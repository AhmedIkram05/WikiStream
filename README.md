# WikiStream

> I built WikiStream to move Wikimedia edits from a public SSE feed into ClickHouse as they happen, then into BigQuery for history. I ran it in Aug 2026. An async Python consumer reads the `recentchange` feed, checks each event with Pydantic, and writes valid events to a single-node ClickHouse as raw JSON plus typed materialised columns. Hourly, an export loads JSONL to GCS staging and MERGEs it into partitioned BigQuery tables. Two checks ran beside it: an hourly SUMS parity check between ClickHouse and BigQuery, and an hourly SQL data-quality gate. Recorded numbers from that run: **58,938,615 events captured 2026-08-14**, **565.5 events/sec average over 24h**, **5,655 events/sec for 60s in burst tests with zero drops in those tests**, **15.0× faster p50 on the Q1 edit-velocity query (materialised view vs raw scan)**, **410 tests with a 100% coverage gate on 7 consumer modules**, and **$41.04/month** itemised cost on one GCP VM.

<p align="center">
<a href="https://clickhouse.com/"><img src="https://img.shields.io/badge/ClickHouse-FFCC01?style=for-the-badge&labelColor=000000&logo=clickhouse"></a>
<a href="https://cloud.google.com/bigquery"><img src="https://img.shields.io/badge/Google_BigQuery-669DF6?style=for-the-badge&labelColor=000000&logo=googlebigquery"></a>
<a href="https://www.python.org/"><img src="https://img.shields.io/badge/Python-3776AB?style=for-the-badge&labelColor=000000&logo=python"></a>
<a href="https://www.terraform.io/"><img src="https://img.shields.io/badge/Terraform-7B42BC?style=for-the-badge&labelColor=000000&logo=terraform"></a>
<a href="https://cloud.google.com/"><img src="https://img.shields.io/badge/Google_Cloud-4285F4?style=for-the-badge&labelColor=000000&logo=googlecloud"></a>
<a href="https://cloud.google.com/storage"><img src="https://img.shields.io/badge/Google_Cloud_Storage-4285F4?style=for-the-badge&labelColor=000000&logo=googlecloudstorage"></a>
<a href="https://grafana.com/"><img src="https://img.shields.io/badge/Grafana-F46800?style=for-the-badge&labelColor=000000&logo=grafana"></a>
<a href="https://www.docker.com/"><img src="https://img.shields.io/badge/Docker-2496ED?style=for-the-badge&labelColor=000000&logo=docker"></a>
<a href="https://github.com/features/actions"><img src="https://img.shields.io/badge/GitHub_Actions-2088FF?style=for-the-badge&labelColor=000000&logo=githubactions"></a>
<a href="https://docs.pytest.org/"><img src="https://img.shields.io/badge/Pytest-0A9EDC?style=for-the-badge&labelColor=000000&logo=pytest"></a>
</p>

> Status: I ran WikiStream in Aug 2026, then had to tear down the GCP estate. Deploys are off unless `GCP_DEPLOY_ENABLED` is `'true'` (`.github/workflows/apply.yml:23-41`). Every number and screenshot below is from that Aug 2026 run. The code, tests, and IaC here are current. `docs/implementation-log.md` is the build diary I kept while building it.

---

<details>
<summary><strong>Table of Contents</strong></summary>

- [Architecture Overview](#architecture-overview)
- [Engineering Highlights](#engineering-highlights)
- [Key Metrics at a Glance](#key-metrics-at-a-glance)
- [Proof - Live System Evidence](#proof---live-system-evidence)
- [Demos](#demos)
- [Component Deep Dives](#component-deep-dives)
- [Design Decisions (ADRs)](#design-decisions-adrs)
- [Testing](#testing)
- [Infrastructure (Terraform)](#infrastructure-terraform)
- [CI/CD Pipeline](#cicd-pipeline)
- [Security Model](#security-model)
- [Getting Started](#getting-started)
- [Documentation](#documentation)
- [Related Projects](#related-projects)

</details>

---

## Architecture Overview

WikiStream ran on one e2-medium GCP VM. Docker Compose ran the async consumer, a single-node ClickHouse, and Grafana. systemd timers ran the batch work: warehouse export, SUMS parity, the SQL data-quality gate, and native backups. Terraform defined the estate in 7 modules plus a bootstrap config. State sat in a GCS bucket. GitHub Actions deployed through Workload Identity Federation, with no static keys.

I split the system in two on purpose. ClickHouse was the hot tier. It held seconds-old edits, served dashboards from pre-aggregated materialised views, and kept raw events for 1 day. That TTL came from disk arithmetic recorded in migration 001: about 0.47 KB per row at about 20M rows/day, roughly 9.3 GB/day, put 30 days at about 280 GB against a 53 GB disk, so a long TTL could never fire. BigQuery owned history instead. The three materialised views carry no TTL in migrations 004 to 006, so their per-minute aggregates outlive `raw_events` in ClickHouse. Hourly staging tables fed MERGE upserts into partitioned KPI tables, so re-running a window landed in the same place. A daily `kpi_daily` gold rollup ran at 06:00. I checked whether the two stores agreed. An hourly parity check compared SUMS between ClickHouse and BigQuery. SummingMergeTree merge state makes row counts unreliable, so sums were the comparison that held up. An hourly SQL gate ran 11 data-quality checks over all of the last completed UTC hour.

```mermaid
flowchart LR
    subgraph Source["Wikimedia (public)"]
        SSE["EventStreams API<br/>recentchange · SSE"]
    end

    subgraph VM["GCP e2-medium VM · us-east1-b · docker-compose"]
        CON["Async Consumer<br/>httpx2 + hand-rolled SSE + Pydantic"]
        DL[("dead_letter<br/>TTL 90d · deduped")]
        CH[("ClickHouse · single-node<br/>raw_events · TTL 1d<br/>raw JSON + MATERIALisED cols")]
        MV["3 SummingMergeTree MVs<br/>edit / new only"]
        GRA["Grafana<br/>7 panels + 5 alerts"]
        HBEAT["Heartbeat · 15s"]
        CON -->|"invalid event"| DL
        CON -->|"valid · batched 1000 rows / 5s"| CH
        CH --> MV --> GRA
        CON --> HBEAT --> CH
    end

    subgraph TIM["systemd timers (4) · 9 unit files"]
        EXP["export · :00"]
        PAR["parity · :05"]
        DQT["data-quality · :30"]
        BAK["backup · 06:20"]
    end

    subgraph GCP["GCP data plane"]
        GCS[("GCS staging<br/>JSONL")]
        BQ[("BigQuery · wikistream<br/>6 finals + 4 staging + view")]
        ROLL["kpi_daily rollup<br/>06:00 scheduled query"]
        BK[("GCS backups<br/>keep-last-2")]
    end

    SSE --> CON
    DQT -->|"11-check SQL gate"| CH
    EXP -->|"JSONL → GCS → bq load → staging → MERGE"| BQ
    BQ --> ROLL
    PAR -->|"SUMS parity + freshness"| BQ
    BAK -->|"BACKUP DATABASE"| BK
```

Delivery was at-least-once, and I chose that. The cursor in `STATE_DIR` was written as a tmp file plus `os.replace`, with fsync on the file and on the directory, and it advanced only after an insert landed. That still leaves a duplicate window, admitted in the code comments, between a landed insert and the cursor save that follows it: a crash in that gap replays rows that are already written. Insert retries in the background waited 0.5s, 1s, then 2s, and kept retrying at 2s until shutdown. The final drain on shutdown retried that schedule once, then dropped the batch through `abandon()`; the cursor stayed behind the dropped rows, so the server replay on restart recovered them. Flush work ran as fire-and-forget `create_task` calls capped by a semaphore of 2 shared between main and dead-letter flushes, so a stalled ClickHouse backpressured the consume loop when a flush spawn waited on the semaphore. A 50k dedup ring absorbed server replays in memory. At the recorded 565.5 events/sec average that ring holds about 90 seconds of ids; the comment in `batcher.py` sises the same ring as about 20 minutes at 44 events/sec. `raw_events` itself has no table-level dedup: migration 001 states that MergeTree keeps every inserted row, so the ring is the only main-path dedup. There were no watermarks and no event-time windows. The materialised views aggregated by ingestion minute (`toStartOfMinute(inserted_at)`), and the hourly export re-sent a 2-hour trailing overlap, so a late event fixed itself on the next run. I sent validation failures to the dead-letter table. Transport failures never went there. The dead-letter table deduped by content fingerprint `sipHash64(reason, wiki, title, event)` under `ReplacingMergeTree` and kept rows for 90 days, but that dedup only collapses repeats that land in the same UTC-day partition, and only at merge time, so a replay crossing midnight UTC can still duplicate. A failed dead-letter flush was at-most-once per attempt: the batch was dropped and logged as `dead_letter_flush_failed`, the cursor did not advance, and there was no secondary dead-letter queue. Replay regenerated those rows. In process, a 10,000-entry landed ring in the dead-letter batcher skipped re-dead-lettering rows that had already landed in that process.

I recorded each choice in a numbered ADR (see [Design Decisions](#design-decisions-adrs)). ClickHouse beat Postgres and BigQuery as the query engine because it is OLAP-native and does not bill per second on a dashboard that stays open. I wrote my own SSE client instead of Kafka because Wikimedia sends one ordered feed. I kept one VM instead of GKE because one VM fit the observed rates. ADR-0012-0014 describe a Kubernetes move I planned at the time and never built. I used systemd timers instead of Cloud Scheduler because the jobs queried a database on the same host.

---

## Engineering Highlights

| Area | Decision | Why |
| --- | --- | --- |
| Streaming ingestion | Async `httpx2` (2.17.2) + hand-rolled SSE parser (`consumer/src/sse.py`, 119 lines) | Zero-dependency parser, full control over `Last-Event-ID` resume semantics on the JSON-array cursor |
| Schema-on-write | Pydantic v2 validation *before* persistence (`consumer/src/models.py`) | Every row in ClickHouse is typed before it hits disk; malformed events route to the dead-letter table, never to the store |
| Batching | 1,000 rows / 5s flush, synchronous inserts (`async_insert=0`, `batcher.py`) | ~1,000× fewer insert round-trips; a returned insert means the part is written to disk |
| Cursor optimisation | Composite cursor selection in `cursors.py` | Picks the correct resume point from multi-topic JSON-array IDs instead of a naive max. Resume is still at-least-once: a crash between a landed insert and the fsynced cursor save replays those rows |
| Query layer | 3 SummingMergeTree materialised views, no `POPULATE`, filtered to `event_type IN ('edit', 'new') AND wiki != ''`, aggregated by ingestion minute, and the edit-velocity and top-pages views also compute `bytes_delta` (`migrations/004-006`) | Dashboard queries skip JSON parsing entirely: 15.0× faster p50 on Q1 (Aug 2026 benchmark), ~200× fewer rows scanned on Q1. Q2 scanned only ~1.2× fewer rows (18.0M to 15.1M), because its 24h slice is most of the top-pages view; the win there is narrower pre-aggregated rows with no JSON extraction and no minute re-grouping |
| Warehouse tier | Hourly JSONL → GCS staging → `bq load` → MERGE into partitioned finals, 2h trailing overlap (`warehouse/export.sh`) | Re-running any window converges (idempotent, upsert-only with no BY SOURCE delete clause, so a shrunk window would leave stale keys; windows only grow in practice); late arrivals rehydrate automatically; a shared `flock` guard in the export/parity systemd units stops overlapping warehouse jobs racing. The KPI tables MERGE upsert on their keys. The raw sample has no natural key, so it used a window DELETE plus INSERT instead. Staging objects got a unique name per run because the VM service account holds only `objectCreator` and `objectViewer` on the staging bucket and cannot overwrite an existing object. `export_runs` stayed append-only, one record appended per run |
| Verification layer | Hourly SUMS parity (`warehouse/parity.py`, :05) + 11-check SQL data-quality gate (`data_quality.py`, :30) | Parity compared sums because merge-state makes row counts meaningless for SummingMergeTree. The ClickHouse side ran the same rollup SQL as the export, nested in an outer SUM, so merge-state alone could not fabricate drift. Parity also gated on freshness: an `export_runs` row with `status = 'success'` for the same `window_end` had to exist |
| Dead-letter queue | `ReplacingMergeTree` dedup on a sipHash64 fingerprint + landed ring (`migrations/013`, `dead_letter.py`) | Repeated bad events collapse to one row per fingerprint per UTC day instead of flooding the DLQ on every reconnect replay. The collapse happens only at merge time and only inside one UTC-day partition, so a replay crossing midnight UTC can still duplicate. The in-process landed ring holds 10,000 entries and is marked only after a successful flush. A failed flush drops the batch (at-most-once), the cursor stays behind, and replay regenerates the rows; there is no secondary dead-letter queue |
| Automation | 4 systemd timers, 9 unit files installed by `scripts/boot.sh`, `OnFailure=` Slack notify template | Export, parity, data-quality, and backup run unattended; a failed run pages immediately; `Persistent=true` catches missed runs after reboot |
| Migration contract | Guard-line migrations, first line `-- guard: <expr>`, evaluated by `migrations/apply.sh` | Schema changes that are only safe conditionally (e.g. engine swaps) encode their precondition in the file itself; guard-0 files are recorded `skipped`, never lost |
| Backup hygiene | Guard-prune-before-snapshot daily backup (`BACKUP DATABASE` → GCS, 06:20) | Prunes to keep-last-2 *before* snapshotting, so a full disk can never block the backup it was about to take |
| Cost control | Time-boxed build → run → teardown → rebuild lifecycle (ADR-001) | Recorded $41.04/month at full run-rate in Aug 2026. Teardown left about $1.18/month residual. |

Contract tests pinned the migration runner, warehouse scripts, systemd units, and Terraform wiring. The infra contract suite ran to 15 files under `tests/infra/test_aud*`.

---

## Key Metrics at a Glance

All figures below come from the Aug 2026 run. Treat them as receipts from that run. I am making no live claim for them now.

| Metric | Value (recorded) |
| --- | --- |
| Events captured 2026-08-14 | **58,938,615** events |
| 24h average throughput | **565.5 events/sec** |
| Real-world peak minute | **2,719 events/sec** (2026-08-13 15:16) |
| Burst-test ceiling | **5,655 events/sec × 60s = 2.08× the real peak, zero drops in the recorded burst tests** (577,738 events total) |
| Dashboard query speedup (MV vs raw scan) | **15.0× p50 / 13.2× p99** (Q1 edit velocity), **3.8× / 3.5×** (Q2 top pages) |
| Rows scanned per query (MV vs raw) | **0.23M vs 46.8M, ~200× fewer** (Q1); **15.1M vs 18.0M, only ~1.2× fewer** (Q2) |
| Test suite | **410 collected** (373 non-ClickHouse + 37 live-ClickHouse) |
| Coverage gate | **100% line coverage on 7 consumer modules** (`sse`, `models`, `batcher`, `dead_letter`, `heartbeat`, `healthcheck`, `data_quality`); ≥90% across `src` in CI (984 statements, 99% overall in the audit run) |
| Data-quality gate | **11 checks, hourly**, over 100% of the last completed UTC hour |
| Warehouse freshness | **< 60 min** to BigQuery in the recorded run, parity-verified hourly |
| Restore verification | **4,514,837 / 4,514,837 rows exact** restored from a GCS backup |
| Infrastructure cost | **$41.04/month** recorded Aug-2026 run-rate · **$1.18/month** residual post-teardown |

Benchmark caveat, Aug 2026: the 15.0× Q1 figure and the Q2 ratios above came from a clean-conditions rerun over the 50.2M-row dataset on a 24h window. A first attempt measured Q1 at only 6.9× while wedged on-VM backups thrashed disk I/O. Deleting those backups freed 28 GB and brought the disk to 46% used before the recorded rerun.

---

## Proof - Live System Evidence

I captured each screenshot below from the running system in Aug 2026. I tore the estate down after that run, as the status note at the top explains.

ClickHouse captures and throughput:

<p align="center">
  <img src="assets/clickhouse-total.png" alt="ClickHouse total row count" width="760"/>
  <em>ClickHouse capture, Aug 2026: 58,938,615 raw events over a 3-day span.</em>
</p>

<p align="center">
  <img src="assets/clickhouse-throughput.png" alt="Per-minute throughput" width="760"/>
  <em>Per-minute throughput capture, Aug 2026, burst windows in the 14K-36K events/min range.</em>
</p>

<p align="center">
  <img src="assets/clickhouse-sample.png" alt="Real ClickHouse rows" width="760"/>
  <em>Sample rows persisted in ClickHouse during the Aug-2026 run.</em>
</p>

Tests and coverage:

<p align="center">
  <img src="assets/pytest-coverage.png" alt="pytest full suite" width="760"/>
  <em>Full-suite capture, Aug 2026: the pytest run behind the 100% coverage gate on the 7 consumer modules.</em>
</p>

Unattended jobs and alerts:

<p align="center">
  <img src="assets/systemd-timers.png" alt="systemd timers" width="760"/>
  <em>systemd timers capture, Aug 2026: all four timers active, export (:00), parity (:05), data-quality (:30), backup (06:20).</em>
</p>

<p align="center">
  <img src="assets/slack.webp" alt="Grafana to Slack alert" width="760"/>
  <em>Aug-2026 capture: a Grafana alert delivered to Slack.</em>
</p>

<p align="center">
  <img src="assets/emails.webp" alt="Cloud Monitoring to email alert" width="760"/>
  <em>Aug-2026 capture: a Cloud Monitoring infra alert delivered by email.</em>
</p>

Dashboard and warehouse:

<p align="center">
  <img src="assets/grafana.png" alt="Grafana live dashboard" width="760"/>
  <em>Aug-2026 capture of the Grafana dashboard. The provisioned dashboard (<code>grafana/dashboards/wikistream-live.json</code>) defines 7 panels: edit velocity (1-hour window, per-minute), bot-vs-human ratio, top pages, project/language breakdown, edit-sise histogram, warehouse freshness, and BQ cost (GB scanned/day).</em>
</p>

<p align="center">
  <img src="assets/bigquery-gcp.webp" alt="BigQuery warehouse tables" width="760"/>
  <em>Aug-2026 capture: the BigQuery dataset in the GCP console.</em>
</p>

<p align="center">
  <img src="assets/storage-buckets-gcp.png" alt="GCS staging and backup buckets" width="760"/>
  <em>Aug-2026 capture: the GCS staging and backup buckets in the console.</em>
</p>

---

## Demos

### Live Dashboard

> The first five Grafana panels queried ClickHouse materialised views. The warehouse freshness and BQ cost panels queried BigQuery instead, so the dashboard was not views-only. For the Q1 edit-velocity query over a 24h window in the Aug 2026 benchmark, the materialised view measured a 6.2s p50 against about 93s p50 over raw rows. That is the 15.0× gap in the metrics table. The displayed edit-velocity panel itself used a 1-hour window. `wikistream-live.json` provisions 7 panels: edit velocity (per-minute over a 1-hour window), bot-vs-human ratio, top pages, project/language breakdown, edit-sise histogram, warehouse freshness, and BQ cost in GB scanned/day from the `v_bq_cost_daily` view. Five Grafana alert rules sent to Slack. Two Cloud Monitoring policies sent email.

### Data Quality Gate

> At :30 each hour, `consumer/src/data_quality.py` ran 11 SQL checks over the last completed UTC hour, all of it, as one ClickHouse aggregate. The 11 checks were six null checks (wiki, title, event_type, is_bot, length_new, event_timestamp), an event_type domain check, median lag at most 300s between `event_timestamp` and `inserted_at`, max skew at most 300s, at least 101 distinct wikis, and a bot ratio between 0.05 and 0.95. A separate row band pre-check required 50,000 to 5,000,000 rows in the hour; an empty window exited 0 as skipped. Each run printed one JSON verdict line, wrote a 1.0 or 0.0 verdict row (source `data_quality`, metric `result`) to `pipeline_health`, and exited 0 or 1 to match. A failed check therefore wrote a 0.0 verdict, which fired the `data-quality-fail` alert. `scripts/boot.sh` seeded one verdict right after migrations, so a fresh deploy had a `data_quality` row before the first timer ran. I kept the gate in the consumer image. No pandas. No external DQ framework.

### Warehouse Export

> Each hour at :00, `warehouse/export.sh` pulled a fixed window from ClickHouse to JSONL, uploaded it to the GCS staging bucket, ran `bq load --replace` into staging tables, and loaded the finals. The KPI tables loaded by committed MERGE upsert on their keys (hour with wiki and is_bot, hour with title and wiki, hour with bucket). Those MERGEs were upsert-only, with no BY SOURCE delete clause, so a shrunk window would leave stale keys; windows only grow in practice. The raw sample has no natural key, so it loaded by window DELETE plus INSERT in `reload_raw_sample.sql` instead. The sample itself was deterministic: `sipHash64(event) % 100 < 10` in the export SQL, the same 10% on every rerun. Staging objects carried a unique per-run name because the VM service account holds only `objectCreator` and `objectViewer` on the bucket and cannot overwrite an existing object, so a rerun of the same hour needed a fresh name. One `export_runs` record was appended per run (append-only, unlike the `--replace` staging loads), and parity read its freshness gate from that table. BigQuery held 6 final KPI tables, 4 staging tables, and 1 view. Five of the six finals set `require_partition_filter` (`export_runs` was the exception, because the parity freshness gate filters it on `window_end` rather than its partition column). The export re-sent a 2-hour trailing overlap each run, so late arrivals landed on the rerun. A shared `flock` guard in the systemd units stopped two warehouse jobs running at once. At :05, parity compared ClickHouse and BigQuery by SUMS over the same rollup SQL as the export, and gated on a successful `export_runs` row for the same `window_end`. At 06:00, a scheduled query rolled hourly KPIs into the daily `kpi_daily` gold table.

### Ops Automation

<p align="center">
  <img src="assets/infra-tour.gif" alt="Infra tour" width="760"/>
  <em>Infra tour carousel (Aug-2026 captures): VM, IAM, and timers.</em>
</p>

<p align="center">
  <img src="assets/vm-gcp.png" alt="GCP VM" width="760"/>
  <em>Aug-2026 capture: the VM, a single e2-medium with a static IP and boot and data disks.</em>
</p>

<p align="center">
  <img src="assets/vpc-gcp.webp" alt="VPC firewall console" width="760"/>
  <em>Aug-2026 capture: the VPC/firewall console.</em>
</p>

### CI/CD Pipeline

> Every pull request got a Terraform plan comment. Every merge to `main` ran CI (lint, unit tests with coverage gates, live-ClickHouse analytics tests, compose smoke), built the container image, and pushed it to Artifact Registry. Two gates sat after that: the `production` GitHub Environment required a reviewer, and `GCP_DEPLOY_ENABLED` had to be `'true'`. Deploys are gated off right now. The `bq-idempotency` job sat skipped for the same reason. Its secrets were not set while the switch stayed off. Turned on, that job ran the real MERGE and reload SQL twice against a throwaway dataset.

<p align="center">
  <img src="assets/cicd-tour.gif" alt="CI/CD tour" width="760"/>
  <em>CI/CD tour carousel (Aug-2026 captures; final slide is the Dec-2026 cd-switch run #120, deploys gated off).</em>
</p>

<p align="center">
  <img src="assets/ci-gh-actions.png" alt="CI run" width="760"/>
  <em>Aug-2026 capture: a CI run in GitHub Actions.</em>
</p>

<p align="center">
  <img src="assets/plan-gh-actions.png" alt="Terraform plan" width="760"/>
  <em>Aug-2026 capture: the automated Terraform plan comment.</em>
</p>

<p align="center">
  <img src="assets/apply-gh-actions.png" alt="Terraform apply" width="760"/>
  <em>Aug-2026 capture: the gated apply workflow.</em>
</p>

<p align="center">
  <img src="assets/cd-switch.png" alt="GitHub Actions console" width="760"/>
  <em>Dec-2026 capture (apply run #120): deploy-switch succeeded; build-push and apply skipped while deploys are gated off.</em>
</p>

---

## Component Deep Dives

I wrote the long version in [docs/deep-dives.md](docs/deep-dives.md). It covers ingestion and the SSE client, ClickHouse schema and migrations, materialised views, Grafana dashboards, the BigQuery warehouse, systemd automation, data quality, resilience (dead letter, resume, dedup), backup and restore, observability and alerting, performance benchmarks, and cost. It also covers the delivery lifecycle, testing strategy, Terraform module notes, the CI/CD pipeline, and the security model. This README is the short version.

---

## Design Decisions (ADRs)

Each ADR number below traces to a document in [docs/planning/vision-and-adr.md](docs/planning/vision-and-adr.md).

| ADR | Decision | Alternative | Why this |
| --- | --- | --- | --- |
| 001 | Build-run-teardown lifecycle | Permanent deployment | Time-boxed demo. The estate could be rebuilt from scratch. |
| 002 | Single e2-medium VM + Docker Compose | GKE / multi-node | Right-sised for the observed rates; one surface to secure |
| 003 | Self-hosted ClickHouse engine | Postgres, TimescaleDB, Druid, Pinot, Snowflake, ClickHouse Cloud | OLAP-native, no per-second billing on a continuous dashboard; BigQuery joined later as the warehouse |
| 004 | Async httpx2 + hand-rolled SSE | Kafka, plain httpx | One ordered source feed; zero broker ops; full control of `Last-Event-ID` resume |
| 005 → 015 | Pydantic inline + SQL data-quality gate (015 supersedes the original GX batch split) | Great Expectations suite | One aggregate over 100% of the window; no GX/pandas dependency or Python pin |
| 006 | Partitioned MergeTree + MVs + raw TTL 1 day (rev. 2026-09-10, disk-sised) + daily native backups | Raw-only, long TTL | Disk arithmetic first: migration 001 sised raw storage at about 0.47 KB per row × about 20M rows/day (about 9.3 GB/day), so a long raw history would not fit on a 53 GB disk. BigQuery owns history. |
| 007 | Terraform with GCS state via bootstrap | Local/remote state elsewhere | State bucket never destroyed by teardown |
| 008 | GitHub Actions + WIF, gated apply | Static keys, auto-apply | Zero long-lived credentials; `production` Environment requires a reviewer |
| 009 | pytest + coverage gates (100% core, ≥90% overall) | No gates | CI rejects PRs below the bar |
| 010 | Grafana (app) + Cloud Monitoring (infra) alerting | Prometheus | Two non-overlapping layers; dashboards-as-code |
| 011 | No ML scope | Add ML | The boundary kept the scope to data engineering. |
| 012-014 | Planned: ephemeral GKE Autopilot deployments, singleton consumer with GCS state, CronJobs over systemd | - | Not built. I recorded this as accepted direction in `docs/adr/`. The shipped system is the VM plus systemd design above. |

I cut four things during design: Snowflake cold path, Cloud Scheduler + Cloud Run Jobs (the database the timers query lives on the same VM), k6 harness (stdlib asyncio was sufficient for the burst harness), Prometheus (Grafana native alerting proven sufficient).

---

## Testing

| Layer | Result |
| --- | --- |
| Full suite | 410 collected, 373 non-ClickHouse tests + 37 live-ClickHouse (`-m ch`) tests |
| Coverage: 7 business-critical modules | 100% line-coverage CI gate (`sse`, `models`, `batcher`, `dead_letter`, `heartbeat`, `healthcheck`, `data_quality`) |
| Coverage: overall | ≥90% across `src` enforced in CI (per-module 100% bars block merges); audit run measured 984 statements / 99% overall |
| CI jobs | `lint`, `unit-tests`, `analytics-tests` (live ClickHouse), `compose-smoke` (boots the full stack and asserts a Grafana panel query returns rows through `/api/ds/query`); `bq-idempotency` exists but is gated/skipped unless `GCP_DEPLOY_ENABLED == 'true'` and its secrets are present, and it has never run live |
| Contract tests | Shell/unit contracts for the migration runner, warehouse export/parity, systemd units, and a 15-file infra contract suite under `tests/infra/test_aud*` pin the Terraform/startup wiring |

CI enforced both bars. It ran the 7 modules with `--cov-fail-under=100` and all of `src` with `--cov-fail-under=90`. A pull request that dropped coverage under either bar failed before merge.

---

## Infrastructure (Terraform)

Single-VM estate, 100% IaC (provider locked at 8.12.0, floor `>= 7.43`), state in `gs://wikistream-505003-terraform-state` (bootstrap config, never destroyed):

| Module | What it owns |
| --- | --- |
| `network` | VPC, subnet `10.0.0.0/24`, firewall rules (22/3000/8123 restricted); GCP default allow-all rules removed |
| `compute` | Static IP, e2-medium VM (Ubuntu 24.04), 50GB boot disk + data disk, OS Login, idempotent `startup.sh` |
| `iam` | VM service account (Secret Manager access, monitoring writer) and deploy SA via Workload Identity Federation; least-privilege bindings documented in a 22-row IAM review (`docs/planning/iam-review.md`) |
| `bigquery` | `wikistream` dataset: KPI tables (partition-pruned, `require_partition_filter` on 5 of 6 finals with `export_runs` the exception, clustering `["wiki", "is_bot"]` on `kpi_edits_hourly` and `["wiki"]` on `kpi_top_pages_hourly`, `raw_events_sample`, and `kpi_daily`; `kpi_edit_sises_hourly` unclustered), staging tables, cost view |
| `storage` | Artifact Registry reader scoped to the consumer image repo |
| `monitoring` | Ops Agent policies (disk-almost-full, vm-unreachable) → email; agentless uptime check |
| `backups` | GCS backups bucket + lifecycle (keep-last-2, age-based expiry) |

On the VM, Docker Compose ran ClickHouse 26.3.17, Grafana 13.1.1, and the consumer (non-root, uid 10001). Two ClickHouse users split the work: `wikistream` wrote, and Grafana read through `wikistream_ro`. Four systemd timers used 9 unit files to drive export (:00), parity (:05), data-quality (:30), and backup (06:20). Each unit had an `OnFailure=` Slack notification. The consumer image carried a wedge-detector healthcheck. It sent SIGTERM only when data was stale and no fresh heartbeat had landed, which pointed to a wedged consumer rather than an upstream outage. The heartbeat ticked every 15s whether events were flowing or not, so a fresh tick with stale data meant upstream starvation and no restart. A currently failing data-quality verdict instead flipped the container health signal unhealthy (exit 1) without restarting anything.

<p align="center">
  <img src="assets/IAM-gcp.png" alt="IAM in the GCP console" width="760"/>
  <em>Aug-2026 capture: the deploy service account in the GCP console.</em>
</p>

---

## CI/CD Pipeline

Four workflows, all using Workload Identity Federation (no stored GCP keys):

| Workflow | Trigger | Guard / purpose |
| --- | --- | --- |
| `ci.yml` | Push, PRs, manual | `lint`, `unit-tests` (coverage gates block), `analytics-tests` (live ClickHouse), `compose-smoke`; `bq-idempotency` is skipped while `GCP_DEPLOY_ENABLED != 'true'` |
| `plan.yml` | Pull requests | `terraform fmt · validate · plan`, posted as a PR comment |
| `apply.yml` | Push to main, after CI | Master switch `GCP_DEPLOY_ENABLED` (`apply.yml:23-41`) and the `production` GitHub Environment (required reviewer), then VM reset with the new startup script |
| `codeql.yml` | Scheduled / push | CodeQL security scanning |

The apply path was also the deploy path. `startup.sh` set the VM's `metadata_startup_script`. On boot, the VM fetched the tree again and reset it to the merged commit, so the VM ran what `main` contained. Deploys are gated off now. Turning them on takes the repo variable and a reviewer. It takes no code change.

---

## Security Model

| Layer | Mechanism |
| --- | --- |
| Credentials | Zero static keys. CI authenticates via Workload Identity Federation; runtime secrets (4: ClickHouse write password, ClickHouse read-only password, Grafana admin password, Slack webhook) live in Secret Manager |
| Database identity | Dual users: `wikistream` (write) for the consumer/migrations, `wikistream_ro` (read-only) for Grafana; a compromised dashboard never holds write credentials |
| Network | Firewall allows 22/3000/8123 only from restricted sources plus the internal /24; GCP default allow-all rules deleted by Terraform |
| VM access | OS Login, no password SSH |
| IAM | Least-privilege service accounts; 22-row review matrix with recorded deviations (`docs/planning/iam-review.md`) |
| Data retention | Raw events TTL 1 day, dead-letter TTL 90 days, `pipeline_health` TTL 7 days (migration 008), backups keep-last-2. The three ClickHouse materialised views carry no TTL in migrations 004 to 006. In BigQuery the KPI finals expire at 730 days, `raw_events_sample` at 90 days, the staging tables at 7 days, and `export_runs` at 365 days; GCS staging JSONL copies expire at 7 days |

---

## Getting Started

### Prerequisites

- Docker + Docker Compose
- Python 3.13+ (CI runs 3.13; the production consumer image is based on Python 3.15) and `uv` for all tooling
- For GCP redeployment only: Terraform and `gcloud` authenticated to a billing-enabled project

### Quick Start

```bash
# 1. Start ClickHouse
docker compose up -d clickhouse

# 2. Bootstrap the application users
#    (creates `wikistream` + read-only `wikistream_ro` from migrations/bootstrap-user.dev.sql)
docker compose exec -T clickhouse clickhouse-client --multiquery < migrations/bootstrap-user.dev.sql

# 3. Apply the migrations
#    CH_PASSWORD is REQUIRED - apply.sh exits without it
CH_PASSWORD=wikistream_dev_password bash migrations/apply.sh

# 4. Run the consumer
#    STATE_DIR and ClickHouse credentials are required in practice:
#    the consumer defaults STATE_DIR=/state and has no default user/password
mkdir -p state
STATE_DIR=./state \
CLICKHOUSE_HOST=localhost \
CLICKHOUSE_USER=wikistream \
CLICKHOUSE_PASSWORD=wikistream_dev_password \
  uv run --project consumer python -m src.consumer
```

Grafana (optional, after `docker compose up -d grafana`) is at <http://localhost:3000> and reads through the `wikistream_ro` identity.

### Configuration

Environment variables (secrets come from Secret Manager on the VM; `.env` locally, see `.env.example`):

| Variable | Purpose | Default |
| --- | --- | --- |
| `STREAM_URL` | Wikimedia recentchange SSE endpoint | `https://stream.wikimedia.org/v2/stream/recentchange` |
| `CLICKHOUSE_HOST` / `CLICKHOUSE_PORT` | ClickHouse endpoint | `localhost` / `8123` (`clickhouse` under Compose) |
| `CLICKHOUSE_USER` | ClickHouse user | *(none for the consumer, required)* |
| `CLICKHOUSE_PASSWORD` | ClickHouse password | *(required, no default)* |
| `STATE_DIR` | Cursor/state directory (`consumer_state.json`) | `/state` in the production image; set `./state` locally |
| `HEALTH_STALE_SECONDS`, `HEALTHCHECK_TABLE`, `HEALTHCHECK_HEARTBEAT_TABLE` | Wedge-detector healthcheck thresholds/tables | `300`, `default.raw_events`, `default.pipeline_health` |
| `DATA_QUALITY_TABLE`, `DATA_QUALITY_WINDOW_HOURS`, `DATA_QUALITY_ROW_MIN`, `DATA_QUALITY_ROW_MAX` | Data-quality gate target, window, and row bounds | `default.raw_events`, `1`, `50000`, `5000000` |
| `GCP_PROJECT` | Project-scoped Grafana datasource default | `wikistream-505003` |
| `SLACK_WEBHOOK_URL` | Slack alerting webhook | *(empty, alerts disabled)* |

Batch sise (1,000 rows / 5s) and dedup ring sise (50,000) are hardcoded in `consumer/src/batcher.py`. They are not environment variables.

### Running Tests

```bash
# Unit suite (no ClickHouse needed)
uv run --project consumer pytest -q -m "not ch"

# Live-ClickHouse suites (requires a running, migrated local ClickHouse - see Quick Start)
uv run --project consumer pytest -q -m ch --cov=src
```

---

## Documentation

| Doc | What it covers |
| --- | --- |
| [docs/deep-dives.md](docs/deep-dives.md) | All 12 component deep dives, delivery lifecycle, testing, infra, CI/CD, security |
| [docs/implementation-log.md](docs/implementation-log.md) | Day-by-day build log: every phase's acceptance criteria, evidence, and incidents |
| [docs/planning/master-plan.md](docs/planning/master-plan.md) | Walking-skeleton methodology, phase dependency graph, Go/No-Go gates |
| [docs/planning/vision-and-adr.md](docs/planning/vision-and-adr.md) | Product vision, component inventory, ADRs 001-011, trade-off analysis |
| [docs/adr/](docs/adr/) | ADR-0012-0015 (planned Kubernetes direction; 0015 records the SQL data-quality gate supersession and the teardown) |
| [docs/planning/iam-review.md](docs/planning/iam-review.md) | 22-row IAM review matrix with recorded deviations |
| [docs/planning/coverage-boundary.md](docs/planning/coverage-boundary.md) | Which modules are business-critical and why |
| [docs/local-clickhouse.md](docs/local-clickhouse.md) | Local-only `legacy-raw-events.tsv.gz` fixture: what it is and how to re-import |

---

## Related Projects

- [W3C Web Logs ETL Pipeline](https://github.com/AhmedIkram05/w3c-etl-pipeline), serverless Azure ETL: W3C web logs through Databricks DLT → dbt → Power BI. The batch-oriented sibling to this streaming story.
- [LAAD](https://github.com/AhmedIkram05/laad), ATM log aggregation & diagnostics: Kafka streaming, 3-layer ML anomaly detection, agentic RAG assistant on AWS ECS Fargate.
- [SWE-Qwen](https://github.com/AhmedIkram05/SWE-Qwen), SWE-bench → QLoRA fine-tuning → execution-based evaluation LLMOps platform.
- [StockLens](https://github.com/AhmedIkram05/stocklens), FinTech mobile app: OCR receipt scanning, portfolio analytics, LSTM forecasting, self-built MCP server.
- [DevSync](https://github.com/AhmedIkram05/DevSync), full-stack project tracker with real-time collaboration and GitHub OAuth integration.

---

<p align="center">
  <b>WikiStream</b>: every Wikipedia edit, as it happens: SSE → ClickHouse → Grafana → BigQuery.<br/>
  Built with Python · httpx2 · ClickHouse · Grafana · Terraform · Google Cloud · GitHub Actions.<br/>
  MIT © Ahmed Ikram
</p>
