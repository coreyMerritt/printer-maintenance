# printer-maintenance

A weekly container job that prints one image on an Epson ET-2760 through CUPS so the nozzles don't clog.

## How it works

1. Checks that the printer accepts a TCP connection on port 631 (3 attempts, 5 second timeout each, 10 seconds apart). If it does not, the job exits 1 before downloading, converting or moving anything.
2. Starts a local CUPS scheduler and registers the printer at `ipps://<address>:631/ipp/print` using the bundled PPD (`EPSON_ET_2760_Series.ppd`).
3. If the image directory holds no files at the start of the run, fetches this week's most popular meme into it (see below), so something is printed every week.
4. Takes the newest file in the image directory and converts it to JPEG with ImageMagick. Only the first frame of animated images is printed.
5. Sends it to the printer and waits up to 120 seconds for the job to leave the queue.
   - Success: the image is moved to the completed directory.
   - Timeout: queued jobs are cancelled, the printer is re-enabled, and the image is moved to the errored directory.
6. After a timeout, moves on to the next newest image. The job exits 0 after the first successful print, or when the image directory is empty.

### Weekly meme

The job asks a [Lemmy](https://join-lemmy.org) instance for the community's top 20 posts of the week, without authentication. Posts marked NSFW (or in an NSFW community), removed or deleted posts, and non-HTTPS links are ignored. The rest are tried from the highest score down until one downloads and is a valid JPEG, PNG, GIF or WebP of at most 25 MiB and 40 megapixels. It is saved unmodified as `YYYY-MM-DD-<title>.<ext>` and ends up in the completed directory, which builds a history of what was printed each week.

If the post list cannot be fetched or no post is usable, the job exits 1 and queues nothing. At most one meme is fetched per run. If it times out while printing, it goes to the errored directory and the job exits 0.

The content is whatever the community voted up. The NSFW filter relies on posts being marked correctly, and nobody reviews the image before it prints.

### Date stamp

Every print carries the current date (`YYYY-MM-DD`, in the `TZ` time zone) in the bottom-right corner. Only the JPEG sent to the printer is changed, not the image file. That printed copy is also turned upright according to its EXIF orientation, has transparency filled with white, is enlarged to 400 pixels on the long side if smaller, and is padded with white if still too narrow or short to hold the date.

## Environment variables

| Variable | Purpose |
| --- | --- |
| `PRINTER_MAINTENANCE_PRINTER_NAME` | CUPS name for the printer |
| `PRINTER_MAINTENANCE_PRINTER_ADDRESS` | Hostname or IP of the printer |
| `PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY` | Directory of images waiting to be printed |
| `PRINTER_MAINTENANCE_COMPLETED_BITMAP_IMAGE_DIRECTORY` | Directory receiving successfully printed images |
| `PRINTER_MAINTENANCE_ERRORED_BITMAP_IMAGE_DIRECTORY` | Directory receiving images whose print timed out |
| `PRINTER_MAINTENANCE_MEME_API_URL` | HTTPS base URL of the Lemmy instance for the weekly meme (chart default `https://lemmy.world`) |
| `PRINTER_MAINTENANCE_MEME_COMMUNITY` | Lemmy community the meme comes from (chart default `memes`) |
| `TZ` | Time zone for log timestamps and the date stamp |

Version 3.0.0 renamed the environment variables to the `PRINTER_MAINTENANCE_` prefixed names above.

## Layout

- `scripts/printer-maintenance.sh`: the job itself (container `CMD`).
- `scripts/test.sh`: tests (see below).
- `scripts/release.sh`, `scripts/deploy.sh`: release and deploy.
- `Dockerfile`, `.dockerignore`: the image. Only the script and PPD are copied in.
- `EPSON_ET_2760_Series.ppd`: printer driver description.
- `deploy/chart`: Helm chart.
- `.gitguardian.yaml`: GitGuardian ignores for test fixtures.

## Testing

```sh
./scripts/test.sh
```

Runs shellcheck on `scripts/*.sh`, then `helm lint` and `helm template` if `deploy/chart` exists. It builds the image and runs it end to end against a fake IPP printer (`ippeveprinter`) and a fake HTTPS meme server (self-signed certificate generated per run) on a private Docker network; no real meme site is contacted. Both fakes run on `ubuntu:24.04` and install their packages at start, unless `PRINTER_MAINTENANCE_TEST_FAKE_PRINTER_IMAGE` names a prepared image. Set `PRINTER_MAINTENANCE_TEST_IMAGE` to test an already built image and skip the build.

## Release

```sh
./scripts/release.sh
```

## Deploy

```sh
./scripts/deploy.sh
```

Deploys the Helm chart in `deploy/chart` to the `printer` namespace. The CronJob runs Sundays at 15:00 in the cluster's cron time zone.

The 1Password reference `op://personal-cli/printer-maintenance/GHCR` is used for GHCR image pulls and, if the first push fails, for the release login. It needs `read:packages` and `write:packages` scopes.
