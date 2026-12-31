---
layout: post
title: "PostgreSQL 19 images: four flavors out of seven"
description: "PostgreSQL 19 is available as base, vector, analytics and spatial. Why timeseries, full and distributed have to wait, why latest stays on 18, and how to move an existing database."
date: 2027-01-02 06:00:00 +0000
tags: [postgresql, docker, timescaledb, citus, pgvector, postgis]
---

The `postgres` image now comes in PostgreSQL 19, for amd64 and arm64. Four of the seven flavors are there. The other three depend on extensions that do not support 19 yet, or not in a version we can use.

| Flavor | PostgreSQL 19 | Reason |
|---|---|---|
| `base` | yes | |
| `vector` | yes | |
| `analytics` | yes | |
| `spatial` | yes | |
| `timeseries` | no | TimescaleDB does not support 19 |
| `full` | no | Contains TimescaleDB and Citus |
| `distributed` | no | Citus supports 19 only in a version that drops 16 |

```bash
docker pull ghcr.io/oorabona/postgres:19-alpine
docker pull ghcr.io/oorabona/postgres:19-alpine-vector
docker pull ghcr.io/oorabona/postgres:19-alpine-analytics
docker pull ghcr.io/oorabona/postgres:19-alpine-spatial
```

The extensions in these four images have the same versions as on 16, 17 and 18. They compiled against 19 without a patch. We ran the test script of the older majors on all four, on amd64, and it passed.

## TimescaleDB

TimescaleDB 2.32.3, the current release, stops during configuration when it finds PostgreSQL 19: it accepts 15 to 18. Support is already in its development branch, so it should come with a later release. There is no date for it that we know of.

`timeseries` can follow once that release is out. `full` also needs Citus.

## Citus

Citus 15.0.0 supports PostgreSQL 19. It also drops PostgreSQL 16, which we publish and which the PostgreSQL project maintains until November 2028. Our build uses one version of each extension for every major, so moving to Citus 15 today would remove `distributed` and `full` from 16.

We tried Citus 15 on 19 anyway. On Alpine it needs one change: its `configure` script asks for the C99 standard, and the PostgreSQL 19 headers do not compile that way with this toolchain. With `-std=gnu23` instead, it builds and passes our tests.

So `distributed` is possible on 19 if we build Citus 14 for the older majors and Citus 15 for the newer ones. That means a version per major in the build, the update monitor and the registry cleanup, for one flavor: `full` would still be waiting for TimescaleDB. We are leaving it out for now. If you need Citus on 19, [open an issue](https://github.com/oorabona/docker-containers/issues); that would change the priority.

## `latest` stays on 18

`latest`, `latest-vector` and the other `latest-*` tags still point to PostgreSQL 18, for two reasons.

A PostgreSQL data directory belongs to one major. If `latest` moved to 19, a container recreated from it with an existing volume would not start. And with 19 as the first version, `latest-timeseries`, `latest-distributed` and `latest-full` would have no image to follow.

For a database you intend to keep, use a tag with the major in it, such as `18-alpine`.

## Moving a database from 18 to 19

If you start the 19 image on a volume created by 18, it stops with an explanation and does not touch the data. The simplest way to move is a dump and a restore into a new volume.

Stop the applications that write to the database first: anything written after the dump stays on 18. Then, with the old container named `pg18`:

```bash
(umask 077; docker exec pg18 pg_dumpall -U postgres > pg18.sql) && echo "dump complete"
```

The file contains your data and the password hashes, so only your user can read it. Go on only if the command prints `dump complete`.

```bash
docker run -d --name pg19 \
  -e POSTGRES_PASSWORD=secret \
  -v pgdata19:/var/lib/postgresql \
  ghcr.io/oorabona/postgres:19-alpine

until docker exec pg19 pg_isready -h 127.0.0.1; do sleep 1; done

docker exec -i pg19 psql -X -U postgres < pg18.sql > restore.log 2>&1
grep -i error restore.log
```

The last command should print one line, `role "postgres" already exists`: the new container has already created it. Any other error means the restore is incomplete. Remove `pg19` and its volume, fix the cause and start again.

If you created the old database with another `POSTGRES_USER`, replace `postgres` after `-U` with that name and pass the same `POSTGRES_USER` to the new container. A second line then says that the database of that name already exists, which is expected too. Use the same flavor on both sides, since the dump recreates the extensions. Keep the old volume until you have checked the new database.

`pg_upgrade` is faster on a large database, but it needs the binaries of both majors, and our images contain only one.

## The volume path changed with 18

From PostgreSQL 18, the volume goes on `/var/lib/postgresql`. Up to 17 it goes on `/var/lib/postgresql/data`. Unless you set `PGDATA` yourself, an 18 or 19 container started with a volume at the old path exits immediately.

Our README gave the old path without saying that it was only for 16 and 17, and the example `docker-compose.yml` had the same mistake. Both are fixed. The README also listed tags such as `17-analytics-alpine` that do not exist: the flavor comes last, as in `17-alpine-analytics`.

## On the site

The [postgres page](https://oorabona.github.io/docker-containers/container/postgres/) lists the flavors missing from a major with the reason, and shows which major `latest` follows. The text comes from the same file that decides what gets built, so adding a flavor and removing its notice happen in one place.
