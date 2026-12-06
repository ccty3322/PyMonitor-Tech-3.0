# PyMonitor Tech 3.0 — Unikraft deployment overlay

Upload these files into the root of the existing `tcccccg/PyMonitor-Tech-3.0` repository.
Do not replace `app.py`, `main.py`, `requirements.txt`, `templates/`, or `static/`.

## Files
- `Dockerfile`: packages the existing Flask project and its Python dependencies.
- `Kraftfile`: Unikraft Cloud image definition (x86_64).
- `.github/workflows/unikraft-build.yml`: builds and pushes `ggdbddhg/pymonitor-tech-3.0:latest`.

## Required GitHub secret
In the repository settings, add Actions secret:
- Name: `UKC_TOKEN`
- Value: an Unikraft Cloud API token with permission to build/push images.

## Build
Use Actions → Build PyMonitor for Unikraft → Run workflow.
This workflow only builds and pushes the image. It does not create an instance or volume. It uses the official CLI environment-profile mode with `UKC_TOKEN` and `UKC_METRO=sin`.

## One-time persistent volume and first deployment
Create a persistent volume in the intended metro first (example uses `sin`):
    unikraft volumes create --metro sin --name pymonitor-data --size 1G

Then deploy the image:
    unikraft run --metro sin --name pymonitor-tech-3-0 \
      --image ggdbddhg/pymonitor-tech-3.0:latest \
      --memory 1024M --vcpus 1 \
      --publish 443:8080/http+tls \
      --volume pymonitor-data:/data \
      --env DATA_DIR=/data \
      --env CHECK_INTERVAL=60 \
      --env SECRET_KEY='REPLACE_WITH_A_LONG_RANDOM_SECRET' \
      --scale-to-zero policy=off

Set Telegram values as additional `--env TELEGRAM_BOT_TOKEN=...` and `--env TELEGRAM_CHAT_ID=...` if needed.

Important:
- The source starts its monitor thread when `app.py` is imported. Keep one Gunicorn worker.
- The SQLite database must stay under `/data`; never delete the volume when redeploying.
- The app currently calls the system `ping` command; the Dockerfile installs `iputils-ping`. Actual ICMP availability still needs runtime verification.
- Test HTTP/HTTPS, TCP, Ping, Telegram, login, and persistence after the first deployment.
- This is a deployment overlay, not a guarantee of runtime compatibility. Unikraft execution must be validated in the target metro.
