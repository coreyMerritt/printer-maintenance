#!/usr/bin/env bash

set -xeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RUN_ID="$$"
NETWORK_NAME="pm-test-net-${RUN_ID}"
FAKE_PRINTER_NAME="pm-test-fake-printer-${RUN_ID}"
FAKE_PRINTER_HOST="fake-printer.test"
MEME_SERVER_NAME="pm-test-meme-server-${RUN_ID}"
MEME_SERVER_HOST="meme.test"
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

# The fake printer and the fake meme server run on Ubuntu (Alpine ships ippeveprinter without
# avahi-daemon). They install their packages at start; PRINTER_MAINTENANCE_TEST_FAKE_PRINTER_IMAGE can
# name a prepared image instead.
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

# Fake HTTPS meme server. It makes a throwaway certificate at start, which the runs trust through
# CURL_CA_BUNDLE. The community name in a request picks which post list it returns.
mkdir -p "$TMP_DIR/www" "$TMP_DIR/certs" "$TMP_DIR/server"

# Single quoted on purpose: it expands inside the container
# shellcheck disable=SC2016
docker run --rm --entrypoint sh -v "$TMP_DIR/www:/out" "$TEST_IMAGE" -c '
  set -e
  magick -size 800x600 xc:red /out/winner.png
  magick -size 640x480 xc:blue /out/third.png
  magick -size 640x480 xc:green /out/nsfw.png
  echo "<html>not an image</html>" > /out/not-an-image.jpg
  printf "\000\000\000\034ftypavif" > /out/unsupported.avif
'

cat > "$TMP_DIR/server/meme-server.py" <<'EOF'
import http.server
import json
import ssl
import urllib.parse

BASE = "https://meme.test"


def post(name, path, score, nsfw=False):
    url = path if path.startswith("https://") else BASE + path
    return {"post": {"name": name, "url": url, "nsfw": nsfw, "removed": False, "deleted": False},
            "community": {"nsfw": False}, "counts": {"score": score}}


LISTINGS = {
    "happy": [
        post("Runner up", "/third.png", 5),
        post("Hello, World! $(touch /tmp/pwned) ../../etc", "/winner.png?size=[1-3]{a,b}", 50),
    ],
    # Deliberately out of order: the script has to sort by score
    "skips": [
        post("Third", "/third.png", 10),
        post("First", "/nsfw.png", 30, nsfw=True),
        post("Second", "/not-an-image.jpg", 20),
    ],
    "unusable": [
        post("Downgrade", "/to-http", 40),
        post("Avif", "/unsupported.avif", 30),
        post("Missing", "/missing.png", 20),
        post("Html", "/not-an-image.jpg", 10),
    ],
}


class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path == "/api/v3/post/list":
            community = urllib.parse.parse_qs(url.query)["community_name"][0]
            body = json.dumps({"posts": LISTINGS[community]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif url.path == "/to-http":
            self.send_response(302)
            self.send_header("Location", "http://meme.test/winner.png")
            self.end_headers()
        else:
            super().do_GET()


server = http.server.ThreadingHTTPServer(("0.0.0.0", 443), lambda *a: Handler(*a, directory="/www"))
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/certs/cert.pem", "/tmp/key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
EOF

# shellcheck disable=SC2016
MEME_SERVER_COMMAND='
set -e
if ! command -v python3 >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends python3 openssl >/dev/null
fi
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=meme.test \
  -addext subjectAltName=DNS:meme.test -keyout /tmp/key.pem -out /certs/cert.pem 2>/dev/null
exec python3 -u /server/meme-server.py
'
STARTED_CONTAINERS+=("$MEME_SERVER_NAME")
docker run -d --name "$MEME_SERVER_NAME" --network "$NETWORK_NAME" --network-alias "$MEME_SERVER_HOST" \
  -v "$TMP_DIR/www:/www:ro" -v "$TMP_DIR/server:/server:ro" -v "$TMP_DIR/certs:/certs" \
  --entrypoint sh "$FAKE_PRINTER_IMAGE" -c "$MEME_SERVER_COMMAND" >/dev/null

info "Waiting for fake meme server to listen on 443"
ready="false"
for _ in $(seq 1 120); do
  if [[ "$(docker inspect -f '{{.State.Running}}' "$MEME_SERVER_NAME")" != "true" ]]; then
    docker logs "$MEME_SERVER_NAME" >&2 || true
    fail "fake meme server exited before listening"
  fi
  if docker exec "$MEME_SERVER_NAME" awk '$2 ~ /:01BB$/ && $4 == "0A" { found = 1 } END { exit !found }' /proc/net/tcp 2>/dev/null; then
    ready="true"
    break
  fi
  sleep 2
done
[[ "$ready" == "true" ]] || fail "fake meme server did not start listening"

function api_call_count() {
  docker logs "$MEME_SERVER_NAME" 2>&1 | grep -c '/api/v3/post/list' || true
}

# Starts the image under test with a given images directory. Extra arguments are passed to
# "docker run" and override the defaults. Collect the result with finish_printer_maintenance.
function start_printer_maintenance() {
  local case_dir="$1"
  shift
  local container_name
  container_name="pm-test-run-${RUN_ID}-$(basename "$case_dir")"
  mkdir -p "$case_dir/completed" "$case_dir/errored"
  STARTED_CONTAINERS+=("$container_name")
  docker run -d --name "$container_name" --network "$NETWORK_NAME" \
    -e PRINTER_MAINTENANCE_PRINTER_NAME="EPSON_ET_2760_Series" \
    -e PRINTER_MAINTENANCE_PRINTER_ADDRESS="$FAKE_PRINTER_HOST" \
    -e PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY="/images" \
    -e PRINTER_MAINTENANCE_COMPLETED_BITMAP_IMAGE_DIRECTORY="/completed" \
    -e PRINTER_MAINTENANCE_ERRORED_BITMAP_IMAGE_DIRECTORY="/errored" \
    -e PRINTER_MAINTENANCE_MEME_API_URL="https://${MEME_SERVER_HOST}" \
    -e PRINTER_MAINTENANCE_MEME_COMMUNITY="happy" \
    -e CURL_CA_BUNDLE="/certs/cert.pem" \
    -e TZ="UTC" \
    -v "$TMP_DIR/certs:/certs:ro" \
    -v "$case_dir/images:/images" \
    -v "$case_dir/completed:/completed" \
    -v "$case_dir/errored:/errored" \
    "$@" \
    "$TEST_IMAGE" >/dev/null
}

# Waits for a started run. Sets RUN_EXIT_CODE and RUN_LOG_FILE.
function finish_printer_maintenance() {
  local case_dir="$1"
  local container_name
  container_name="pm-test-run-${RUN_ID}-$(basename "$case_dir")"
  RUN_LOG_FILE="$case_dir/run.log"
  RUN_EXIT_CODE="$(docker wait "$container_name")"
  docker logs "$container_name" > "$RUN_LOG_FILE" 2>&1 || true
  docker rm -f "$container_name" >/dev/null 2>&1 || true
}

function run_printer_maintenance() {
  start_printer_maintenance "$@"
  finish_printer_maintenance "$1"
}

# Every file in the images directory, hidden ones included
function image_file_count() {
  find "$1/images" -mindepth 1 -type f | wc -l
}

# Case 1: one image is printed, moved to completed/, and the fake printer receives a job
CASE_ONE="$TMP_DIR/case-one"
mkdir -p "$CASE_ONE/images"
cp "$TMP_DIR/source-images/test-image.png" "$CASE_ONE/images/"
calls_before="$(api_call_count)"
run_printer_maintenance "$CASE_ONE"
[[ "$RUN_EXIT_CODE" -eq 0 ]] || { cat "$RUN_LOG_FILE" >&2; fail "case one exited ${RUN_EXIT_CODE}"; }
completed_count="$(find "$CASE_ONE/completed" -mindepth 1 -maxdepth 1 -type f | wc -l)"
[[ "$completed_count" -eq 1 ]] || fail "case one: expected 1 completed image, found ${completed_count}"
errored_count="$(find "$CASE_ONE/errored" -mindepth 1 -maxdepth 1 | wc -l)"
[[ "$errored_count" -eq 0 ]] || fail "case one: expected errored/ to be empty, found ${errored_count}"
[[ "$(fake_printer_job_count)" -ge 1 ]] || fail "case one: fake printer received no non-empty job"
[[ "$(api_call_count)" -eq "$calls_before" ]] || fail "case one: called the meme API although an image was waiting"
info "Case one passed: printed, moved to completed/, fake printer received a job, no API call"

# Case 2: an empty images directory fetches the top meme, prints it once, stamped, and keeps the original
CASE_TWO="$TMP_DIR/case-two"
mkdir -p "$CASE_TWO/images"
jobs_before="$(fake_printer_job_count)"
calls_before="$(api_call_count)"
date_before="$(date -u +%Y-%m-%d)"
run_printer_maintenance "$CASE_TWO"
date_after="$(date -u +%Y-%m-%d)"
[[ "$RUN_EXIT_CODE" -eq 0 ]] || { cat "$RUN_LOG_FILE" >&2; fail "case two exited ${RUN_EXIT_CODE}"; }
slug="hello-world-touch-tmp-pwned-etc"
completed_file="$CASE_TWO/completed/${date_before}-${slug}.png"
[[ -f "$completed_file" ]] || completed_file="$CASE_TWO/completed/${date_after}-${slug}.png"
[[ -f "$completed_file" ]] || { cat "$RUN_LOG_FILE" >&2; fail "case two: dated meme missing from completed/"; }
cmp "$completed_file" "$TMP_DIR/www/winner.png" || fail "case two: completed meme differs from the original"
[[ "$(image_file_count "$CASE_TWO")" -eq 0 ]] || fail "case two: files left in the images directory"
jobs_after="$(fake_printer_job_count)"
[[ "$jobs_after" -eq $((jobs_before + 1)) ]] || fail "case two: expected 1 new job (${jobs_before} -> ${jobs_after})"
[[ "$(api_call_count)" -eq $((calls_before + 1)) ]] || fail "case two: expected exactly 1 API call"
[[ "$(docker logs "$MEME_SERVER_NAME" 2>&1 | grep -c 'GET /winner.png')" -eq 1 ]] \
  || fail "case two: brackets in the post URL were expanded into several requests"
info "Case two passed: meme fetched, printed once, original kept in completed/"

# The stamp: on the received print, the plain red meme has white text bottom-right and nowhere else
mkdir -p "$TMP_DIR/received"
docker exec "$FAKE_PRINTER_NAME" sh -c 'cat "$(ls -t /spool/* | head -n 1)"' > "$TMP_DIR/received/print.jpg"
function brightest_pixel_percent() {
  docker run --rm --entrypoint magick -v "$TMP_DIR/received:/in:ro" "$TEST_IMAGE" \
    /in/print.jpg -gravity "$1" -crop 200x50+0+0 +repage -colorspace gray -format '%[fx:int(maxima*100)]' info:
}
[[ "$(brightest_pixel_percent southeast)" -gt 80 ]] || fail "stamp: no date bottom-right on the received print"
[[ "$(brightest_pixel_percent northwest)" -lt 50 ]] || fail "stamp: unexpected bright pixels top-left"
info "Stamp check passed: the received print carries the stamp"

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

# Case 4: the top post is NSFW and the next is not an image, so the third is chosen
CASE_FOUR="$TMP_DIR/case-four"
mkdir -p "$CASE_FOUR/images"
run_printer_maintenance "$CASE_FOUR" -e PRINTER_MAINTENANCE_MEME_COMMUNITY="skips"
[[ "$RUN_EXIT_CODE" -eq 0 ]] || { cat "$RUN_LOG_FILE" >&2; fail "case four exited ${RUN_EXIT_CODE}"; }
completed_files=("$CASE_FOUR"/completed/*)
[[ "${#completed_files[@]}" -eq 1 && "${completed_files[0]}" == *-third.png ]] \
  || { cat "$RUN_LOG_FILE" >&2; fail "case four: expected only the third post, found ${completed_files[*]}"; }
cmp "${completed_files[0]}" "$TMP_DIR/www/third.png" || fail "case four: completed meme differs from the original"
info "Case four passed: skipped the NSFW post and the non-image"

# The remaining cases print nothing, so they run in parallel
jobs_before="$(fake_printer_job_count)"
calls_before="$(api_call_count)"

# Case 5: API down
CASE_FIVE="$TMP_DIR/case-five"
mkdir -p "$CASE_FIVE/images"
start_printer_maintenance "$CASE_FIVE" -e PRINTER_MAINTENANCE_MEME_API_URL="https://${MEME_SERVER_HOST}:9"
# Case 6: no usable post (redirect to http, unsupported format, 404, not an image)
CASE_SIX="$TMP_DIR/case-six"
mkdir -p "$CASE_SIX/images"
start_printer_maintenance "$CASE_SIX" -e PRINTER_MAINTENANCE_MEME_COMMUNITY="unusable"
# Cases 7 and 8: nothing listens on port 631 of the printer address, with and without a waiting image
CASE_SEVEN="$TMP_DIR/case-seven"
mkdir -p "$CASE_SEVEN/images"
cp "$TMP_DIR/source-images/test-image.png" "$CASE_SEVEN/images/"
start_printer_maintenance "$CASE_SEVEN" -e PRINTER_MAINTENANCE_PRINTER_ADDRESS="$MEME_SERVER_HOST"
CASE_EIGHT="$TMP_DIR/case-eight"
mkdir -p "$CASE_EIGHT/images"
start_printer_maintenance "$CASE_EIGHT" -e PRINTER_MAINTENANCE_PRINTER_ADDRESS="$MEME_SERVER_HOST"

for case_dir in "$CASE_FIVE" "$CASE_SIX" "$CASE_SEVEN" "$CASE_EIGHT"; do
  finish_printer_maintenance "$case_dir"
  case_name="$(basename "$case_dir")"
  [[ "$RUN_EXIT_CODE" -eq 1 ]] || { cat "$RUN_LOG_FILE" >&2; fail "${case_name} exited ${RUN_EXIT_CODE}, expected 1"; }
  [[ -z "$(find "$case_dir/completed" "$case_dir/errored" -mindepth 1)" ]] || fail "${case_name}: moved a file"
done
[[ "$(image_file_count "$CASE_FIVE")" -eq 0 ]] || fail "case five: something was queued"
[[ "$(image_file_count "$CASE_SIX")" -eq 0 ]] || fail "case six: something was queued"
cmp "$CASE_SEVEN/images/test-image.png" "$TMP_DIR/source-images/test-image.png" || fail "case seven: waiting image changed"
[[ "$(image_file_count "$CASE_SEVEN")" -eq 1 ]] || fail "case seven: images directory changed"
[[ "$(image_file_count "$CASE_EIGHT")" -eq 0 ]] || fail "case eight: something was queued"
[[ "$(fake_printer_job_count)" -eq "$jobs_before" ]] || fail "cases five to eight: something was printed"
# Only case six reaches the API: five points elsewhere, seven and eight stop before it
[[ "$(api_call_count)" -eq $((calls_before + 1)) ]] || fail "cases five to eight: unexpected API calls"
info "Cases five to eight passed: API down, no usable meme, printer unreachable"

if [[ "$TEST_IMAGE_BUILT_HERE" == "true" ]]; then
  docker rmi "$TEST_IMAGE" >/dev/null 2>&1 || true
fi

info "All tests passed"
exit 0
