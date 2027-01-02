---
layout: container-detail
name: fixture-detail-summary-metrics
current_version: summary-metrics-alpine
current_version_confirmed: true
github_username: fixture-owner
dockerhub_username: fixture-owner
has_variants: true
pull_count_formatted: "328.7K"
ghcr_downloads_formatted: "434.3K"
published: true
builtin_extensions:
  - pg_builtin
dependency_monitoring:
  enabled: true
  total: 1
  monitored: 1
  sources:
    - name: DEP_VERSION
      type: github-release
      monitor: true
      lifecycle: tracked
versions:
  - tag: summary-metrics
    base_tag: summary-metrics
    variants:
      - name: alpine
        tag: summary-metrics-alpine
        is_default: true
        published: true
        size_amd64: 10.0MB
        size_arm64: 9.0MB
        multi_arch_platforms: [amd64, arm64]
        publication_observation:
          registry: ghcr.io
          repository: fixture-owner/fixture-detail-summary-metrics
          tag: summary-metrics-alpine
          source: registry_manifest_lookup
          index_digest: sha256:1111111111111111111111111111111111111111111111111111111111111111
        multi_arch_index_digest: sha256:1111111111111111111111111111111111111111111111111111111111111111
        manifest_digest_amd64: sha256:2222222222222222222222222222222222222222222222222222222222222222
        manifest_digest_arm64: sha256:3333333333333333333333333333333333333333333333333333333333333333
        image_platform: linux/amd64
        image_digest: sha256:2222222222222222222222222222222222222222222222222222222222222222
        last_build_iso: "2026-09-26T10:00:00Z"
        build_commit: cccccccccccccccccccccccccccccccccccccccc
        base_images:
          - ref: docker.io/library/alpine:3.22
            digest: sha256:4444444444444444444444444444444444444444444444444444444444444444
        build_args:
          - name: DEP_VERSION
            value: "1.2.3"
        verify_command: gh attestation verify oci://ghcr.io/fixture-owner/fixture-detail-summary-metrics@sha256:2222222222222222222222222222222222222222222222222222222222222222 --repo fixture-owner/docker-containers --predicate-type https://spdx.dev/Document/v2.3
        attestation_id: "4242"
        attestation_url: https://github.com/fixture-owner/docker-containers/attestations/4242
        sbom_summary:
          apk: 52
          generic: 2
          oci: 1
          total: 55
        sbom_packages:
          generic:
            - n: "it's <b>odd</b>"
              v: "1.0"
        changelog:
          summary:
            added: 2
            removed: 1
            updated: 3
          changes:
            - type: added
              name: "it's <b>odd</b>"
              version: 1.0.0
            - type: added
              name: added-package-two
              version: 2.0.0
            - type: removed
              name: removed-package
              version: 3.0.0
            - type: updated
              name: updated-package-one
              from: 1.0.0
              to: 1.1.0
            - type: updated
              name: updated-package-two
              from: 2.0.0
              to: 2.1.0
            - type: updated
              name: updated-package-three
              from: 3.0.0
              to: 3.1.0
        build_history:
          - digest: sha256:2222222222222222222222222222222222222222222222222222222222222222
            created: "2026-09-26T10:00:00Z"
            packages: 55
            changes: {added: 2, removed: 1, updated: 3}
          - digest: sha256:5555555555555555555555555555555555555555555555555555555555555555
            created: "2026-09-25T10:00:00Z"
            packages: 54
            changes: null
      - name: unsigned
        tag: summary-metrics-unsigned
        published: true
        size_amd64: 11.0MB
        size_arm64: ""
        multi_arch_platforms: [amd64]
        publication_observation:
          registry: ghcr.io
          repository: fixture-owner/fixture-detail-summary-metrics
          tag: summary-metrics-unsigned
          source: registry_manifest_lookup
          index_digest: sha256:6666666666666666666666666666666666666666666666666666666666666666
        manifest_digest_amd64: sha256:6666666666666666666666666666666666666666666666666666666666666666
        image_platform: linux/amd64
        image_digest: sha256:6666666666666666666666666666666666666666666666666666666666666666
        last_build_iso: "2026-09-20T10:00:00Z"
        base_image_digest: sha256:7777777777777777777777777777777777777777777777777777777777777777
        build_history:
          - digest: sha256:6666666666666666666666666666666666666666666666666666666666666666
            created: "2026-09-20T10:00:00Z"
            packages: null
            changes: null
      - name: arm
        tag: summary-metrics-arm
        published: true
        size_amd64: ""
        size_arm64: 8.0MB
        multi_arch_platforms: [arm64]
        manifest_digest_arm64: sha256:8888888888888888888888888888888888888888888888888888888888888888
      - name: absent
        tag: summary-metrics-absent
        published: false
---
# Fixture: a signed image, an image without signature, an arm64-only tag and an unpublished tag
