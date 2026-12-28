#!/usr/bin/env bash

set -xeuo pipefail

# Ensure our starting dir is the repo root
repo_root="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
cd "$repo_root"

NAMESPACE="printer"
RELEASE="printer-maintenance"
CHART_PATH="deploy/chart"
MIN_HELM_MAJOR=3
MIN_HELM_MINOR=17

# Required tooling
for tool in kubectl helm op; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: '$tool' was not found in PATH." >&2
    exit 1
  fi
done

# --take-ownership (adopting the existing resources in place) requires helm >= 3.17
helm_version="$(helm version --template '{{.Version}}')"
helm_version="${helm_version#v}"
IFS=. read -r helm_major helm_minor _ <<<"$helm_version"
if (( helm_major < MIN_HELM_MAJOR )) || (( helm_major == MIN_HELM_MAJOR && helm_minor < MIN_HELM_MINOR )); then
  echo "ERROR: helm ${MIN_HELM_MAJOR}.${MIN_HELM_MINOR}+ is required (found ${helm_version}) for --take-ownership." >&2
  exit 1
fi

# Helm 4.0 does not pass --force-conflicts through on a first "upgrade --install"
if (( helm_major == 4 && helm_minor < 1 )); then
  echo "ERROR: helm 4.1+ is required for Helm 4 (found ${helm_version})." >&2
  exit 1
fi

# Helm 4 requires --force-conflicts to take over fields owned by a previous manager
extra_helm_args=()
if (( helm_major >= 4 )); then
  extra_helm_args+=(--force-conflicts)
fi

# Namespace (not owned by the chart, so uninstalling the release never deletes it)
kubectl apply -f deploy/namespace.yaml

# Secrets (not owned by the chart). Rendered output is piped straight to kubectl and never written to disk.
shopt -s nullglob
templates=(deploy/secrets/*.yaml.template)
shopt -u nullglob
if (( ${#templates[@]} == 0 )); then
  echo "ERROR: no secret templates found in deploy/secrets." >&2
  exit 1
fi
for template in "${templates[@]}"; do
  op inject --in-file "$template" | kubectl apply -f -
done

# Chart (adopts the existing CronJob and ConfigMap in place)
helm upgrade --install "$RELEASE" "$CHART_PATH" \
  --namespace "$NAMESPACE" \
  --take-ownership \
  "${extra_helm_args[@]}" \
  --wait \
  --timeout 5m

kubectl -n "$NAMESPACE" get cronjob,configmap
exit 0
