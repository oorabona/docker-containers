# Workflow Architecture - Docker Containers Automation

## Overview

This document describes the complete CI/CD architecture: version detection, multi-platform builds, registry push, dashboard generation, and maintenance automation.

## Complete Automation Flow

```
┌───────────────────────────────────────────────────────────────┐
│              UPSTREAM VERSION MONITOR                          │
│              (Cron: daily 6 AM UTC)                           │
│              upstream-monitor.yaml                            │
└─────────────────────────┬─────────────────────────────────────┘
                          │
                          ▼
               ┌─────────────────────┐
               │ check-upstream-     │
               │ versions action     │
               │                     │
               │ Compare: upstream   │
               │ vs registry tags    │
               └──────────┬──────────┘
                          │
            ┌─────────────┴─────────────┐
            │                           │
     ┌──────▼────────┐        ┌────────▼────────┐
     │ No Updates    │        │ Updates Found   │
     └───────────────┘        └────────┬────────┘
                                       │
                          ┌────────────▼────────────┐
                          │ classify-version-change  │
                          │ (major / minor / patch)  │
                          └────────────┬────────────┘
                                       │
                          ┌────────────▼────────────┐
                          │ close-duplicate-prs      │
                          │ Create PR with bump      │
                          │ Auto-merge if minor      │
                          └────────────┬────────────┘
                                       │
┌──────────────────────────────────────▼────────────────────────┐
│                    AUTO-BUILD PIPELINE                         │
│                    auto-build.yaml                            │
│                                                               │
│  Triggers: push (master), PR, workflow_call, manual           │
│                                                               │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────────┐   │
│  │ detect-      │  │ cache-base-  │  │ build-extensions │   │
│  │ containers   │──│ images       │──│ (postgres ext)   │   │
│  └──────┬───────┘  └──────────────┘  └────────┬─────────┘   │
│         │                                      │              │
│         ▼                                      ▼              │
│  ┌────────────────────────────────────────────────────┐      │
│  │ select-builds (without PostgreSQL if an extension  │      │
│  │ job failed)                                        │      │
│  └────────────────────┬───────────────────────────────┘      │
│                       │                                       │
│  ┌────────────────────▼───────────────────────────────┐      │
│  │ build-and-push (matrix: per-container per-platform)│      │
│  │  amd64 runner ─────┐                               │      │
│  │  arm64 runner ─────┼──▶ push to GHCR + DockerHub   │      │
│  │  amd64 only: SBOM (syft) + GitHub attestation      │      │
│  └────────────────────┼───────────────────────────────┘      │
│                       │                                       │
│  ┌────────────────────▼───────────────────────────────┐      │
│  │ create-manifest (multi-arch manifest list)          │      │
│  └────────────────────┬───────────────────────────────┘      │
│                       │                                       │
│  ┌────────────────────▼───────────────────────────────┐      │
│  │ cache-lineage (.build-lineage/ for the monitor)     │      │
│  └────────────────────┬───────────────────────────────┘      │
│                       │                                       │
│  ┌────────────────────▼───────────────────────────────┐      │
│  │ update-dashboard (workflow_call)                     │      │
│  └────────────────────────────────────────────────────┘      │
└───────────────────────────────────────────────────────────────┘

┌───────────────────────────────────────────────────────────────┐
│ SUPPORTING WORKFLOWS                                          │
│                                                               │
│  recreate-manifests       ─ Manifest-only (no rebuild)        │
│  shellcheck.yaml          ─ Lint all .sh on push/PR           │
│  validate-version-scripts ─ Test version.sh on PR             │
│  sync-dockerhub-readme    ─ Sync README to Docker Hub         │
│  cleanup-registry         ─ Daily GHCR image cleanup          │
│  update-dashboard         ─ Jekyll site → GitHub Pages        │
└───────────────────────────────────────────────────────────────┘
```

`build-and-push` builds the Windows images, and every image of a pull request from a fork or with
`run_tests`. In the other runs, the bake jobs of the same workflow take the Linux images of every version,
beside it. In a run that publishes:

```
select-builds ──▶ bake-plan ──▶ bake-build-amd64 ──┬──▶ test-images-amd64 ──┐
                           └──▶ bake-build-arm64 ──┴──▶ test-images-arm64 ──┴──▶ bake-merge
                                push <tag>-amd64        start and test each      publish the final
                                and <tag>-arm64         pushed image             tags of the images
                                to GHCR                                          that passed on both
```

In the other pull requests, `bake-plan` and the two builds run, and nothing is pushed. A dry run makes the plan
and prints the tags that it would write: it builds no bake image. With `rebuild=sync`, none of these jobs runs.

## Workflows

### 1. auto-build.yaml (Main Pipeline)

**Triggers:** `push` (master), `pull_request` (container changes), `workflow_call`, `workflow_dispatch`

**Jobs:**

| Job | Purpose | Depends On |
|-----|---------|------------|
| `detect-containers` | Smart change detection via git diff or force input | - |
| `sync-base-images` | Mirror Docker Hub base images to GHCR (avoids rate limits during builds) | detect |
| `build-extensions` | Build PostgreSQL extension images (pgvector, etc.) | sync |
| `select-builds` | Give the next jobs their lists of images: those detected, without PostgreSQL when an extension job failed | extensions, green or red |
| `build-and-push` | Multi-platform builds per container (amd64 + arm64 runners) + SBOM + attestation | select-builds, sync |
| `create-manifest` | Create multi-arch manifest lists and push, except in a pull request or a dry run | build |
| `bake-plan` | Describe the bake images of the run and read their external base images, for the build records | select-builds, sync |
| `bake-build-amd64`, `bake-build-arm64` | Build with `docker buildx bake` and, outside pull requests, push `<tag>-<arch>` to GHCR, one job per architecture. A dry run builds nothing | bake-plan |
| `test-images-amd64`, `test-images-arm64` | Start every image just pushed on a machine of its architecture and run its `test.sh` | both bake builds, green or red |
| `bake-merge` | Publish the final tags of the images that passed on both architectures, then copy them to Docker Hub | image tests |
| `cache-lineage` | Cache the `.build-lineage/` records for the monitor of base images | manifest |
| `update-dashboard` | Trigger dashboard regeneration | cache-lineage |

**Key features:**
- Native multi-platform builds (separate amd64/arm64 runners, no QEMU)
- Descriptive build digest labels and lineage tracking
- Registry cache (`--cache-from/--cache-to type=registry`)
- Build lineage tracking (base image digest, build args, timestamps)
- `skip_extensions` input: skip extension compilation, reuse existing GHCR extension images
- **Scoped builds**: `scope_versions`, `scope_flavors`, `scope_extensions` inputs filter the build matrix to only affected builds. Upstream-monitor computes the scope automatically (e.g., PG 18 base update → only PG 18 variants, citus update → only distributed+full flavors). Empty scope = build everything (backward compatible).
- Docker Hub manifests created via cross-registry from GHCR sources

#### An image that does not build (bake images)

Each bake build makes up to three attempts, and an attempt goes on with the other images when one fails.
In a pull request, an attempt stops at its first failure, and nothing is pushed.
The job is red if its last attempt failed. Outside pull requests and dry runs, it is also red if an image
has no valid digest. Its log then names the images that were not built and pushed. In those runs, once
both build jobs have ended, green or red, the other images go on to the tests and the checks described
below. An image built on one that failed does not build either.

On amd64, a build record or a package list that cannot be made or sent gives a warning that names the image.
It changes neither the colour of the job nor what is tested and published.

An external base image that `bake-plan` cannot read gives a warning. The builds of its images are still
tried, and the build record of one that builds is refused with a warning.

When a run has bake images to build and its `bake-plan` or a bake build is not green, `build-gate` is red.
After a push to master, such a run then does this:

- every container of the run stays in the list to build again at the next push that builds images;
- the general issue "Auto Build Failed" is opened or commented, and no issue of a container is closed.

When its checkpoint sees that a newer run has overtaken it, the run changes neither the list nor the issues.

A container has its own issue when a result of the run says that one of its images was not built or not
published. The issue links to the run and does not say why: read the log. It is closed by the push to master that
takes the container off the list.

#### An extension job that fails

After an extension job that failed or was cancelled, its plan included, `select-builds` leaves every PostgreSQL
image out of the lists: the matrix jobs and the bake jobs build and publish none. The other images are built, tested
and published under the same conditions as in any run. `build-gate` is red, and after a push to
master the list and the general issue are handled as above. PostgreSQL has its own issue when the failed job left
its result; a plan that failed leaves none.

An older version of an extension can fail to build without failing its job: PostgreSQL is then built.

Two jobs do not read these lists. The copy of `rebuild=sync` can copy a PostgreSQL image of GHCR to Docker Hub. In
a pull request where only the plan failed, the extension builds are skipped, and the e2e test can still build a
PostgreSQL image on its runner, without publishing it.

For a passing problem, choose "Re-run failed jobs": the lists are computed again. Otherwise fix the extension.

#### PostgreSQL is held back

On `master`, except with `rebuild=sync` or in a dry run, `merge-extension-manifests` checks the published image of each
extension that the run covers, at its configured version. It is red when one of them was not built from the Dockerfile
and the source repository of the commit, or cannot be read. With `skip_extensions`, the job does not run. The older versions that an extension keeps are not read: PostgreSQL can take one that an
earlier recipe built. Its log has one or more of these messages:

| Message | What to do |
|---------|------------|
| `PostgreSQL is held back: not built from the recipe of this commit: <images>` | Another run wrote these images after the builds, or they could not be read before the builds. Start a new run on `master` that selects PostgreSQL and these extensions: it builds them again. After a push to `master` that no newer one has passed, the next push that builds images also does it, because PostgreSQL stays in the list to build again |
| `PostgreSQL is held back: cannot read <images>` | The registry did not answer twice. Choose "Re-run failed jobs" |
| `PostgreSQL is held back: cannot read the recipe of <extension>` | Restore its Dockerfile or its `repo` in `postgres/extensions/config.yaml`, or remove the extension from this file |

#### Tests before publication (bake images)

`scripts/test-pushed-images.sh` pulls each image by the digest that the build pushed, and runs
the test of its container. `scripts/bake-merge-manifests.sh` publishes the digests that passed, and nothing
else. It refuses an image that did not pass on both architectures, or whose architecture tag names another
digest when it reads it. A refused image does not hold back the others: the run is red, and the final tags
of that image do not change. The images of `build-and-push` do not have this check.

A pull request skips these test jobs and the merge of the bake images. A dry run tests no bake image and
publishes no tag for it.

What to do when an image is not published:

| Message | Action |
|---------|--------|
| `<image> failed its test`, `could not pull` | Read the log of `Test images (<arch>)`. For a passing problem, choose "Re-run failed jobs": jobs that are green and depend on no failed job do not run again. Otherwise fix the image |
| `<image> … was not built and pushed with a valid digest` | Read the log of the build step of `Bake build (<arch>)`. For a passing problem, choose "Re-run failed jobs". Otherwise fix the image |
| `no usable entry in the list of tested images of <arch>` | Read the logs of `Bake build (<arch>)` and `Test images (<arch>)`. If both are green and name the image, start a new run |
| `The bake plan of this run cannot be read` | Start a new run: the plan is kept for one day |
| `The build gave no usable list`, `invalid entries` | Start a new run |
| `a newer build replaced …`, `<branch> moved …` | Start a new run: this one would publish an older image |
| `could not read the current digest` | Choose "Re-run failed jobs" |

"Re-run failed jobs" also refuses to publish when the branch or tag of the run has moved, or cannot be
read. The merge reads it once, before it publishes. Outside pull requests and dry runs, `build-and-push` and
`create-manifest` read it once, when they start, and stop before they write to a registry.
`plan-extension-legs` reads it too, before any extension is built, also with `rebuild=sync`. It runs again only with
"Re-run all jobs", or when it failed.
A branch that moves after it was read does not stop a job. The copy of `rebuild=sync` does not read it.
When `detect-containers`, `plan-extension-legs`, `build-and-push` or `create-manifest` fails at its checkout in a
re-run, as for a Git tag that moved or was deleted, its log says to start a new run in that case. Pull requests and dry
runs do not have this message.

### 2. upstream-monitor.yaml

**Triggers:** `schedule` (6 AM UTC daily), `workflow_dispatch`

**Flow:**
1. `check-upstream-versions` composite action compares `version.sh` output vs published registry tags
2. `classify-version-change.sh` determines if update is major, minor, or patch
3. `close-duplicate-prs` action prevents PR duplication
4. Creates PR with version bump file changes
5. Auto-merge for minor/patch updates (skipped for major)

### 3. update-dashboard.yaml

**Triggers:** `workflow_call` (from auto-build), `push` (master, docs changes), `workflow_dispatch`

**Flow:**
1. Runs `generate-dashboard.sh` to produce Jekyll data files
2. Builds Jekyll site
3. Deploys to GitHub Pages

### 4. Recreate Manifests (`recreate-manifests.yaml`)

**Triggers:** `workflow_dispatch` only

Recreates multi-arch manifest lists without rebuilding containers. Useful when manifests need to be regenerated (e.g., after a manifest creation fix, or to sync Docker Hub with GHCR).

**Inputs:**
- `container` (optional): Specific container, or all if empty
- `registry`: `both` (default), `ghcr`, or `dockerhub`

**Flow:**
1. `detect-containers` action lists all containers/variants (force_rebuild=true)
2. `create-manifest` matrix creates manifest lists using `docker buildx imagetools create`
3. Docker Hub manifests use GHCR images as cross-registry sources

This workflow does not check that the images were tested. Do not use it to publish an image that
`auto-build.yaml` refused: it would put the refused image under the final tags.

**Usage:**
```bash
# Recreate Docker Hub manifests for all containers
gh workflow run recreate-manifests.yaml -f registry=dockerhub

# Recreate manifests for a specific container on both registries
gh workflow run recreate-manifests.yaml -f container=postgres
```

### 5. Supporting Workflows

| Workflow | Trigger | Purpose |
|----------|---------|---------|
| `shellcheck.yaml` | push, PR | Lint the build-system, version and test shell scripts with shellcheck, and the YAML config files with yamllint. Container runtime scripts are deliberately excluded |
| `validate-version-scripts.yaml` | PR (version.sh changes) | Validate version.sh scripts can run |
| `sync-dockerhub-readme.yaml` | push (README changes) | Sync README.md to Docker Hub descriptions |
| `cleanup-registry.yaml` | schedule (daily), workflow_dispatch | Delete old GHCR images per retention policy; the manifests of kept versions are read from the Actions cache when it has them, because GHCR counts each manifest request as a download |
| `weekly-os-updates.yaml` | schedule (Sunday 22:17 UTC), workflow_dispatch | Rebuild every retained Linux version so that the published images get their distribution's package updates |
| `delete-dockerhub-tags.yaml` | workflow_dispatch | Delete named Docker Hub tags whose digest GHCR no longer serves; dry run by default |

## Composite Actions

All located in `.github/actions/`:

| Action | Purpose |
|--------|---------|
| `detect-containers` | Smart container detection: git diff, force_rebuild flag, or explicit input; supports scope_versions/scope_flavors filtering; outputs JSON matrix |
| `build-container` | Builds single container with Docker Buildx for specified platform |
| `check-upstream-versions` | Compares upstream version.sh output vs published registry tags |
| `close-duplicate-prs` | Closes existing PRs for same container/version |
| `check-dependency-versions` | Checks 3rd party dependency versions against upstream releases |
| `update-version` | Updates container version files and creates commits |
| `docker-login` | Logs into GHCR (required) and Docker Hub (optional) |
| `setup-github-cli` | Ensures `gh` CLI is available for PR/merge operations |

## Local Scripts

### Build Pipeline (`scripts/`)

| Script | Purpose |
|--------|---------|
| `build-container.sh` | Orchestrates Docker Buildx builds, cache, build args, lineage |
| `build-extensions.sh` | Builds PostgreSQL extension images |
| `extension-recipes.sh` | Finds the extensions whose published image, at the configured version, was not built from the recipe of the commit |
| `push-container.sh` | Pushes images to GHCR and Docker Hub |
| `test-pushed-images.sh` | Starts and tests the images a bake build pushed, before their publication |
| `bake-merge-manifests.sh` | Publishes the final tags of the bake images that passed their test |
| `check-version.sh` | Detects upstream versions via version.sh |

### Shared Utilities (`helpers/`)

| Helper | Purpose |
|--------|---------|
| `logging.sh` | Shared log/info/warn/error/debug output functions |
| `variant-utils.sh` | Read variants.yaml, determine container variants/flavors |
| `build-args-utils.sh` | Extract build arguments from config.yaml |
| `build-cache-utils.sh` | Compute build digests and their OCI label arguments |
| `extension-utils.sh` | PostgreSQL extension image build helpers |
| `registry-utils.sh` | Docker Hub and GHCR API query utilities |
| `sbom-utils.sh` | SBOM generation (syft), package diffing, changelog, build history |
| `version-utils.sh` | Version detection with registry pattern fallback |
| `retry.sh` | Retry with exponential backoff for transient failures |
| `latest-docker-tag` | Get latest Docker tag matching regex from any registry |
| `latest-git-tag` | Get latest Git tag matching a regex pattern |
| `check-docker-tag` | Check if specific image tag exists in registry |
| `docker-registry` | Low-level Docker registry API queries |
| `docker-tag` | Get metadata about a Docker tag (digest, date) |
| `docker-tags` | List all tags for a Docker image via skopeo |
| `git-tags` | List available Git tags |
| `python-tags` | Query PyPI for latest Python package versions |

## Version Source of Truth

```
Container version.sh
    │
    ├── version.sh (no args)          → Latest upstream version
    ├── version.sh --upstream         → Upstream download URL version
    ├── version.sh --registry-pattern → Regex for matching registry tags
    └── version.sh --check-updates    → Quick update check
```

Each container defines its own `version.sh` that queries the upstream source (GitHub releases, Docker Hub, PyPI, etc.) and returns version information.

Published versions are detected via `helpers/version-utils.sh` which calls `latest-docker-tag` with the container's registry pattern (or a semver fallback).

## Container Configuration

Each container directory may include:

| File | Purpose |
|------|---------|
| `Dockerfile` | Container build definition |
| `version.sh` | Upstream version detection script |
| `config.yaml` | Build configuration (base_image, build_args, schedules) |
| `variants.yaml` | Multi-variant definitions (e.g., postgres: base, vector, full) |
| `test.sh` | Test of the running container, executable. A Linux image is published only after it passed on both architectures |

## Build Lineage

Every build produces a `.build-lineage/<container>.json` artifact:

```json
{
  "container": "postgres",
  "version": "17-alpine",
  "tag": "17-alpine-full",
  "platform": "linux/amd64,linux/arm64",
  "build_digest": "sha256:...",
  "base_image_ref": "postgres:17-alpine",
  "base_image_digest": "sha256:...",
  "built_at": "2026-01-31T12:00:00+00:00",
  "build_args": {"PG_MAJOR": "17"}
}
```

This enables:
- Reproducible builds (exact base image pinning)
- Build digest labels and lineage fields
- Dashboard version mismatch detection
- Audit trail for container provenance

### SBOM & Supply Chain Compliance

The jobs that push an image make its SBOM (Software Bill of Materials) with **syft**, in SPDX JSON format, from the amd64 image that they pushed. `actions/attest-sbom` signs it for the digest of that image, and GitHub keeps it in the attestations of the repository. An SBOM that describes another image is never signed. The signature is advisory: when it fails, the image is published without one.

The repository stores no package list. The site reads what is published, each time it is generated:

```
tag → GHCR: index → image → its BuildKit record (base images, commit, build arguments)
image digest → `gh attestation verify` → signed SBOM → packages
previous images of the tag (image-history.json of the published site) → history and changes
```

Details: `helpers/published-image.sh` and `helpers/attestation-utils.sh`. The files of `.build-lineage/` serve the monitor of base images; the pages do not read them.
