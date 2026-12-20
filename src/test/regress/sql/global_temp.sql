--
-- GLOBAL TEMP
--
CREATE SCHEMA global_temp_tests;
GRANT USAGE ON SCHEMA global_temp_tests TO PUBLIC;
SET search_path = global_temp_tests;
CREATE ROLE regress_global_temp_user;
GRANT CREATE ON SCHEMA global_temp_tests TO regress_global_temp_user;
GRANT CREATE ON DATABASE regression TO regress_global_temp_user;
SET ROLE regress_global_temp_user;

-- Test table creation
CREATE GLOBAL TEMP TABLE pg_temp.tmp1 (a int); -- fail
CREATE GLOBAL TEMP TABLE tmp1 (a int PRIMARY KEY, b text);
CREATE SCHEMA global_temp_xxx CREATE GLOBAL TEMP TABLE tmp2 (a int);
CREATE SCHEMA global_temp_yyy;
CREATE GLOBAL TEMP TABLE global_temp_yyy.tmp3 (a int);

\d tmp1
\dt+ global_temp_*.tmp*

-- Information schema
SELECT table_catalog, table_schema, table_name, table_type
  FROM information_schema.tables
 WHERE table_name ~ 'tmp' AND table_schema ~ 'global_temp'
 ORDER BY table_name;

-- Check pg_stat_activity
INSERT INTO global_temp_yyy.tmp3 VALUES (1);
SELECT global_temp_frozenxid, global_temp_minmxid -- not visible without privilege
  FROM pg_stat_activity
 WHERE pid = pg_backend_pid();

RESET ROLE;
GRANT pg_read_all_stats TO regress_global_temp_user;
SET ROLE regress_global_temp_user;

SELECT age(global_temp_frozenxid) - (SELECT max(age(t.relfrozenxid))
                               FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
                              WHERE c.relpersistence = 'g'
                                AND t.relfrozenxid != 0),
       age(global_temp_minmxid) - (SELECT max(age(t.relminmxid))
                             FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
                            WHERE c.relpersistence = 'g'
                              AND t.relminmxid != 0)
  FROM pg_stat_activity
 WHERE pid = pg_backend_pid();

DROP SCHEMA global_temp_xxx CASCADE;
DROP SCHEMA global_temp_yyy CASCADE;

-- Basic tests
INSERT INTO tmp1 VALUES (1, 'xxx');
SELECT * FROM tmp1;
\c
SET search_path = global_temp_tests;
SELECT * FROM tmp1;

-- Test pg_global_temp_relation_info() and pg_global_temp_relations()
\c
SET search_path = global_temp_tests;
SELECT * FROM pg_global_temp_relation_info('tmp1'::regclass);
SELECT * FROM pg_global_temp_relations();

SELECT * FROM tmp1;

SELECT c.relfilenode = c.oid,
       pg_relation_filenode('tmp1'::regclass) = c.relfilenode,
       t.relfilenode = c.relfilenode,
       t.reltablespace = c.reltablespace,
       t.relpages = c.relpages,
       t.reltuples = c.reltuples,
       t.relallvisible = c.relallvisible,
       t.relallfrozen = c.relallfrozen,
       age(t.relfrozenxid) <= age(c.relfrozenxid),
       age(t.relminmxid) <= age(c.relminmxid),
       t.has_data
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp1'::regclass;

SELECT c.relname,
       t.relfilenode = c.relfilenode,
       t.reltablespace = c.reltablespace,
       t.relpages = c.relpages,
       t.reltuples = c.reltuples,
       t.relallvisible = c.relallvisible,
       t.relallfrozen = c.relallfrozen,
       age(t.relfrozenxid) <= age(c.relfrozenxid),
       age(t.relminmxid) <= age(c.relminmxid),
       t.has_data
  FROM pg_global_temp_relations() t LEFT JOIN pg_class c ON c.oid = t.oid
 ORDER BY c.relname;

-- Basic test of has_data (rollback doesn't truncate storage)
SELECT has_data FROM pg_global_temp_relation_info('tmp1');
BEGIN;
INSERT INTO tmp1 VALUES (1);
SELECT has_data FROM pg_global_temp_relation_info('tmp1');
ROLLBACK;
SELECT has_data FROM pg_global_temp_relation_info('tmp1');

-- VACUUM truncating the table to zero size clears has_data (but the index
-- still has data)
DELETE FROM tmp1;
VACUUM tmp1;
SELECT c.relname, t.has_data
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid IN ('tmp1'::regclass, 'tmp1_pkey'::regclass)
 ORDER BY c.relname;

-- pg_global_temp_index_info() reports the effective state, even for an
-- index not yet opened in this session
\c
SET search_path = global_temp_tests;
SELECT * FROM pg_global_temp_index_info('tmp1_pkey');
SELECT * FROM pg_global_temp_index_info('pg_class_oid_index'); -- NULL

-- Test index
INSERT INTO tmp1 VALUES (1, 'xxx');
CREATE INDEX tmp1_b_idx ON tmp1(b);
SET enable_seqscan = off;
EXPLAIN (COSTS OFF)
SELECT * FROM tmp1 WHERE b = 'xxx';
SELECT * FROM tmp1 WHERE b = 'xxx';
RESET enable_seqscan;

-- Concurrent index build/reindex/drop not allowed
CREATE INDEX CONCURRENTLY tmp1_b_idx ON tmp1(b); -- fail
REINDEX INDEX CONCURRENTLY tmp1_pkey; -- fail
REINDEX TABLE CONCURRENTLY tmp1; -- fail
REINDEX SCHEMA CONCURRENTLY global_temp_tests; -- skips with a warning
DROP INDEX CONCURRENTLY tmp1_b_idx; -- fail

-- Test REINDEX -- relfilenode only changes locally
SELECT c.relfilenode AS global_relfilenode, t.relfilenode AS local_relfilenode
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp1_b_idx'::regclass \gset

REINDEX INDEX tmp1_b_idx;
SELECT CASE WHEN c.relfilenode = :global_relfilenode THEN 'unchanged' ELSE 'changed' END AS global_relfilenode,
       CASE WHEN t.relfilenode = :local_relfilenode THEN 'unchange' ELSE 'changed' END AS local_relfilenode
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp1_b_idx'::regclass;
DROP INDEX tmp1_b_idx;

-- Test ON COMMIT DELETE ROWS
CREATE GLOBAL TEMP TABLE tmp2 (a int) ON COMMIT DELETE ROWS;
BEGIN;
SELECT relfrozenxid = 0, relminmxid = 0 FROM pg_global_temp_relation_info('tmp2'::regclass);
INSERT INTO tmp2 VALUES (1);
SELECT relfrozenxid = 0, relminmxid = 0 FROM pg_global_temp_relation_info('tmp2'::regclass);
SELECT * FROM tmp2;
COMMIT;
SELECT * FROM tmp2;
SELECT relfrozenxid = 0, relminmxid = 0 FROM pg_global_temp_relation_info('tmp2'::regclass);

-- Repeat test in a new session
\c
SET search_path = global_temp_tests;
BEGIN;
INSERT INTO tmp2 VALUES (1);
SELECT * FROM tmp2;
COMMIT;
SELECT * FROM tmp2;
DROP TABLE tmp2;

-- ON COMMIT DROP not allowed
CREATE GLOBAL TEMP TABLE tmp2 (a int) ON COMMIT DROP; -- fail

-- Two-phase commit not allowed with global temp tables
BEGIN;
SELECT * FROM tmp1;
PREPARE TRANSACTION 'twophase'; -- fail

-- Test partitioned global temp table
CREATE GLOBAL TEMP TABLE tmp2 (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE tmp2_p1 PARTITION OF tmp2 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE tmp2_p2 (a int);
ALTER TABLE tmp2 ATTACH PARTITION tmp2_p2 FOR VALUES IN (2);

CREATE TEMP TABLE local_tmp PARTITION OF tmp2 FOR VALUES IN (3); -- fail
CREATE TEMP TABLE local_tmp (a int);
ALTER TABLE tmp2 ATTACH PARTITION local_tmp FOR VALUES IN (3); -- fail

CREATE TABLE perm PARTITION OF tmp2 FOR VALUES IN (3); -- fail
CREATE TABLE perm (a int);
ALTER TABLE tmp2 ATTACH PARTITION perm FOR VALUES IN (3); -- fail

INSERT INTO tmp2 VALUES (1), (2);
SELECT tableoid::regclass, * FROM tmp2 ORDER BY a;
\c
SET search_path = global_temp_tests;
SELECT tableoid::regclass, * FROM tmp2 ORDER BY a;
DROP TABLE tmp2, perm;

-- Test partitioned index validity
CREATE GLOBAL TEMP TABLE tmp2 (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE tmp2_p1 PARTITION OF tmp2 FOR VALUES IN (1);
CREATE INDEX tmp2_a_idx ON tmp2 (a);
SELECT c.relname, i.indisvalid AS global_valid, i.indisready AS global_ready,
       t.indisvalid AS local_valid, t.indisready AS local_ready
  FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
       LATERAL pg_global_temp_index_info(c.oid) t
 WHERE c.relname ~ 'tmp2(.*)_a_idx'
 ORDER BY c.relname;
\d tmp2
\d tmp2_a_idx

DROP INDEX tmp2_a_idx;
CREATE INDEX tmp2_a_idx ON ONLY tmp2 (a);
SELECT c.relname, i.indisvalid AS global_valid, i.indisready AS global_ready,
       t.indisvalid AS local_valid, t.indisready AS local_ready
  FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
       LATERAL pg_global_temp_index_info(c.oid) t
 WHERE c.relname ~ 'tmp2(.*)_a_idx'
 ORDER BY c.relname;
\d tmp2
\d tmp2_a_idx

CREATE INDEX tmp2_p1_a_idx ON tmp2_p1 (a);
ALTER INDEX tmp2_a_idx ATTACH PARTITION tmp2_p1_a_idx;
SELECT c.relname, i.indisvalid AS global_valid, i.indisready AS global_ready,
       t.indisvalid AS local_valid, t.indisready AS local_ready
  FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
       LATERAL pg_global_temp_index_info(c.oid) t
 WHERE c.relname ~ 'tmp2(.*)_a_idx'
 ORDER BY c.relname;
\d tmp2
\d tmp2_a_idx
\d tmp2_p1_a_idx
DROP TABLE tmp2;

-- ALTER TABLE with rewrite is not supported yet
CREATE GLOBAL TEMP TABLE tmp2 (a int);
INSERT INTO tmp2 VALUES (1);
ALTER TABLE tmp2 ALTER COLUMN a SET DATA TYPE numeric; -- fail
ALTER TABLE tmp2 ADD COLUMN b float8 DEFAULT random(); -- fail
ALTER TABLE tmp2 ADD COLUMN b int DEFAULT 0; -- OK, no rewrite
ALTER TABLE tmp2 ADD CONSTRAINT tmp2_a_check CHECK (a > 0); -- OK, no other sessions
ALTER TABLE tmp2 ALTER COLUMN a SET NOT NULL; -- OK, no other sessions
SELECT a, pg_typeof(a), b FROM tmp2;
CREATE UNIQUE INDEX tmp2_a_idx ON tmp2(a);
ALTER TABLE tmp2 ADD PRIMARY KEY USING INDEX tmp2_a_idx; -- OK, no other sessions
\d tmp2
DROP TABLE tmp2;

-- Domain constraints are validated against this session's data
CREATE DOMAIN gtt_dom AS int;
CREATE GLOBAL TEMP TABLE tmp2 (a gtt_dom);
INSERT INTO tmp2 VALUES (-1);
ALTER DOMAIN gtt_dom ADD CONSTRAINT gtt_dom_check CHECK (VALUE > 0); -- fail
DELETE FROM tmp2;
ALTER DOMAIN gtt_dom ADD CONSTRAINT gtt_dom_check CHECK (VALUE > 0);
DROP TABLE tmp2;
DROP DOMAIN gtt_dom;

-- Test foreign keys
CREATE TABLE perm_pk_rel (a int PRIMARY KEY);
CREATE TEMP TABLE temp_pk_rel (a int PRIMARY KEY);
CREATE GLOBAL TEMP TABLE gtemp_pk_rel (a int PRIMARY KEY);
CREATE TABLE tmp2 (a int REFERENCES gtemp_pk_rel); -- fail
CREATE TEMP TABLE tmp2 (a int REFERENCES gtemp_pk_rel); -- fail
CREATE GLOBAL TEMP TABLE tmp2 (a int REFERENCES perm_pk_rel); -- fail
CREATE GLOBAL TEMP TABLE tmp2 (a int REFERENCES temp_pk_rel); -- fail
CREATE GLOBAL TEMP TABLE tmp2 (a int REFERENCES gtemp_pk_rel);
INSERT INTO gtemp_pk_rel VALUES (1);
INSERT INTO tmp2 VALUES (1);
INSERT INTO tmp2 VALUES (2); -- fail
DELETE FROM gtemp_pk_rel WHERE a = 1; -- fail
ALTER TABLE tmp2 DROP CONSTRAINT tmp2_a_fkey;
ALTER TABLE tmp2 ADD FOREIGN KEY (a) REFERENCES gtemp_pk_rel ON DELETE CASCADE;
DELETE FROM gtemp_pk_rel WHERE a = 1;
SELECT * FROM tmp2;
DROP TABLE perm_pk_rel, temp_pk_rel, tmp2;

-- ALTER TABLE ... SET TABLESPACE is not supported yet
CREATE GLOBAL TEMP TABLE tmp2 (a int);
ALTER TABLE tmp2 SET TABLESPACE regress_tblspace; -- fail
ALTER INDEX tmp1_pkey SET TABLESPACE regress_tblspace; -- fail
REINDEX (TABLESPACE regress_tblspace) TABLE tmp2; -- fail
DROP TABLE tmp2;

-- Test dependency on tablespace
SET allow_in_place_tablespaces = true;
CREATE TABLESPACE regress_temp_test_tablespace LOCATION '';
CREATE GLOBAL TEMP TABLE tmp2 (a int) TABLESPACE regress_temp_test_tablespace;
\c
SET search_path = global_temp_tests;
DROP TABLESPACE regress_temp_test_tablespace; -- fail
DROP TABLE tmp2;
DROP TABLESPACE regress_temp_test_tablespace;

-- TRUNCATE is not supported yet
TRUNCATE tmp1; -- fail

-- REPACK, CLUSTER and VACUUM FULL are not supported yet
REPACK tmp1; -- fail
CLUSTER tmp1 USING tmp1_pkey; -- fail
VACUUM FULL tmp1; -- skipped with a warning
VACUUM (FULL, ANALYZE) tmp1; -- skips the VACUUM FULL, but analyzes

-- Global temporary sequences, and serial and identity columns are not
-- supported yet
CREATE GLOBAL TEMP SEQUENCE tmp_seq; -- fail
CREATE GLOBAL TEMP TABLE tmp2 (a serial); -- fail
CREATE GLOBAL TEMP TABLE tmp2 (a int GENERATED ALWAYS AS IDENTITY); -- fail
CREATE GLOBAL TEMP TABLE tmp2 (a int);
ALTER TABLE tmp2 ALTER COLUMN a ADD GENERATED ALWAYS AS IDENTITY; -- fail
ALTER TABLE tmp2 ADD COLUMN b serial; -- fail
DROP TABLE tmp2;

-- Test subtransaction rollback of DROP
\c
SET search_path = global_temp_tests;
BEGIN;
SELECT count(*) FROM tmp1;
SAVEPOINT sp;
DROP TABLE tmp1;
ROLLBACK TO sp;
INSERT INTO tmp1 VALUES (1, 'xxx');
COMMIT;

-- Re-check pg_global_temp_relations()
SELECT c.relname,
       t.relfilenode = c.relfilenode,
       t.reltablespace = c.reltablespace,
       t.has_data
  FROM pg_global_temp_relations() t LEFT JOIN pg_class c ON c.oid = t.oid
 WHERE c.relname !~ 'pg_toast_'
 ORDER BY c.relname;

-- Test view creation
CREATE VIEW v AS SELECT * FROM tmp1;
SELECT * FROM v;
DROP VIEW v;

CREATE TEMP VIEW v AS SELECT * FROM tmp1;
SELECT * FROM v;
DROP VIEW v;

CREATE GLOBAL TEMP VIEW v AS SELECT * FROM tmp1; -- fail

-- Test stats updates applied by CREATE INDEX, ANALYZE, and VACUUM
CREATE GLOBAL TEMP TABLE tmp2 (a int);
INSERT INTO tmp2 SELECT * FROM generate_series(1, 100);
SELECT c.oid::regclass,
       c.relpages AS global_relpages, c.reltuples AS global_reltuples,
       CASE WHEN t.relpages = 0 THEN 'zero' ELSE 'non-zero' END AS local_relpages,
       t.reltuples AS local_reltuples
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp2'::regclass;

CREATE INDEX tmp2_a_idx ON tmp2(a);
SELECT c.oid::regclass,
       c.relpages AS global_relpages, c.reltuples AS global_reltuples,
       CASE WHEN t.relpages = 0 THEN 'zero' ELSE 'non-zero' END AS local_relpages,
       t.reltuples AS local_reltuples
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp2'::regclass OR c.oid = 'tmp2_a_idx'::regclass
 ORDER BY 1;

INSERT INTO tmp2 SELECT * FROM generate_series(101, 300);
ANALYZE tmp2;
SELECT c.oid::regclass,
       c.relpages AS global_relpages, c.reltuples AS global_reltuples,
       CASE WHEN t.relpages = 0 THEN 'zero' ELSE 'non-zero' END AS local_relpages,
       t.reltuples AS local_reltuples
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp2'::regclass OR c.oid = 'tmp2_a_idx'::regclass
 ORDER BY 1;

DELETE FROM tmp2 WHERE a % 2 = 0;
VACUUM ANALYZE tmp2;
SELECT c.oid::regclass,
       c.relpages AS global_relpages, c.reltuples AS global_reltuples,
       CASE WHEN t.relpages = 0 THEN 'zero' ELSE 'non-zero' END AS local_relpages,
       t.reltuples AS local_reltuples
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp2'::regclass OR c.oid = 'tmp2_a_idx'::regclass
 ORDER BY 1;

-- Test stats usage
CREATE FUNCTION row_estimate(query text) RETURNS int
LANGUAGE plpgsql AS
$$
DECLARE
  line text;
BEGIN
  FOR line IN EXECUTE FORMAT('EXPLAIN %s', query)
  LOOP
    RETURN (regexp_match(line, 'rows=(\d*)'))[1]::int;
  END LOOP;
END;
$$;

SELECT row_estimate('SELECT * FROM tmp2');

-- Test in-place stats update (non-transactional)
DROP TABLE tmp2;
CREATE GLOBAL TEMP TABLE tmp2 (a int);
INSERT INTO tmp2 VALUES (0);
SELECT reltuples FROM pg_global_temp_relation_info('tmp2'::regclass);
SELECT row_estimate('SELECT * FROM tmp2');

BEGIN;
INSERT INTO tmp2 SELECT * FROM generate_series(1, 100);
ANALYZE tmp2;
SELECT reltuples FROM pg_global_temp_relation_info('tmp2'::regclass);
SELECT row_estimate('SELECT * FROM tmp2');
ROLLBACK;

SELECT reltuples FROM pg_global_temp_relation_info('tmp2'::regclass);
SELECT row_estimate('SELECT * FROM tmp2');

-- Test in-place stats update after regular update (transactional)
BEGIN;
DISCARD GLOBAL TEMP;
INSERT INTO tmp2 SELECT * FROM generate_series(1, 50);
ANALYZE tmp2;
SELECT reltuples FROM pg_global_temp_relation_info('tmp2'::regclass);
SELECT row_estimate('SELECT * FROM tmp2');
ROLLBACK;

SELECT reltuples FROM pg_global_temp_relation_info('tmp2'::regclass);
SELECT row_estimate('SELECT * FROM tmp2');

-- Test manually updating stats
SELECT pg_clear_relation_stats('global_temp_tests', 'tmp2');
SELECT oid::regclass, relpages, reltuples, relallvisible, relallfrozen
  FROM pg_class WHERE oid = 'tmp2'::regclass;
SELECT oid::regclass, t.relpages, t.reltuples, t.relallvisible, t.relallfrozen
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp2'::regclass;

SELECT pg_restore_relation_stats(
  'schemaname', 'global_temp_tests',
  'relname', 'tmp2',
  'relpages', 5,
  'reltuples', 150::real,
  'relallvisible', 10,
  'relallfrozen', 20);
SELECT oid::regclass, relpages, reltuples, relallvisible, relallfrozen
  FROM pg_class WHERE oid = 'tmp2'::regclass;
SELECT oid::regclass, t.relpages, t.reltuples, t.relallvisible, t.relallfrozen
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'tmp2'::regclass;

DROP TABLE tmp2;

-- Test global_temp_frozenxid/global_temp_minmxid updates.  These are lowered
-- immediately when a relation acquires data (and not raised again by a
-- rollback), but only advanced on commit.
\c
SET search_path = global_temp_tests;
SELECT global_temp_frozenxid IS NULL, global_temp_minmxid IS NULL FROM pg_stat_activity WHERE pid = pg_backend_pid();

BEGIN;
CREATE GLOBAL TEMP TABLE tmp2 (a int);
INSERT INTO tmp2 VALUES (1);
SELECT global_temp_frozenxid IS NULL, global_temp_minmxid IS NULL FROM pg_stat_activity WHERE pid = pg_backend_pid();
ROLLBACK;
SELECT global_temp_frozenxid IS NULL, global_temp_minmxid IS NULL FROM pg_stat_activity WHERE pid = pg_backend_pid();

BEGIN;
SAVEPOINT sp;
CREATE GLOBAL TEMP TABLE tmp2 (a int);
INSERT INTO tmp2 VALUES (1);
SELECT global_temp_frozenxid IS NULL, global_temp_minmxid IS NULL FROM pg_stat_activity WHERE pid = pg_backend_pid();
ROLLBACK TO sp;
SELECT global_temp_frozenxid IS NULL, global_temp_minmxid IS NULL FROM pg_stat_activity WHERE pid = pg_backend_pid();
COMMIT;
SELECT global_temp_frozenxid IS NULL, global_temp_minmxid IS NULL FROM pg_stat_activity WHERE pid = pg_backend_pid();

CREATE GLOBAL TEMP TABLE tmp2 (a int);
INSERT INTO tmp2 VALUES (1);
SELECT age(global_temp_frozenxid) - (SELECT max(age(t.relfrozenxid))
                               FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
                              WHERE c.relpersistence = 'g'
                                AND t.relfrozenxid != 0),
       age(global_temp_minmxid) - (SELECT max(age(t.relminmxid))
                             FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
                            WHERE c.relpersistence = 'g'
                              AND t.relminmxid != 0)
  FROM pg_stat_activity
 WHERE pid = pg_backend_pid();

BEGIN;
SAVEPOINT sp;
DROP TABLE tmp2;
ROLLBACK TO SAVEPOINT sp;
COMMIT;

SELECT age(global_temp_frozenxid) - (SELECT max(age(t.relfrozenxid))
                               FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
                              WHERE c.relpersistence = 'g'
                                AND t.relfrozenxid != 0),
       age(global_temp_minmxid) - (SELECT max(age(t.relminmxid))
                             FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
                            WHERE c.relpersistence = 'g'
                              AND t.relminmxid != 0)
  FROM pg_stat_activity
 WHERE pid = pg_backend_pid();

DROP TABLE tmp2;

-- Column and extended stats are not supported yet: ANALYZE skips them, and
-- they cannot be set manually
CREATE GLOBAL TEMP TABLE tmp2 (a int, b int, c int);
INSERT INTO tmp2
  SELECT x, floor(sqrt(x)), floor(sqrt(x)) + 100 FROM generate_series(36, 99) x;
CREATE STATISTICS tmp2_stats ON b, c FROM tmp2;
ANALYZE tmp2;
SELECT count(*) FROM pg_statistic WHERE starelid = 'tmp2'::regclass;
SELECT count(*) FROM pg_statistic_ext s JOIN pg_statistic_ext_data d ON d.stxoid = s.oid
 WHERE s.stxname = 'tmp2_stats';
SELECT reltuples FROM pg_global_temp_relation_info('tmp2'::regclass);

SELECT pg_restore_attribute_stats(
  'schemaname', 'global_temp_tests',
  'relname', 'tmp2',
  'attname', 'a',
  'inherited', false,
  'null_frac', 0.5::real); -- fail
SELECT pg_clear_attribute_stats('global_temp_tests', 'tmp2', 'a', false); -- fail
SELECT pg_clear_extended_stats('global_temp_tests', 'tmp2',
                               'global_temp_tests', 'tmp2_stats', false); -- fail

-- ANALYZE of a permanent table does not sample global temporary children
CREATE TABLE perm_parent (a int);
CREATE GLOBAL TEMP TABLE tmp3 () INHERITS (perm_parent);
INSERT INTO perm_parent SELECT generate_series(1, 10);
INSERT INTO tmp3 SELECT generate_series(1, 100);
ANALYZE perm_parent;
SELECT count(*) FROM pg_stats WHERE tablename = 'perm_parent' AND inherited;
SELECT max(x) FROM (SELECT unnest(histogram_bounds::text::int[]) x FROM pg_stats
                     WHERE tablename = 'perm_parent' AND inherited) s;
DROP TABLE perm_parent CASCADE;

DROP TABLE tmp2;

-- Test DISCARD GLOBAL TEMP
\c
SET search_path = global_temp_tests;
INSERT INTO tmp1 VALUES (1, 'xxx'), (10, 'yyy');
SELECT * FROM tmp1;
CREATE GLOBAL TEMP TABLE tmp2 (a int PRIMARY KEY, b text) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE tmp2_p1 PARTITION OF tmp2 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE tmp2_p2 PARTITION OF tmp2 FOR VALUES IN (2);
INSERT INTO tmp2 VALUES (1, 'Row 1'), (2, 'Row 2');
SELECT tableoid::regclass, * FROM tmp2;

DISCARD GLOBAL TEMP;
SELECT global_temp_frozenxid, global_temp_minmxid
  FROM pg_stat_activity
 WHERE pid = pg_backend_pid();
SELECT oid::regclass, has_data FROM pg_global_temp_relations();
SELECT relname, pg_relation_size(oid)
  FROM pg_class
 WHERE (relname ~ 'tmp1' OR relname ~ 'tmp2' OR relname ~ 'pg_temp_')
   AND relpersistence = 'g' AND relkind IN ('r', 'p')
 ORDER BY relname;

-- Relfilenodes should revert back to their defaults after reopening
SELECT * FROM tmp1;
SELECT * FROM tmp2;
SELECT c.relname,
       t.relfilenode = c.relfilenode,
       t.reltablespace = c.reltablespace,
       t.has_data
  FROM pg_global_temp_relations() t LEFT JOIN pg_class c ON c.oid = t.oid
 WHERE c.relname ~ 'tmp1' OR c.relname ~ 'tmp2'
 ORDER BY c.relname;

-- Reopening in same transaction should give new relfilenodes
INSERT INTO tmp1 VALUES (1, 'xxx'), (10, 'yyy');
BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM tmp1;
INSERT INTO tmp1 VALUES (1, 'xxx'), (10, 'yyy');
COMMIT;
SELECT * FROM tmp1;

SELECT c.relname,
       t.relfilenode = c.relfilenode,
       t.reltablespace = c.reltablespace,
       t.has_data
  FROM pg_global_temp_relations() t LEFT JOIN pg_class c ON c.oid = t.oid
 WHERE c.relname ~ 'tmp1' OR c.relname ~ 'tmp2'
 ORDER BY c.relname;

-- Test rollback of DISCARD GLOBAL TEMP
BEGIN;
DISCARD GLOBAL TEMP;
ROLLBACK;
SELECT * FROM tmp1;

BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM tmp1;
ROLLBACK;
SELECT * FROM tmp1;

BEGIN;
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
SELECT * FROM tmp1;
ROLLBACK TO sp;
SELECT * FROM tmp1;
COMMIT;
SELECT * FROM tmp1;
