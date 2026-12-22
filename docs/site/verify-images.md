---
layout: verify
title: How we verify images
description: Reproduce every trust signal yourself — SBOM, Trivy, multi-arch, dependency monitoring.
permalink: /verify-images/
nav_active: verify
---

## Why this page exists

The trust badges on each container card link here so anyone can replicate every check independently. We surface SBOM attestations, Trivy scan results, multi-arch manifests, and upstream dependency tracking — not to ask you to trust a badge, but to give you the exact commands to verify them yourself.

## Verifying the SBOM attestation

Each container's SBOM is signed via Sigstore using `actions/attest-sbom`. The attestation is anchored to the image digest and recorded in the GitHub attestations API, which is publicly accessible without authentication. To verify locally using the GitHub CLI:

<div class="code-block" data-copy="gh attestation verify oci://ghcr.io/oorabona/&lt;container&gt;:&lt;tag&gt; --owner oorabona">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="prompt">$</span> gh attestation verify oci://ghcr.io/oorabona/&lt;container&gt;:&lt;tag&gt; --owner oorabona</code></pre>
</div>

The SBOM badge in each container card opens the public attestation viewer directly in your browser — no login required. For example, a direct URL looks like `https://github.com/oorabona/docker-containers/attestations/<id>`. The viewer shows the SBOM payload, the Sigstore bundle, and the signing certificate chain.

<a id="trivy"></a>

## Reading Trivy scan results

Trivy scans run on every build in advisory mode: findings do not block the build, but they are surfaced. Results are uploaded to GitHub via `github/codeql-action/upload-sarif`, which populates the Code Scanning API. Note that the Security tab UI in GitHub requires authentication even for public repos — that is why each container's detail page embeds the scan summary directly. To query findings programmatically with any authenticated GitHub session (`gh auth login` is enough; no special scope is required):

<div class="code-block" data-copy="gh api 'repos/oorabona/docker-containers/code-scanning/alerts?tool_name=Trivy&amp;state=open&amp;per_page=100' --paginate -q '.[] | {rule_id: .rule.id, severity: (if (.rule.security_severity_level | IN(&quot;critical&quot;, &quot;high&quot;, &quot;medium&quot;, &quot;low&quot;)) then .rule.security_severity_level else &quot;info&quot; end), category: .most_recent_instance.category, package: .most_recent_instance.location.path}'">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="prompt">$</span> gh api 'repos/oorabona/docker-containers/code-scanning/alerts?tool_name=Trivy&amp;state=open&amp;per_page=100' \
  --paginate \
  -q '.[] | {rule_id: .rule.id, severity: (if (.rule.security_severity_level | IN("critical", "high", "medium", "low")) then .rule.security_severity_level else "info" end), category: .most_recent_instance.category, package: .most_recent_instance.location.path}'</code></pre>
</div>

To filter findings to a single container variant, match on the `category` field, which encodes the container name and platform:

<div class="code-block" data-copy="gh api 'repos/oorabona/docker-containers/code-scanning/alerts?tool_name=Trivy&amp;state=open&amp;per_page=100' --paginate -q '.[] | select(.most_recent_instance.category == &quot;container-postgres-18-alpine-linux/amd64&quot;)'">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="comment"># Replace the category value with the variant you want to inspect</span>
<span class="prompt">$</span> gh api 'repos/oorabona/docker-containers/code-scanning/alerts?tool_name=Trivy&amp;state=open&amp;per_page=100' --paginate \
  -q '.[] | select(.most_recent_instance.category == "container-postgres-18-alpine-linux/amd64")'</code></pre>
</div>

If the badge says **recorded scan** rather than **Code Scanning**, its source is the scan record, not an API observation. In the dashboard checkout, inspect the matching `.trivy-scan-history/<category-without-container-prefix-and-with-/-replaced-by-->.json` file and compare its `last_scan` and five `counts` values with the badge. For example:

<div class="code-block" data-copy="jq '{last_scan, status, counts, alert_count}' .trivy-scan-history/postgres-18-alpine-linux-amd64.json">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="prompt">$</span> jq '{last_scan, status, counts, alert_count}' .trivy-scan-history/postgres-18-alpine-linux-amd64.json</code></pre>
</div>

### Per-severity breakdown

Each container's detail page surfaces all scanned severities (CRITICAL → INFO). CRITICAL gets the strongest visual emphasis (red ring); HIGH gets a warning emphasis. MEDIUM, LOW, and INFO render as advisory context with neutral styling. The resolver reads `.rule.security_severity_level`; `UNKNOWN`, a missing value, and any other unclassified value fall into the **INFO** column. All findings, including non-blocking ones, are uploaded to GitHub Code Scanning under category `container-<name>-<tag>-<platform>`; the `gh api` command above queries the current open Code Scanning alert list.

The scan policy runs all severities (`UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL`) in advisory mode. Vulnerabilities without a published fix are left out, so an image can hold known vulnerabilities that are not listed here. Scans made before 2026-12-22 can still list some. `continue-on-error: true` is permanent policy — no severity level blocks the build. The `vulnerability_severity` input of `.github/actions/build-container/action.yaml` filters the table in the build log only: the uploaded report always holds every severity.

## Inspecting multi-arch manifests

Multi-arch images publish a manifest list that references per-platform image manifests. To see which CPU architectures are present for any tag:

<div class="code-block" data-copy="docker manifest inspect ghcr.io/oorabona/&lt;container&gt;:&lt;tag&gt;">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="prompt">$</span> docker manifest inspect ghcr.io/oorabona/&lt;container&gt;:&lt;tag&gt;</code></pre>
</div>

Look at the `manifests` array in the output — each entry's `platform.architecture` field reveals the published architectures. Multi-arch images list both `amd64` and `arm64`; single-arch images list one. The architecture badge on each card reflects this inspection at build time.

## Auditing dependency monitoring

Daily upstream monitoring runs via `.github/workflows/upstream-monitor.yaml`. Each container's `config.yaml` declares `dependency_sources`, which lists the upstream packages to watch. The workflow proposes the newest version that was released at least 14 days ago, and opens an automatic pull request once its files can be downloaded and the packages that must move together agree. It does not wait when the version in use has a published advisory on [osv.dev](https://osv.dev) that the newest version no longer has, when the package is the main software of the image, or for the packages read from GitLab. The summary of each run lists the versions that wait and the day they become eligible, when it is known. To audit the monitoring history and open PRs:

- Workflow run history: <https://github.com/oorabona/docker-containers/actions/workflows/upstream-monitor.yaml>
- The dependency badge on each card shows how many sources are tracked daily and links to that same workflow page.

Nothing in this pipeline is opaque: the `version.sh` script in each container directory implements the upstream query logic, and the workflow YAML is the complete source of truth for scheduling and automation.

## Reproducing builds locally

Every container build is driven by shell scripts with no opaque CI steps. To reproduce a build on your own machine:

<div class="code-block" data-copy="git clone https://github.com/oorabona/docker-containers.git&#10;cd docker-containers&#10;./make build &lt;container&gt; [version]">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="prompt">$</span> git clone https://github.com/oorabona/docker-containers.git
<span class="prompt">$</span> cd docker-containers
<span class="prompt">$</span> ./make build &lt;container&gt; [version]</code></pre>
</div>

BuildKit must be enabled (`DOCKER_BUILDKIT=1` or Docker 23+). The `./make` entry point accepts the same arguments as the CI pipeline. See each container's `README.md` and the top-level `docs/` directory for full build documentation, including multi-variant matrix builds, extension layers, and SBOM generation.

<a id="pinning"></a>

## Pinning by digest

A tag is rebuilt when its upstream release, its base image or one of its dependencies changes, and the rebuild points the tag at a new digest. To run exactly the image you verified, pin the tag together with its digest. The `Digest:` line of this command is the digest the tag names today:

<div class="code-block" data-copy="docker buildx imagetools inspect ghcr.io/oorabona/&lt;container&gt;:&lt;tag&gt;">
  <div class="code-block__header">
    <span class="code-block__lang">bash</span>
    <button class="code-block__copy" type="button" data-copy-button aria-label="Copy command"><i class="ti ti-copy" aria-hidden="true"></i><span class="copy-label">Copy</span></button>
  </div>
  <pre><code><span class="prompt">$</span> docker buildx imagetools inspect ghcr.io/oorabona/&lt;container&gt;:&lt;tag&gt;</code></pre>
</div>

Then reference the image as `ghcr.io/oorabona/<container>:<tag>@sha256:<digest>`. The tag keeps the reference readable; the digest decides what is pulled.

When a tag that is still published is rebuilt, the digest it named before stays pullable on ghcr.io for **30 days**, together with its per-platform images and attestations. The 30 days start at the daily registry cleanup that first finds the digest without any tag. During that time the package lists the digest under a tag `superseded-<YYYYMMDD>-<digest>`, where the date is that first cleanup run: it records when the retention period started and is not a release to pull. When the 30 days are over, the digest is deleted and a reference to it no longer pulls.

Two cases get no new 30 days. A tag that is no longer published at all, such as a version dropped from the build matrix, is removed with its digest by the next cleanup: move pins to a published tag before that version is dropped. And a digest's 30 days count from the first time it was replaced, even if the same digest is published again later.

Let a dependency update tool refresh your digest pins at least weekly. Renovate, for example, updates the digest of a `tag@sha256` reference when the tag moves. A weekly update leaves four update cycles before a replaced digest is deleted.

## Frequently asked questions

### Why does the dashboard show "Trivy scan results are advisory"?

Trivy runs as `continue-on-error` in CI. The build does not fail when findings are detected; it surfaces the total reported count for the operator to triage. Use the count as input to your image-acceptance policy, not as a blocking gate.

### What does the SBOM badge state mean?

The badge has two states. **ATTESTED** means both `attestation_url` and `attestation_id` are present in the published lineage record — the SBOM has been signed via Sigstore and is verifiable with cosign. **PENDING** covers all other cases (no attestation yet, or partial data) and indicates the image will be re-attested on the next successful build.

### How is the SBOM signed?

Each successful build runs `anchore/sbom-action` to generate an SPDX JSON SBOM, then `actions/attest-sbom` signs it via Sigstore (keyless, OIDC-based) and uploads the attestation to GHCR. You can verify with `gh attestation verify oci://ghcr.io/oorabona/<image>:<tag> --owner oorabona`.

### Can I trust a container that shows "SBOM PENDING"?

It is not a security flag. PENDING means the build pipeline has not yet re-run since the image was published, or the attestation pipeline encountered a transient failure that will be retried. Pull by digest from a previous attested build if you need verifiable SBOM provenance immediately.

### How fresh are the Trivy scan dates shown on the dashboard?

The "SCANNED YYYY-MM-DD" timestamp on each Trivy badge reflects the most recent successful Trivy run for the corresponding image variant. Scans run on every build; if a container has not been rebuilt for an extended period, the date will reflect that staleness.

{% include jsonld-howto-verify.html %}
{% include jsonld-faq.html %}
