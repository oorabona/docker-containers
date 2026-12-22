# Architectural Decisions

Lightweight decision log for changes that don't warrant a full ADR.
Cross-reference: `docs/adr/` for major structural decisions.

---

## #530 — Per-variant base_image truth pipeline

### Design

Five atomic fixes address base_image_ref leaking `${...}` placeholders into lineage files:

- **A1** (`scripts/build-container.sh::_resolve_base_image` ~line 191): Extended the substitution pipeline with a `_BUILD_ARGS_RESOLVED` pass (Step 2.5). After CUSTOM_BUILD_ARGS overrides are applied, iterates the associative array populated by `_prepare_build_args` — up to 10 passes to resolve cross-arg chains (A→B→C). Covers ARGs from `config.yaml::build_args` that are invisible to both CUSTOM_BUILD_ARGS and Dockerfile ARG defaults.

- **A2** (`scripts/build-container.sh::_resolve_base_image` ~line 131, `build_container` caller ~line 456): `_resolve_base_image` is now called post-template-generation with `from_generated=1` (4th positional parameter). For template containers (web-shell, github-runner), the generated per-flavor Dockerfile's `FROM` line is the authoritative base image source. Calling before template generation reads the default-distro value from `config.yaml`, not the per-flavor value.

- **B** (`generate-dashboard.sh::resolve_lineage_file`): Lineage file lookup now uses the container's default variant (via an inline yq query equivalent to `default_variant()`) when no flavor-specific file is found, rather than falling back to unversioned or network-fetched data.

- **C** (`scripts/build-container.sh::_emit_build_lineage`): `jq -n` with `--arg` / `--argjson` replaces inline JSON string construction, eliminating shell-metacharacter injection and quoting hazards in the emitted lineage JSON.

- **D** (`scripts/build-container.sh::_resolve_base_image` ~line 260): `printf -v` replaces `eval` for appending the base digest to `label_args`. Removes the eval-based injection vector with no behavioral change.

- **E** (`scripts/build-container.sh::_emit_build_lineage`, `generate-dashboard.sh::resolve_lineage_file`): Lineage files now carry `lineage_schema_version: 2`. Dashboard read sanitizes v1 files (strips any surviving `${...}` placeholders, replaces with empty string) before surfacing to the UI.

### Rejected alternatives

**(a) Backfill corrupted lineage files in-repo.** Not viable: `.gitignore` lines 70-71 exclude the `.build-lineage/` directory from version control. Lineage files are build artifacts, not source. Patching them at rest would require a CI-run trigger per affected container anyway — identical cost to letting the next build self-heal.

**(b) Dashboard-side substitution (resolve `${...}` at regen time).** Rejected because `generate-dashboard.sh` does not have access to the build-time ARG values. The dashboard reads already-written lineage files; it cannot reconstruct the `_prepare_build_args` resolved set from `config.yaml` without re-implementing the entire build pipeline. The bug is a write-time omission — the fix belongs at write time (A1/A2).

**(c) Per-distro `yq` read at build time (alternative to A2 relocation).** Equivalent in outcome to relocating `_resolve_base_image` post-template-generation, but requires threading `flavor` as a new parameter through the call chain and adding a yq lookup that duplicates what `generate-dockerfile.sh` already does. The A2 relocation uses the generated Dockerfile as the single authoritative source, which is simpler and less coupled.

### lineage_schema_version: 2 — consumer audit

`lineage_schema_version: 2` is new as of #530. Audit of all `.build-lineage/*.json` consumers (scripts/, helpers/, .github/):

| Consumer | Fields read | Handles schema v2? |
|----------|-------------|-------------------|
| `generate-dashboard.sh` | all fields incl. `base_image_ref`, `lineage_schema_version` | Yes — primary consumer; sanitize-at-read keyed on placeholder presence, not version field |
| `scripts/enrich-lineage.sh` | `.container`, `.tag`, `.multi_arch_index_digest` | Yes — uses `// empty` guards; ignores unknown fields |
| `helpers/extension-duration-utils.sh` | `.duration_seconds` | Yes — uses `// 0` guard; ignores unknown fields |
| `.github/actions/build-container/action.yaml` | file existence check only (no jq field reads) | Yes — additive fields are transparent |
| `scripts/detect-base-digest-drift.sh` | `base_image_ref`, `base_image_digest` | Yes — semantic reader; its workflow validation consumes its status result |

The dashboard and drift detector are semantic consumers of the new fields. Future
tools that read `base_image_ref` or `lineage_schema_version` must handle the
field with a `// default` guard for backward compatibility with v1 files still
present in the GHA cache.

### Post-merge expectation

Affected containers (sslh, web-shell, wordpress) currently have v1 lineage files with `${...}` placeholders. Until their next CI rebuild writes a v2 file, the dashboard sanitize-at-read path (Fix E) will surface an empty `base_image_ref` rather than a raw placeholder. Each container self-heals on its next triggered build with no manual intervention required.

### Integration smoke origin

`tests/unit/dashboard-integration-smoke.bats` was added per `feedback_perf_integration_smoke_test.md`: a layer-shifting refactor (base_image written at build time, read at dashboard-regen time) requires an end-to-end mutation guard. Unit tests of each individual function are insufficient because the bug manifests at the seam between the write phase and the read phase. Two of the smoke's cases guard the build-arg resolution specifically: disabling the `_BUILD_ARGS_RESOLVED` substitution loop causes `base_image_ref` to read `${OS_IMAGE_BASE}:${OS_IMAGE_TAG}` in the written lineage file, which the case asserting a concrete `base_image_ref` catches.

## #532 — Universal base-image digest drift detection cron

**Issue:** #532. Completes the 3-issue architectural series (#530 → #531 → #532).

### Problem

After #530 began recording `base_image_digest` in lineage files, there was no automated mechanism to detect when a container's base image had been updated upstream without the container being rebuilt. Stale base images accumulate security patches silently.

### Decision

Daily cron (via `upstream-monitor.yaml`) compares each container/variant's `base_image_digest` from the GHA lineage cache against the current registry digest via `docker buildx imagetools inspect --format '{{json .Manifest}}' | jq -r '.digest'` (canonical multi-arch image-index digest — order-independent, single source of truth matching `scripts/build-container.sh`). Drift opens one PR per drifted container listing all affected variants. Merging the PR updates `LAST_REBUILD.md` → `auto-build.yaml` path filter triggers rebuild → new lineage written → next-day cron sees match → no further PR.

### Key design choices

**Status enum** (`drift` / `unchanged` / `error` / `legacy` / `no_external_base` / `sibling_target` / `not_evaluable`): probe failures are not collapsed to drift to avoid false-positive rebuilds. `legacy` handles pre-#530 lineage without `base_image_digest`; `no_external_base` means the stage has no external base to compare against, so there is nothing to act on. `sibling_target` means the base is another target built in the same invocation, so there is no registry comparison to make and the record is complete. `not_evaluable` records are structurally valid lineage whose external base was declared unresolvable or never observed; they are reported separately and do not fail the scan. `upstream-monitor.yaml` validates records against this same set.

**Per-container grouping**: output is `[{container, variants[]}]` rather than one record per variant. This enables one PR per container (not one per variant), reducing PR noise.

**`is_lineage_sidecar()` helper** (`helpers/lineage-utils.sh`): what the whole-directory readers — `detect-base-digest-drift.sh` and `enrich-lineage.sh` — use to skip `.sbom.json`, `.changelog.json`, `.history.json`, `ext-*.json` and `.bake-attest-entries.json`. Read the predicate for the current list rather than copying it here. It does not cover every non-lineage file in the directory: `build-result-*.json` is kept away from those readers by the artifact upload's exclusion list, not by this helper, and the lineage-count diagnostic in `auto-build.yaml` still hand-writes its own filter.

**`LAST_REBUILD.md` reuse**: the existing `<container>/LAST_REBUILD.md` pattern (written by upstream-monitor for version updates, watched by auto-build path filter) is reused with a distinct `## base-digest-drift (YYYY-MM-DD)` section header. No new marker file needed.

**Branch-upsert dedup** (`update/base-digest-<container>` — no date suffix): peter-evans/create-pull-request upserts the branch on re-run. N cron firings produce 1 open PR with the latest digest delta, not N PRs.

**`--baseline-only` flag**: suppresses real drift records, emits only `legacy` entries. Operator runs ONCE after #532 merge to baseline pre-#530 lineage files without flooding CI with drift PRs.

**Multi-arch index digest**: `docker buildx imagetools inspect --format '{{json .Manifest}}' <ref> | jq -r '.digest'` — same extraction as `scripts/build-container.sh`. Returns the image-index manifest digest, not a per-arch digest.

### Cascade pattern (chained-on-own)

If container A's base is container B (also project-produced), and both drift, two PRs open. Merging B's PR first avoids a 2-day cascade. PR body documents this. The `parent_lineage_digest` field for cascade-suppression is deferred to a follow-up issue.

### Rejected alternatives

**(a) Per-variant PRs.** Rejected: N variants per container would open N PRs, most for minor digest-only refreshes. Per-container grouping keeps PR volume manageable.

**(b) Auto-merge for digest-only drifts.** Deferred: requires explicit policy decision about risk tolerance for unreviewed base image changes.

**(c) Event-driven detection (registry webhooks).** Deferred: webhook infrastructure cost exceeds benefit at current project scale; daily cron is sufficient.

---

## #1523 — Lineage schema v3 base identity

The bake path is the production schema-v3 lineage writer. A record has one of
five base identities: external, `sibling_target`, `no_external_base`,
`unresolved_external_base`, or `not_evaluated`. The plan may emit only the
first three: a cell with no usable declaration, an unresolved declaration, or
an external reference outside the writer's grammar fails planning rather than
becoming a monitoring exclusion. A newly bake-managed container must declare
`base_image` (or a flavour-specific base) or `scratch`.

The identity is the base the container declares in `config.yaml`, not a selected
runnable Dockerfile stage: the flavour's `distros.<flavor>.base_image` takes
precedence, otherwise the top-level `base_image`, after substitution with the
cell's build arguments. Consequently `sslh` and `terraform` are watched
against their declared source stage rather than their runtime image (#1655).

For an external identity, the plan snapshots the OCI image-index or manifest-list
descriptor before either architecture builds. A BAKE LINEAGE record is written
from the successful amd64 build using that descriptor's digest and the published
image's build metadata; it is admitted to the durable cache only when the
`bake-merge` job succeeds. Admission follows that job's overall result, so a
merge where some cells publish and others fail admits nothing (#1829). The digest
is a run snapshot, not a pin for either build (#1823) or dependency-closure target
(#1824).

## #2386 — Grace period for superseded digests

A rebuild moves a tag to a new digest. The previous digest becomes an untagged
version that no other version references, and consumers that pin
`tag@sha256:<digest>` still name it. `cleanup-outdated-tags.sh` keeps such a
*superseded root* for `SUPERSEDED_GRACE_DAYS` (30, set in
`cleanup-registry.yaml`) after it first finds it, then deletes it and its
children.

### Design

- **State lives on the version.** On the first run that finds an untagged
  version referenced by no kept manifest, no other untagged candidate and no
  obsolete version, the cleanup tags it `superseded-<YYYYMMDD>-<digest hex>`
  (UTC day of that run) by re-uploading its exact manifest bytes under the new
  tag. GHCR records no time for a tag move: on 2026-11-28 every one of the 89
  `github-runner` versions had `updated_at` equal to `created_at`.
- **Holding reuses the existing protection.** A marker whose date is younger
  than the grace and whose hex equals the version's own digest counts as a
  valid tag of that version, so the version is kept and its children are
  protected like any published image's. Afterwards the marker is an obsolete
  tag: the version goes through the obsolete path (re-read before DELETE) and
  its children are deleted in the orphan phase that follows.
- **Children follow their root.** A candidate that another candidate or an
  obsolete version references is a child. Children of a root are held with it.
  Children of an obsolete version are deleted after it, so an expiring marker
  does not hand its children a grace of their own. A child of a held root is
  kept even when its own tag is obsolete or its own marker has expired.
- **Same guards as a deletion.** The marker write passes the deletion authority
  gate (`DRY_RUN` exactly `false`), follows a re-read of the version (no marker
  when it gained a tag or is gone), checks that the uploaded bytes hash to the
  digest and that the registry answers 201 with that digest. A failed write
  leaves the root and its children in place and counts as a delete failure,
  which fails the run. When the package has untagged candidates, the manifest
  of every candidate and every obsolete version is read before the first
  DELETE, and one that cannot be read or classified stops the package. A
  marker whose date cannot be read also stops it.
- **The age pruner defers.** `cleanup-old-versions.sh` keeps a version whose
  only tags are markers, as it keeps untagged versions, whatever its
  `created_at`.
- **Per-architecture tags are roots too.** Tags such as `2.338.2-amd64` name
  their own manifests, not children of the multi-architecture index (measured
  on `github-runner` on 2026-11-28), so a root may be a plain image manifest.
  A platform manifest left without its index (by the age pruner, or by a
  failed orphan deletion) is held as a root as well: the error is retention,
  never an early deletion.

### Limits

- **Only untagged digests get the grace.** A version that still carries a tag
  no longer declared (a version dropped from the build matrix) takes the
  obsolete path and is deleted at the next run.
- **The grace counts from the first marker.** GHCR cannot remove a tag from a
  version, so a digest that is marked, published again under a declared tag,
  and replaced again keeps its first marker; once that marker is past the
  grace, the digest is deleted at the next run.

### Cost

Measured on 2026-11-28: the last three scheduled runs deleted 0, 722 and 292
orphans (about 2.5 versions per rebuilt tag). A dry run of this change at 800
kept versions took 3 min 30 s for the job: 0.146 s per manifest read to
protect children and 0.014 s per listed version. Each held root costs one more
manifest read per run. Estimate, from those rates: a 30-day grace holds about
4,000 roots and adds about 14 minutes to a run, so a deletion-heavy run stays
near 35 minutes against the job's 75-minute timeout.

### Rejected alternatives

- **A floor on `created_at`.** Stateless, but a digest built more than the
  floor before its tag moves is deleted on the next run, which is the defect
  itself for any tag left unrebuilt that long.
- **First-seen state outside the registry** (git refs, workflow artifacts):
  needs `contents: write` or artifact retention on a destructive workflow, and
  the state can drift from the versions it describes.

### Tag consumers

A marker exists only on GHCR packages listed by `./make list`. Nothing that
publishes, mirrors, renders or rebuilds reads a package's GHCR tag list: the
Docker Hub mirror (`dockerhub-reconcile.yaml`, `helpers/mirror-dockerhub.sh`),
`recreate-manifests.yaml`, `sync-dockerhub-readme.yaml`, the dashboard
(`update-dashboard.yaml`), `cascade-resolver.yaml`, `version-drift.yaml` and
`upstream-monitor.yaml` work from declared versions and named references. The
only GHCR tag-list readers are the two cleanup scripts and
`helpers/ghcr-package-utils.sh`, which reads `ext-*` extension packages that
never carry markers. In the Docker Hub pass of `cleanup-outdated-tags.sh`, a
Docker Hub tag named like a marker is never a valid tag, while a digest held on
GHCR still counts as published there: a Docker Hub tag that points at it is
kept until the hold ends.

## Runtime user baseline

A Linux image's effective user (`.Config.User` of the built image) is non-root.
`tests/e2e-test.sh` enforces this on every image it tests, which is the e2e-enabled
Linux cells a pull request selects; an image outside that set is not checked.
Exceptions are named, with the reason, in the same script:

- `postgres`: the user comes from the upstream base image's entrypoint, which drops
  to `postgres`.
- `github-runner` (Linux): starts as root to fix volume ownership, then
  `exec gosu runner` (`github-runner/entrypoint.sh`).
- `openvpn`: starts as root for network setup and drops to `nobody` with
  `SETUID`/`SETGID`.
- `web-shell`: a root supervisor (account setup, `sshd`) whose shell runs as the
  unprivileged shell user.

Compose capabilities, `no-new-privileges`, read-only root filesystems and
HEALTHCHECKs are properties of each tested deployment profile, not a repository-wide
rule: the compose files are documentation, and several containers document their
runtime in `examples/` instead.

## #2338 — No separate deps image for github-runner

On 2026-11-19 a retained `ubuntu-2404-dev` amd64 build hit the 60-minute job
limit because `archive.ubuntu.com` was slow. Two larger changes were considered
and not adopted (#2345): publishing the OS packages as a `github-runner-deps`
image, and building the retained versions through Bake.

- **The slowness did not come back.** From 2026-11-20 to 2026-12-21, 13 master runs
  built 208 Linux github-runner legs. The longest took 17 minutes and none failed.
- **There is little to save.** At normal mirror speed the apt steps take about
  40 seconds (base) to 90 seconds (dev) per leg. A deps image adds a container to
  build, scan, mirror and retain, and a new failure point for every Linux variant.
- **The layers can already be shared.** `ARG VERSION` stood above the OS packages, so
  each runner version had its own copy of identical layers. It is now declared
  below them.

apt `Acquire::Retries` and `Acquire::http::Timeout` were left out: the timeout
applies to a stalled connection, not to a slow one, and the file would ship in the
published image.

Reconsider when a Linux github-runner leg takes more than 30 minutes because of its
apt steps.
