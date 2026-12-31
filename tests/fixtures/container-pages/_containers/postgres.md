---
layout: container-detail
name: postgres
current_version: 18-alpine
current_version_confirmed: false
github_username: fixture-owner
dockerhub_username: fixture-owner
has_variants: true
versions:
  - tag: "18"
    variants:
      - name: base
        tag: 18-alpine
  - tag: "19"
    unavailable:
      - variants: [timeseries, full]
        reason: "First reason."
      - variants: [distributed]
        reason: "Second reason."
    variants:
      - name: base
        tag: 19-alpine
---
# Fixture: a version without some of the variants
