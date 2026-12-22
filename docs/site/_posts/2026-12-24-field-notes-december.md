---
layout: post
title: "Field notes: public SSH host keys in web-shell, and three build fixes"
description: "The Debian and Ubuntu web-shell images contained their SSH host private keys. Who is affected and what to do, then three build fixes: WordPress on the wrong PHP, filtered builds that failed, and extension releases we cannot compile."
date: 2026-12-24 06:00:00 +0000
tags: [docker, security, ssh, web-shell, wordpress, buildkit, postgresql, ci]
---

If you run `web-shell` with `ENABLE_SSH=true` on the Debian or Ubuntu image, read the first section. The other three are about how the images are built.

| Change | Symptom | Cause | PR |
|---|---|---|---|
| web-shell host keys | Every container presents the same SSH identity | Keys generated while building the image | #2523 |
| WordPress base | WordPress 7.2.0 shipped on PHP 8.5.14 instead of 8.6.1 | BuildKit drops `:latest` before looking up a named context | #2524 |
| Filtered builds | A build limited to some versions failed at the planning step | One plan received filters meant for another | #2526 |
| Postgres extensions | The same update PR red every day from 2026-12-09 | Two upstream releases we cannot compile | #2520 |

## 1. SSH host keys in the web-shell image

On Debian and Ubuntu, installing `openssh-server` generates the machine's host keys. In a Dockerfile that happens at build time, so the private keys end up in a layer of a public image. `web-shell` has installed the package that way since its first version in February.

SSH is off by default. With `ENABLE_SSH=true`, every container started from the same image presented the same host key, and anyone could extract the private half and impersonate the server.

**Affected:** `1.7.7`, `latest`, `1.7.7-ubuntu` and `latest-ubuntu` pulled before 05:10 UTC on 22 December 2026, when SSH is enabled.

Docker Hub also had single-architecture tags from June with the same problem (`1.7.7-amd64`, `1.7.7-arm64`, `1.7.7-ubuntu-amd64`, `1.7.7-ubuntu-arm64`). They were deleted on 22 December; use the multi-arch tags instead.

Old images can still be pulled by digest, so treat the keys they contain as public.

**What to do:** pull the new image and recreate the container. SSH clients will warn that the host identification has changed, which is expected this once; `ssh-keygen -R <host>` clears the old entry. If `/etc/ssh` is in a volume, that volume contains the exposed keys, so start with a new one after pulling.

To check an image you already have:

```bash
docker run --rm --entrypoint sh ghcr.io/oorabona/web-shell:latest -c 'ls /etc/ssh/ssh_host_*'
```

A fixed image answers `No such file or directory`.

The keys came to light through a Code Scanning alert for private keys in an image layer. The build now deletes them in the same `RUN` that installs the package (deleting them in a later one would leave them readable in the earlier layer), and the entrypoint runs `ssh-keygen -A` before starting `sshd`. A restart keeps the keys. Recreating the container makes new ones unless `/etc/ssh` is in a volume.

Alpine and Rocky do not generate keys on install, so on those variants SSH did not start: `sshd: no hostkeys available -- exiting.` Fixing that exposed one more login problem on each. Rocky's `/etc/shadow` has mode 0000, which PAM's helper cannot read with a container's default capabilities. On Alpine, the entrypoint locked the account with `passwd -l` when no password was set, and Alpine's `sshd` refuses key logins for a locked account.

`web-shell/test.sh` now reads every layer of the image looking for host keys, and logs in over SSH on all four variants.

## 2. WordPress on the previous PHP

Our WordPress image is built on our PHP image. When both change in one run, Bake is supposed to build PHP first and hand the result to WordPress through a named context:

```
"ghcr.io/oorabona/php:latest" = "target:php_8_6_1_fpm_alpine"
```

The published `wordpress:7.2.0-alpine` ran PHP 8.5.14, although the same run had built 8.6.1.

BuildKit normalises the `FROM` reference before it looks for a matching context, and that step removes `:latest`. Bake passes the key as written. `php` and `php:latest` do not match, so BuildKit falls back to the registry and pulls the previous image. There is no warning. Our debian consumers use `debian:trixie`, a tag that is not stripped, and they were fine.

A small Bake file with a base that exists nowhere made it visible:

| `FROM` tag | Context key | Result |
|---|---|---|
| `latest` | with `:latest` | registry lookup, build fails |
| `latest` | without tag | uses the local target |
| `trixie` | with `:trixie` | uses the local target |
| `trixie` | without tag | registry lookup, build fails |

The generator now writes the key without `:latest`. It had been writing it the other way since the move to Bake in June.

## 3. Builds limited to some versions

The build workflow can be started by hand, or by the monitor, for a few versions only:

```json
{"php": {"versions": "8.5.14-fpm-alpine"}, "wordpress": {}}
```

Each run makes up to two Bake plans, one for the latest versions and one for older versions we still publish. Some containers skip Bake and go through a separate job matrix. In the example, the older PHP goes to the matrix and WordPress to Bake, but the Bake plan still received the PHP filter, found no PHP to apply it to, and stopped.

Each plan now gets the containers it builds and the filters that concern them. A filter that matches nothing, such as a mistyped version, is refused at the start of the run; for containers built by the matrix it used to be ignored and the container was skipped.

This has been tested by running the workflow's steps locally. No filtered build has gone through GitHub Actions with the fix yet.

## 4. Extension releases we cannot compile

One pull request groups the postgres extension updates. From 2026-12-09 it failed every day on two of its four entries:

- Citus 15.0.0 dropped PostgreSQL 16, and we build one Citus version for 16, 17 and 18.
- pgvector 1.0.0 does not compile on Alpine arm64 ([pgvector#1087](https://github.com/pgvector/pgvector/issues/1087)). The fix is in 1.0.1, which is not released yet.

The monitor always proposed the newest release, and there was no way to tell it that one was unusable. An extension can now declare `excluded_releases`, a regular expression. Citus skips 15 and later until PostgreSQL 16 is retired. pgvector skips 1.0.0 only, so 1.0.1 will be proposed on its own.

Skipping a release meant choosing the next best one, and sorting by publication date turned out to be wrong: Citus published 13.6.0 three minutes after 14.4.1, so the "latest" remaining release would have been a downgrade. With an exclusion in place, releases are sorted by version number.

Building Citus 15 for PostgreSQL 17 and 18 and keeping 14 for 16 was the other option. It needs a version per PostgreSQL major in the build, the manifests and the cleanup, and Citus 14 is still maintained.
