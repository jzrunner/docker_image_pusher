#!/usr/bin/env bash
set -uo pipefail

# ==============================================================================
# Incremental Docker image sync to Aliyun ACR via skopeo
# - 100% compatible with tech-shrimp/docker_image_pusher images.txt syntax
#   (supports comments, --platform=os/arch[/variant], @sha256:..., duplicate
#    image names across namespaces -> <namespace>_<name>:<tag>)
# - Pinned version tags: check Aliyun ACR first, skip if present (0 upstream hits)
# - Floating tags: compare upstream vs Aliyun ACR digest/layers, copy only on diff
# - Per-image fault tolerance + Markdown job summary
# ==============================================================================

IMAGES_FILE="${IMAGES_FILE:-images.txt}"
SYNC_MODE="${SYNC_MODE:-incremental}"     # incremental | force
EVENT_NAME="${EVENT_NAME:-workflow_dispatch}"
BEFORE_SHA="${BEFORE_SHA:-}"
AFTER_SHA="${AFTER_SHA:-HEAD}"
TARGET_IMAGES="${TARGET_IMAGES:-}"
DRY_RUN="${DRY_RUN:-false}"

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
chmod 600 "$AUTH_FILE"
printf '{}\n' > "$AUTH_FILE"
trap 'rm -f "$AUTH_FILE"' EXIT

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

# Inspect helper returning "Digest|Created|layer1,layer2,..."
inspect_fingerprint() {
  local ref="$1"
  skopeo "${SKOPEO_GLOBAL_OPTS[@]}" inspect \
    --authfile "$AUTH_FILE" \
    --retry-times 3 \
    --format '{{.Digest}}|{{.Created}}|{{range .Layers}}{{.}},{{end}}' \
    "docker://${ref}" 2>/dev/null
}

# Quick existence check on destination registry
dest_exists() {
  local ref="$1"
  skopeo "${SKOPEO_GLOBAL_OPTS[@]}" inspect \
    --authfile "$AUTH_FILE" \
    --raw \
    --retry-times 2 \
    "docker://${ref}" >/dev/null 2>&1
}

copy_image() {
  local src="$1"
  local dst="$2"
  local err_log
  err_log="$(mktemp)"

  if skopeo "${SKOPEO_GLOBAL_OPTS[@]}" copy \
      --authfile "$AUTH_FILE" \
      --retry-times 3 \
      "docker://${src}" "docker://${dst}" 2>"$err_log"; then
    rm -f "$err_log"
    return 0
  fi

  echo "  Default copy failed, retrying with Docker v2s2 manifest format..."
  cat "$err_log"
  if skopeo "${SKOPEO_GLOBAL_OPTS[@]}" copy \
      --authfile "$AUTH_FILE" \
      --retry-times 3 \
      --format v2s2 \
      "docker://${src}" "docker://${dst}" 2>"$err_log"; then
    rm -f "$err_log"
    return 0
  fi

  cat "$err_log"
  rm -f "$err_log"
  return 1
}

COPIED_COUNT=0
SKIPPED_PINNED_COUNT=0
SKIPPED_UNCHANGED_COUNT=0
FAILED_COUNT=0

declare -a COPIED_LIST=()
declare -a FAILED_LIST=()

idx=0
total="${#target_lines[@]}"

for line in "${target_lines[@]}"; do
  idx=$((idx + 1))
  parse_image_line "$line"
  dest_image="$(compute_dest_image)"
  build_platform_opts "$PARSED_PLATFORM"

  pinned="false"
  if is_pinned_tag "$PARSED_TAG" "$PARSED_HAS_DIGEST"; then
    pinned="true"
  fi

  echo ""
  echo "[$idx/$total] ${PARSED_SRC_IMAGE} -> ${dest_image} (pinned=${pinned}, platform=${PARSED_PLATFORM:-linux/amd64})"

  if [[ "$SYNC_MODE" != "force" ]]; then
    if [[ "$pinned" == "true" ]]; then
      if dest_exists "$dest_image"; then
        echo "  -> SKIP (pinned tag already exists in Aliyun ACR; 0 upstream requests)"
        SKIPPED_PINNED_COUNT=$((SKIPPED_PINNED_COUNT + 1))
        continue
      fi
      echo "  -> Pinned tag not yet in Aliyun ACR; copying..."
    else
      dst_fp="$(inspect_fingerprint "$dest_image" || true)"
      if [[ -n "$dst_fp" ]]; then
        src_fp="$(inspect_fingerprint "$PARSED_SRC_IMAGE" || true)"
        if [[ -z "$src_fp" ]]; then
          echo "::warning::Failed to inspect upstream image ${PARSED_SRC_IMAGE}; will attempt direct copy."
        else
          IFS='|' read -r src_digest src_created src_layers <<< "$src_fp"
          IFS='|' read -r dst_digest dst_created dst_layers <<< "$dst_fp"
          if [[ -n "$src_digest" && "$src_digest" == "$dst_digest" ]]; then
            echo "  -> SKIP (digest unchanged: ${src_digest})"
            SKIPPED_UNCHANGED_COUNT=$((SKIPPED_UNCHANGED_COUNT + 1))
            continue
          fi
          if [[ -n "$src_layers" && "$src_layers" == "$dst_layers" && -n "$src_created" && "$src_created" == "$dst_created" ]]; then
            echo "  -> SKIP (layers & created timestamp unchanged)"
            SKIPPED_UNCHANGED_COUNT=$((SKIPPED_UNCHANGED_COUNT + 1))
            continue
          fi
          echo "  -> Upstream updated (src=${src_digest}, dst=${dst_digest}); copying..."
        fi
      else
        echo "  -> Not found in Aliyun ACR; copying..."
      fi
    fi
  else
    echo "  -> Force mode; copying..."
  fi

  if copy_image "$PARSED_SRC_IMAGE" "$dest_image"; then
    echo "  -> COPIED OK"
    COPIED_COUNT=$((COPIED_COUNT + 1))
    COPIED_LIST+=("${PARSED_SRC_IMAGE} -> ${dest_image}")
  else
    echo "::error::Failed to sync ${PARSED_SRC_IMAGE} -> ${dest_image}"
    FAILED_COUNT=$((FAILED_COUNT + 1))
    FAILED_LIST+=("${PARSED_SRC_IMAGE} -> ${dest_image}")
  fi
done

echo ""
echo "=============================================================================="
echo "Sync completed:"
echo "  Copied:            ${COPIED_COUNT}"
echo "  Skipped (pinned):  ${SKIPPED_PINNED_COUNT}"
echo "  Skipped (same):    ${SKIPPED_UNCHANGED_COUNT}"
echo "  Failed:            ${FAILED_COUNT}"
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
