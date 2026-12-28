FROM alpine:3.24.1

WORKDIR /opt

RUN apk add \
  --no-cache \
  # General
  bash \
  # Root certificates for HTTPS to the meme API and image hosts
  ca-certificates \
  # Supports better datetime rendering
  coreutils \
  # Scheduler for cups & printer tools
  cups \
  # Stops the job from printing 92 pages of encoded garbage (rip 92 sheets of paper)
  cups-filters \
  # Downloads the weekly meme
  curl \
  # Font for the date stamp on every print
  font-dejavu \
  # Used to convert bitmap images to expected format
  imagemagick \
  # Reads the meme API's JSON
  jq \
  libwebp-tools \
  # Allows "date" to utilize the TZ env var
  tzdata

COPY scripts/printer-maintenance.sh ./printer-maintenance.sh
COPY EPSON_ET_2760_Series.ppd ./EPSON_ET_2760_Series.ppd

CMD ["bash", "./printer-maintenance.sh"]
