#!/usr/bin/env bash

set -xeuo pipefail

# Validation
[[ -n "$PRINTER_MAINTENANCE_PRINTER_ADDRESS" ]]
[[ -n "$PRINTER_MAINTENANCE_PRINTER_NAME" ]]
[[ -d "$PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY" ]]
[[ -d "$PRINTER_MAINTENANCE_COMPLETED_BITMAP_IMAGE_DIRECTORY" ]]
[[ -d "$PRINTER_MAINTENANCE_ERRORED_BITMAP_IMAGE_DIRECTORY" ]]
[[ -n "$PRINTER_MAINTENANCE_MEME_API_URL" ]]
[[ -n "$PRINTER_MAINTENANCE_MEME_COMMUNITY" ]]

# Constants
STAMP_FONT="/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf"
MEME_MAX_BYTES=26214400 # 25 MiB
MEME_MAX_PIXELS=40000000

# Functions
function info() {
  msg="$1"
  datetime="$(date +"%Y-%m-%d %H:%M:%S.%3N %Z")"
  light_blue="\033[38;2;91;91;255m"
  white="\033[0m"
  echo -e "[$datetime]  [${light_blue}INFO${white}]  $msg"
}

function error() {
  msg="$1"
  datetime="$(date +"%Y-%m-%d %H:%M:%S.%3N %Z")"
  red="\033[38;2;255;0;0m"
  white="\033[0m"
  echo -e "[$datetime] [${red}ERROR${white}]  $msg" >&2
}

function getNewestFilepathInDir() {
  dir="$1"
  bitmap_image_files=("$dir"/*)
  newest_file_path=""
  newest_mtime=0
  for f in "${bitmap_image_files[@]}"; do
    [[ -f "$f" ]] || continue
    mtime="$(stat -c %Y "$f")"
    if (( mtime > newest_mtime )); then
      newest_mtime="$mtime"
      newest_file_path="$f"
    fi
  done
  echo "$newest_file_path"
}

# Writes the printable JPEG for one image: first frame only, upright, on white, with today's date
# stamped bottom-right. Returns non-zero if ImageMagick cannot read or write it.
function renderPrintable() {
  local input="$1" output="$2"
  local im=(magick) identify=(magick identify)
  if ! command -v magick >/dev/null 2>&1; then
    im=(convert)
    identify=(identify)
  fi
  local dimensions width height orientation
  dimensions="$("${identify[@]}" -ping -format '%w %h %[orientation]' "${input}[0]")" || return 1
  read -r width height orientation <<< "$dimensions"
  case "$orientation" in
    LeftTop | RightTop | RightBottom | LeftBottom) read -r width height <<< "$height $width" ;;
  esac
  local long=$(( width > height ? width : height ))
  local short=$(( width > height ? height : width ))
  # Enlarge tiny images so the date can be read
  if (( long < 400 )); then
    width=$(( width * 400 / long ))
    height=$(( height * 400 / long ))
    short=$(( short * 400 / long ))
    long=400
  fi
  # 3% of the smaller side, but never under 1.5% of the longer side (very wide or tall images) or 12px
  local font_size=$(( short * 3 / 100 ))
  if (( font_size < long * 15 / 1000 )); then
    font_size=$(( long * 15 / 1000 ))
  fi
  if (( font_size < 12 )); then
    font_size=12
  fi
  local margin=$(( font_size / 2 ))
  # Pad images too narrow or too short to hold the date
  # (only then, because -extent copies the whole image, which costs memory on huge ones)
  local pad=()
  if (( width < font_size * 8 || height < font_size * 2 )); then
    local canvas_width=$(( width > font_size * 8 ? width : font_size * 8 ))
    local canvas_height=$(( height > font_size * 2 ? height : font_size * 2 ))
    pad=(-gravity center -extent "${canvas_width}x${canvas_height}")
  fi
  # Non-breaking spaces pad both ends of the box behind the date (leading plain spaces are not filled)
  local padding=$'\xc2\xa0'
  # The limits keep big images within the pod's memory (-annotate copies the image) by paging to disk
  "${im[@]}" -limit memory 256MiB -limit map 512MiB \
    "${input}[0]" -auto-orient +repage -background white -alpha remove -alpha off \
    -colorspace sRGB -resize '400x400<' \
    "${pad[@]}" \
    -gravity southeast -font "$STAMP_FONT" -pointsize "$font_size" \
    -fill white -undercolor '#000000B0' -annotate "+${margin}+${margin}" "${padding}$(date +%Y-%m-%d)${padding}" \
    -interlace none "$output" || return 1
}

function convertBitmapImage() {
  printable_path="/tmp/printer-meme-$(date +%s)-$$.jpg"
  info "Converting to a printable format: ${newest_file_path} -> ${printable_path}"
  renderPrintable "$newest_file_path" "$printable_path"
}

function checkPrinterReachable() {
  local attempt
  for attempt in 1 2 3; do
    # Single quoted on purpose: $1 expands inside the child bash
    # shellcheck disable=SC2016
    if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/631"' _ "$PRINTER_MAINTENANCE_PRINTER_ADDRESS"; then
      return 0
    fi
    info "Printer not reachable on port 631 (attempt ${attempt} of 3)"
    if (( attempt < 3 )); then
      sleep 10
    fi
  done
  error "Cannot connect to ${PRINTER_MAINTENANCE_PRINTER_ADDRESS}:631. No files were touched."
  return 1
}

# HTTPS only (redirects too), bounded in time and size. Everything it downloads is untrusted.
# --globoff: brackets and braces in a post URL must not expand into many requests.
function fetchUrl() {
  curl --fail --silent --show-error --location --globoff \
    --proto '=https' --proto-redir '=https' \
    --connect-timeout 10 --max-time 60 --max-filesize "$MEME_MAX_BYTES" \
    --retry 3 --retry-connrefused --retry-max-time 90 \
    "$@"
}

# Prints the extension matching the file's magic bytes; fails for anything but JPEG, PNG, GIF, WebP
function imageExtension() {
  local magic
  magic="$(head -c 12 "$1" | od -An -v -tx1 | tr -d ' \n')"
  case "$magic" in
    ffd8ff*) echo jpg ;;
    89504e470d0a1a0a*) echo png ;;
    474946383761* | 474946383961*) echo gif ;;
    52494646????????57454250) echo webp ;;
    *) return 1 ;;
  esac
}

function isValidImage() {
  local input="$1" check_output="$2"
  local identify=(magick identify)
  command -v magick >/dev/null 2>&1 || identify=(identify)
  local dimensions width height
  dimensions="$("${identify[@]}" -ping -format '%w %h' "${input}[0]")" || return 1
  read -r width height <<< "$dimensions"
  (( width > 0 && height > 0 && width * height <= MEME_MAX_PIXELS )) || return 1
  # Run the real conversion, so nothing gets queued that the print loop cannot convert
  renderPrintable "$input" "$check_output" || return 1
}

# Puts this week's most popular meme into the image directory, or exits 1 leaving nothing there
function fetchWeeklyMeme() {
  local url slug extension filename
  meme_work_dir="$(mktemp -d)"
  meme_partial_path=""
  trap 'rm -rf "$meme_work_dir" ${meme_partial_path:+"$meme_partial_path"}' EXIT

  info "Fetching this week's top posts from ${PRINTER_MAINTENANCE_MEME_COMMUNITY}..."
  if ! fetchUrl --get \
    --data-urlencode "community_name=${PRINTER_MAINTENANCE_MEME_COMMUNITY}" \
    --data "sort=TopWeek" \
    --data "limit=20" \
    --output "$meme_work_dir/posts.json" \
    "${PRINTER_MAINTENANCE_MEME_API_URL%/}/api/v3/post/list"; then
    error "Could not fetch the post list from ${PRINTER_MAINTENANCE_MEME_API_URL}"
    exit 1
  fi
  # Titles are reduced to a slug here, so the raw text never reaches the shell
  if ! jq -r '
    [ .posts[]
      | select(.post.nsfw == false and .community.nsfw == false
          and .post.removed == false and .post.deleted == false
          and ((.post.url // "") | test("^https://[^\\s\\\\\\p{Cc}]+$"))) ]
    | sort_by(-.counts.score)[]
    | [ .post.url,
        (.post.name | ascii_downcase | gsub("[^a-z0-9]+"; "-") | ltrimstr("-") | .[0:60] | rtrimstr("-")
          | if . == "" then "meme" else . end) ]
    | join(" ")
  ' "$meme_work_dir/posts.json" > "$meme_work_dir/candidates"; then
    error "Unexpected post list from ${PRINTER_MAINTENANCE_MEME_API_URL}"
    exit 1
  fi

  while read -r url slug; do
    rm -f "$meme_work_dir/download"
    if ! fetchUrl --output "$meme_work_dir/download" --url "$url"; then
      info "Skipping ${slug}: download failed"
      continue
    fi
    if (( $(stat -c %s "$meme_work_dir/download") > MEME_MAX_BYTES )); then
      info "Skipping ${slug}: larger than ${MEME_MAX_BYTES} bytes"
      continue
    fi
    if ! extension="$(imageExtension "$meme_work_dir/download")"; then
      info "Skipping ${slug}: not a JPEG, PNG, GIF or WebP"
      continue
    fi
    if ! isValidImage "${extension}:${meme_work_dir}/download" "$meme_work_dir/check.jpg"; then
      info "Skipping ${slug}: invalid or oversized image"
      continue
    fi
    filename="$(date +%Y-%m-%d)-${slug}.${extension}"
    # Copy under a hidden name (ignored by the print loop), then rename, so no partial file is queued
    meme_partial_path="${PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY}/.${filename}.part"
    cp "$meme_work_dir/download" "$meme_partial_path"
    mv "$meme_partial_path" "${PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY}/${filename}"
    info "Queued this week's meme: ${filename}"
    rm -rf "$meme_work_dir"
    trap - EXIT
    return 0
  done < "$meme_work_dir/candidates"

  error "No usable meme among this week's top posts"
  exit 1
}

# Fail before anything is downloaded, converted or moved
checkPrinterReachable || exit 1

# Ensure root is recognized as a CUPS system/admin user
echo "SystemGroup root" >> /etc/cups/cups-files.conf

# Start a local CUPS scheduler
info "Starting local CUPS scheduler..."
mkdir -p /run/cups /var/log/cups /var/spool/cups/tmp
/usr/sbin/cupsd
sleep 2  # give cupsd a moment to come up before we talk to it

# Register the printer
if ! lpstat -p "$PRINTER_MAINTENANCE_PRINTER_NAME" >/dev/null 2>&1; then
  info "Registering printer ${PRINTER_MAINTENANCE_PRINTER_NAME} at ${PRINTER_MAINTENANCE_PRINTER_ADDRESS}..."
  lpadmin \
    -p "$PRINTER_MAINTENANCE_PRINTER_NAME" \
    -E \
    -v "ipps://${PRINTER_MAINTENANCE_PRINTER_ADDRESS}:631/ipp/print" \
    -P "./EPSON_ET_2760_Series.ppd"
fi

# Only when there was nothing to print at the start of the run, so at most once per run
if [[ -z "$(getNewestFilepathInDir "$PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY")" ]]; then
  fetchWeeklyMeme
fi

timeout=120
while true; do
  newest_file_path="$(getNewestFilepathInDir "$PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY")"
  if [[ -z "$newest_file_path" ]]; then
    info "No files found in ${PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY}. Nothing to print."
    exit 0
  fi
  convertBitmapImage "$newest_file_path"
  trap 'rm -f "$printable_path"' EXIT
  info "Attempting to print: ${newest_file_path}"
  lp -d "$PRINTER_MAINTENANCE_PRINTER_NAME" "$printable_path"
  start_time="$(date +%s)"
  succeeded=true
  while lpstat -o "$PRINTER_MAINTENANCE_PRINTER_NAME" >/dev/null 2>&1 && [[ -n "$(lpstat -o "$PRINTER_MAINTENANCE_PRINTER_NAME")" ]]; do
    current_time="$(date +%s)"
    if (( current_time - start_time > timeout )); then
      succeeded=false
      break
    fi
    info "Waiting for print job to complete..."
    sleep 1
  done
  rm -f "$printable_path"
  if [[ "$succeeded" == true ]]; then
    info "Successfully printed: ${newest_file_path}"
    mv "$newest_file_path" "${PRINTER_MAINTENANCE_COMPLETED_BITMAP_IMAGE_DIRECTORY}/"
    break
  else
    error "Timed out printing: ${newest_file_path}"
    cancel -a "$PRINTER_MAINTENANCE_PRINTER_NAME" || true
    cupsenable "$PRINTER_MAINTENANCE_PRINTER_NAME" || true
    mv "$newest_file_path" "${PRINTER_MAINTENANCE_ERRORED_BITMAP_IMAGE_DIRECTORY}/"
  fi
done
exit 0
