# Project: docker-containers

Custom Docker container images with automated upstream version monitoring and CI/CD pipelines.

- **Architecture decisions:** [`docs/adr/`](docs/adr/) — ADR-001 to ADR-006
- **Documentation index:** [`docs/DOCUMENTATION_INDEX.md`](docs/DOCUMENTATION_INDEX.md)

## Project Structure

```
docker-containers/
├── docs/                    # User docs + ADRs (see DOCUMENTATION_INDEX.md)
│   ├── adr/                 # Architecture Decision Records
│   └── site/                # Jekyll source for the dashboard (GitHub Pages)
├── .github/workflows/       # CI/CD pipelines
├── .github/actions/         # Composite actions (build-container, etc.)
├── helpers/                 # Shared shell utilities
├── scripts/                 # Build/push/version scripts
├── tests/                   # Test harness + e2e tests
├── examples/                # Docker Compose stacks
├── <container>/             # One directory per container
│   ├── Dockerfile           # Or Dockerfile.template + generate-dockerfile.sh
│   ├── config.yaml          # Build args, base image, dep sources
│   ├── variants.yaml        # Version + variant matrix
│   ├── version.sh           # Upstream version discovery
│   └── README.md
├── TODO.md                  # Active backlog
└── make                     # Project entry point — see Commands below
```

## Stack

- **Language:** Bash (shell scripts)
- **Container runtime:** Docker with BuildKit
- **CI/CD:** GitHub Actions
- **Documentation:** Jekyll on GitHub Pages (source in `docs/site/`)
- **Testing:** Custom shell test framework (`tests/`)

## Containers

Run `./make list` for the live list. See each `<container>/README.md` for usage.

## Commands

| Action | Command |
|--------|--------|
| List containers | `./make list` |
| Build | `./make build <target> [version]` |
| Build extensions | `./make build-extensions <target> [version] [--local-only]` |
| Push | `./make push <target> [version]` |
| Run | `./make run <target> [version]` |
| Check version | `./make version <target>` |
| Check updates | `./make check-updates [target]` |
| Check dep updates | `./make check-dep-updates [target]` |
| Generate SBOM | `./make sbom <target> [tag]` |
| Test all containers | `./test-all-containers.sh` |
| Validate version scripts | `./validate-version-scripts.sh` |
| Local CI test (via `act`) | `./test-github-actions.sh` |
| ARC reuse guide | [`docs/guides/how-to-use-github-runner-with-arc.md`](docs/guides/how-to-use-github-runner-with-arc.md) |

## Conventions

### Shell Scripts
- Lint with `shellcheck` (CI enforced)
- Source shared utilities from `helpers/`
- Use logging functions from `helpers/logging.sh`

### Dockerfiles
- Multi-stage builds where applicable
- Use BuildKit features (cache mounts, etc.)
- Pin base image versions
- The final stage of a Linux image with a package manager upgrades its packages below `ARG OS_UPDATES_DATE` (the UTC build day, passed by both build paths), after the slow steps; `weekly-os-updates.yaml` rebuilds every retained Linux version on Sunday night

### Version Discovery
- Each container has `version.sh` for upstream version detection
- Scripts must output JSON for automation
- Build digest labels are descriptive provenance; ADR-002 records the superseded skip decision
- Containers whose Dockerfile downloads a release artifact can declare `artifact_url` (+ optional `artifact_signature_suffix`) in `config.yaml`: it is passed to the build as `ARG ARTIFACT_URL` / `ARTIFACT_SIGNATURE_URL` (matrix and bake), derived from the frozen tag, and `make check-updates` holds a candidate back (`status: artifact-pending`, no error) until those URLs answer 2xx — a git tag can exist before its release assets. An invalid declaration is an explicit failure, never "pending" (see `helpers/artifact-utils.sh`). A candidate pending for 3+ days (`ARTIFACT_PENDING_THRESHOLD_DAYS`) is escalated by `scripts/track-artifact-pending.sh` (monitor workflow): one issue per container labelled `artifact-pending:<container>` with the probed URLs and last HTTP status, auto-closed when the artifact appears or the candidate is superseded; first-seen state lives in `artifact-pending/<container>` git tags
- Dependency bumps wait until a version is 14 days old, unless the newest version clears an advisory of the pinned one (`helpers/release-age.sh`); waiting versions are listed under `held`. A dependency that is the main software of its image declares `main_software: true` and does not wait; neither do the `gitlab-tags` sources
- Dependencies tracked via `dependency_sources` can declare `artifact_urls` (list of `https://…${VERSION}…` templates, one per downloaded asset/arch): `scripts/check-dependency-versions.sh` holds the bump back (warning, no error, no PR) until every URL answers 2xx, because a release can exist before its assets (see `dep_artifact_ready` in `helpers/artifact-utils.sh`). A malformed declaration is reported as an error, never as pending. Declared for the TFLint/Trivy/terragrunt/terraform-docs/infracost/gh downloads of `terraform` and `opentofu`

### Multi-Distro Containers
- `web-shell` and `github-runner` use the template+generator pattern (see ADR-006)
- Edit `Dockerfile.template` + `config.yaml`; generator produces per-distro Dockerfiles at build time

### Git
- Branch naming: `<type>/<description>` (`feat/`, `fix/`, `refactor/`, `docs/`, `ci/`, `chore/`)
- Commit format: `<type>(<scope>): <description>`

## CI/CD

| Workflow | Purpose |
|----------|---------|
| `auto-build.yaml` | Build + push containers (smoke build on PR, full build + push on master) |
| `upstream-monitor.yaml` | Daily upstream + dep checks → auto-PRs via GitHub App bot |

Other workflows in `.github/workflows/`: `recreate-manifests`, `update-dashboard`, `validate-version-scripts`, `cleanup-registry`, `shellcheck`, `sync-dockerhub-readme`.

## Important Notes

- **When adding a new container, update the root `README.md`'s container table** (`## What's in the box`) — easy to forget since it's not part of any build/test path
- Always return to root directory before running `./make`
- Dashboard auto-generated from what GHCR and the repository attestations hold for each tag — don't edit `docs/site/_data/containers.yml` manually
- Version scripts must handle network failures gracefully
- Use `act` for local GitHub Actions testing (see `.actrc`)
