-- Removes one month (1M rows) from a 2M-row table, once with DELETE and once
-- by dropping a partition. Run with: psql -q -f bench/delete_vs_drop.sql
\set ON_ERROR_STOP 1
DROP TABLE IF EXISTS plain, parted CASCADE;
CREATE TABLE plain (id bigserial PRIMARY KEY, name text, payload text, inserted_at timestamptz NOT NULL);
CREATE INDEX ON plain (inserted_at);
CREATE TABLE parted (id bigserial, name text, payload text, inserted_at timestamptz NOT NULL, PRIMARY KEY (id, inserted_at)) PARTITION BY RANGE (inserted_at);
CREATE INDEX ON parted (inserted_at);
CREATE TABLE parted_p2026_11 PARTITION OF parted FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');
CREATE TABLE parted_p2026_12 PARTITION OF parted FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');
-- 1M rows in November, 1M in December
INSERT INTO plain (name, payload, inserted_at)
  SELECT 'signup', md5(g::text) || md5((g+1)::text) || md5((g+2)::text), '2026-11-01'::timestamptz + (g % 1000000) * interval '2.5 seconds' + (g / 1000000) * interval '30 days'
  FROM generate_series(0, 1999999) g;
INSERT INTO parted SELECT * FROM plain;
VACUUM ANALYZE plain; VACUUM ANALYZE parted;
SELECT count(*) FILTER (WHERE inserted_at < '2026-12-01') AS nov, count(*) FILTER (WHERE inserted_at >= '2026-12-01') AS dec FROM plain;
SELECT 'plain size before' AS what, pg_size_pretty(pg_total_relation_size('plain'));
SELECT 'parted size before', pg_size_pretty(pg_total_relation_size('parted_p2026_11') + pg_total_relation_size('parted_p2026_12'));
CHECKPOINT;
SELECT pg_current_wal_lsn() AS lsn0 \gset
\timing on
DELETE FROM plain WHERE inserted_at < '2026-12-01 00:00:00+00';
\timing off
SELECT pg_current_wal_lsn() AS lsn1 \gset
SELECT 'DELETE wal' AS what, pg_size_pretty(pg_wal_lsn_diff(:'lsn1', :'lsn0'));
SELECT 'plain size after DELETE', pg_size_pretty(pg_total_relation_size('plain'));
SELECT 'plain dead tuples', n_dead_tup FROM pg_stat_user_tables WHERE relname = 'plain';
\timing on
VACUUM plain;
\timing off
SELECT 'plain size after VACUUM', pg_size_pretty(pg_total_relation_size('plain'));
CHECKPOINT;
SELECT pg_current_wal_lsn() AS lsn2 \gset
\timing on
DROP TABLE parted_p2026_11;
\timing off
SELECT pg_current_wal_lsn() AS lsn3 \gset
SELECT 'DROP wal' AS what, pg_size_pretty(pg_wal_lsn_diff(:'lsn3', :'lsn2'));
SELECT 'parted size after DROP', pg_size_pretty(pg_total_relation_size('parted_p2026_12'));
SELECT version();
DROP TABLE plain, parted;
