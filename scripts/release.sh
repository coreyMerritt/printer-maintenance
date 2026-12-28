#!/usr/bin/env bash

set -xeuo pipefail

# Ensure our starting dir is the repo root
repo_root="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
cd "$repo_root"

IMAGE_REPOSITORY="ghcr.io/coreymerritt/printer-maintenance"
REGISTRY="ghcr.io"
REGISTRY_USER="coreyMerritt"
CHART_FILE="deploy/chart/Chart.yaml"
REMOTE="origin"
BASE_BRANCH="master"

# Reads a top-level scalar from Chart.yaml, stripping any quotes
chart_field() {
  local field="$1"
  grep -E "^${field}:" "$CHART_FILE" | head -n 1 | sed -E "s/^${field}:[[:space:]]*//; s/[\"']//g; s/[[:space:]]+$//"
}

# Version checks
chart_version="$(chart_field version)"
app_version="$(chart_field appVersion)"
if [[ "$app_version" != "$chart_version" ]]; then
  echo "ERROR: appVersion (${app_version}) must equal chart version (${chart_version})." >&2
  exit 1
fi
if [[ ! "$app_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: version (${app_version}) must be x.y.z." >&2
  exit 1
fi
version="$app_version"
tag="$version"
image="${IMAGE_REPOSITORY}:${version}"

# Clean tree
if [[ -n "$(git status --porcelain)" ]]; then
  echo "ERROR: working tree is not clean. Commit or remove changes before releasing." >&2
  exit 1
fi

# HEAD must be the freshly fetched base branch
git fetch --quiet "$REMOTE" "$BASE_BRANCH"
head_commit="$(git rev-parse HEAD)"
base_commit="$(git rev-parse "refs/remotes/${REMOTE}/${BASE_BRANCH}")"
if [[ "$head_commit" != "$base_commit" ]]; then
  echo "ERROR: HEAD (${head_commit}) is not ${REMOTE}/${BASE_BRANCH} (${base_commit})." >&2
  exit 1
fi

# Tag checks: an existing tag is only acceptable if it points at HEAD (so reruns work)
local_tag_commit="$(git rev-parse -q --verify "refs/tags/${tag}^{commit}" || true)"
if [[ -n "$local_tag_commit" && "$local_tag_commit" != "$head_commit" ]]; then
  echo "ERROR: local tag ${tag} points at ${local_tag_commit}, not HEAD." >&2
  exit 1
fi
remote_tag_lines="$(git ls-remote --tags "$REMOTE" "refs/tags/${tag}")"
remote_tag_commit="$(awk -v ref="refs/tags/${tag}" '
  $2 == ref "^{}" { peeled = $1 }
  $2 == ref       { direct = $1 }
  END { if (peeled != "") print peeled; else print direct }
' <<<"$remote_tag_lines")"
if [[ -n "$remote_tag_commit" && "$remote_tag_commit" != "$head_commit" ]]; then
  echo "ERROR: remote tag ${tag} points at ${remote_tag_commit}, not HEAD." >&2
  exit 1
fi

# Build and push the image
docker build -t "$image" .
if ! docker push "$image"; then
  echo "Push failed; logging in to ${REGISTRY} and retrying once."
  # Keep the secret out of the trace
  set +x
  token="$(op read op://personal-cli/printer-maintenance/GHCR)"
  printf '%s' "$token" | docker login "$REGISTRY" --username "$REGISTRY_USER" --password-stdin
  unset token
  set -x
  docker push "$image"
fi

# Tag only after the image is published
if [[ -z "$local_tag_commit" ]]; then
  git tag "$tag" "$head_commit"
fi
if [[ -z "$remote_tag_commit" ]]; then
  git push "$REMOTE" "refs/tags/${tag}:refs/tags/${tag}"
fi
exit 0
