# PostgreSQL Database Container

[![Docker Hub](https://img.shields.io/docker/v/oorabona/postgres?sort=semver&label=Docker%20Hub)](https://hub.docker.com/r/oorabona/postgres)
[![GHCR](https://img.shields.io/badge/GHCR-oorabona%2Fpostgres-blue)](https://ghcr.io/oorabona/postgres)
[![Build](https://github.com/oorabona/docker-containers/actions/workflows/auto-build.yaml/badge.svg)](https://github.com/oorabona/docker-containers/actions/workflows/auto-build.yaml)

Production-ready PostgreSQL containers with multiple **flavors** optimized for different workloads: AI/RAG, analytics, or general purpose. Built on Alpine Linux with pre-compiled extensions.

## Verify this image

The page of this image on the [dashboard](https://oorabona.github.io/docker-containers/container/postgres/) shows its packages and scan results. When the image has a signed SBOM, the page also gives the command that checks it. How to run these checks → <https://oorabona.github.io/docker-containers/verify-images/>

## Quick Start

```bash
# Base PostgreSQL (smallest image)
docker pull ghcr.io/oorabona/postgres:17-alpine

# With pgvector for AI/RAG applications
docker pull ghcr.io/oorabona/postgres:17-alpine-vector

# With analytics extensions
docker pull ghcr.io/oorabona/postgres:17-alpine-analytics

# With TimescaleDB for time-series data
docker pull ghcr.io/oorabona/postgres:17-alpine-timeseries

# With PostGIS for geospatial data
docker pull ghcr.io/oorabona/postgres:17-alpine-spatial

# With Citus for distributed PostgreSQL
docker pull ghcr.io/oorabona/postgres:17-alpine-distributed

# All extensions included
docker pull ghcr.io/oorabona/postgres:17-alpine-full
```

## Available Flavors

| Flavor | Description | Extensions | Use Case |
|--------|-------------|------------|----------|
| **base** | Standard PostgreSQL | Built-in only | General purpose, smallest size |
| **vector** | AI/ML optimized | + pgvector, paradedb, pg_cron, pg_ivm | RAG, embeddings, full-text search |
| **analytics** | Data warehouse | + pg_partman, hypopg, pg_qualstats, postgis, pg_cron, pg_ivm | Large tables, query tuning, geospatial |
| **timeseries** | Time-series data | + TimescaleDB, pg_partman, postgis, pg_cron, pg_ivm | IoT, metrics, logs |
| **spatial** | Geospatial | + postgis, pg_cron, pg_ivm | GIS, mapping, location data |
| **distributed** | Horizontal scaling | + Citus, pg_cron, pg_ivm | Multi-node clusters, sharding |
| **full** | Everything | All extensions | Development, testing |

### Flavor Details

#### Base (`*-alpine`)
Standard PostgreSQL with built-in extensions:
- `pg_stat_statements` - Query statistics
- `pgcrypto` - Cryptographic functions
- `uuid-ossp` - UUID generation
- `btree_gin`, `btree_gist` - Additional index types
- `pg_trgm` - Trigram matching for fuzzy search

#### Vector (`*-alpine-vector`)
Includes base + **pgvector** for AI/ML workloads:
```sql
-- Store embeddings from OpenAI, Anthropic, etc.
CREATE TABLE documents (
    id SERIAL PRIMARY KEY,
    content TEXT,
    embedding vector(1536)  -- OpenAI ada-002 dimension
);

-- Create HNSW index for fast similarity search
CREATE INDEX ON documents USING hnsw (embedding vector_cosine_ops);

-- Find similar documents
SELECT * FROM documents
ORDER BY embedding <=> '[0.1, 0.2, ...]'::vector
LIMIT 10;
```

#### Analytics (`*-alpine-analytics`)
Includes base + extensions for data warehousing:
- **pg_partman** - Automatic partition management for time-series data
- **hypopg** - Hypothetical indexes for query planning
- **pg_qualstats** - Predicate statistics for index suggestions
- **pg_buffercache** - Buffer cache inspection
- **pg_prewarm** - Data preloading

```sql
-- Auto-partition a time-series table
SELECT partman.create_parent(
    p_parent_table := 'public.events',
    p_control := 'created_at',
    p_interval := 'daily'
);

-- Check hypothetical index benefit
SELECT hypopg_create_index('CREATE INDEX ON users(email)');
EXPLAIN SELECT * FROM users WHERE email = 'test@example.com';
```

#### Timeseries (`*-alpine-timeseries`)
Includes base + extensions for time-series workloads:
- **TimescaleDB** - High-performance time-series database
- **pg_partman** - Automatic partition management

```sql
-- Create a hypertable for time-series data
CREATE TABLE metrics (
    time TIMESTAMPTZ NOT NULL,
    device_id TEXT,
    temperature DOUBLE PRECISION
);

SELECT create_hypertable('metrics', by_range('time'));

-- Use time_bucket for aggregations
SELECT time_bucket('1 hour', time) AS bucket,
       device_id,
       AVG(temperature) AS avg_temp
FROM metrics
WHERE time > NOW() - INTERVAL '1 day'
GROUP BY bucket, device_id
ORDER BY bucket DESC;
```

#### Spatial (`*-alpine-spatial`)
Includes base + PostGIS for geospatial workloads:
- **PostGIS** - Geospatial types, indexing, and functions
- **pg_cron** - Scheduled jobs
- **pg_ivm** - Incremental materialized views

```sql
CREATE EXTENSION postgis;

CREATE TABLE places (
    id SERIAL PRIMARY KEY,
    name TEXT,
    location GEOGRAPHY(POINT, 4326)
);

-- Find places within 10km
SELECT name, ST_Distance(location, ST_MakePoint(-73.99, 40.73)::geography) AS dist
FROM places
WHERE ST_DWithin(location, ST_MakePoint(-73.99, 40.73)::geography, 10000)
ORDER BY dist;
```

#### Distributed (`*-alpine-distributed`)
Includes base + Citus for horizontal scaling:
- **Citus** - Distributed PostgreSQL for multi-node clusters

```sql
-- Create a distributed table
SELECT citus_set_coordinator_host('coordinator', 5432);
SELECT create_distributed_table('events', 'tenant_id');

-- Or create a reference table (replicated across nodes)
SELECT create_reference_table('config');

-- Queries are automatically distributed
SELECT tenant_id, COUNT(*)
FROM events
GROUP BY tenant_id;
```

#### Full (`*-alpine-full`)
All extensions for development and testing. Includes everything from all other flavors (vector, analytics, timeseries, spatial, distributed).

## Supported Versions

| Version | Flavors | Status |
|---------|---------|--------|
| PostgreSQL 19 | base, vector, analytics, spatial | Partial: no timeseries, distributed or full flavor yet |
| PostgreSQL 18 | base, vector, analytics, timeseries, spatial, distributed, full | **Latest** (`latest` for base, `latest-<flavor>` for the others) |
| PostgreSQL 17 | base, vector, analytics, timeseries, spatial, distributed, full | **Recommended** |
| PostgreSQL 16 | base, vector, analytics, timeseries, spatial, distributed, full | LTS |

PostgreSQL 19 has no `timeseries` or `full` flavor because the pinned TimescaleDB does not support it, and no `distributed` flavor because the pinned Citus stops at PostgreSQL 18. The `latest` tags stay on PostgreSQL 18, which has every flavor.

### Upgrading to a New Major

A data directory created by one PostgreSQL major does not start on another. On a volume created by PostgreSQL 18, with the same mount path and the same `PGDATA`, the PostgreSQL 19 image stops with an explanation and leaves the data as it is. Move the data with `pg_upgrade` or with `pg_dumpall` and a restore into a new volume.

### Image Tags

```
ghcr.io/oorabona/postgres:{version}-alpine[-{flavor}]
```

Examples:
- `17-alpine` - PG17 base
- `17-alpine-vector` - PG17 with pgvector
- `16-alpine-analytics` - PG16 with analytics extensions
- `17-alpine-full` - PG17 with all extensions

## Usage

The examples below use PostgreSQL 17. **From PostgreSQL 18 on, mount the volume at `/var/lib/postgresql`** instead of `/var/lib/postgresql/data`: unless you set `PGDATA` yourself, the image refuses to start with a volume at the old path.

### Docker Compose

```yaml
services:
  postgres:
    image: ghcr.io/oorabona/postgres:17-alpine-vector
    environment:
      POSTGRES_DB: myapp
      POSTGRES_USER: myuser
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    ports:
      - "127.0.0.1:5432:5432"
    volumes:
      - postgres_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U myuser -d myapp"]
      interval: 30s
      timeout: 10s
      retries: 3

volumes:
  postgres_data:
```

### Docker Run

```bash
export POSTGRES_PASSWORD=choose-one

docker run -d \
  --name postgres \
  -e POSTGRES_DB=myapp \
  -e POSTGRES_USER=myuser \
  -e POSTGRES_PASSWORD \
  -p 127.0.0.1:5432:5432 \
  -v postgres_data:/var/lib/postgresql/data \
  ghcr.io/oorabona/postgres:17-alpine-vector
```

### Building Locally

```bash
# Build a flavor through the supported generator path
./make build postgres --flavor vector
```

`postgres/Dockerfile` is a template, not a directly buildable Dockerfile.
Alternatively, generate a flavor-specific Dockerfile first and build that generated file.

The generated file is **not self-contained**: it bind-mounts `install-ext.sh` from the
build context, so the context must be `postgres/`. Building it with the repository root
or an output directory as context fails on a source BuildKit cannot find, and the error
names a cache key rather than the context. `./make build` and the bake path both use
`postgres/` already.

```bash
docker build -f /path/to/generated.Dockerfile postgres/
```

## Configuration

### Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `POSTGRES_DB` | Database name | postgres |
| `POSTGRES_USER` | Database user | postgres |
| `POSTGRES_PASSWORD` | User password | (required) |
| `POSTGRES_INITDB_ARGS` | Additional initdb arguments | |
| `PGDATA` | Data directory | `/var/lib/postgresql/<major>/docker` from PostgreSQL 18 on, `/var/lib/postgresql/data` before |

### Initialization Scripts

Place `.sql` or `.sh` files in a volume mounted to `/docker-entrypoint-initdb.d/`:

```yaml
volumes:
  - ./init:/docker-entrypoint-initdb.d
```

Scripts run alphabetically on first container start:
```
init/
├── 01-schema.sql
├── 02-seed-data.sql
└── 03-setup.sh
```

### Performance Tuning

For production workloads, consider these settings in `postgresql.conf`:

```ini
# Memory
shared_buffers = 256MB
effective_cache_size = 1GB
work_mem = 16MB
maintenance_work_mem = 128MB

# Write-Ahead Log
wal_buffers = 16MB
checkpoint_completion_target = 0.9
max_wal_size = 2GB

# Query Planner
random_page_cost = 1.1
effective_io_concurrency = 200
default_statistics_target = 100
```

## Extensions Reference

### Compiled Extensions

| Extension | Version | Description | Flavors | License |
|-----------|---------|-------------|---------|---------|
| pgvector | 0.8.1 | Vector similarity search | vector, full | PostgreSQL |
| ParadeDB (pg_search) | 0.21.8 | BM25 full-text search | vector, full | AGPL-3.0 |
| pg_partman | 5.4.2 | Partition management | analytics, timeseries, full | PostgreSQL |
| hypopg | 1.4.2 | Hypothetical indexes | analytics, full | PostgreSQL |
| pg_qualstats | 2.1.3 | Predicate statistics | analytics, full | PostgreSQL |
| PostGIS | 3.6.2 | Geospatial types and functions | analytics, timeseries, spatial, full | GPL-2.0 |
| TimescaleDB | 2.27.1 | Time-series database | timeseries, full | Apache-2.0 + TSL |
| Citus | 14.0.0 | Distributed PostgreSQL | distributed, full | AGPL-3.0 |
| pg_cron | 1.6.7 | Job scheduler | vector, analytics, timeseries, spatial, distributed, full | PostgreSQL |
| pg_ivm | 1.13 | Incremental materialized views | vector, analytics, timeseries, spatial, distributed, full | PostgreSQL |

The build gives each image `ghcr.io/<owner>/ext-<name>:pg<major>-<version>` the label
`io.github.oorabona.extension.recipe`. An image published before this label existed has none until it is built again. The
label identifies the Dockerfile of the extension and its `repo` in `extensions/config.yaml`. When one of them changes, the
extension is built again at the same version. Until its configured version is built, a push to `master` does not publish
PostgreSQL. The older versions that an extension keeps are built again too, but their label is not checked: PostgreSQL
can take an earlier image of them. The weekly run of system updates builds no extension: it publishes PostgreSQL with
the earlier image.
A new base image or Alpine package does not change the label.

### Built-in Extensions

All flavors include these PostgreSQL contrib extensions:
- `pg_stat_statements` - Query performance statistics
- `pgcrypto` - Cryptographic functions
- `uuid-ossp` - UUID generation
- `btree_gin` / `btree_gist` - Additional index types
- `pg_trgm` - Fuzzy string matching

Analytics and full flavors also include:
- `pg_buffercache` - Shared buffer inspection
- `pg_prewarm` - Buffer cache preloading
- `file_fdw` / `postgres_fdw` - Foreign data wrappers (full only)

## TimescaleDB Version Retention

**Why this exists.** TimescaleDB uses a version-agnostic loader: on first backend access it `dlopen`s the exact `timescaledb-<version>.so` recorded in the database's `pg_extension` catalog. If the image shipped only the current `.so`, a persisted database created on an *older* TimescaleDB version would become **unstartable** after an image upgrade (`FATAL: could not access file "$libdir/timescaledb-<old>.so"`). To prevent that, the `timeseries` and `full` flavors retain a window of TimescaleDB versions.

**What is retained.** The image ships up to `version_set.retain_count` (default **12**) of the most-recent TimescaleDB versions per PostgreSQL major that successfully build for the Alpine/musl platform. A persisted database on any version within that window **starts without any migration** — PostgreSQL loads the `.so` matching the catalog version. Versions that fail to compile under musl are tolerated and excluded; they are recorded in the versionset artifact (`.build-lineage/ext-timescaledb-pg<major>-versionset.json`, `excluded[]`) and not shipped. The retain count is configurable via `version_set.retain_count` in `postgres/extensions/config.yaml`. The retained window is derived from the upstream `timescale/timescaledb-ha` support matrix, so it differs per PostgreSQL major (a TimescaleDB version that never supported a given PostgreSQL major is not retained for it):

| PostgreSQL major | Oldest TimescaleDB supported upstream | Default image retains |
|------------------|--------------------------------------|-----------------------|
| 18               | 2.23.0                               | up to 12 most-recent  |
| 17               | 2.17.2                               | up to 12 most-recent  |
| 16               | 2.13.0                               | up to 12 most-recent  |

The upstream support window of each PostgreSQL major runs from the version in the table to the ceiling. The shipped image retains the **12 most-recent** versions from that window (configurable via `version_set.retain_count` in `postgres/extensions/config.yaml`). Databases on versions older than the retained window use `ALTER EXTENSION timescaledb UPDATE` to migrate to the ceiling.

The ceiling is the pinned version in `postgres/extensions/config.yaml`; the floor and retained count track upstream and refresh automatically as new TimescaleDB versions are released and the pin is bumped.

The `timescaledb.control` file sets `default_version` to the pinned ceiling, so a fresh `CREATE EXTENSION timescaledb` installs the latest version.

**How retained versions are shipped.** All retained versions for a given PostgreSQL major are assembled into a single per-major bundle image (`ghcr.io/<owner>/ext-timescaledb:pg<major>-bundle`). The bundle stores each version's files under `/<ver>/{extension,lib}/`. The postgres Dockerfile consumes the bundle with one `COPY --from=<bundle> / /tmp/ext/timescaledb/` instruction — one layer regardless of how many versions are retained (up to `retain_count` default **12**). The `install_ext` shell function in `postgres/install-ext.sh`, which the Dockerfile bind-mounts and sources at build time, iterates `/tmp/ext/timescaledb/` subdirectories and installs each version's `.so`; the ceiling version's `.control` file is written last so `default_version` reflects the pinned ceiling. To move an existing database to a newer version, run `ALTER EXTENSION timescaledb UPDATE;` (see below).

> **Local build requirement:** Building the `timeseries` or `full` flavors locally (e.g. `./make build postgres 18-alpine --flavor timeseries`) requires **`skopeo`** on the build host. When the versionset artifact is not present (it is produced by the CI extension build job), the Dockerfile generator resolves the retained TimescaleDB set by querying the upstream registry via `skopeo list-tags`. Install with `sudo apt-get install -y skopeo` (Debian/Ubuntu) or `brew install skopeo` (macOS). macOS also requires **GNU coreutils** (`brew install coreutils`) because the version-set resolution uses `sort -V`, which is not available in the BSD sort shipped with macOS.

### Moving an existing database to the pinned version

To upgrade TimescaleDB in a persisted database (e.g. after pulling an image with a newer ceiling), connect to each database that has TimescaleDB installed and run:

```sql
ALTER EXTENSION timescaledb UPDATE;
```

The migration SQL for all retained versions is bundled in the image. The database continues to start on the old `.so` until you run this command — no forced migration on boot.

> **Note:** `/docker-entrypoint-initdb.d/` scripts run only on a **fresh** (empty) data directory and have no effect on existing volumes. To upgrade TimescaleDB in an existing database, always use the manual `ALTER EXTENSION` command above.

## Security

### Credential Management

**Never hardcode passwords:**

```yaml
# BAD
environment:
  POSTGRES_PASSWORD: mysecretpassword

# GOOD - Environment variable
environment:
  POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}

# BETTER - Docker secrets
secrets:
  postgres_password:
    file: ./secrets/postgres_password.txt
```

### Runtime Hardening

```yaml
services:
  postgres:
    image: ghcr.io/oorabona/postgres:17-alpine
    read_only: true
    tmpfs:
      - /tmp
      - /run/postgresql
    cap_drop:
      - ALL
    cap_add:
      - CHOWN
      - SETGID
      - SETUID
      - DAC_OVERRIDE
    security_opt:
      - no-new-privileges:true
    ports:
      - "127.0.0.1:5432:5432"  # Local only
```

### Network Security

- Bind to `127.0.0.1` for local-only access
- Use Docker networks for service communication
- Enable SSL for remote connections

## Monitoring

### Health Check

```bash
# Check if PostgreSQL is ready
docker exec postgres pg_isready -U myuser -d myapp

# Connection test
docker exec postgres psql -U myuser -d myapp -c "SELECT 1"
```

### Query Statistics

```sql
-- Enable pg_stat_statements (already enabled in all flavors)
-- Top 10 slowest queries
SELECT query, calls, mean_exec_time, total_exec_time
FROM pg_stat_statements
ORDER BY mean_exec_time DESC
LIMIT 10;
```

### Buffer Cache Analysis (analytics/full)

```sql
-- Buffer cache usage by table
SELECT c.relname,
       count(*) AS buffers,
       pg_size_pretty(count(*) * 8192) AS size
FROM pg_buffercache b
JOIN pg_class c ON b.relfilenode = c.relfilenode
GROUP BY c.relname
ORDER BY buffers DESC
LIMIT 10;
```

## Backup & Restore

### Create Backup

```bash
# SQL dump
docker exec postgres pg_dump -U myuser myapp > backup.sql

# Binary backup (faster for large DBs)
docker exec postgres pg_basebackup -U myuser -D /backup -Ft -z
```

### Restore

```bash
# From SQL dump
docker exec -i postgres psql -U myuser -d myapp < backup.sql

# Create fresh database from backup
docker exec postgres createdb -U myuser myapp_restored
docker exec -i postgres psql -U myuser -d myapp_restored < backup.sql
```

## Version Management

```bash
# Check current version
./version.sh

# Check latest upstream version
./version.sh latest

# Output format (JSON for CI integration)
./version.sh --json
```

## Architecture

```
postgres/
├── Dockerfile              # Multi-flavor build
├── variants.yaml           # Version/flavor matrix
├── extensions/
│   ├── config.yaml         # Extension definitions
│   ├── build/              # Build scripts per extension
│   └── artifacts/          # Compiled extension tarballs
├── flavors/
│   ├── base.yaml           # Base flavor config
│   ├── vector.yaml         # Vector flavor config
│   ├── analytics.yaml      # Analytics flavor config
│   ├── timeseries.yaml     # Timeseries flavor config
│   ├── spatial.yaml        # Spatial flavor config
│   ├── distributed.yaml    # Distributed flavor config
│   └── full.yaml           # Full flavor config
└── custom-init/            # Custom initialization scripts
```

## Creating Custom Flavors

You can create your own flavor by combining extensions to match your specific needs.

A flavour is declared in two places, and both are required. `extensions/config.yaml`
is what the build reads: its `flavors` section lists which compiled extensions the
image assembles, and generation fails if the flavour is missing there. The file in
`flavors/` carries the flavour's description and is what the cache-digest path uses
to recognise a postgres-style build.

### Step 1: Declare the extensions the flavour assembles

In `extensions/config.yaml`, under `flavors`, add the flavour and the extensions it
includes. Each name must be an extension declared in the same file's `extensions`
section, listed once:

```yaml
flavors:
  myapp:
    - pgvector
    - pg_partman
```

### Step 2: Create the Flavor Definition

Create a new file in `flavors/`:

```yaml
# flavors/myapp.yaml
name: myapp
description: "Custom flavor for my application"
extends: base

# Select which compiled extensions to include
extensions:
  - pgvector      # For AI features
  - pg_partman    # For time-series data

# Additional built-in extensions
builtin_extensions:
  - pg_buffercache

# Extensions requiring shared_preload_libraries
shared_preload_libraries: []

# Image tags to publish
tags:
  - "{version}-myapp-alpine"
  - "{major}-myapp-alpine"
```

### Step 3: Update variants.yaml

Add your variant to the version matrix:

```yaml
# variants.yaml
versions:
  - tag: "17"
    variants:
      # ... existing variants ...
      - name: myapp
        suffix: "-myapp"
        flavor: myapp
        description: "Custom flavor for my application"
```

### Step 4: Declare Initdb Policy

Every compiled extension needs an explicit `initdb.mode` in `config.yaml`:

```yaml
extensions:
  myext:
    initdb:
      mode: create
      # sql_name: my_extension_name  # optional; defaults to the config key
```

Use `mode: manual` with a `reason` when creating the extension cannot be done
reliably during initdb. Flavor installs and `01-init-flavor.sql` are generated
from the same filtered flavor list.

### Step 5: Build Your Flavor

```bash
# Build locally through the supported generator path
./make build postgres --flavor myapp

# Test it
docker run -d --name pg-test \
  -e POSTGRES_PASSWORD=test \
  postgres:17-myapp

# Verify extensions
docker exec pg-test psql -U postgres -c "\dx"
```

### Adding New Extensions

To add an extension not yet supported:

1. **Create build script** in `extensions/build/`:
   ```bash
   # extensions/build/myext.sh
   #!/bin/bash
   git clone https://github.com/org/myext.git
   cd myext
   make USE_PGXS=1
   make USE_PGXS=1 install DESTDIR=/output
   ```

2. **Add to config.yaml**:
   ```yaml
   extensions:
     myext:
       version: "1.0.0"
       description: "My custom extension"
       repo: "org/myext"
       build_deps:
         - build-base
       shared_preload: false
   ```

3. **Build the extension**:
   ```bash
   ./scripts/build-extensions.sh postgres myext
   ```

4. **Reference in Dockerfile** using `COPY --from=`

## Roadmap

### Planned Extensions

(none currently — all target extensions have been integrated)

### Future Improvements

- PostgreSQL 19 `timeseries`, `distributed` and `full` flavors (once TimescaleDB and Citus allow it)
- pg_stat_monitor integration
