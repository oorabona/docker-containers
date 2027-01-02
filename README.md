# Docker Containers

Production-ready Docker images with **zero-touch upstream monitoring** — when a new version drops, builds happen automatically.

[![Auto Build](https://github.com/oorabona/docker-containers/actions/workflows/auto-build.yaml/badge.svg)](https://github.com/oorabona/docker-containers/actions/workflows/auto-build.yaml)
[![Upstream Monitor](https://github.com/oorabona/docker-containers/actions/workflows/upstream-monitor.yaml/badge.svg)](https://github.com/oorabona/docker-containers/actions/workflows/upstream-monitor.yaml)
[![ShellCheck](https://github.com/oorabona/docker-containers/actions/workflows/shellcheck.yaml/badge.svg)](https://github.com/oorabona/docker-containers/actions/workflows/shellcheck.yaml)

## What's in the box

| Container | What it does | Variants |
|-----------|-------------|----------|
| [postgres](postgres/) | PostgreSQL with extension ecosystem | base, vector, analytics, timeseries, spatial, distributed, full |
| [terraform](terraform/) | Terraform CLI, cloud-provider scoped | base, aws, azure, gcp, full |
| [opentofu](opentofu/) | OpenTofu CLI, cloud-provider scoped | base, aws, azure, gcp, full |
| [github-runner](github-runner/) | Self-hosted GitHub Actions runner | ubuntu-2404, debian-trixie, windows-ltsc2022 × base/dev |
| [web-shell](web-shell/) | Browser-accessible shell over HTTPS | debian (default), alpine, ubuntu, rocky |
| [wordpress](wordpress/) | WordPress with PHP optimizations | — |
| [openresty](openresty/) | Nginx + Lua web platform | — |
| [php](php/) | PHP-FPM runtime | — |
| [ansible](ansible/) | Automation platform | — |
| [vector](vector/) | Datadog Vector log/metrics shipper | — |
| [debian](debian/) | Minimal base image | — |
| [jekyll](jekyll/) | Static site generator | — |
| [openvpn](openvpn/) | VPN server | — |
| [sslh](sslh/) | SSL/SSH port multiplexer | — |
| [tor](tor/) | Tor SOCKS proxy — relay, exit, bridge, hidden-service | default, monitoring |

All images are published to [GHCR](https://github.com/oorabona?tab=packages) and [Docker Hub](https://hub.docker.com/u/oorabona).

## How it works

```
Upstream releases new version
        │
        ▼
  upstream-monitor.yaml     ← daily at 06:00 UTC
  detects version change
        │
        ▼
  Creates PR + triggers
  auto-build.yaml
        │
        ▼
  Build digest label          ← source-cache provenance
  recorded on matrix and direct `./make push` builds
        │
        ▼
  Multi-arch build           ← linux/amd64 + linux/arm64
  (native runners, no QEMU)
        │
        ▼
  Push to GHCR + Docker Hub
  Emit build lineage JSON
        │
        ▼
  Auto-merge PR
```

**Key differentiators:**

- **Build digest labels** — matrix builds and direct `./make push` builds carry the descriptive source-cache label; Bake records its OCI `containerimage.digest` (`sha256:`) as lineage `build_digest` ([ADR-002](docs/adr/ADR-002-smart-rebuild-detection.md))
- **Declarative variants** — one Dockerfile, N flavors via `variants.yaml` ([ADR-003](docs/adr/ADR-003-variant-system.md))
- **Build lineage tracking** — full provenance chain from source to published image ([ADR-004](docs/adr/ADR-004-build-lineage-tracking.md))
- **Native multi-arch & multi-OS** — parallel `linux/amd64` + `linux/arm64` builds on dedicated runners with no emulation, plus `windows-ltsc2022` for the github-runner image ([ADR-001](docs/adr/ADR-001-multi-platform-native-runners.md))
- **Multi-distro from one source** — github-runner and web-shell expand a single template into per-distro Dockerfiles at build time ([ADR-006](docs/adr/ADR-006-multi-distro-template-pattern.md))
- **Supply-chain transparency** — the dashboard shows, for each published image, the digests that GHCR serves, its Trivy scan results and, when the image has one, its signed SBOM. These are click-through trust badges; the `/verify-images/` page documents how to reproduce each check locally.

## Quick start

```bash
# List containers
./make list

# Build a container (auto-discovers latest upstream version)
./make build postgres

# Build with specific version
./make build postgres 17

# Push to your own registries, once logged in to them: replace my-org
# (not github-runner, postgres or web-shell: CI publishes their variants)
GITHUB_REPOSITORY_OWNER=my-org ./make push sslh

# Check what's upstream
./make version postgres

# Check all containers for updates
./make check-updates

# Show build lineage
./make lineage postgres

# Show image sizes
./make sizes
```

## Adding a container

1. Create a directory with a `Dockerfile` and a `version.sh`:

```bash
mkdir my-app
```

2. `version.sh` discovers the latest upstream version:

```bash
#!/bin/bash
source "$(dirname "$0")/../helpers/docker-registry"

get_latest_upstream() {
    latest-docker-tag library/nginx "^[0-9]+\.[0-9]+\.[0-9]+$"
}

handle_version_request "$1" "oorabona/my-app" "^[0-9]+\.[0-9]+\.[0-9]+$" "get_latest_upstream"
```

3. For CI, declare `base_image` in `config.yaml` and the versions in `variants.yaml`, and add an executable
   `test.sh` that checks the running container: a Linux image is published only after it passed on amd64 and arm64.

4. Build and test:

```bash
./make build my-app
./make run my-app
```

That's it. The CI picks it up automatically on next push.

## Requirements

- Docker Engine 20.10+ (or Podman)
- Supported Bash baseline: 4.4+ — `mapfile -d` is used on the documented extension build path.
- [Mike Farah's yq](https://github.com/mikefarah/yq)
- [jq](https://jqlang.org/) (for extension builds)
- `sha256sum` (for extension-build resolver cache identities). GNU coreutils
  provides it; on macOS, `brew install coreutils` and put its `libexec/gnubin`
  on `PATH`.
- A `timeout` accepting `-k`, for the e2e suite and registry helpers — it keeps
  container cleanup and registry operations from waiting forever on a child
  that ignores SIGTERM. GNU coreutils provides it and most Linux distributions
  ship it; on macOS, `brew install coreutils` and put its `libexec/gnubin` on
  `PATH`. Both consumers probe at startup for a `timeout` that accepts `-k`, so
  one that does not fails immediately rather than during cleanup or a registry
  operation. That probe reads the interface, not the behaviour: an
  implementation that took the flag and ignored it would still get through.

## Documentation

- [Development Guide](docs/DEVELOPMENT.md) — internals, variants, build system
- [CI/CD Workflows](docs/GITHUB_ACTIONS.md) — GitHub Actions reference
- [Architecture](docs/WORKFLOW_ARCHITECTURE.md) — pipeline design
- [Local Development](docs/LOCAL_DEVELOPMENT.md) — dev setup
- [Testing Guide](docs/TESTING_GUIDE.md) — running tests locally
- [Container Dashboard](https://oorabona.github.io/docker-containers/) — live build status with trust badges
- [Image list as JSON](https://oorabona.github.io/docker-containers/images.json) — every image with its tags, platforms and exact compressed sizes in bytes (`null` when unknown), as of its `date`; `version` is this repository's own version entry, with its suffix if it has one (`0.4.9.18-alpine`, `18` for postgres)
- [Verify Images](https://oorabona.github.io/docker-containers/verify-images/) — reproduce SBOM / Trivy / multi-arch checks locally

## License

[MIT](LICENSE)
