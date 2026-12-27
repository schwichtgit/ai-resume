# Deployment Guide

## Architecture Overview

The AI Resume stack consists of three runtime services plus a one-shot ingest pipeline:

| Service            | Runtime Base                              | Port  | Protocol | Lifecycle  |
| ------------------ | ----------------------------------------- | ----- | -------- | ---------- |
| ai-resume-frontend | alpine:3.25 (OpenResty/nginx)             | 8080  | HTTP     | Long-lived |
| ai-resume-api      | ubi10/ubi-micro (Python 3.14 runtime)     | 3000  | HTTP     | Long-lived |
| ai-resume-memvid   | gcr.io/distroless/static-debian13:nonroot | 50051 | gRPC     | Long-lived |
| ai-resume-ingest   | ubi10/ubi-micro (Python 3.14 runtime)     | none  | none     | One-shot   |

Traffic flow: reverse proxy -> frontend (8080) -> api (3000) -> memvid (50051 gRPC)

The ingest service runs once to build the `.mv2` vector database file from
the resume markdown, then exits (`restart: "no"`).

## Container Image Architecture Support

All service images build and run on both **amd64** and **arm64** architectures.

| Service        | amd64 | arm64 | Notes                                                     |
| -------------- | ----- | ----- | --------------------------------------------------------- |
| frontend       | Yes   | Yes   | Alpine + OpenResty available on both arches               |
| api-service    | Yes   | Yes   | UBI 10 micro runtime + Rocky Linux 10 builder, multi-arch |
| memvid-service | Yes   | Yes   | Rust cross-compiles via `--platform` flag                 |

The memvid-service Dockerfile uses `ARG TARGETARCH` for platform-aware builds.
The frontend and api-service use base images that natively support both architectures.

## Building Multi-Architecture Images

The canonical path is the Taskfile, which builds amd64 + arm64 for every service
(run `task deps` first to verify the toolchain):

```bash
task container:build            # all services
task container:build:frontend   # or a single service
```

The manual `podman`/`docker` recipes below are equivalent fallbacks.

### With Podman

Build multi-arch manifests for all services:

```bash
# Create manifest and build for both architectures
for svc in frontend api-service memvid-service; do
  podman manifest create localhost/ai-resume-${svc}:latest
  podman build --platform linux/amd64 --manifest localhost/ai-resume-${svc}:latest ${svc}/
  podman build --platform linux/arm64 --manifest localhost/ai-resume-${svc}:latest ${svc}/
done
```

Inspect manifest to verify architectures:

```bash
podman manifest inspect localhost/ai-resume-frontend:latest
```

### With Docker Buildx

```bash
docker buildx create --use --name multiarch

for svc in frontend api-service memvid-service; do
  docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t ai-resume-${svc}:latest \
    --load \
    ${svc}/
done
```

### Single-Architecture Build

For local development or same-arch deployments:

```bash
# Builds for the host architecture only
docker build -t ai-resume-frontend:latest frontend/
docker build -t ai-resume-api:latest api-service/
docker build -t ai-resume-memvid:latest memvid-service/
```

## Memory Requirements

Per the project constitution, each service must run within **<200MB** of memory.
The `deployment/compose.yaml` enforces this with deploy resource limits:

```yaml
deploy:
  resources:
    limits:
      memory: 200M
```

All three services are configured with this 200MB hard limit, ensuring the full
stack fits within 600MB total -- well within a 4GB ARM64 edge device.

Typical observed memory usage:

| Service        | Idle  | Under Load | Limit |
| -------------- | ----- | ---------- | ----- |
| frontend       | ~15MB | ~30MB      | 200M  |
| api-service    | ~60MB | ~120MB     | 200M  |
| memvid-service | ~20MB | ~80MB      | 200M  |

## ARM64 / Edge Deployment

The stack is designed to run on ARM64 edge devices (Raspberry Pi 4/5, NanoPi,
ODROID, or any ARM64 SBC with 4GB+ RAM).

### Prerequisites

- ARM64 Linux host (aarch64)
- Podman 4.x+ or Docker 24.x+ with Compose v2
- 4GB RAM minimum
- Network connectivity for OpenRouter API calls (LLM inference)

### Quick Start

1. Prepare the host directory structure:

```bash
sudo mkdir -p /opt/ai-resume/data/.memvid
# Copy your trained .mv2 file
sudo cp resume.mv2 /opt/ai-resume/data/.memvid/
```

1. Configure environment:

```bash
cd deployment/
cp .env.example .env
# Edit .env -- at minimum set OPENROUTER_API_KEY
```

1. Create the network:

```bash
podman network create yellow-net \
  --subnet 192.168.100.0/24 \
  --gateway 192.168.100.1
```

1. Start the stack:

```bash
cd deployment/
podman compose up -d
```

1. Verify all services are healthy:

```bash
podman compose ps
# All services should show "healthy" status
```

The frontend is accessible at `http://<host-ip>:8080`.

### Deploying with Compose

`podman compose` is canonical (Docker Compose works as a drop-in if you prefer):

```bash
cd deployment/
podman compose up -d
podman compose ps
```

### Production Compose Files Are Hand-Managed

`deployment/compose.yaml` is the reference and template. Production does not
run it, and does not deploy through `scripts/deploy.sh`, which copies the repo
compose file to a single-stack host and starts it there. Each production site
runs from its own hand-maintained compose file and `.env` on the host, with
static addresses on an external network and no published ports.

A change to the repo compose file (restart policy, tmpfs mounts, environment)
therefore does not reach production on its own. Mirror it by hand into each
site's compose file, then recreate that site's containers:

```bash
podman-compose down && podman-compose up -d
```

A container keeps the settings it was created with; editing the file or
restarting the container does not apply the change.

### Surviving a Host Reboot

Podman has no daemon, so a container's restart policy only acts while
podman is running it. After a reboot, nothing comes back unless the host
starts it: on systemd hosts that is `podman-restart.service`, which runs
`podman start --all --filter restart-policy=always`. Containers with
`unless-stopped` are left stopped.

The services in `deployment/compose.yaml` therefore use `restart: always`.
Production ran with `unless-stopped` until 0.2.6.

The policy alone does nothing on a host without systemd, and the production
router runs OpenWrt. Every restart of the router from October to December 2026
took both sites down until somebody started the containers by hand; the last
one, a power cut, for more than two days. Install the watchdog below there,
then check after a reboot:

```bash
podman ps -a --format '{{.Names}} {{.Status}}'
podman inspect ai-resume-api --format '{{.HostConfig.RestartPolicy.Name}}'   # expect: always
```

An existing container keeps the policy it was created with; recreate it
(`podman compose up -d --force-recreate`) to pick up a changed policy.

### Container Watchdog

`deployment/health-watchdog.sh` starts a site's containers when they exist but
are not running: memvid, then api, then frontend, waiting up to 40 seconds for
each of the first two to be healthy. Cron runs it every five minutes, once per
site. It needs only busybox `sh` and `podman`.

It only runs `podman start`. It never creates, recreates, pulls or removes a
container, so a missing one is logged and needs a deploy. A container that
runs but is unhealthy is logged, not restarted. Without systemd, podman does
not run health checks on its own, so do not rely on this to notice one.

**Install** on the host, as root. Copy the script into each site's directory
and add one line per site with `crontab -e`:

```text
*/5 * * * * AI_RESUME_DIR=/mnt/configs/ai-resume-jane AI_RESUME_PREFIX=ai-resume /mnt/configs/ai-resume-jane/health-watchdog.sh
*/5 * * * * AI_RESUME_DIR=/mnt/configs/ai-resume-frank AI_RESUME_PREFIX=frank-ai-resume /mnt/configs/ai-resume-frank/health-watchdog.sh
```

`AI_RESUME_PREFIX` is the container name without `-memvid`, `-api` or
`-frontend`.

**Pause** it before stopping containers on purpose or deploying; otherwise it
starts them again within five minutes:

```bash
touch /mnt/configs/ai-resume-frank/.watchdog-paused
rm /mnt/configs/ai-resume-frank/.watchdog-paused   # resume
```

**Check** it by stopping one container and running the cron command by hand.
It logs to syslog, and only when it starts something or something is wrong:

```bash
logread -e ai-resume-watchdog
```

**Uninstall** by removing the cron line and the script.

### Security Hardening

The compose configuration includes several hardening measures already applied:

- `read_only: true` -- read-only root filesystem on all containers
- `no-new-privileges:true` -- prevents privilege escalation
- Non-root users in all Dockerfiles (nginx, appuser, memvid)
- tmpfs mounts for writable paths with size limits
- Health checks on all services with dependency ordering

### Updating Images

```bash
cd deployment/

# Pull or rebuild images
podman compose pull  # if using a registry
# OR rebuild locally:
# podman build -t localhost/ai-resume-frontend:latest ../frontend/
# podman build -t localhost/ai-resume-api:latest ../api-service/
# podman build -t localhost/ai-resume-memvid:latest ../memvid-service/

# Rolling restart
podman compose up -d
```

### Troubleshooting

Check service logs:

```bash
podman compose logs ai-resume-memvid
podman compose logs ai-resume-api
podman compose logs ai-resume-frontend
```

Verify gRPC connectivity from api to memvid:

```bash
podman exec ai-resume-api python -c "
import grpc
ch = grpc.insecure_channel('ai-resume-memvid:50051')
grpc.channel_ready_future(ch).result(timeout=5)
print('gRPC channel ready')
"
```

Check memory usage against limits:

```bash
podman stats --no-stream
```
