#!/usr/bin/env bash
set -uo pipefail

# ==============================================================================
# Incremental Docker image sync to Aliyun ACR via skopeo (+ docker fallback)
# - 100% compatible with tech-shrimp/docker_image_pusher images.txt syntax
#   (supports comments, --platform=os/arch[/variant], @sha256:..., duplicate
#    image names across namespaces -> <namespace>_<name>:<tag>)
# - Pinned version tags: check Aliyun ACR first, skip if present (0 upstream hits)
# - Floating tags: zero-quota Docker Hub HEAD digest + cached state comparison,
#   falling back to skopeo inspect when cache is cold
# - Automatic docker pull/push fallback for images whose chunked/OCI upload is
#   rejected by Aliyun ACR (e.g. "unknown: blob type invalid")
# - Per-image fault tolerance + Markdown job summary
# ==============================================================================

IMAGES_FILE="${IMAGES_FILE:-images.txt}"
SYNC_MODE="${SYNC_MODE:-incremental}"     # incremental | force
EVENT_NAME="${EVENT_NAME:-workflow_dispatch}"
BEFORE_SHA="${BEFORE_SHA:-}"
AFTER_SHA="${AFTER_SHA:-HEAD}"
TARGET_IMAGES="${TARGET_IMAGES:-}"
DRY_RUN="${DRY_RUN:-false}"
STATE_FILE="${STATE_FILE:-${RUNNER_TEMP:-/tmp}/docker-sync-cache/sync-state.json}"
SKOPEO_INSPECT_TIMEOUT="${SKOPEO_INSPECT_TIMEOUT:-60}"
SKOPEO_COPY_TIMEOUT="${SKOPEO_COPY_TIMEOUT:-480}"
SKOPEO_COPY_ATTEMPTS="${SKOPEO_COPY_ATTEMPTS:-2}"
DOCKER_FALLBACK_TIMEOUT="${DOCKER_FALLBACK_TIMEOUT:-600}"
VERIFY_CACHED_DEST="${VERIFY_CACHED_DEST:-auto}" # auto | true | false
SYNC_WORKERS="${SYNC_WORKERS:-1}"

if ! [[ "$SYNC_WORKERS" =~ ^[0-9]+$ ]] || [[ "$SYNC_WORKERS" -lt 1 ]]; then
  SYNC_WORKERS=1
fi

ALIYUN_REGISTRY="${ALIYUN_REGISTRY:-}"
ALIYUN_NAME_SPACE="${ALIYUN_NAME_SPACE:-}"
ALIYUN_REGISTRY_USER="${ALIYUN_REGISTRY_USER:-}"
ALIYUN_REGISTRY_PASSWORD="${ALIYUN_REGISTRY_PASSWORD:-}"
DOCKERHUB_USERNAME="${DOCKERHUB_USERNAME:-}"
DOCKERHUB_TOKEN="${DOCKERHUB_TOKEN:-}"

if [[ "$DRY_RUN" != "true" ]]; then
  for var in ALIYUN_REGISTRY ALIYUN_NAME_SPACE ALIYUN_REGISTRY_USER ALIYUN_REGISTRY_PASSWORD; do
    if [[ -z "${!var}" ]]; then
      echo "::error::Missing required environment variable: $var"
      exit 1
    fi
  done
else
  ALIYUN_REGISTRY="${ALIYUN_REGISTRY:-registry.example.com}"
  ALIYUN_NAME_SPACE="${ALIYUN_NAME_SPACE:-demo-ns}"
fi

if ! mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || [[ ! -w "$(dirname "$STATE_FILE")" ]]; then
  STATE_FILE="${RUNNER_TEMP:-/tmp}/docker-sync-cache/sync-state.json"
  mkdir -p "$(dirname "$STATE_FILE")"
fi
if [[ ! -s "$STATE_FILE" ]]; then
  printf '{}\n' > "$STATE_FILE"
fi
STATE_LOCK="${STATE_FILE}.lock"

# Strip CR and leading/trailing whitespace
trim_line() {
  local s="$1"
  s="${s%$'\r'}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

is_ignored_line() {
  local s
  s="$(trim_line "$1")"
  [[ -z "$s" || "$s" == \#* ]]
}

# Parse an images.txt line into globals:
#   PARSED_PLATFORM, PARSED_PLATFORM_PREFIX, PARSED_SRC_IMAGE,
#   PARSED_IMAGE_NO_DIGEST, PARSED_NAME_SPACE, PARSED_IMAGE_NAME,
#   PARSED_TAG, PARSED_IMAGE_NAME_TAG, PARSED_HAS_DIGEST
parse_image_line() {
  local raw="$1"
  local line
  line="$(trim_line "$raw")"

  PARSED_PLATFORM=""
  PARSED_PLATFORM_PREFIX=""
  PARSED_SRC_IMAGE=""
  PARSED_IMAGE_NO_DIGEST=""
  PARSED_NAME_SPACE=""
  PARSED_IMAGE_NAME=""
  PARSED_TAG=""
  PARSED_IMAGE_NAME_TAG=""
  PARSED_HAS_DIGEST="false"

  # Extract optional --platform=xxx or --platform xxx
  if [[ "$line" =~ --platform[[:space:]=]([^[:space:]]+) ]]; then
    PARSED_PLATFORM="${BASH_REMATCH[1]}"
    PARSED_PLATFORM_PREFIX="${PARSED_PLATFORM//\//_}_"
  fi

  # Last whitespace-separated token is the image reference
  PARSED_SRC_IMAGE="$(awk '{print $NF}' <<< "$line")"
  if [[ "$PARSED_SRC_IMAGE" == *@* ]]; then
    PARSED_HAS_DIGEST="true"
  fi

  # Strip @sha256:... for target naming (compatible with original script)
  PARSED_IMAGE_NO_DIGEST="${PARSED_SRC_IMAGE%%@*}"

  # Extract name:tag (last slash component)
  PARSED_IMAGE_NAME_TAG="${PARSED_IMAGE_NO_DIGEST##*/}"

  # Extract namespace matching original behavior:
  #   NF==1 -> ""
  #   NF==2 -> $1
  #   NF==3 -> $2
  #   NF>3  -> $(NF-1)
  PARSED_NAME_SPACE="$(awk -F'/' '{
    if (NF >= 3) print $(NF-1);
    else if (NF == 2) print $1;
    else print "";
  }' <<< "$PARSED_IMAGE_NO_DIGEST")"

  if [[ "$PARSED_IMAGE_NAME_TAG" == *:* ]]; then
    PARSED_IMAGE_NAME="${PARSED_IMAGE_NAME_TAG%%:*}"
    PARSED_TAG="${PARSED_IMAGE_NAME_TAG#*:}"
  else
    PARSED_IMAGE_NAME="$PARSED_IMAGE_NAME_TAG"
    PARSED_TAG="latest"
    PARSED_IMAGE_NAME_TAG="${PARSED_IMAGE_NAME}:latest"
  fi

  # Normalize source image if it has neither tag nor digest -> append :latest
  if [[ "$PARSED_HAS_DIGEST" == "false" && "${PARSED_SRC_IMAGE##*/}" != *:* ]]; then
    PARSED_SRC_IMAGE="${PARSED_SRC_IMAGE}:latest"
  fi
}

# Classify whether a tag is immutable/pinned vs floating/rolling
is_pinned_tag() {
  local tag="$1"
  local has_digest="$2"

  if [[ "$has_digest" == "true" ]]; then
    return 0
  fi

  # Exact numeric semver / dated tags, e.g. 8.0.32, 4.4, v3.5.5, v2.5.0-beta,
  # 4.40.0-20260120, 144.0-chromedriver-144.0-grid-4.40.0-20260120,
  # RELEASE.2026-09-16T00-00-00Z
  if [[ "$tag" =~ ^v?[0-9]+\.[0-9]+(\.[0-9]+)?([-._].*)?$ ]]; then
    return 0
  fi
  if [[ "$tag" =~ ^RELEASE\.[0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
    return 0
  fi

  return 1
}

# Build skopeo global platform override flags array SKOPEO_GLOBAL_OPTS
build_platform_opts() {
  local platform="$1"
  SKOPEO_GLOBAL_OPTS=()

  if [[ -z "$platform" ]]; then
    SKOPEO_GLOBAL_OPTS=(--override-os linux --override-arch amd64)
    return
  fi

  local IFS='/'
  read -r os arch variant <<< "$platform"
  [[ -n "${os:-}" ]] && SKOPEO_GLOBAL_OPTS+=(--override-os "$os")
  [[ -n "${arch:-}" ]] && SKOPEO_GLOBAL_OPTS+=(--override-arch "$arch")
  [[ -n "${variant:-}" ]] && SKOPEO_GLOBAL_OPTS+=(--override-variant "$variant")
}

# State cache helpers (maps "<dest_image>" -> "<upstream_head_digest>")
state_get() {
  local key="$1"
  python3 - "$STATE_FILE" "$key" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    val = data.get(sys.argv[2], "")
    if isinstance(val, str):
        print(val, end="")
except Exception:
    pass
PY
}

state_set() {
  local key="$1"
  local val="$2"
  [[ -z "$val" ]] && return 0
  (
    flock -x 9
    python3 - "$STATE_FILE" "$key" "$val" <<'PY'
import json, os, sys
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        data = {}
except Exception:
    data = {}
data[key] = val
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
os.replace(tmp, path)
PY
  ) 9>"$STATE_LOCK"
}

# Zero-quota HEAD digest query for Docker Hub (HEAD does NOT consume pull quota)
dockerhub_head_digest() {
  local ref="$1"
  python3 - "$ref" <<'PY'
import base64, json, os, sys, urllib.request

ref = sys.argv[1]
if "@" in ref:
    sys.exit(0)

parts = ref.split("/")
if len(parts) == 1:
    repo_tag = "library/" + parts[0]
elif "." in parts[0] or ":" in parts[0] or parts[0] == "localhost":
    if parts[0] in ("docker.io", "registry-1.docker.io", "index.docker.io"):
        rest = parts[1:]
        repo_tag = ("library/" + rest[0]) if len(rest) == 1 else "/".join(rest)
    else:
        sys.exit(0)
else:
    repo_tag = "/".join(parts)

if ":" in repo_tag.rsplit("/", 1)[-1]:
    repo, tag = repo_tag.rsplit(":", 1)
else:
    repo, tag = repo_tag, "latest"

tok_headers = {}
user = os.environ.get("DOCKERHUB_USERNAME", "")
pwd = os.environ.get("DOCKERHUB_TOKEN", "")
if user and pwd:
    basic = base64.b64encode(f"{user}:{pwd}".encode()).decode()
    tok_headers["Authorization"] = f"Basic {basic}"

try:
    tok_url = f"https://auth.docker.io/token?service=registry.docker.io&scope=repository:{repo}:pull"
    req_tok = urllib.request.Request(tok_url, headers=tok_headers)
    with urllib.request.urlopen(req_tok, timeout=15) as r:
        token = json.loads(r.read().decode())["token"]

    req_head = urllib.request.Request(
        f"https://registry-1.docker.io/v2/{repo}/manifests/{tag}",
        method="HEAD",
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": ", ".join([
                "application/vnd.oci.image.index.v1+json",
                "application/vnd.docker.distribution.manifest.list.v2+json",
                "application/vnd.docker.distribution.manifest.v2+json",
                "application/vnd.oci.image.manifest.v1+json",
            ]),
        },
    )
    with urllib.request.urlopen(req_head, timeout=15) as r:
        digest = r.headers.get("Docker-Content-Digest", "")
        if digest:
            print(digest, end="")
except Exception:
    pass
PY
}

# Step 1: Scan FULL images.txt (+ target_images if any) to detect cross-namespace duplicates
declare -A temp_map=()
declare -A duplicate_images=()
declare -a all_lines=()

if [[ -f "$IMAGES_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    if is_ignored_line "$line"; then
      continue
    fi
    cleaned="$(trim_line "$line")"
    all_lines+=("$cleaned")
  done < "$IMAGES_FILE"
fi

declare -a extra_target_lines=()
if [[ -n "$TARGET_IMAGES" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    if is_ignored_line "$line"; then
      continue
    fi
    extra_target_lines+=("$(trim_line "$line")")
  done < <(printf '%s\n' "$TARGET_IMAGES" | tr ',' '\n')
fi

for line in "${all_lines[@]}" "${extra_target_lines[@]}"; do
  parse_image_line "$line"
  ns_key="${PARSED_NAME_SPACE}_"
  if [[ -n "${temp_map[$PARSED_IMAGE_NAME]:-}" ]]; then
    if [[ "${temp_map[$PARSED_IMAGE_NAME]}" != "$ns_key" ]]; then
      duplicate_images["$PARSED_IMAGE_NAME"]="true"
    fi
  else
    temp_map["$PARSED_IMAGE_NAME"]="$ns_key"
  fi
done

# Step 2: Determine candidate lines to process based on trigger event & inputs
declare -a target_lines=()
SELECTION_REASON=""

if [[ ${#extra_target_lines[@]} -gt 0 ]]; then
  target_lines=("${extra_target_lines[@]}")
  SELECTION_REASON="manual target_images input (${#target_lines[@]} item(s))"
elif [[ "$EVENT_NAME" == "push" && -n "$BEFORE_SHA" && "$BEFORE_SHA" != "0000000000000000000000000000000000000000" ]] && git cat-file -e "${BEFORE_SHA}^{commit}" 2>/dev/null; then
  changed_files="$(git diff --name-only "$BEFORE_SHA" "$AFTER_SHA" || true)"
  workflow_changed="false"
  if grep -Eq '^\.github/(workflows/docker\.yaml|scripts/)' <<< "$changed_files"; then
    workflow_changed="true"
  fi

  if [[ "$workflow_changed" == "true" ]]; then
    target_lines=("${all_lines[@]}")
    SELECTION_REASON="push modified workflow/scripts -> incremental scan of all ${#target_lines[@]} image(s)"
  else
    # Only images.txt changed: extract added/modified lines
    declare -A added_names=()
    declare -a diff_lines=()
    while IFS= read -r diff_line; do
      if is_ignored_line "$diff_line"; then
        continue
      fi
      cleaned="$(trim_line "$diff_line")"
      diff_lines+=("$cleaned")
      parse_image_line "$cleaned"
      if [[ -n "${duplicate_images[$PARSED_IMAGE_NAME]:-}" ]]; then
        added_names["$PARSED_IMAGE_NAME"]="true"
      fi
    done < <(git diff --unified=0 "$BEFORE_SHA" "$AFTER_SHA" -- "$IMAGES_FILE" | grep -E '^\+[^+]' | sed 's/^+//' || true)

    # Include any existing lines sharing a newly-conflicting duplicate image name
    declare -A seen_line=()
    for l in "${diff_lines[@]}"; do
      if [[ -z "${seen_line[$l]:-}" ]]; then
        target_lines+=("$l")
        seen_line["$l"]="1"
      fi
    done
    if [[ ${#added_names[@]} -gt 0 ]]; then
      for l in "${all_lines[@]}"; do
        parse_image_line "$l"
        if [[ -n "${added_names[$PARSED_IMAGE_NAME]:-}" && -z "${seen_line[$l]:-}" ]]; then
          target_lines+=("$l")
          seen_line["$l"]="1"
        fi
      done
    fi
    SELECTION_REASON="push modified images.txt -> ${#target_lines[@]} changed/affected image(s)"
  fi
else
  target_lines=("${all_lines[@]}")
  SELECTION_REASON="${EVENT_NAME} (${SYNC_MODE}) -> ${#target_lines[@]} image(s)"
fi

# Deduplicate target_lines while preserving order
declare -A uniq_seen=()
declare -a dedup_targets=()
for l in "${target_lines[@]}"; do
  if [[ -z "${uniq_seen[$l]:-}" ]]; then
    dedup_targets+=("$l")
    uniq_seen["$l"]="1"
  fi
done
target_lines=("${dedup_targets[@]}")

echo "=============================================================================="
echo "Sync selection: ${SELECTION_REASON}"
echo "Sync mode:      ${SYNC_MODE}"
echo "Total images:   ${#target_lines[@]}"
echo "=============================================================================="

if [[ ${#target_lines[@]} -eq 0 ]]; then
  echo "No images to sync."
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### Docker Image Sync Summary"
      echo "- **Selection**: ${SELECTION_REASON}"
      echo "- **Result**: No new or modified images to sync."
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 0
fi

# Compute target image reference in Aliyun ACR
compute_dest_image() {
  local name_space_prefix=""
  if [[ -n "${duplicate_images[$PARSED_IMAGE_NAME]:-}" && -n "$PARSED_NAME_SPACE" ]]; then
    name_space_prefix="${PARSED_NAME_SPACE}_"
  fi
  printf '%s/%s/%s%s%s' \
    "$ALIYUN_REGISTRY" \
    "$ALIYUN_NAME_SPACE" \
    "$PARSED_PLATFORM_PREFIX" \
    "$name_space_prefix" \
    "$PARSED_IMAGE_NAME_TAG"
}

if [[ "$DRY_RUN" == "true" ]]; then
  for line in "${target_lines[@]}"; do
    parse_image_line "$line"
    dest_image="$(compute_dest_image)"
    build_platform_opts "$PARSED_PLATFORM"
    if is_pinned_tag "$PARSED_TAG" "$PARSED_HAS_DIGEST"; then
      kind="pinned"
    else
      kind="floating"
    fi
    printf '[%8s] %-58s -> %-65s (%s)\n' \
      "$kind" "$PARSED_SRC_IMAGE" "$dest_image" "${SKOPEO_GLOBAL_OPTS[*]}"
  done
  exit 0
fi

# Step 3: Authenticate skopeo via temporary authfile
AUTH_FILE="$(mktemp)"
WORK_DIR="$(mktemp -d)"
DOCKER_LOGIN_LOCK="${WORK_DIR}/docker-login.lock"
DOCKER_LOGIN_STAMP="${WORK_DIR}/docker-logged-in"
STDOUT_LOCK="${WORK_DIR}/stdout.lock"
chmod 600 "$AUTH_FILE"
printf '{}\n' > "$AUTH_FILE"
trap 'rm -rf "$AUTH_FILE" "$WORK_DIR"' EXIT

echo "Logging in to Aliyun ACR (${ALIYUN_REGISTRY})..."
if ! skopeo login --authfile "$AUTH_FILE" \
  --username "$ALIYUN_REGISTRY_USER" \
  --password-stdin "$ALIYUN_REGISTRY" <<< "$ALIYUN_REGISTRY_PASSWORD"; then
  echo "::error::Failed to login to Aliyun ACR (${ALIYUN_REGISTRY})"
  exit 1
fi

if [[ -n "$DOCKERHUB_USERNAME" && -n "$DOCKERHUB_TOKEN" ]]; then
  echo "Logging in to Docker Hub (authenticated pull quota)..."
  skopeo login --authfile "$AUTH_FILE" \
    --username "$DOCKERHUB_USERNAME" \
    --password-stdin docker.io <<< "$DOCKERHUB_TOKEN" || \
    echo "::warning::Optional Docker Hub login failed; continuing with anonymous access."
fi

ensure_docker_login() {
  if [[ -f "$DOCKER_LOGIN_STAMP" ]]; then
    return 0
  fi
  (
    flock -x 9
    if [[ -f "$DOCKER_LOGIN_STAMP" ]]; then
      exit 0
    fi
    echo "  Initializing Docker fallback login to Aliyun ACR..."
    docker login --username "$ALIYUN_REGISTRY_USER" --password-stdin "$ALIYUN_REGISTRY" <<< "$ALIYUN_REGISTRY_PASSWORD" || exit 1
    if [[ -n "$DOCKERHUB_USERNAME" && -n "$DOCKERHUB_TOKEN" ]]; then
      docker login --username "$DOCKERHUB_USERNAME" --password-stdin <<< "$DOCKERHUB_TOKEN" || true
    fi
    touch "$DOCKER_LOGIN_STAMP"
  ) 9>"$DOCKER_LOGIN_LOCK"
}

# Decide whether to verify Aliyun ACR existence on HEAD-digest cache hits.
# In "auto" mode, skip redundant cross-border checks Mon-Sat on daily schedule
# runs and run a full ACR integrity verification every Sunday UTC (or on push/dispatch).
should_verify_cached_dest() {
  case "$VERIFY_CACHED_DEST" in
    true|TRUE|1) return 0 ;;
    false|FALSE|0) return 1 ;;
    *)
      if [[ "$EVENT_NAME" == "schedule" && "$(date -u +%u)" != "7" ]]; then
        return 1
      fi
      return 0
      ;;
  esac
}

# Inspect helper returning "Digest|Created|layer1,layer2,..."
inspect_fingerprint() {
  local ref="$1"
  timeout --kill-after=15s "$SKOPEO_INSPECT_TIMEOUT" \
    skopeo --command-timeout "${SKOPEO_INSPECT_TIMEOUT}s" "${SKOPEO_GLOBAL_OPTS[@]}" inspect \
    --authfile "$AUTH_FILE" \
    --retry-times 2 \
    --format '{{.Digest}}|{{.Created}}|{{range .Layers}}{{.}},{{end}}' \
    "docker://${ref}" 2>/dev/null
}

# Quick existence check on destination registry
dest_exists() {
  local ref="$1"
  timeout --kill-after=15s "$SKOPEO_INSPECT_TIMEOUT" \
    skopeo --command-timeout "${SKOPEO_INSPECT_TIMEOUT}s" "${SKOPEO_GLOBAL_OPTS[@]}" inspect \
    --authfile "$AUTH_FILE" \
    --raw \
    --retry-times 2 \
    "docker://${ref}" >/dev/null 2>&1
}

# Copy with skopeo first (with per-attempt hard timeout to prevent stalled TCP
# uploads from blocking the whole 60m job); on Aliyun ACR blob/manifest rejection
# or repeated skopeo timeouts, fall back to timeout-bounded docker pull/push.
copy_image() {
  local src="$1"
  local dst="$2"
  local platform="$3"
  local attempt err_log err_text rc

  for ((attempt = 1; attempt <= SKOPEO_COPY_ATTEMPTS; attempt++)); do
    err_log="$(mktemp)"
    timeout --kill-after=30s "$SKOPEO_COPY_TIMEOUT" \
      skopeo --command-timeout "${SKOPEO_COPY_TIMEOUT}s" "${SKOPEO_GLOBAL_OPTS[@]}" copy \
      --authfile "$AUTH_FILE" \
      --retry-times 2 \
      "docker://${src}" "docker://${dst}" 2>"$err_log"
    rc=$?

    if [[ "$rc" -eq 0 ]]; then
      rm -f "$err_log"
      return 0
    fi

    err_text="$(cat "$err_log")"
    rm -f "$err_log"
    [[ -n "$err_text" ]] && echo "$err_text"

    # Do NOT waste pull quota retrying immediately if Docker Hub rate-limited us
    if grep -qi "toomanyrequests" <<< "$err_text"; then
      echo "::warning::Hit Docker Hub unauthenticated pull rate limit for ${src}; consider adding DOCKERHUB_USERNAME/DOCKERHUB_TOKEN secrets."
      return 1
    fi

    if [[ "$rc" -eq 124 || "$rc" -eq 137 ]] || grep -qiE "context deadline exceeded|i/o timeout|connection reset|unexpected EOF|TLS handshake timeout" <<< "$err_text"; then
      echo "::warning::skopeo copy attempt ${attempt}/${SKOPEO_COPY_ATTEMPTS} timed out or hit transient network error (rc=${rc}, limit=${SKOPEO_COPY_TIMEOUT}s) for ${src}"
      if [[ "$attempt" -lt "$SKOPEO_COPY_ATTEMPTS" ]]; then
        echo "  Re-establishing fresh connection in 5s..."
        sleep 5
        continue
      fi
      break
    fi

    # Non-network registry rejection (e.g. Aliyun ACR rejecting OCI zstd layers with "blob type invalid"):
    # first try streaming v2s2 + gzip re-compression via skopeo before falling back to docker pull/push.
    if grep -qiE "blob type invalid|manifest invalid|unsupported.*media|zstd" <<< "$err_text"; then
      echo "  Retrying skopeo copy with v2s2 + gzip compression for Aliyun ACR compatibility..."
      err_log="$(mktemp)"
      timeout --kill-after=30s "$SKOPEO_COPY_TIMEOUT" \
        skopeo --command-timeout "${SKOPEO_COPY_TIMEOUT}s" "${SKOPEO_GLOBAL_OPTS[@]}" copy \
        --authfile "$AUTH_FILE" \
        --format v2s2 \
        --dest-compress-format gzip \
        --retry-times 2 \
        "docker://${src}" "docker://${dst}" 2>"$err_log"
      rc=$?
      if [[ "$rc" -eq 0 ]]; then
        rm -f "$err_log"
        return 0
      fi
      err_text="$(cat "$err_log")"
      rm -f "$err_log"
      [[ -n "$err_text" ]] && echo "$err_text"
    fi

    # Otherwise go straight to docker fallback
    break
  done

  # Fallback to standard Docker daemon pull/tag/push (handles Aliyun ACR "blob type invalid" chunked rejections)
  echo "  Falling back to docker pull/tag/push (timeout=${DOCKER_FALLBACK_TIMEOUT}s per phase)..."
  if ! ensure_docker_login; then
    return 1
  fi

  local -a pull_args=()
  if [[ -n "$platform" ]]; then
    pull_args=(--platform "$platform")
  else
    pull_args=(--platform "linux/amd64")
  fi

  if timeout --kill-after=30s "$DOCKER_FALLBACK_TIMEOUT" docker pull "${pull_args[@]}" "$src" \
    && docker tag "$src" "$dst" \
    && timeout --kill-after=30s "$DOCKER_FALLBACK_TIMEOUT" docker push "$dst"; then
    docker rmi "$dst" "$src" >/dev/null 2>&1 || true
    return 0
  fi

  docker rmi "$dst" "$src" >/dev/null 2>&1 || true
  return 1
}

COPIED_COUNT=0
SKIPPED_PINNED_COUNT=0
SKIPPED_CACHED_COUNT=0
SKIPPED_UNCHANGED_COUNT=0
FAILED_COUNT=0

declare -a COPIED_LIST=()
declare -a FAILED_LIST=()

total="${#target_lines[@]}"

process_one_image() {
  local idx="$1"
  local line="$2"
  local log_file="${WORK_DIR}/log_${idx}.txt"
  local res_file="${WORK_DIR}/res_${idx}.tsv"

  {
    parse_image_line "$line"
    local dest_image
    dest_image="$(compute_dest_image)"
    build_platform_opts "$PARSED_PLATFORM"

    local pinned="false"
    if is_pinned_tag "$PARSED_TAG" "$PARSED_HAS_DIGEST"; then
      pinned="true"
    fi

    echo ""
    echo "[$idx/$total] ${PARSED_SRC_IMAGE} -> ${dest_image} (pinned=${pinned}, platform=${PARSED_PLATFORM:-linux/amd64})"

    local src_head_digest=""
    if [[ "$SYNC_MODE" != "force" ]]; then
      if [[ "$pinned" == "true" ]]; then
        if dest_exists "$dest_image"; then
          echo "  -> SKIP (pinned tag already exists in Aliyun ACR; 0 upstream requests)"
          printf 'SKIPPED_PINNED\t%s\t%s\t0\n' "$PARSED_SRC_IMAGE" "$dest_image" > "$res_file"
          return 0
        fi
        echo "  -> Pinned tag not yet in Aliyun ACR; copying..."
      else
        # 1) Zero-quota Docker Hub HEAD digest + cached state check
        src_head_digest="$(dockerhub_head_digest "$PARSED_SRC_IMAGE" || true)"
        local cached_head_digest
        cached_head_digest="$(state_get "$dest_image" || true)"

        if [[ -n "$src_head_digest" && -n "$cached_head_digest" && "$src_head_digest" == "$cached_head_digest" ]]; then
          if ! should_verify_cached_dest; then
            echo "  -> SKIP (upstream HEAD digest unchanged in cache: ${src_head_digest}; fast-path)"
            printf 'SKIPPED_CACHED\t%s\t%s\t0\n' "$PARSED_SRC_IMAGE" "$dest_image" > "$res_file"
            return 0
          fi
          if dest_exists "$dest_image"; then
            echo "  -> SKIP (upstream HEAD digest unchanged in cache: ${src_head_digest}; ACR verified)"
            printf 'SKIPPED_CACHED\t%s\t%s\t0\n' "$PARSED_SRC_IMAGE" "$dest_image" > "$res_file"
            return 0
          fi
        fi

        # 2) Inspect Aliyun ACR destination
        local dst_fp
        dst_fp="$(inspect_fingerprint "$dest_image" || true)"
        if [[ -n "$dst_fp" ]]; then
          local dst_digest dst_created dst_layers
          IFS='|' read -r dst_digest dst_created dst_layers <<< "$dst_fp"

          # Fast-path: single-arch image where upstream HEAD digest directly equals ACR digest
          if [[ -n "$src_head_digest" && "$src_head_digest" == "$dst_digest" ]]; then
            echo "  -> SKIP (upstream HEAD digest matches ACR digest: ${dst_digest}; 0 pull quota used)"
            state_set "$dest_image" "$src_head_digest"
            printf 'SKIPPED_UNCHANGED\t%s\t%s\t0\n' "$PARSED_SRC_IMAGE" "$dest_image" > "$res_file"
            return 0
          fi

          # Cold-cache fallback: inspect upstream manifest via skopeo
          local src_fp
          src_fp="$(inspect_fingerprint "$PARSED_SRC_IMAGE" || true)"
          if [[ -z "$src_fp" ]]; then
            echo "::warning::Failed to inspect upstream image ${PARSED_SRC_IMAGE}; will attempt direct copy."
          else
            local src_digest src_created src_layers
            IFS='|' read -r src_digest src_created src_layers <<< "$src_fp"
            if [[ -n "$src_digest" && "$src_digest" == "$dst_digest" ]]; then
              echo "  -> SKIP (digest unchanged: ${src_digest})"
              state_set "$dest_image" "$src_head_digest"
              printf 'SKIPPED_UNCHANGED\t%s\t%s\t0\n' "$PARSED_SRC_IMAGE" "$dest_image" > "$res_file"
              return 0
            fi
            if [[ -n "$src_layers" && "$src_layers" == "$dst_layers" && -n "$src_created" && "$src_created" == "$dst_created" ]]; then
              echo "  -> SKIP (layers & created timestamp unchanged)"
              state_set "$dest_image" "$src_head_digest"
              printf 'SKIPPED_UNCHANGED\t%s\t%s\t0\n' "$PARSED_SRC_IMAGE" "$dest_image" > "$res_file"
              return 0
            fi
            echo "  -> Upstream updated (src=${src_digest}, dst=${dst_digest}); copying..."
          fi
        else
          echo "  -> Not found in Aliyun ACR; copying..."
        fi
      fi
    else
      src_head_digest="$(dockerhub_head_digest "$PARSED_SRC_IMAGE" || true)"
      echo "  -> Force mode; copying..."
    fi

    local img_start_ts img_elapsed
    img_start_ts="$(date +%s)"
    if copy_image "$PARSED_SRC_IMAGE" "$dest_image" "$PARSED_PLATFORM"; then
      img_elapsed="$(( $(date +%s) - img_start_ts ))"
      echo "  -> COPIED OK (${img_elapsed}s)"
      if [[ -z "$src_head_digest" && "$pinned" != "true" ]]; then
        src_head_digest="$(dockerhub_head_digest "$PARSED_SRC_IMAGE" || true)"
      fi
      state_set "$dest_image" "$src_head_digest"
      printf 'COPIED\t%s\t%s\t%s\n' "$PARSED_SRC_IMAGE" "$dest_image" "$img_elapsed" > "$res_file"
    else
      img_elapsed="$(( $(date +%s) - img_start_ts ))"
      echo "::error::Failed to sync ${PARSED_SRC_IMAGE} -> ${dest_image} (${img_elapsed}s)"
      printf 'FAILED\t%s\t%s\t%s\n' "$PARSED_SRC_IMAGE" "$dest_image" "$img_elapsed" > "$res_file"
    fi
  } > "$log_file" 2>&1

  (
    flock -x 9
    cat "$log_file"
  ) 9>"$STDOUT_LOCK"
}

if [[ "$SYNC_WORKERS" -gt 1 && "$total" -gt 1 ]]; then
  echo "Running with ${SYNC_WORKERS} parallel sync worker(s) (state: ${STATE_FILE})..."
  declare -a worker_pids=()
  for i in "${!target_lines[@]}"; do
    idx=$((i + 1))
    while (( $(jobs -rp | wc -l) >= SYNC_WORKERS )); do
      wait -n 2>/dev/null || true
    done
    ( process_one_image "$idx" "${target_lines[$i]}" ) &
    worker_pids+=($!)
  done
  for pid in "${worker_pids[@]}"; do
    wait "$pid" || true
  done
else
  echo "Running sequentially (state: ${STATE_FILE})..."
  for i in "${!target_lines[@]}"; do
    idx=$((i + 1))
    process_one_image "$idx" "${target_lines[$i]}"
  done
fi

for ((idx = 1; idx <= total; idx++)); do
  res_file="${WORK_DIR}/res_${idx}.tsv"
  if [[ ! -f "$res_file" ]]; then
    FAILED_COUNT=$((FAILED_COUNT + 1))
    FAILED_LIST+=("item #${idx} (missing worker result)")
    continue
  fi
  IFS=$'\t' read -r res_status res_src res_dst res_elapsed < "$res_file"
  case "$res_status" in
    COPIED)
      COPIED_COUNT=$((COPIED_COUNT + 1))
      COPIED_LIST+=("${res_src} -> ${res_dst} (${res_elapsed}s)")
      ;;
    SKIPPED_PINNED)
      SKIPPED_PINNED_COUNT=$((SKIPPED_PINNED_COUNT + 1))
      ;;
    SKIPPED_CACHED)
      SKIPPED_CACHED_COUNT=$((SKIPPED_CACHED_COUNT + 1))
      ;;
    SKIPPED_UNCHANGED)
      SKIPPED_UNCHANGED_COUNT=$((SKIPPED_UNCHANGED_COUNT + 1))
      ;;
    *)
      FAILED_COUNT=$((FAILED_COUNT + 1))
      FAILED_LIST+=("${res_src} -> ${res_dst} (${res_elapsed}s)")
      ;;
  esac
done

echo ""
echo "=============================================================================="
echo "Sync completed:"
echo "  Copied:                  ${COPIED_COUNT}"
echo "  Skipped (pinned):        ${SKIPPED_PINNED_COUNT}"
echo "  Skipped (HEAD cached):   ${SKIPPED_CACHED_COUNT}"
echo "  Skipped (same digest):   ${SKIPPED_UNCHANGED_COUNT}"
echo "  Failed:                  ${FAILED_COUNT}"
echo "=============================================================================="

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### Docker Image Sync Summary"
    echo ""
    echo "- **Selection**: ${SELECTION_REASON}"
    echo "- **Mode**: \`${SYNC_MODE}\`"
    echo ""
    echo "| Status | Count |"
    echo "|---|---:|"
    echo "| Copied | ${COPIED_COUNT} |"
    echo "| Skipped (pinned already in ACR) | ${SKIPPED_PINNED_COUNT} |"
    echo "| Skipped (zero-quota HEAD cache hit) | ${SKIPPED_CACHED_COUNT} |"
    echo "| Skipped (digest/layers unchanged) | ${SKIPPED_UNCHANGED_COUNT} |"
    echo "| Failed | ${FAILED_COUNT} |"

    if [[ ${#COPIED_LIST[@]} -gt 0 ]]; then
      echo ""
      echo "#### Copied Images"
      for item in "${COPIED_LIST[@]}"; do
        echo "- \`${item}\`"
      done
    fi

    if [[ ${#FAILED_LIST[@]} -gt 0 ]]; then
      echo ""
      echo "#### Failed Images"
      for item in "${FAILED_LIST[@]}"; do
        echo "- \`${item}\`"
      done
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [[ "$FAILED_COUNT" -gt 0 ]]; then
  echo "::warning::${FAILED_COUNT} image(s) failed to sync (all other images were processed)."
  exit 1
fi
