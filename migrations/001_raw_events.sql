-- 001_raw_events.sql
-- Typed raw_events. All typed columns are MATERIALIZED over `event`, so the
-- consumer's insert shape (inserted_at, event) is unchanged (Q1): they
-- compute at insert and backfill, feeding the MVs, dashboards, warehouse
-- export, and Phase 4's SQL data-quality gate (consumer/src/data_quality.py).
-- Raw TTL = 1 day (ADR-006 rev 2026-09-10): sized by capacity arithmetic, not by
-- aspiration — measured ~0.47 KB/row at ~20M rows/day puts 30 days at ~280 GB
-- against a 53 GB disk; the TTL could never fire there. Every live consumer
-- (dashboards, the SQL data-quality rolling window, parity slice) needs <= 24h; BQ (hourly KPIs,
-- 10% deterministic sample, kpi_daily) owns the history.
-- max_suspicious_broken_parts = 1000: broken-parts-after-reset mitigation
-- (implementation-log §2.6) — every PR deploy is a reset, and 001 is its
-- only home now that initdb.d retires.
CREATE TABLE IF NOT EXISTS default.raw_events
(
    inserted_at    DateTime64(3, 'UTC'),
    event          String,
    wiki           String      MATERIALIZED JSONExtractString(event, 'wiki'),
    title          String      MATERIALIZED JSONExtractString(event, 'title'),
    user           String      MATERIALIZED JSONExtractString(event, 'user'),
    event_type     String      MATERIALIZED JSONExtractString(event, 'type'),
    is_bot         UInt8       MATERIALIZED JSONExtractBool(event, 'bot'),
    length_new     UInt32      MATERIALIZED JSONExtractUInt(event, 'length', 'new'),
    length_old     UInt32      MATERIALIZED JSONExtractUInt(event, 'length', 'old'),
    event_timestamp DateTime64(3, 'UTC') MATERIALIZED parseDateTime64BestEffort(JSONExtractString(event, 'timestamp'))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(inserted_at)
-- The hash co-locates same-timestamp rows by event (compression/query locality); it dedups nothing —
-- MergeTree keeps every inserted row; the consumer's ~20-min dedup ring absorbs SSE replays.
ORDER BY (inserted_at, sipHash64(event))
TTL inserted_at + INTERVAL 1 DAY
SETTINGS max_suspicious_broken_parts = 1000
