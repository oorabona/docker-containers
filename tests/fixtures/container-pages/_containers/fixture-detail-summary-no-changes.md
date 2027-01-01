---
layout: container-detail
name: fixture-detail-summary-no-changes
current_version: summary-no-changes-alpine
current_version_confirmed: true
github_username: fixture-owner
dockerhub_username: fixture-owner
has_variants: true
pull_count_formatted: "328.7K"
ghcr_downloads_formatted: ""
published: true
versions:
  - tag: summary-no-changes
    base_tag: summary-no-changes
    variants:
      - name: alpine
        tag: summary-no-changes-alpine
        published: true
        size_amd64: 1.0MB
        size_arm64: ""
        multi_arch_platforms: [amd64]
        manifest_digest_amd64: sha256:3333333333333333333333333333333333333333333333333333333333333333
        image_platform: linux/amd64
        image_digest: sha256:3333333333333333333333333333333333333333333333333333333333333333
        verify_command: gh attestation verify oci://ghcr.io/fixture-owner/fixture-detail-summary-no-changes@sha256:3333333333333333333333333333333333333333333333333333333333333333 --repo fixture-owner/docker-containers --predicate-type https://spdx.dev/Document/v2.3
        sbom_summary:
          total: 0
        sbom_packages: {}
        changelog:
          summary: {added: 0, removed: 0, updated: 0}
          changes: []
        build_history:
          - digest: sha256:3333333333333333333333333333333333333333333333333333333333333333
            created: "2026-09-26T10:00:00Z"
            packages: 0
            changes: {added: 0, removed: 0, updated: 0}
---
# Fixture: an image with no package and no package change
