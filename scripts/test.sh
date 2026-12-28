#!/usr/bin/env bash

set -xeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RUN_ID="$$"
NETWORK_NAME="pm-test-net-${RUN_ID}"
FAKE_PRINTER_NAME="pm-test-fake-printer-${RUN_ID}"
FAKE_PRINTER_HOST="fake-printer.test"
TEST_IMAGE_BUILT_HERE="false"
TMP_DIR="$(mktemp -d)"
STARTED_CONTAINERS=()
NETWORK_CREATED="false"

# Invoked indirectly via the EXIT trap below
# shellcheck disable=SC2329
function cleanup() {
  for container in "${STARTED_CONTAINERS[@]}"; do
    docker rm -f "$container" >/dev/null 2>&1 || true
  done
  if [[ "$NETWORK_CREATED" == "true" ]]; then
    docker network rm "$NETWORK_NAME" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap 'cleanup' EXIT

function fail() {
  echo "TEST FAILED: $1" >&2
  exit 1
}

function info() {
  echo "[test] $1"
}

# 1. Shell lint
shellcheck scripts/*.sh

# 2. Helm chart (only once a chart exists)
if [[ -d deploy/chart ]]; then
  helm lint deploy/chart
  helm template test-release deploy/chart >/dev/null
fi

# 3. Image build + end-to-end
if [[ -n "${PRINTER_MAINTENANCE_TEST_IMAGE:-}" ]]; then
  TEST_IMAGE="$PRINTER_MAINTENANCE_TEST_IMAGE"
  info "Using pre-built image ${TEST_IMAGE}"
else
  TEST_IMAGE="printer-maintenance:test-${RUN_ID}"
  TEST_IMAGE_BUILT_HERE="true"
  docker build -t "$TEST_IMAGE" .
fi

# The fake printer runs on Ubuntu (Alpine ships ippeveprinter without avahi-daemon). It installs its
# packages at start; PRINTER_MAINTENANCE_TEST_FAKE_PRINTER_IMAGE can name a prepared image instead.
FAKE_PRINTER_IMAGE="${PRINTER_MAINTENANCE_TEST_FAKE_PRINTER_IMAGE:-ubuntu:24.04}"
info "Fake printer image: ${FAKE_PRINTER_IMAGE}"

# Generate a test image with the image under test (it ships ImageMagick)
mkdir -p "$TMP_DIR/source-images"
docker run --rm --entrypoint sh -v "$TMP_DIR/source-images:/out" "$TEST_IMAGE" \
  -c 'if command -v magick >/dev/null 2>&1; then magick -size 320x240 gradient:blue-white /out/test-image.png; else convert -size 320x240 gradient:blue-white /out/test-image.png; fi'
[[ -s "$TMP_DIR/source-images/test-image.png" ]] || fail "could not generate test image"

docker network create "$NETWORK_NAME" >/dev/null
NETWORK_CREATED="true"

# Fake IPP printer: ippeveprinter on 631 (TLS), resource /ipp/print, keeps spooled jobs
# Single quoted on purpose: it expands inside the fake printer container
# shellcheck disable=SC2016
FAKE_PRINTER_COMMAND='
set -e
if ! command -v ippeveprinter >/dev/null 2>&1 || ! command -v avahi-daemon >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends cups-ipp-utils avahi-daemon dbus >/dev/null
fi
mkdir -p /run/dbus /keys /spool
dbus-daemon --system --fork
avahi-daemon --daemonize --no-drop-root --no-rlimits
sleep 2
# ippeveprinter binds by resolving -n for IPv4 and IPv6; Docker DNS only answers for IPv4
echo ":: fake-printer.test" >> /etc/hosts
exec ippeveprinter -K /keys -d /spool -k -n fake-printer.test -p 631 -f image/jpeg,image/urf -m ET-2760 "Fake Printer"
'
STARTED_CONTAINERS+=("$FAKE_PRINTER_NAME")
docker run -d --name "$FAKE_PRINTER_NAME" --network "$NETWORK_NAME" --network-alias "$FAKE_PRINTER_HOST" \
  --entrypoint sh "$FAKE_PRINTER_IMAGE" -c "$FAKE_PRINTER_COMMAND" >/dev/null

info "Waiting for fake printer to listen on 631"
ready="false"
for _ in $(seq 1 120); do
  if [[ "$(docker inspect -f '{{.State.Running}}' "$FAKE_PRINTER_NAME")" != "true" ]]; then
    docker logs "$FAKE_PRINTER_NAME" >&2 || true
    fail "fake printer exited before listening"
  fi
  if docker exec "$FAKE_PRINTER_NAME" awk '$2 ~ /:0277$/ && $4 == "0A" { found = 1 } END { exit !found }' /proc/net/tcp 2>/dev/null; then
    ready="true"
    break
  fi
  sleep 2
done
[[ "$ready" == "true" ]] || fail "fake printer did not start listening"

function fake_printer_job_count() {
  docker exec "$FAKE_PRINTER_NAME" sh -c 'find /spool -type f -size +0c 2>/dev/null | wc -l'
}

# Runs the image under test with a given images directory.
# Sets RUN_EXIT_CODE and RUN_LOG_FILE.
function run_printer_maintenance() {
  local case_dir="$1"
  local case_name container_name
  case_name="$(basename "$case_dir")"
  container_name="pm-test-run-${RUN_ID}-${case_name}"
  mkdir -p "$case_dir/completed" "$case_dir/errored"
  RUN_LOG_FILE="$case_dir/run.log"
  RUN_EXIT_CODE=0
  STARTED_CONTAINERS+=("$container_name")
  docker run --name "$container_name" --network "$NETWORK_NAME" \
    -e PRINTER_MAINTENANCE_PRINTER_NAME="EPSON_ET_2760_Series" \
    -e PRINTER_MAINTENANCE_PRINTER_ADDRESS="$FAKE_PRINTER_HOST" \
    -e PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY="/images" \
    -e PRINTER_MAINTENANCE_COMPLETED_BITMAP_IMAGE_DIRECTORY="/completed" \
    -e PRINTER_MAINTENANCE_ERRORED_BITMAP_IMAGE_DIRECTORY="/errored" \
    -e TZ="UTC" \
    -v "$case_dir/images:/images" \
    -v "$case_dir/completed:/completed" \
    -v "$case_dir/errored:/errored" \
    "$TEST_IMAGE" >/dev/null 2>&1 || RUN_EXIT_CODE=$?
  docker logs "$container_name" > "$RUN_LOG_FILE" 2>&1 || true
  docker rm -f "$container_name" >/dev/null 2>&1 || true
}

# Case 1: one image is printed, moved to completed/, and the fake printer receives a job
CASE_ONE="$TMP_DIR/case-one"
mkdir -p "$CASE_ONE/images"
cp "$TMP_DIR/source-images/test-image.png" "$CASE_ONE/images/"
run_printer_maintenance "$CASE_ONE"
[[ "$RUN_EXIT_CODE" -eq 0 ]] || { cat "$RUN_LOG_FILE" >&2; fail "case one exited ${RUN_EXIT_CODE}"; }
completed_count="$(find "$CASE_ONE/completed" -mindepth 1 -maxdepth 1 -type f | wc -l)"
[[ "$completed_count" -eq 1 ]] || fail "case one: expected 1 completed image, found ${completed_count}"
errored_count="$(find "$CASE_ONE/errored" -mindepth 1 -maxdepth 1 | wc -l)"
[[ "$errored_count" -eq 0 ]] || fail "case one: expected errored/ to be empty, found ${errored_count}"
[[ "$(fake_printer_job_count)" -ge 1 ]] || fail "case one: fake printer received no non-empty job"
info "Case one passed: printed, moved to completed/, fake printer received a job"

# Case 2: empty images directory exits 0 and prints nothing
CASE_TWO="$TMP_DIR/case-two"
mkdir -p "$CASE_TWO/images"
jobs_before="$(fake_printer_job_count)"
run_printer_maintenance "$CASE_TWO"
[[ "$RUN_EXIT_CODE" -eq 0 ]] || { cat "$RUN_LOG_FILE" >&2; fail "case two exited ${RUN_EXIT_CODE}"; }
if grep -q "Attempting to print" "$RUN_LOG_FILE"; then
  fail "case two: printed something from an empty directory"
fi
jobs_after="$(fake_printer_job_count)"
[[ "$jobs_before" -eq "$jobs_after" ]] || fail "case two: fake printer job count changed (${jobs_before} -> ${jobs_after})"
info "Case two passed: empty directory exits 0 and prints nothing"

# Case 3: a multi-frame GIF is printed once
CASE_THREE="$TMP_DIR/case-three"
mkdir -p "$CASE_THREE/images"
docker run --rm --entrypoint sh -v "$CASE_THREE/images:/out" "$TEST_IMAGE" \
  -c 'if command -v magick >/dev/null 2>&1; then magick -size 320x240 xc:red xc:green xc:blue /out/animated.gif; else convert -size 320x240 xc:red xc:green xc:blue /out/animated.gif; fi'
[[ -s "$CASE_THREE/images/animated.gif" ]] || fail "could not generate animated test image"
jobs_before="$(fake_printer_job_count)"
run_printer_maintenance "$CASE_THREE"
[[ "$RUN_EXIT_CODE" -eq 0 ]] || { cat "$RUN_LOG_FILE" >&2; fail "case three exited ${RUN_EXIT_CODE}"; }
completed_count="$(find "$CASE_THREE/completed" -mindepth 1 -maxdepth 1 -type f | wc -l)"
[[ "$completed_count" -eq 1 ]] || fail "case three: expected 1 completed image, found ${completed_count}"
errored_count="$(find "$CASE_THREE/errored" -mindepth 1 -maxdepth 1 | wc -l)"
[[ "$errored_count" -eq 0 ]] || fail "case three: expected errored/ to be empty, found ${errored_count}"
jobs_after="$(fake_printer_job_count)"
[[ "$jobs_after" -eq $((jobs_before + 1)) ]] || fail "case three: expected 1 new job (${jobs_before} -> ${jobs_after})"
info "Case three passed: animated GIF printed once"

if [[ "$TEST_IMAGE_BUILT_HERE" == "true" ]]; then
  docker rmi "$TEST_IMAGE" >/dev/null 2>&1 || true
fi

info "All tests passed"
exit 0
