# printer-maintenance

A weekly container job that prints one image on an Epson ET-2760 through CUPS so the nozzles don't clog.

## How it works

1. Starts a local CUPS scheduler and registers the printer at `ipps://<address>:631/ipp/print` using the bundled PPD (`EPSON_ET_2760_Series.ppd`).
2. Takes the newest file in the image directory and converts it to JPEG with ImageMagick. Only the first frame of animated images is printed.
3. Sends it to the printer and waits up to 120 seconds for the job to leave the queue.
   - Success: the image is moved to the completed directory.
   - Timeout: queued jobs are cancelled, the printer is re-enabled, and the image is moved to the errored directory.
4. Repeats with the next newest image. When the image directory is empty, the job exits 0.

## Environment variables

| Variable | Purpose |
| --- | --- |
| `PRINTER_MAINTENANCE_PRINTER_NAME` | CUPS name for the printer |
| `PRINTER_MAINTENANCE_PRINTER_ADDRESS` | Hostname or IP of the printer |
| `PRINTER_MAINTENANCE_BITMAP_IMAGE_DIRECTORY` | Directory of images waiting to be printed |
| `PRINTER_MAINTENANCE_COMPLETED_BITMAP_IMAGE_DIRECTORY` | Directory receiving successfully printed images |
| `PRINTER_MAINTENANCE_ERRORED_BITMAP_IMAGE_DIRECTORY` | Directory receiving images whose print timed out |
| `TZ` | Time zone for log timestamps |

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

Runs shellcheck on `scripts/*.sh`, then `helm lint` and `helm template` if `deploy/chart` exists. It builds the image and runs it end to end against a fake IPP printer (`ippeveprinter`) on a private Docker network. Set `PRINTER_MAINTENANCE_TEST_IMAGE` to test an already built image and skip the build.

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
