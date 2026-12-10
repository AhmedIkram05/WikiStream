# WikiStream - Deep Dives

Heavy detail extracted from the main README so the top-level story stays recruiter-readable. Everything here is receipt-backed live-system evidence from the Aug 2026 run. The estate has since been torn down (ADR-0015) and deploys are gated off (`GCP_DEPLOY_ENABLED`); the system below is Terraform-defined and rebuildable, not currently live.

**The delivery lifecycle** - every phase gated by a Go/No-Go checkpoint, evidence captured once, everything rebuildable from scratch:

```mermaid
flowchart LR
    P0["P0 Foundations<br/>state bucket · envs"] --> P1["P1 Walking Skeleton<br/>SSE → CH local"]
    P1 --> P2["P2 GCP Deploy<br/>TF + CI/CD"]
    P2 --> G1{"Gate 1<br/>deployment stable?"}
    G1 -->|GO| P3["P3 Data Model<br/>3A schema · 3B MVs · 3C BigQuery"]
    G1 -->|NO| P2
    P3 --> P4["P4 Quality & Resilience<br/>SQL quality · DLQ · backups"]
    P3 --> P5["P5 Observability & Security<br/>alerts · chaos battery"]
    P4 --> G2{"Gate 2<br/>resilience holds?"}
    P5 --> G2
    G2 -->|GO| P6["P6 Coverage Bar<br/>100% core modules"]
    P6 --> P7["P7 Performance & Cost<br/>burst · benchmark · FinOps"]
    P7 --> P8["P8 Evidence & Teardown<br/>README · destroy · rebuild"]
```

**Why this shape?** Every choice traces to an explicit trade-off analysis (ADR-001…011, full table in [Design Decisions](../README.md#design-decisions-adrs)) - ClickHouse over Postgres/BigQuery-as-engine (OLAP-native, no per-second billing on a continuous dashboard), native SSE over Kafka (the source is a single ordered feed; proven on a sibling project), a single VM over GKE (right-sized for ~40K events/min), and systemd timers over Cloud Scheduler (the database the jobs query lives on the same host).

## Component Deep Dives

### 1. Ingestion & SSE Client

The consumer is a single async loop with three independent concerns, all testable in isolation. It runs as non-root uid 10001 (`consumer/Dockerfile`); a one-shot `consumer-init` container chowns the bind-mounted state directory before it starts (`docker-compose.yml`).

**SSE parsing** (`src/sse.py`, 119 lines, stdlib-only):

| Behavior | Detail |
| --- | --- |
| Protocol | WHATWG Server-Sent Events, strict UTF-8, trailing-`\r` hold for split frames |
| Resume | Sends `Last-Event-ID`; the Wikimedia server accepts the **JSON-array** id and replays from the first event strictly after it |
| Backoff | `SSE retry:` / HTTP `Retry-After` → `min(max(retry_ms/1000 if set else 1.0, retry_after), 30.0)` - capped at 30s, never thundering |
| Reconnect log contract | `connected url=… / reconnect reason=… / insert_failed=… / inserted events=<n> total=<cum>` - greppable, alertable |

**Transport** - `httpx2` (the maintained continuation of the stalled `httpx` project; Pydantic stewarded), pinned `==2.17.2` (`consumer/pyproject.toml`). Streaming response with a per-chunk parse boundary.

**Model validation** (`src/models.py`) - the real shape of the feed surprised us: Wikimedia sends `timestamp` as **integer epoch seconds** (`{"timestamp": 1786626323}`), not ISO-8601, and the SSE `id:` is a **JSON array** of topic/partition cursors, not a plain number. `validate_timestamp` accepts `int | float`, coerces epoch → UTC datetime, tolerates naive input and a 5-minute clock skew. A 21-test matrix pins the pydantic coercion behavior (lax-mode bools coerce everything; `str` does *not* coerce ints).

### 2. ClickHouse Schema & Migrations

**Migration runner** - plain `bash` + ClickHouse HTTP API (no client binary in the container), `set -euo pipefail`, a 30×2s readiness wait, and a `default.schema_migrations` bookkeeping table. Idempotent by design: re-running on a clean database applies exactly once (`SKIP 000 / APPLY 001 / SKIP 002 / SKIP 003`); re-running against an applied schema skips everything. A migration may carry a first-line `-- guard: <expr>` contract (`migrations/apply.sh`): the file applies only if `SELECT <expr>` is 1, and a guard-0 file is recorded as `skipped`, never left unrecorded. Boot creates two ClickHouse identities - the write user `wikistream` (scoped to `default.*`) and the read-only `wikistream_ro` for Grafana (`scripts/boot.sh`); `scripts/secret_helpers.sh` escapes passwords for the bootstrap SQL and redacts raw and SQL-escaped forms from the boot log.

**`001_raw_events`** - the full typed schema:

```sql
CREATE TABLE default.raw_events (
    inserted_at   DateTime64(3, 'UTC'),
    event         String,
    wiki          String MATERIALIZED JSONExtractString(event, 'wiki'),
    title         String MATERIALIZED JSONExtractString(event, 'title'),
    user          String MATERIALIZED JSONExtractString(event, 'user'),
    event_type    String MATERIALIZED JSONExtractString(event, 'type'),
    is_bot        UInt8  MATERIALIZED JSONExtractBool(event, 'bot'),
    length_new    UInt32 MATERIALIZED JSONExtractUInt(event, 'length', 'new'),
    length_old    UInt32 MATERIALIZED JSONExtractUInt(event, 'length', 'old'),
    event_timestamp DateTime64(3, 'UTC')
                  MATERIALIZED parseDateTime64BestEffort(JSONExtractString(event, 'timestamp'))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(inserted_at)
ORDER BY (inserted_at, sipHash64(event))
TTL inserted_at + INTERVAL 1 DAY
SETTINGS max_suspicious_broken_parts = 1000
```

| Setting | Value | Rationale |
| --- | --- | --- |
| Partitioning | Daily on `inserted_at` | Cheap partition-level drops at TTL, time-travel windowed queries |
| Sort key | `(inserted_at, sipHash64(event))` | The hash gives the dedup key a 64-bit collision-safe spread |
| TTL | **1 day** (ADR-006 rev 2026-09-10, §9.12) | Measured ~0.47 KB/row × ~20M rows/day: 30 days ≈ 280 GB vs a 53 GB disk — the TTL could never fire; every live consumer needs ≤ 24 h, and BQ (hourly KPIs + sample + `kpi_daily`) owns history |
| `max_suspicious_broken_parts` | 1000 | Survives unclean shutdowns without refusing to merge (learned the hard way) |

Sample of real persisted rows:

<p align="center">
  <img src="../assets/clickhouse-sample.png" alt="Real ClickHouse rows" width="760"/>
  <em>Actual rows from the live table - categorize/edit/new events across commons, zh, wikidata projects.</em>
</p>

### 3. Materialized Views

Three views, all `ENGINE = SummingMergeTree`, all created **without `POPULATE`** (history starts at deploy; refreshes continuously at ingestion rate):

| View | Grain | Measures | Purpose |
| --- | --- | --- | --- |
| `004_mv_edits_per_minute` | `(minute, wiki, is_bot)` | `count() AS edits`, `sum(toInt64(length_new) - toInt64(length_old)) AS bytes_delta` | Edit velocity + bytes churn |
| `005_mv_top_pages_per_minute` | `(minute, title, wiki)` | `count() AS edits`, `sum(toInt64(length_new) - toInt64(length_old)) AS bytes_delta` | Composite key so identical titles on different wikis never collapse |
| `006_mv_edit_sizes_per_minute` | `(minute, bucket)` | `count() AS edits` | 6 size buckets via `multiIf`: `0 / 1-10 / 11-100 / 101-1000 / 1001-10000 / 10000+` |

All three MVs filter `WHERE event_type IN ('edit', 'new') AND wiki != ''` (`migrations/004/005/006`).

**Exactness is verified, not assumed** - the MV equivalence suite asserts `MV == raw` on live data:

```
sum(edits)      MV 5821     == raw 5821
sum(bytes_delta) MV 4693117 == raw 4693117     (exact, TSVWithNames)
```

MV row counts are deliberately **never** compared to raw counts - `SummingMergeTree` row counts are merge-state-dependent, which is also why the warehouse parity layer compares SUMS (see §5).

### 4. Grafana Dashboards

`wikistream-live` ("WikiStream Live Analytics"), provisioned as code, 10s refresh:

| Panel | Query source | Verified output |
| --- | --- | --- |
| Edit velocity | `004_mv_edits_per_minute` | 1-hour window (`now() - INTERVAL 1 HOUR`), up to 60 min × bot/human |
| Bot vs human | `004` ratio | 2 series |
| Top pages | `005_mv_top_pages_per_minute` | 10 rows |
| Project language | `004` grouped by wiki | 15 rows |
| Edit-size histogram | `006_mv_edit_sizes_per_minute` | 6 buckets (1h sum up to 6,008) |
| BQ cost (panel 7) | `v_bq_cost_daily` — `region-US.INFORMATION_SCHEMA.JOBS`, 30-day cap | GB scanned / day per user, in the same dashboard as freshness |

Plugins pinned via `GF_PLUGINS_PREINSTALL`: `grafana-clickhouse-datasource@4.20.0` and `grafana-bigquery-datasource@3.2.0` (the `GF_INSTALL_PLUGINS` path is broken in Grafana 13.1.1 - 404 crash-loop - another hard-won pin).

### 5. BigQuery Warehouse

The warehouse tier answers "what happened last month?" without keeping raw data forever. Every boundary in the plane is UTC end-to-end — the Wikimedia feed carries epoch-UTC timestamps, ClickHouse stores `DateTime64(..., 'UTC')`, and `DATE(hour)` / `DATE(creation_time)` in BigQuery are UTC days; the 06:00 rollup therefore rolls UTC days, by design rather than by accident.

| Piece | Design |
| --- | --- |
| Dataset | `wikistream` (US) — 6 partitioned finals: `kpi_edits_hourly`, `kpi_top_pages_hourly`, `kpi_edit_sizes_hourly`, `raw_events_sample`, `export_runs`, `kpi_daily` — plus 4 per-run **staging** tables the loader writes before merging |
| Partitioning | `require_partition_filter` on the BQ finals (scans must narrow a partition) - **not** every table: the 4 staging tables, `export_runs` and the `v_bq_cost_daily` view lack it (parity's freshness gate filters `export_runs` on `window_end`, not its partition column; a view cannot take the flag). DAY partitions with expirations: 730d KPIs, 90d raw sample, 7d staging, 365d `export_runs`; clustered `["wiki","is_bot"]` on `kpi_edits_hourly`, `["wiki"]` on `kpi_top_pages_hourly`, `raw_events_sample` and `kpi_daily` - `kpi_edit_sizes_hourly` has **no** clustering |
| Export | systemd timer **:00** - `formatDateTime` RFC3339, `if(is_bot,'true','false')` bool cast, deterministic 10% sample via `sipHash64(event) % 100 < 10`; **trailing 2-hour overlap**: each run re-exports the previous hour too, so a late-arriving event (timestamped 09:59, ingested 10:15) rehydrates into BQ on the next run — MERGE upserts make the overlap a no-op for existing keys; parity mirrors the same 2-hour slice, so rehydration is *checked*, not assumed; JSONL also copied to GCS as a 7-day backup (parallel to, not part of, the load) |
| Load | `bq load` NEWLINE_DELIMITED_JSON into `<final>_staging` → committed **MERGE** upsert (`merge_edits.sql` on `(hour, wiki, is_bot)`, `merge_top_pages.sql` on `(hour, title, wiki)`, `merge_sizes.sql` on `(hour, bucket)`; `raw_events_sample` window DELETE+INSERT in a transaction). Re-running any window converges — the actual mechanism behind "re-run `export.sh` restores parity" |
| Gold rollup | `kpi_daily` (day, wiki, edits, bytes_delta, prev_day_edits, dod_growth_pct) — `rollup_daily.sql` MERGE over the hourly table with `LAG(…)` DoD growth, run daily **06:00 by a BigQuery scheduled query** (Terraform-managed transfer config, `tokenCreator` IAM) |
| Governance | `v_bq_cost_daily` view over `region-US.INFORMATION_SCHEMA.JOBS` (jobs, GB scanned, slot-seconds per user/day, 30-day cap) — Grafana panel 7 |
| Parity | systemd timer **:05** - stdlib-only `warehouse/parity.py` compares **SUMS** (edits, bytes) between CH window and BQ tables, writes a 1.0/0.0 verdict into `pipeline_health`; failed parity fires `parity-drift` |
| Freshness | Grafana panel 6: `TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), MAX(exported_at), MINUTE)` - green < 60, orange 60-120, red > 120 |

**Proven end-to-end:** export run at 18:00:19 → 18:03:33 delivered `rows_edits=272, rows_top_pages=40,870, rows_sizes=6, rows_raw_sample=10,516`; the parity check confirmed `edits=48,833 / bytes_delta=43,943,656` match ClickHouse exactly; freshness panel read 14 minutes. When parity *did* fire during chaos testing (a windowed DELETE of the BQ tables), the remediation - re-run `export.sh`, which reloads the identical window - restored `verdict 1.0` and the alert cleared.

<p align="center">
  <img src="../assets/bigquery-gcp.webp" alt="BigQuery console" width="760"/>
  <em>The BigQuery dataset in the GCP console - partitioned tables loaded through staging + MERGE, hourly, verified parity.</em>
</p>

### 6. systemd Automation

The batch plane is nine unit files - eight installed at boot plus the on-demand `wikistream-fail-notify@` template - all installed by `boot.sh`:

| Timer | Schedule | `Persistent=true` | Job |
| --- | --- | --- | --- |
| `wikistream-backup.timer` | 06:20 daily | yes | Native `BACKUP DATABASE` → GCS, keep-last-2 (cadence sized in §9.12) |
| `wikistream-data-quality.timer` | :30 hourly | yes | SQL data-quality gate on the latest hour |
| `wikistream-export.timer` | :00 hourly | yes | `bq load` → staging tables → MERGE upsert (+ JSONL → GCS backup) |
| `wikistream-parity.timer` | :05 hourly | yes | SUMS parity + freshness verdict |

Plus a **15-second consumer heartbeat** that writes deltas (`inserted_delta`, `dead_lettered_delta`, `insert_failed_delta`, `duplicates_skipped_delta`) into `pipeline_health` - the single source every alert queries. The export and parity units share one warehouse lock - `flock -w 3600 /run/wikistream-warehouse.lock` - so the two jobs can never run against the same window concurrently.

**Failure paging (OnFailure):** all four batch oneshots (`export`, `parity`, `backup`, `data-quality`) carry `OnFailure=wikistream-fail-notify@%n.service` - a templated oneshot that reads `SLACK_WEBHOOK_URL` from `.env` and pages Slack instantly with the failed unit's name. A 03:00 crash therefore pages within seconds instead of waiting for the freshness panel to go red at +120 min; the data-quality case matters most, where a *crashed* run writes no 0.0 verdict and would otherwise escape `data-quality-fail` entirely.

### 7. Data Quality - Pydantic + SQL gate

Two layers, deliberately split (ADR-005, superseded by ADR-0015):

1. **Inline (sub-second):** Pydantic v2 validation at the edge - type, timestamp parseability, schema shape. Failures route to `dead_letter`, never to the store.
2. **Batch (hourly):** one ClickHouse aggregate over the **last completed UTC hour, 100% of the window** - no sampling, no pandas, no GX runtime.

The gate checks (all tuned to *measured* live bounds, not guessed ones):

| Check | Measured live bound | Why |
| --- | --- | --- |
| Row count in range | `(50,000, 5,000,000)` | Full-window pre-check; VM volume is 1.2M rows/hr, not the planned 160K |
| Nulls = 0 | wiki, title, event_type, is_bot, length_new, event_timestamp | Schema-on-write should make nulls impossible |
| `event_type` domain | `{edit, new, log, categorize}` | Value-set gate; schema-drift guard itself is enforced in CI |
| Median lag | `< 300s` between `event_timestamp` and `inserted_at` | Freshness - the pipeline must keep up |
| Max skew | `< 300s` | Clock anomalies |
| Wiki cardinality | `> 100` distinct | Live feed sanity |
| Bot ratio | `∈ (0.05, 0.95)` | Measured mean is 0.493 |

The gate is one aggregate query; no rows leave ClickHouse. A failed check **exits 1** and writes a 0.0 verdict to `pipeline_health`, which fires the `data-quality-fail` alert.

### 8. Resilience - Dead Letter, Resume, Dedup

**Dead-letter table** (`dead_letter`, TTL 90 days):

- Written **only** from the validation branch - invalid JSON, unparseable timestamps, pydantic errors. Transport failures never land here (keeps the DLQ-rate alert semantically honest).
- Final table form (`migrations/013-016`): a `ReplacingMergeTree` keyed on the content fingerprint `sipHash64(reason, wiki, title, event)` (built 013, backfilled 014, atomically swapped in 015, old table dropped 016) - replays across restarts collapse at merge, within the same UTC-day partition. In-process, a 10,000-entry landed-id ring (`DeadLetterBatcher`, marked only on a successful flush) skips re-dead-lettering an already-landed event.
- Batched synchronous insert (`async_insert=0`), one insert per batch. A **failed DL flush is at-most-once: the batch is dropped and logged (`dead_letter_flush_failed`), the cursor does not advance, and there is no secondary DLQ** - the server replay re-runs those events, relying on the durable cursor staying behind (`dead_letter.py`). Across reconnects and kills the cursor itself is durable and SIGKILL-proofed (see below).
- Proved: `dead_letter GROUP BY reason → 4× timestamp_missing, 1× validation:invalid_json, 4× timestamp_unparseable`, with `dead_lettered=4, insert_failed=0`.

**Durable resume** - the cursor lives on the ch-data disk (`/mnt/ch-data/state/consumer_state.json`), written atomically via `tmp + os.replace`. The durable id **advances only on a successful flush or DL insert** - never on receipt. Graceful shutdown joins within 10s.

> **The SIGKILL proof:** `sudo docker kill` the consumer mid-stream (exit 137). On restart it emitted `resumed_from=[…]`, replayed the kill-window redeliveries into the dedup ring, and logged `inserted events=1000 total=4370 duplicates_skipped=85→150` - **zero loss, zero duplicates**.

**Batcher + dedup ring:** `EventBatcher(max_rows=1000, max_age_s=5.0, dedup_capacity=50_000)` - flush at ≥1,000 rows or ≥5s, one synchronous insert (`async_insert=0`). A `deque(maxlen=50_000)` + set mirror (~20 min at 44 ev/s) absorbs the server's own replays: live runs show `duplicates_skipped=3/7/10` catching native redeliveries. On a flush exception the batch is **re-queued for in-place retry**; only `abandon()` (after the retry schedule is exhausted) drops it, and that drop is counted - never silent.

**Wedge-detector healthcheck** (`healthcheck.py`): the probe SIGTERMs PID 1 (restart) only when `raw_events` is stale **and** no fresh consumer heartbeat exists - staleness with a fresh heartbeat is an upstream outage, not a wedge, and is left alone. A currently-failing data-quality verdict instead exits 1 (unhealthy) **without** restarting anything: degradation is observable, never a restart policy.

### 9. Backup & Restore

| Piece | Detail |
| --- | --- |
| Backup | `BACKUP DATABASE default TO Disk('backups', '<name>')` - native ClickHouse, `case *BACKUP_CREATED*` completion guard |
| Upload | `gsutil -q -o GSUtil:parallel_composite_upload_threshold=0 cp -r` → `gs://wikistream-505003-backups/` (composite uploads need an object-delete permission the SA intentionally lacks) |
| Pruning | keep-last-2 locally + GCS bucket lifecycle (Delete, age 2 days). Before creating a snapshot, a guard prune keeps only the last 4 local backups, so a repeatedly failing BACKUP/lift can never wedge the disk by accumulating snapshots; the post-lift prune then tightens to 2 |
| Cost | ~3.4s CPU per backup |
| Restore | **Verified once, exactly:** restored `backup-20260813-165326` from GCS → `restore_check.raw_events` `count() WHERE inserted_at <= 16:53:28.084` = **4,514,837 == 4,514,837 exact** |
| Caveat | `raw_events` TTL is 1 day (`001_raw_events.sql`), so restoring a backup older than ~24h leaves `raw_events` near-empty once the next TTL merge runs — such restores only recover `dead_letter` / `pipeline_health` (the verified restore above was same-day). |

<p align="center">
  <img src="../assets/storage-buckets-gcp.png" alt="GCS storage buckets" width="760"/>
  <em>GCS in the console - the backups bucket (keep-last-2, age-2-day lifecycle) and the BigQuery staging bucket (7-day lifecycle).</em>
</p>

### 10. Observability & Alerting

Two **non-overlapping** layers (ADR-010) - app/pipeline vs infrastructure:

```mermaid
flowchart TD
    CH[("ClickHouse<br/>pipeline_health")]
    H["Heartbeat · 15s"] --> CH
    DQ["data-quality gate"] -->|verdict 1.0/0.0| CH
    PAR["Parity check"] -->|verdict 1.0/0.0| CH
    CH --> G1["consumer-down · 45s"]
    CH --> G2["dlq-rate-high · 2m"]
    CH --> G3["ch-insert-failure · 2m"]
    CH --> G4["parity-drift · 1m"]
    CH --> G5["data-quality-fail · 1m"]
    G1 & G2 & G3 & G4 & G5 --> SL["Slack · contact point 'slack-alerts'"]

    ON["systemd OnFailure<br/>export / parity / backup / data-quality"] --> SL

    OA["Cloud Monitoring + Ops Agent"] --> P1["disk-almost-full · >80% for 300s"]
    OA --> P2["vm-unreachable · absent 120s"]
    P1 & P2 --> EM["email · [redacted]"]
```

| Rule | Trigger | Proven in chaos run |
| --- | --- | --- |
| `consumer-down` | Heartbeats absent (45s) | Fired 01:01:37, inactive 01:04:41 after resume |
| `dlq-rate-high` | Dead-letter delta ratio → 1.0 (2m) | Fired 01:14:30 on 8,211 injected malformed rows, Slack delivered, cleared ~01:24 |
| `ch-insert-failure` | `insert_failed_delta > 0` (2m) | Fired 01:24:00 with ClickHouse down 90s (182K failed inserts absorbed, no crash) |
| `parity-drift` | BQ vs CH SUM mismatch (1m) | Fired 01:40:34 after a windowed BQ DELETE; cleared 01:48:16 after re-export |
| `data-quality-fail` | data-quality exit ≠ 0 (1m) | Forced failure produced the exact error payload and a 0.0 verdict |

Every rule fired, **Slack and email delivery confirmed by the recipient**, then each was verified cleared. The chaos battery ran **8/8 injections** (consumer kill, DLQ flood, ClickHouse outage, parity drift, data-quality forced-fail, 17GB disk fill to 86%, VM stop/unreachable, firewall lockdown) - each fired its alert, was remediated, and cleared.

Fourth channel added 2026-09-10: systemd **`OnFailure` → templated Slack page** (`wikistream-fail-notify@%n`) on all four batch oneshots — it covers the blind spot where a job *fails* without writing a pipeline_health verdict (data-quality crash = no 0.0 verdict; export/merge errors only surface via freshness after 2h). Not exercised by the chaos battery; verified by a guarded dry run (missing webhook → loud exit 1, so a broken alert config self-reports rather than silently paging nothing) plus shell/CI lint gates; first live page lands with the next gated GCP apply.

<p align="center">
  <img src="../assets/slack.webp" alt="Slack alert delivery" width="760"/>
  <em>Slack alert delivery - the alert fired, then cleared, end-to-end on the live system.</em>
</p>

<p align="center">
  <img src="../assets/emails.webp" alt="Email alert delivery" width="760"/>
  <em>Cloud Monitoring email alerts for disk-almost-full and vm-unreachable.</em>
</p>

### 11. Performance - Burst & Benchmark

**Burst harness** (`scripts/burst_test.py`, Aug 2026 measurements) - stdlib-only asyncio (deliberately not k6), the *real* consumer binary as a subprocess, fresh state per level, zero consumer code changes, 1% malformed traffic by design. Against a baseline measured from the real dataset (50.2M rows at capture; the store had passed 58.9M by receipt time):

| Level | Target | Sent | Valid | Dead-lettered | Drops |
| --- | --- | --- | --- | --- | --- |
| baseline | 565.5 ev/s | - | - | - | - |
| smoke | 200/s | 998 | 992 | 6 | **0** |
| 2× | 1,131/s | 67,849 | 67,196 | 653 | **0** |
| 5× | 2,828/s | 169,639 | 167,889 | 1,750 | **0** |
| 10× | 5,655/s | 339,252 | 335,870 | 3,382 | **0** |

**577,738 events through the real pipeline, zero drops at every multiple.** The 10× level sustained **5,655 ev/s for 60s - 2.08× the real observed peak minute (2,719 ev/s)** - and no ceiling appeared below 10× baseline. Dead-letter routing matched injection exactly per reason at every level; the durable cursor matched the flushed valid count exactly.

**Query benchmark** (Aug 2026) - real 50.2M-row dataset, client-side `time.perf_counter`, 1 warmup + 5 timed runs, 24h window, canonical dashboard queries:

| Query | Raw p50 | MV p50 | Speedup | Rows scanned |
| --- | --- | --- | --- | --- |
| Q1 edit velocity | 92,837 ms | 6,198 ms | **15.0x** (p99 13.2x) | **46.8M → 0.23M (~200x fewer)** |
| Q2 top pages | 218,791 ms | 58,026 ms | **3.8x** (p99 3.5x) | 18.0M → 15.1M |

Q2's smaller scan reduction is expected - the win there is pre-aggregated narrower rows (no `JSONExtract`, no minute re-grouping).

> Absolute query times include ~40 ms network RTT (Mac → us-east1); the raw-vs-MV delta is the signal.

### 12. Cost / FinOps

Itemized from the real `gcloud` inventory at us-east1 Aug 2026 rates (a full month was never billed, so the run-rate is projected):

| Item | Monthly |
| --- | --- |
| e2-medium VM (1 × 2 vCPU / 4GB, `$0.0359/h`) | $26.21 |
| Boot disk 50GB pd-standard | $5.00 |
| ch-data disk 50GB pd-standard | $5.00 |
| Static external IP | $3.65 |
| GCS (backups ~2 × 7-9 GB daily age-2d + staging 8.8 GB age-7d) | ~$0.50 |
| 4 × Secret Manager secrets | $0.18 |
| BigQuery (6 finals + 4 staging tables + 1 view = 11 BQ resources, <0.1GB) | < $0.50 |
| Artifact Registry + Cloud Monitoring | ~$0 |
| **Total run-rate** | **≈ $41.04/mo** |

- **$300 trial ≈ 7.2 months** of full run-rate.
- VM + disks + IP = **$39.86 ≈ 96%** of the bill - everything on the teardown list (ADR-001).
- **Residual post-teardown ≈ $1.18/mo** (buckets, secrets, BQ dataset).

## Testing

| Layer | Result |
| --- | --- |
| CI suite (`pytest -m "not ch"`) | offline gate in the `unit-tests` job - the consumer project suite, data-quality unit tests included (they live in the consumer project, there is no separate GX venv) |
| Full suite (all tests, live ClickHouse) | **373 non-CH + 37 live-CH** at this change; the live-CH CI job is the authority |
| Shell batch jobs | **5 black-box contracts** - PATH-shimmed `date/docker/bq/gcloud/gsutil` harness proves window math, bq orchestration, the `export_runs` JSON contract, fail-loud exit codes (OnFailure paging), and backup prune order/count without any cloud or container |
| Batch-unit wiring | **4 contracts** - OnFailure Slack-page assertions over the four unit files, the fail-notify template, the guarded script, and boot.sh's install line |
| `pytest-coverage.png` receipt | the full-suite coverage card |
| Coverage - consumer src | **99% (984 stmts, 12 miss) offline; 100% on the 7 business-critical modules** |
| Coverage - 7 business-critical modules | **458/458 = 100.00%** (`sse`, `models`, `batcher`, `dead_letter`, `heartbeat`, `healthcheck`, `data_quality`) |
| Coverage - `consumer/src/data_quality.py` | **100%** (pytest-cov) |
| Integration (`-m ch`, real ClickHouse) | 37 tests: migrations, MV equivalence, kill/resume, DLQ, healthchecks, data-quality fixtures |
| Data-quality tests | unit + CH fixtures - cover every exit path, the 11 checks, and the verdict row |
| Warehouse SQL shape tests | 3 green - placeholder-substitution checks on `merge_*.sql` / `rollup_daily.sql` / `v_bq_cost_daily.sql` (no live BQ needed) |
| CI gate | Per-module `--cov-fail-under=100` + overall `--cov-fail-under=90` - **blocks merges** |
| `bq-idempotency` (ci.yml) | Live-BigQuery MERGE idempotency gate - gated on `vars.GCP_DEPLOY_ENABLED == 'true'` (needs the WIF-backed deploy identity), so it is skipped while deploys are off; it has never actually run |
| `compose-smoke` (ci.yml) | Boots the full stack, runs migrations, waits for rows, and asserts a Grafana panel query (`/api/ds/query`) returns rows through Grafana |
| CodeQL (`codeql.yml`) | Fourth GitHub workflow - Python + Actions security analysis (push/PR, plus a weekly `security-extended` run) |

The data-quality tests run under the consumer project; there is no separate GX venv or Python pin. The gate is exercised by the valid/bad CH fixtures and a forced-failure run (0.0 verdict + alert).

## Infrastructure (Terraform)

| Module | Resources | Notes |
| --- | --- | --- |
| `network` | VPC, subnet `10.0.0.0/24`, **4 firewall rules** | Ports 22/3000/8123 restricted to one IP (`allow_internal` for the /24); a `null_resource` deletes GCP's default allow-all rules |
| `compute` | Static IP, e2-medium, 50GB boot, ubuntu-2404 + OSLogin, startup script | `startup.sh` is idempotent: installs agent/CLI, renders `.env`, runs migrations, `compose pull && up`. The 50GB `ch-data` disk carries `prevent_destroy` - it survives every startup-driven instance recreate |
| `iam` | VM SA (secretAccessor ×4 - one per secret id in `main.tf`: `clickhouse-password`, `clickhouse-ro-password`, `grafana-admin-password`, `slack-webhook-url`; `monitoring.metricWriter` + `logging.logWriter` for Ops Agent), deploy SA (9 roles) | Least-privilege; a 22-row IAM review matrix documents every binding (`docs/planning/iam-review.md`) |
| `bigquery` | Dataset + 6 finals (incl. `kpi_daily`) + 4 staging tables + 1 view (`v_bq_cost_daily`) = 11 BQ resources + `kpi_daily` daily scheduled transfer, staging bucket | Dataset `dataEditor` + project-scoped `bigquery.jobUser` + `bigquery.resourceViewer` (the cost view scans project `INFORMATION_SCHEMA.JOBS`) + transfer `tokenCreator` (queries need `jobs.create`); ADR-010 |
| `storage` | Artifact Registry reader | Scoped to the single image repo |
| `monitoring` | Ops Agent policies: disk-almost-full, vm-unreachable | Email channel; agentless uptime check |
| `backups` | Backups bucket + IAM | Legacy-bucket-reader role; 2-day lifecycle |

State lives in `gs://wikistream-505003-terraform-state` (bootstrap config, local state, **never destroyed**). Terraform is pinned at 1.15.6 in CI (`required_version >= 1.5`); the Google provider constraint is `>= 7.43` and the lock file pins **8.12.0**.

<p align="center">
  <img src="../assets/vm-gcp.png" alt="GCP VM" width="760"/>
  <em>The VM - e2-medium, static IP, both disks, OS Login.</em>
</p>

<p align="center">
  <img src="../assets/vpc-gcp.webp" alt="VPC network" width="760"/>
  <em>The VPC network - custom subnet and the four lockdown firewall rules.</em>
</p>
## CI/CD Pipeline

Four workflows (`ci.yml`, `plan.yml`, `apply.yml`, `codeql.yml`), using Workload Identity Federation (no stored GCP keys) where they touch GCP:

```mermaid
flowchart TD
    PR["Pull request"] --> PLAN["plan.yml<br/>terraform fmt · validate · plan"]
    PLAN --> CMT["Posts plan comment<br/>apply gated by required reviewer"]

    M["Merge to main"] --> CI["ci.yml<br/>ruff · pytest · coverage gates"]
    CI --> DS{"deploy-switch<br/>GCP_DEPLOY_ENABLED == 'true'?"}
    DS -->|no: build-push + apply skipped| SKIP["workflow concludes<br/>success, deploys off"]
    DS -->|yes| IMG["Build image → push<br/>Artifact Registry"]
    IMG --> ENV{"GitHub Environment<br/>'production' · required reviewer"}
    ENV -->|approve| AP["apply.yml<br/>terraform apply"]
    AP --> RE["gcloud compute instances reset<br/>new startup script"]
```

| Workflow | Trigger | Guard |
| --- | --- | --- |
| `plan.yml` | Any PR | Auto-comment with the plan diff |
| `ci.yml` | Push, PRs, manual | Lint + tests + **coverage gates block**; `bq-idempotency` and `compose-smoke` jobs (see Testing) |
| `apply.yml` | Push to main, after CI | `deploy-switch` job first: `build-push` and `apply` run only when `vars.GCP_DEPLOY_ENABLED == 'true'` and are **skipped otherwise** (the workflow still concludes success); `apply` additionally sits behind the `production` Environment, required reviewer, concurrency per-ref |
| `codeql.yml` | Push/PR to main, weekly schedule, manual | Python + Actions analysis; `security-extended` queries only on the weekly run |

The apply path does double duty as the deploy mechanism: `startup.sh` edits force a VM recreate (`metadata_startup_script` is `ForceNew` in the provider). The boot-time `git fetch origin && git reset --hard origin/HEAD` is VM-side only (`templates/startup.sh:35-36`, run at every boot) - it is not part of `apply.yml` - and guarantees the VM runs exactly the merged tree.

<p align="center">
  <img src="../assets/ci-gh-actions.png" alt="CI run" width="760"/>
  <em>CI - lint, unit tests, analytics tests, and compose-smoke (bq-idempotency is gated and not shown).</em>
</p>

<p align="center">
  <img src="../assets/plan-gh-actions.png" alt="Terraform plan" width="760"/>
  <em>plan.yml - automatic plan comment on every PR.</em>
</p>

<p align="center">
  <img src="../assets/apply-gh-actions.png" alt="Terraform apply" width="760"/>
  <em>apply.yml - gated apply, then VM reset.</em>
</p>
## Security Model

| Layer | Mechanism |
| --- | --- |
| Credentials | **Zero static keys.** WIF for CI; Secret Manager holds 4 secrets: `clickhouse-password`, `clickhouse-ro-password`, `grafana-admin-password`, `slack-webhook-url` (81-byte webhook URL) |
| Network | Firewall allows only ports 22/3000/8123 **from a single IP**; internal /24; GCP default allow-all rules deleted by Terraform. Cloud Shell is refused, home IP passes |
| VM access | OS Login (`user:[redacted]`), no password SSH |
| IAM | Dataset-scoped BQ `dataEditor` + project-scoped `bigquery.jobUser` + `bigquery.resourceViewer` + transfer `tokenCreator`, repo-scoped AR reader, minimal SA roles - 22-row review matrix with recorded deviations (D1-D6; scheduled-query binding D7 in the addendum) |
| Data | Raw TTL **1 day**, dead-letter 90d, `pipeline_health` 7d; backups age 2d |
| Secrets in state | `secrets.tf` generates `random_password` → Secret Manager only; rotation noted as a Phase-5 follow-up |

<p align="center">
  <img src="../assets/IAM-gcp.png" alt="IAM review" width="760"/>
  <em>IAM - the deploy service account in the GCP console; every binding reviewed in the 22-row matrix.</em>
</p>
## Project Structure

Nine consumer src modules (`__init__.py` aside): `consumer`, `sse`, `models`, `batcher`, `cursors`, `dead_letter`, `heartbeat`, `healthcheck`, `data_quality`.

```
wikistream/
├── consumer/                 # Async SSE consumer + ClickHouse client
│   └── src/
│       ├── consumer.py       # Main loop: connect, parse, validate, batch, insert
│       ├── sse.py            # WHATWG SSE parser (stdlib only)
│       ├── models.py         # Pydantic event models + timestamp coercion
│       ├── batcher.py        # 1k-row / 5s batching + dedup ring
│       ├── dead_letter.py    # Batched DLQ writer (failed flush dropped, cursor holds for replay)
│       ├── heartbeat.py      # 15s pipeline_health writer
│       ├── healthcheck.py    # Docker healthcheck entrypoint
│       ├── data_quality.py   # Hourly SQL data-quality gate + verdict writer
│       └── cursors.py        # Composite-cursor rank comparison (209 lines; rank carried by batchers so only the incoming id is parsed per event)
├── migrations/               # Versioned .sql migrations (000-016 + bootstrap-user.dev.sql) + bash runner
├── warehouse/                # Export/parity scripts + SQL + systemd units
├── infra/
│   ├── bootstrap/            # State bucket + WIF (local state, never destroyed)
│   └── main/                 # network/compute/iam/bigquery/storage/monitoring/backups
├── scripts/                  # burst_test.py, etc.
├── tests/                    # pytest suites (unit + -m ch integration)
├── docs/                     # implementation log, master plan, vision + ADRs
├── assets/                   # Screenshots & terminal evidence
├── docker-compose.yml
└── .github/workflows/        # ci.yml, plan.yml, apply.yml, codeql.yml
```
