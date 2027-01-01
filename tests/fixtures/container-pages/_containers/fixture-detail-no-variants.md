---
layout: container-detail
name: fixture-detail-no-variants
current_version: 1.0.0
current_version_confirmed: true
github_username: fixture-owner
dockerhub_username: fixture-owner
has_variants: false
published: true
publication_observation:
  registry: ghcr.io
  repository: fixture-owner/fixture-detail-no-variants
  tag: 1.0.0
  source: registry_manifest_lookup
  index_digest: sha256:9999999999999999999999999999999999999999999999999999999999999999
manifest_digest_amd64: sha256:9999999999999999999999999999999999999999999999999999999999999999
image_platform: windows/amd64
multi_arch_platforms: [amd64]
image_digest: sha256:9999999999999999999999999999999999999999999999999999999999999999
verify_command: gh attestation verify oci://ghcr.io/fixture-owner/fixture-detail-no-variants@sha256:9999999999999999999999999999999999999999999999999999999999999999 --repo fixture-owner/docker-containers --predicate-type https://spdx.dev/Document/v2.3
attestation_id: "99"
attestation_url: https://github.com/fixture-owner/docker-containers/attestations/99
sbom_summary:
  apk: 3
  total: 3
---
# Fixture: a container without variants
