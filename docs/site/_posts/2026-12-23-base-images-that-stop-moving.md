---
layout: post
title: "Base images that stop moving"
description: "The jekyll image was built for months on a Ruby tag nobody publishes any more, and the daily check had nothing to report. What happened there, a similar case in web-shell's Rocky variant, and what both fixes cost in megabytes."
date: 2026-12-23 06:00:00 +0000
tags: [docker, security, alpine, ruby, rocky-linux, ci]
---

On 2026-12-22 a pass over the open Code Scanning alerts turned up two images full of known vulnerabilities that upstream had already fixed. Both are rebuilt regularly. The rebuilds changed nothing, because the packages they started from were old.

| | jekyll | web-shell, Rocky variant |
|---|---|---|
| Base image | `ruby:3.3-alpine3.21` | `rockylinux:9` |
| State of the base | Last pushed 2025-10-27, Alpine 3.21 out of support since 2026-11-01 | Maintained, rarely republished; packages from 2026-11-13 |
| Before | 106 known vulnerabilities, 4 critical | 92 fixable high-severity alerts |
| Fix | `ruby:3.4-alpine3.24` and `apk upgrade` (#2529) | `dnf upgrade` before the install (#2527) |
| After | 1, low severity | No pending security update |
| Size, uncompressed | 191 MB to 217 MB | 285 MB to 356 MB |

The "after" figures come from amd64 images built locally that day.

## What the daily check looks at

Every morning a workflow compares the digest of each base image with the digest recorded when our image was last built. If upstream pushed something new under the same tag, it opens a pull request that triggers a rebuild. It opened 43 of them between 1 and 22 December.

Jekyll's base is declared in `jekyll/config.yaml`:

```yaml
build_args:
  RUBY_VERSION: "3.3"
  ALPINE_VERSION: "3.21"
dependency_sources:
  ALPINE_VERSION:
    monitor: false
    reason: "Base image version component — tracked via base_image_cache"
```

The version itself is not monitored, and the reason given is that the digest check covers it. That holds while upstream keeps pushing the tag. The official Ruby image supports a couple of Alpine releases at a time, and when 3.21 left that list its tags stayed on Docker Hub without further updates. The digest has not changed since October 2025, so the check never mentioned jekyll.

Meanwhile the gem versions kept being bumped, and each bump rebuilt the image on Ruby 3.3.10 and an OpenSSL two patch releases behind.

The push date is public, and one request is enough to read it:

```bash
curl -s https://hub.docker.com/v2/repositories/library/ruby/tags/3.3-alpine3.21 | jq -r .last_updated
```

## Picking the new Ruby base

Four combinations were built with the same gems and scanned with the Trivy version CI uses:

| Base | Known vulnerabilities | Critical | High | Ruby supported until |
|---|---|---|---|---|
| Ruby 3.3, Alpine 3.21 | 106 | 4 | 28 | March 2027 |
| Ruby 3.3, Alpine 3.24 | 35 | 0 | 13 | March 2027 |
| Ruby 3.4, Alpine 3.24 | 33 | 0 | 13 | March 2028 |
| Ruby 4.0, Alpine 3.24 | 33 | 0 | 13 | March 2029 |

All four pass the container's test suite. This site was also built with the old base, Ruby 3.4 and Ruby 4.0, and the HTML came out identical.

Ruby 3.4 won over 4.0 because people install their own plugins on top of this image, and a major version is where those tend to break. Alpine 3.25 is out, but its Ruby image was four days old, and new versions wait two weeks here unless they fix a vulnerability.

The 13 high-severity entries left on Alpine 3.24 were in BusyBox and OpenSSL. Alpine had the fixed packages; the Ruby image predated them. Running `apk upgrade` in the Dockerfile takes the total from 33 to 1, a low-severity entry in the `json` gem that ships with Ruby.

## Rocky

`rockylinux:9` is a supported tag, so changing it would not help. The image is just not rebuilt very often. On the day of the scan, the copy we use was five weeks old, and the Dockerfile installed its tools without touching what was already there: OpenSSL, glibc, SQLite, Expat.

The debian image in this repository has run `apt-get dist-upgrade` since 2025. The Rocky variant never got the equivalent. It now runs `dnf upgrade` in the same `RUN` as the install. The package list is the same before and after, 264 packages.

## The cost

Upgrading inside a Dockerfile makes the image bigger. The old files stay in the base layer and the new ones are written on top, so Rocky carries two copies of glibc and OpenSSL and grows by 71 MB. Jekyll gains 26 MB: 19 from the newer base image and 7 from the upgrade.

There is also a caching limit. Docker reuses the upgrade layer as long as neither the base image nor the instruction changes. A fix released next week will wait for the next rebuild that invalidates that layer.

The jekyll change failed its first CI run. Pull request builds only read base images from our own GHCR mirror, and the mirror had never seen `ruby:3.4-alpine3.24`. The tag had to be copied there first with a dry run of the build workflow.

## What is still missing

Nothing warns yet when a base tag stops being published. Jekyll was the only container here that declared its base versions as unmonitored, and it is on a supported pair again, but Alpine 3.24 goes out of support in June 2028 and the same silence would follow. Comparing the push date of each base tag with a threshold would catch it.

If you use the jekyll image with gems installed in a mounted volume, run `bundle install` again after pulling: native extensions compiled for Ruby 3.3 do not load on 3.4.
