--
-- GLOBAL TEMP
--
-- Each section below creates the objects it needs and drops them at the end,
-- so that sections do not depend on one another.  Tests that need more than
-- one session are in src/test/isolation/specs/global-temp*.spec.
--

CREATE ROLE regress_global_temp_user;
CREATE SCHEMA global_temp_tests AUTHORIZATION regress_global_temp_user;
GRANT USAGE ON SCHEMA global_temp_tests TO PUBLIC;
SET search_path = global_temp_tests;
GRANT CREATE ON DATABASE regression TO regress_global_temp_user;
SET allow_in_place_tablespaces = true;
CREATE TABLESPACE regress_global_temp_tblspc LOCATION '';
GRANT CREATE ON TABLESPACE regress_global_temp_tblspc TO regress_global_temp_user;
RESET allow_in_place_tablespaces;

-- Helper functions, used throughout

-- Session-local state of global temporary relations: whether they have been
-- initialized in this session, whether they have data, and whether they are
-- using their default relfilenode (from pg_class) or a new one
CREATE FUNCTION gtt_state(VARIADIC rels regclass[])
RETURNS TABLE (rel regclass, initialized bool, has_data bool, relfilenode text)
LANGUAGE sql AS
$$
  SELECT c.oid::regclass, t.relfilenode IS NOT NULL, t.has_data,
         CASE WHEN t.relfilenode IS NULL THEN NULL
              WHEN t.relfilenode = c.relfilenode THEN 'default'
              ELSE 'new' END
    FROM unnest(rels) WITH ORDINALITY u(r, n)
         JOIN pg_class c ON c.oid = u.r
         LEFT JOIN LATERAL pg_global_temp_relation_info(c.oid) t ON true
   ORDER BY u.n
$$;

-- Global (pg_class) and session-local relation stats
CREATE FUNCTION gtt_stats(VARIADIC rels regclass[])
RETURNS TABLE (rel regclass,
               global_relpages int, global_reltuples real,
               local_relpages text, local_reltuples real)
LANGUAGE sql AS
$$
  SELECT c.oid::regclass, c.relpages, c.reltuples,
         CASE WHEN t.relpages > 0 THEN 'non-zero' ELSE t.relpages::text END,
         t.reltuples
    FROM unnest(rels) WITH ORDINALITY u(r, n)
         JOIN pg_class c ON c.oid = u.r
         LEFT JOIN LATERAL pg_global_temp_relation_info(c.oid) t ON true
   ORDER BY u.n
$$;

-- Planner's row estimate for a query
CREATE FUNCTION row_estimate(query text) RETURNS int
LANGUAGE plpgsql AS
$$
DECLARE
  line text;
BEGIN
  FOR line IN EXECUTE format('EXPLAIN %s', query)
  LOOP
    RETURN (regexp_match(line, 'rows=(\d*)'))[1]::int;
  END LOOP;
END;
$$;

-- This session's advertised global temp frozen XIDs, relative to the oldest
-- values over its global temporary relations (should both be 0)
CREATE FUNCTION frozen_xids_check(OUT xid_diff int, OUT mxid_diff int)
LANGUAGE sql AS
$$
  SELECT age(a.global_temp_frozenxid) -
           (SELECT max(age(t.relfrozenxid))
              FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
             WHERE c.relpersistence = 'g' AND t.relfrozenxid != 0),
         mxid_age(a.global_temp_minmxid) -
           (SELECT max(mxid_age(t.relminmxid))
              FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
             WHERE c.relpersistence = 'g' AND t.relminmxid != 0)
    FROM pg_stat_activity a
   WHERE a.pid = pg_backend_pid()
$$;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA global_temp_tests TO PUBLIC;
SET ROLE regress_global_temp_user;

--
-- Creating global temporary tables
--

-- Valid syntax variants
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
CREATE GLOBAL TEMPORARY TABLE gtt2 (a int) ON COMMIT PRESERVE ROWS;
CREATE GLOBAL TEMP TABLE gtt3 (a int) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt4 (LIKE gtt1 INCLUDING ALL);
CREATE GLOBAL TEMP TABLE gtt5 (a int) WITH (fillfactor = 50);
CREATE GLOBAL TEMP TABLE gtt6 AS SELECT 1 AS a;
SELECT 1 AS a INTO GLOBAL TEMP gtt7;
SELECT 1 AS a INTO GLOBAL TEMPORARY TABLE gtt8;
CREATE SCHEMA global_temp_xxx CREATE GLOBAL TEMP TABLE gtt9 (a int);

-- All the relations (including indexes and TOAST relations) are global
-- temporary
SELECT regexp_replace(c.relname, '^pg_toast_\d+', 'pg_toast_NNN') AS relname,
       c.relkind, c.relpersistence, c.reloncommit,
       c.relfilenode = c.oid AS default_relfilenode
  FROM pg_class c
 WHERE c.relnamespace IN ('global_temp_tests'::regnamespace,
                          'global_temp_xxx'::regnamespace)
    OR c.oid IN (SELECT reltoastrelid FROM pg_class
                  WHERE relname = 'gtt1'
                    AND relnamespace = 'global_temp_tests'::regnamespace)
 ORDER BY 1;
-- They are initialized in the session that created them, but not in other
-- sessions
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt2', 'gtt6');
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
-- (Here and below, ignore the global temporary system catalogs, which are
-- initialized in any session that looks up statistics for a global
-- temporary relation)
SELECT * FROM pg_global_temp_relations() WHERE oid >= 16384;

\d gtt1
\d+ gtt3
\dt+ global_temp_*.gtt*

SELECT table_schema, table_name, table_type
  FROM information_schema.tables
 WHERE table_schema IN ('global_temp_tests', 'global_temp_xxx')
 ORDER BY table_name;

DROP TABLE gtt1, gtt2, gtt3, gtt4, gtt5, gtt6, gtt7, gtt8;
DROP SCHEMA global_temp_xxx CASCADE;

-- Invalid cases
CREATE GLOBAL TEMP TABLE pg_temp.gtt1 (a int); -- fail
CREATE GLOBAL TEMP TABLE gtt1 (a int) ON COMMIT DROP; -- fail
CREATE TEMP TABLE global_temp_tests.lt1 (a int); -- fail
CREATE GLOBAL TEMP VIEW gtt_view AS SELECT 1; -- fail
CREATE GLOBAL TEMP SEQUENCE pg_temp.gtt_seq; -- fail

--
-- Data is session-local
--
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
INSERT INTO gtt1 VALUES (1, 'one'), (2, 'two');
COPY gtt1 FROM stdin;
3	three
\.
-- TOAST values
INSERT INTO gtt1 SELECT 4, string_agg(md5(x::text), '') FROM generate_series(1, 500) x;
SELECT a, length(b) FROM gtt1 ORDER BY a;
UPDATE gtt1 SET b = b || 'x' WHERE a = 4;
SELECT a, length(b) FROM gtt1 ORDER BY a;

-- Storage is session-local too
SELECT pg_relation_size('gtt1') > 0 AS has_size,
       pg_total_relation_size('gtt1') > pg_relation_size('gtt1') AS has_extra,
       pg_relation_filepath('gtt1') ~ '^base/\d+/t\d+_\d+$' AS local_path,
       pg_relation_filenode('gtt1') = (SELECT relfilenode
                                         FROM pg_global_temp_relation_info('gtt1')) AS local_filenode;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');

-- A new session starts with an empty table
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT pg_relation_size('gtt1');
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey'); -- initialized (but not its index)
SELECT * FROM gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
INSERT INTO gtt1 VALUES (1, 'new one');
SELECT * FROM gtt1;
DROP TABLE gtt1;

-- Global temporary tables are never scanned in parallel, and a parallel
-- worker can open a relation, but not initialize it.  Functions that return
-- the size of a relation are parallel restricted, since they need its storage.
CREATE GLOBAL TEMP TABLE gtt1 (a int);
CREATE TABLE perm1 (a int);
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SET debug_parallel_query = on;
EXPLAIN (COSTS OFF) SELECT * FROM perm1;
EXPLAIN (COSTS OFF) SELECT * FROM gtt1;
EXPLAIN (COSTS OFF) SELECT pg_relation_is_updatable('gtt1', false);
SELECT pg_relation_is_updatable('gtt1', false);
EXPLAIN (COSTS OFF) SELECT pg_table_size('gtt1');
RESET debug_parallel_query;
SELECT * FROM gtt_state('gtt1');
DROP TABLE gtt1, perm1;

--
-- Session-local storage and has_data tracking
--
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY);
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;

-- Initialization in a transaction that rolls back is undone, but the table
-- is reinitialized on next use
BEGIN;
SELECT * FROM gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
ROLLBACK;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT * FROM gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey'); -- index storage is never empty

-- Likewise for a subtransaction
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
BEGIN;
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (1);
SELECT * FROM gtt_state('gtt1');
ROLLBACK TO sp;
SELECT * FROM gtt_state('gtt1');
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (1);
RELEASE sp;
SELECT * FROM gtt_state('gtt1');
COMMIT;
SELECT * FROM gtt_state('gtt1');
SELECT * FROM gtt1;

-- Rolling back an insert doesn't truncate the storage, so has_data remains
-- set
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt1;
BEGIN;
INSERT INTO gtt1 VALUES (1);
ROLLBACK;
SELECT * FROM gtt_state('gtt1');
SELECT * FROM gtt1;

-- VACUUM truncating the table to zero size clears it
VACUUM gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
INSERT INTO gtt1 VALUES (1);
DELETE FROM gtt1;
SELECT * FROM gtt_state('gtt1');
VACUUM gtt1;
SELECT * FROM gtt_state('gtt1');

-- Data inserted in a released subtransaction is kept if the outer
-- transaction commits
BEGIN;
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (2);
RELEASE sp;
COMMIT;
SELECT * FROM gtt_state('gtt1');
SELECT * FROM gtt1;
DROP TABLE gtt1;

--
-- An index first opened after its table lasts for as long as the table's
-- storage.  If the index was instead reinitialized after a rollback, it would
-- be marked as invalid, since the table is no longer empty (it contains dead
-- tuples), and uniqueness would not be enforced.
--
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text STORAGE EXTERNAL);
CREATE GLOBAL TEMP TABLE gtt2 (a int REFERENCES gtt1);

-- Table opened in an earlier transaction, index opened in a transaction that
-- rolls back
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT pg_relation_size('gtt1'); -- opens the table, but not the index
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
BEGIN;
INSERT INTO gtt1 VALUES (1, repeat('x', 10000));
ROLLBACK;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT * FROM pg_global_temp_index_info('gtt1_pkey');
INSERT INTO gtt1 VALUES (1, repeat('y', 10000));
INSERT INTO gtt1 VALUES (1, 'z'); -- fail
INSERT INTO gtt1 VALUES (1, 'z') ON CONFLICT (a) DO NOTHING;
INSERT INTO gtt2 VALUES (1);
SELECT a, length(b), left(b, 1) FROM gtt1;

-- Likewise for an exception block
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
CREATE FUNCTION gtt1_insert(x int) RETURNS text LANGUAGE plpgsql AS
$$
DECLARE
  r gtt1%ROWTYPE;
BEGIN
  r.a := x;
  INSERT INTO gtt1 SELECT r.*;
  IF x < 0 THEN
    RAISE EXCEPTION 'negative';
  END IF;
  RETURN 'inserted';
EXCEPTION WHEN raise_exception OR unique_violation THEN
  RETURN SQLERRM;
END
$$;
SELECT gtt1_insert(-1);
SELECT gtt1_insert(1);
SELECT gtt1_insert(1);
SELECT gtt1_insert(-1);
SELECT gtt1_insert(-1);
SELECT * FROM gtt1;
DROP FUNCTION gtt1_insert;

-- Table opened in an outer (sub)transaction
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
BEGIN;
SAVEPOINT sp1;
SELECT pg_relation_size('gtt1');
SAVEPOINT sp2;
SAVEPOINT sp3;
INSERT INTO gtt1 VALUES (1);
RELEASE sp3;
ROLLBACK TO sp2;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT * FROM pg_global_temp_index_info('gtt1_pkey');
INSERT INTO gtt1 VALUES (1);
SAVEPOINT sp3;
INSERT INTO gtt1 VALUES (1); -- fail
ROLLBACK TO sp1; -- undoes initialization of both the table and the index
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
INSERT INTO gtt1 VALUES (1);
COMMIT;
INSERT INTO gtt1 VALUES (1); -- fail
SELECT * FROM gtt1;

-- Table reopened after DISCARD in the same transaction
BEGIN;
DISCARD GLOBAL TEMP;
SELECT pg_relation_size('gtt1');
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (2);
ROLLBACK TO sp;
SELECT * FROM pg_global_temp_index_info('gtt1_pkey');
INSERT INTO gtt1 VALUES (2);
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (2); -- fail
ROLLBACK TO sp;
SET LOCAL enable_seqscan = off;
SET LOCAL enable_bitmapscan = off;
SELECT * FROM gtt1 WHERE a = 2;
ROLLBACK;
INSERT INTO gtt1 VALUES (1); -- fail
SELECT * FROM gtt1;

-- Index opened before its table.  If a rollback deletes the table's storage,
-- it must also delete the index's storage, which might contain entries that
-- would otherwise point to unrelated rows added to the table later.
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT pg_relation_size('gtt1_pkey') > 0 AS index_opened;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
BEGIN;
INSERT INTO gtt1 VALUES (1), (2), (3);
ROLLBACK;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
INSERT INTO gtt1 VALUES (4);
INSERT INTO gtt1 VALUES (2);
INSERT INTO gtt1 VALUES (2); -- fail
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT a FROM gtt1 WHERE a = 1;
SELECT a FROM gtt1 WHERE a > 0;

-- Likewise in subtransactions, after DISCARD
BEGIN;
DISCARD GLOBAL TEMP;
SELECT pg_relation_size('gtt1_pkey') > 0 AS index_opened;
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (1), (2), (3);
ROLLBACK TO sp;
INSERT INTO gtt1 VALUES (5), (3);
SELECT a FROM gtt1 WHERE a > 0;
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (3); -- fail
ROLLBACK TO sp;
COMMIT;
SELECT a FROM gtt1 WHERE a > 0;
DROP TABLE gtt2, gtt1;

-- Partitioned table (which has no storage) first opened in a transaction that
-- rolls back
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1);
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
BEGIN;
INSERT INTO gtt1 VALUES (1);
ROLLBACK;
INSERT INTO gtt1 VALUES (1);
ANALYZE gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_p1', 'gtt1_p1_pkey');
DROP TABLE gtt1;

-- Using many global temporary tables in one transaction or subtransaction
-- (more than the end-of-transaction lists can hold)
DO $$
BEGIN
  FOR i IN 1..40 LOOP
    EXECUTE format('CREATE GLOBAL TEMP TABLE gtt_many_%s (a int)', i);
  END LOOP;
END
$$;
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
CREATE FUNCTION gtt_many_insert() RETURNS void
LANGUAGE plpgsql AS
$$
BEGIN
  FOR i IN 1..40 LOOP
    EXECUTE format('INSERT INTO gtt_many_%s VALUES (%s)', i, i);
  END LOOP;
END
$$;
CREATE FUNCTION gtt_many_count(OUT initialized int, OUT has_data int, OUT nrows int)
LANGUAGE plpgsql AS
$$
DECLARE
  n int;
BEGIN
  initialized := 0;
  has_data := 0;
  nrows := 0;
  FOR i IN 1..40 LOOP
    IF (SELECT t.relfilenode IS NOT NULL
          FROM pg_global_temp_relation_info(format('gtt_many_%s', i)::regclass) t) THEN
      initialized := initialized + 1;
    END IF;
    IF (SELECT t.has_data
          FROM pg_global_temp_relation_info(format('gtt_many_%s', i)::regclass) t) THEN
      has_data := has_data + 1;
    END IF;
  END LOOP;
  -- Note: counting rows initializes the tables
  FOR i IN 1..40 LOOP
    EXECUTE format('SELECT count(*) FROM gtt_many_%s', i) INTO n;
    nrows := nrows + n;
  END LOOP;
END
$$;
BEGIN;
SELECT gtt_many_insert();
ROLLBACK;
SELECT * FROM gtt_many_count();
DISCARD GLOBAL TEMP;
BEGIN;
SAVEPOINT sp;
SELECT gtt_many_insert();
ROLLBACK TO sp;
SAVEPOINT sp;
SELECT gtt_many_insert();
RELEASE sp;
COMMIT;
SELECT * FROM gtt_many_count();
BEGIN;
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
ROLLBACK TO sp;
COMMIT;
SELECT * FROM gtt_many_count();
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_many_count();
DROP FUNCTION gtt_many_insert(), gtt_many_count();
DO $$
BEGIN
  FOR i IN 1..40 LOOP
    EXECUTE format('DROP TABLE gtt_many_%s', i);
  END LOOP;
END
$$;

--
-- Transactional CREATE and DROP
--
BEGIN;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY);
INSERT INTO gtt1 VALUES (1);
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
ROLLBACK;
SELECT * FROM pg_global_temp_relations() WHERE oid >= 16384;

BEGIN;
SAVEPOINT sp;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY);
INSERT INTO gtt1 VALUES (1);
ROLLBACK TO sp;
SELECT * FROM pg_global_temp_relations() WHERE oid >= 16384;
SAVEPOINT sp;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY);
INSERT INTO gtt1 VALUES (1);
RELEASE sp;
COMMIT;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT * FROM gtt1;

-- DROP rolled back keeps the data
BEGIN;
DROP TABLE gtt1;
SELECT count(*) FROM pg_global_temp_relations() WHERE oid >= 16384;
ROLLBACK;
SELECT * FROM gtt1;

BEGIN;
SAVEPOINT sp;
DROP TABLE gtt1;
ROLLBACK TO sp;
INSERT INTO gtt1 VALUES (2);
SAVEPOINT sp;
DROP TABLE gtt1;
RELEASE sp;
ROLLBACK;
SELECT * FROM gtt1;

-- DROP really drops
BEGIN;
SAVEPOINT sp;
DROP TABLE gtt1;
RELEASE sp;
COMMIT;
SELECT * FROM pg_global_temp_relations() WHERE oid >= 16384;

-- CREATE and DROP in the same (sub)transaction
BEGIN;
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 VALUES (1);
SAVEPOINT sp;
DROP TABLE gtt1;
ROLLBACK TO sp;
SELECT * FROM gtt1;
DROP TABLE gtt1;
COMMIT;
SELECT * FROM pg_global_temp_relations() WHERE oid >= 16384;

-- Session-local info is not available for relations dropped in the current
-- transaction
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY);
INSERT INTO gtt1 VALUES (1);
BEGIN;
DROP TABLE gtt1;
SELECT * FROM pg_global_temp_relations() WHERE oid >= 16384;
ROLLBACK;
BEGIN;
CREATE TEMP TABLE oids AS
  SELECT 'gtt1'::regclass::oid AS tbl, 'gtt1_pkey'::regclass::oid AS idx;
DROP TABLE gtt1;
SELECT t.* FROM oids, pg_global_temp_relation_info(tbl) t;
SELECT t.* FROM oids, pg_global_temp_index_info(idx) t;
ROLLBACK;
DROP TABLE gtt1;

--
-- ON COMMIT DELETE ROWS
--
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt2 (a int) ON COMMIT PRESERVE ROWS;
BEGIN;
INSERT INTO gtt1 SELECT x, repeat(md5(x::text), 100) FROM generate_series(1, 10) x;
INSERT INTO gtt2 VALUES (1);
SELECT count(*) FROM gtt1;
COMMIT;
SELECT count(*) FROM gtt1;
SELECT count(*) FROM gtt2;
-- (the table is truncated, so it no longer has data, but an index is never
-- empty, because it has a metapage)
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');

-- rows inserted outside a transaction block are also deleted
INSERT INTO gtt1 VALUES (1, 'x');
SELECT count(*) FROM gtt1;

-- rollback, and subtransactions
BEGIN;
INSERT INTO gtt1 VALUES (1, 'x');
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (2, 'y');
ROLLBACK TO sp;
SELECT * FROM gtt1;
ROLLBACK;
SELECT * FROM gtt1;

BEGIN;
SAVEPOINT sp;
INSERT INTO gtt1 VALUES (1, 'x');
RELEASE sp;
SELECT * FROM gtt1;
COMMIT;
SELECT * FROM gtt1;

-- index still works after truncation
BEGIN;
INSERT INTO gtt1 VALUES (1, 'x');
INSERT INTO gtt1 VALUES (1, 'x'); -- fail
ROLLBACK;

-- the action applies to the table in a new session too
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
BEGIN;
INSERT INTO gtt1 VALUES (1, 'x');
SELECT * FROM gtt1;
COMMIT;
SELECT * FROM gtt1;

-- and after DISCARD (which forgets the ON COMMIT action) in the same
-- transaction
BEGIN;
INSERT INTO gtt1 VALUES (1, 'x');
DISCARD GLOBAL TEMP;
INSERT INTO gtt1 VALUES (2, 'y');
COMMIT;
SELECT * FROM gtt1;

-- no relfrozenxid or relminmxid while empty
SELECT relfrozenxid = 0 AS no_xid, relminmxid = 0 AS no_mxid
  FROM pg_global_temp_relation_info('gtt1');
BEGIN;
INSERT INTO gtt1 VALUES (1, 'x');
SELECT relfrozenxid = 0 AS no_xid, relminmxid = 0 AS no_mxid
  FROM pg_global_temp_relation_info('gtt1');
COMMIT;
SELECT relfrozenxid = 0 AS no_xid, relminmxid = 0 AS no_mxid
  FROM pg_global_temp_relation_info('gtt1');
DROP TABLE gtt1, gtt2;

-- As with local temporary tables, ON COMMIT DELETE ROWS on a partitioned
-- table does not cascade to its partitions
CREATE GLOBAL TEMP TABLE gtt1 (a int) PARTITION BY LIST (a) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES IN (2) ON COMMIT DELETE ROWS;
INSERT INTO gtt1 VALUES (1), (2);
SELECT tableoid::regclass, * FROM gtt1;
DROP TABLE gtt1;

--
-- ON COMMIT DELETE ROWS and foreign keys
--
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk) ON COMMIT DELETE ROWS;
DISCARD GLOBAL TEMP;
-- OK, even though this session has not used the referencing table since DISCARD
INSERT INTO gtt_pk VALUES (1);
BEGIN;
INSERT INTO gtt_pk VALUES (1);
INSERT INTO gtt_fk VALUES (1);
SELECT * FROM gtt_fk;
COMMIT;
SELECT * FROM gtt_pk;
SELECT * FROM gtt_fk;
DROP TABLE gtt_fk;
-- Not allowed if only the referenced table is ON COMMIT DELETE ROWS
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk); -- fail
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk) ON COMMIT PRESERVE ROWS; -- fail
CREATE GLOBAL TEMP TABLE gtt_fk (a int);
ALTER TABLE gtt_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk; -- fail
ALTER TABLE gtt_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk NOT VALID; -- fail
DROP TABLE gtt_fk, gtt_pk;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b int REFERENCES gtt1) ON COMMIT DELETE ROWS;
INSERT INTO gtt1 VALUES (1, 1);
SELECT * FROM gtt1;
DROP TABLE gtt1;
-- OK for only the referencing table to be ON COMMIT DELETE ROWS
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY);
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk) ON COMMIT DELETE ROWS;
INSERT INTO gtt_pk VALUES (1);
INSERT INTO gtt_fk VALUES (1);
SELECT * FROM gtt_pk;
SELECT * FROM gtt_fk;
DROP TABLE gtt_fk, gtt_pk;
-- The same rules apply to NOT ENFORCED foreign keys, since they might later be
-- altered to be ENFORCED
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk NOT ENFORCED); -- fail
CREATE GLOBAL TEMP TABLE gtt_fk (a int);
ALTER TABLE gtt_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk NOT ENFORCED; -- fail
DROP TABLE gtt_fk;
CREATE GLOBAL TEMP TABLE gtt_fk (a int CONSTRAINT gtt_fk_fkey REFERENCES gtt_pk NOT ENFORCED) ON COMMIT DELETE ROWS;
BEGIN;
INSERT INTO gtt_pk VALUES (1);
INSERT INTO gtt_fk VALUES (1), (2);
SELECT * FROM gtt_fk;
COMMIT;
SELECT * FROM gtt_pk;
SELECT * FROM gtt_fk;
ALTER TABLE gtt_fk ALTER CONSTRAINT gtt_fk_fkey ENFORCED;
INSERT INTO gtt_fk VALUES (2); -- fail
BEGIN;
INSERT INTO gtt_pk VALUES (1);
INSERT INTO gtt_fk VALUES (1);
SELECT * FROM gtt_fk;
COMMIT;
DROP TABLE gtt_fk, gtt_pk;
-- Foreign keys ignore inheritance children, so their settings don't matter
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY);
CREATE GLOBAL TEMP TABLE gtt_pk_child () INHERITS (gtt_pk) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk);
DROP TABLE gtt_fk, gtt_pk_child, gtt_pk;
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_fk (a int) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_fk_child () INHERITS (gtt_fk);
ALTER TABLE gtt_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk;
DROP TABLE gtt_fk_child, gtt_fk, gtt_pk;
-- With partitioned tables, it is the partitions' settings that matter
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_pk1 PARTITION OF gtt_pk FOR VALUES IN (1) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_fk (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_fk1 PARTITION OF gtt_fk FOR VALUES IN (1);
ALTER TABLE gtt_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk; -- fail
DROP TABLE gtt_fk1;
CREATE GLOBAL TEMP TABLE gtt_fk1 PARTITION OF gtt_fk FOR VALUES IN (1) ON COMMIT DELETE ROWS;
ALTER TABLE gtt_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk;
INSERT INTO gtt_pk VALUES (1);
BEGIN;
INSERT INTO gtt_pk VALUES (1);
INSERT INTO gtt_fk VALUES (1);
SELECT * FROM gtt_fk;
COMMIT;
SELECT * FROM gtt_pk;
SELECT * FROM gtt_fk;
-- New partitions of the referencing table
CREATE GLOBAL TEMP TABLE gtt_fk2 PARTITION OF gtt_fk FOR VALUES IN (2); -- fail
CREATE GLOBAL TEMP TABLE gtt_fk2 (a int);
ALTER TABLE gtt_fk ATTACH PARTITION gtt_fk2 FOR VALUES IN (2); -- fail
DROP TABLE gtt_fk2;
CREATE GLOBAL TEMP TABLE gtt_fk2 (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_fk2_1 PARTITION OF gtt_fk2 FOR VALUES IN (2);
ALTER TABLE gtt_fk ATTACH PARTITION gtt_fk2 FOR VALUES IN (2); -- fail
DROP TABLE gtt_fk2_1;
ALTER TABLE gtt_fk ATTACH PARTITION gtt_fk2 FOR VALUES IN (2);
CREATE GLOBAL TEMP TABLE gtt_fk2_1 PARTITION OF gtt_fk2 FOR VALUES IN (2); -- fail
CREATE GLOBAL TEMP TABLE gtt_fk2_1 PARTITION OF gtt_fk2 FOR VALUES IN (2) ON COMMIT DELETE ROWS;
DROP TABLE gtt_fk, gtt_pk;
-- New partitions of the referenced table
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_fk (a int REFERENCES gtt_pk) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_fk1 PARTITION OF gtt_fk FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt_pk1 PARTITION OF gtt_pk FOR VALUES IN (1) ON COMMIT DELETE ROWS; -- fail
CREATE GLOBAL TEMP TABLE gtt_pk1 (a int PRIMARY KEY) ON COMMIT DELETE ROWS;
ALTER TABLE gtt_pk ATTACH PARTITION gtt_pk1 FOR VALUES IN (1); -- fail
DROP TABLE gtt_pk1;
CREATE GLOBAL TEMP TABLE gtt_pk1 PARTITION OF gtt_pk FOR VALUES IN (1);
INSERT INTO gtt_pk VALUES (1);
INSERT INTO gtt_fk VALUES (1);
SELECT * FROM gtt_fk;
DROP TABLE gtt_fk, gtt_pk;

--
-- Two-phase commit is not allowed after using global temporary tables
--
CREATE GLOBAL TEMP TABLE gtt1 (a int);
BEGIN;
SELECT * FROM gtt1;
PREPARE TRANSACTION 'gtt'; -- fail
BEGIN;
INSERT INTO gtt1 VALUES (1);
PREPARE TRANSACTION 'gtt'; -- fail
BEGIN;
CREATE GLOBAL TEMP TABLE gtt2 (a int);
PREPARE TRANSACTION 'gtt'; -- fail
SELECT * FROM gtt1;
DROP TABLE gtt1;

--
-- Indexes
--

-- All index AMs, built on a table with data in this session, and on a table
-- with no data (in which case a new session builds an empty index)
CREATE GLOBAL TEMP TABLE gtt1 (a int, b int4range, c text, d point, e int[]);
INSERT INTO gtt1
  SELECT x, int4range(x, x + 10), 'row ' || x, point(x, x), ARRAY[x, x + 1]
    FROM generate_series(1, 1000) x;
CREATE GLOBAL TEMP TABLE gtt2 (LIKE gtt1);

CREATE INDEX gtt1_btree ON gtt1 USING btree (a);
CREATE INDEX gtt1_hash ON gtt1 USING hash (c);
CREATE INDEX gtt1_gist ON gtt1 USING gist (b);
CREATE INDEX gtt1_spgist ON gtt1 USING spgist (d);
CREATE INDEX gtt1_gin ON gtt1 USING gin (e);
CREATE INDEX gtt1_brin ON gtt1 USING brin (a);
CREATE UNIQUE INDEX gtt1_unique ON gtt1 (c);
CREATE INDEX gtt1_expr ON gtt1 ((a % 10)) WHERE a > 500;

CREATE INDEX gtt2_btree ON gtt2 USING btree (a);
CREATE INDEX gtt2_hash ON gtt2 USING hash (c);
CREATE INDEX gtt2_gist ON gtt2 USING gist (b);
CREATE INDEX gtt2_spgist ON gtt2 USING spgist (d);
CREATE INDEX gtt2_gin ON gtt2 USING gin (e);
CREATE INDEX gtt2_brin ON gtt2 USING brin (a);
CREATE UNIQUE INDEX gtt2_unique ON gtt2 (c);
CREATE INDEX gtt2_expr ON gtt2 ((a % 10)) WHERE a > 500;

\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
INSERT INTO gtt1
  SELECT x, int4range(x, x + 10), 'row ' || x, point(x, x), ARRAY[x, x + 1]
    FROM generate_series(1, 1000) x;
INSERT INTO gtt2 SELECT * FROM gtt1;
INSERT INTO gtt2 VALUES (1, NULL, 'row 1'); -- fail
VACUUM ANALYZE gtt1, gtt2;

SET enable_seqscan = off;
SET enable_bitmapscan = off;
EXPLAIN (COSTS OFF) SELECT a FROM gtt2 WHERE a = 100;
SELECT a FROM gtt2 WHERE a = 100;
EXPLAIN (COSTS OFF) SELECT a FROM gtt2 WHERE c = 'row 100';
SELECT a FROM gtt2 WHERE c = 'row 100';
EXPLAIN (COSTS OFF) SELECT a FROM gtt2 WHERE b @> 105 ORDER BY a;
SELECT a FROM gtt2 WHERE b @> 105 ORDER BY a;
EXPLAIN (COSTS OFF) SELECT a FROM gtt2 WHERE d ~= point(100, 100);
SELECT a FROM gtt2 WHERE d ~= point(100, 100);
EXPLAIN (COSTS OFF) SELECT a FROM gtt2 WHERE a % 10 = 3 AND a > 500 ORDER BY a;
SELECT count(*), min(a), max(a) FROM gtt2 WHERE a % 10 = 3 AND a > 500;
RESET enable_seqscan;
RESET enable_bitmapscan;
SET enable_seqscan = off;
SET enable_indexscan = off;
EXPLAIN (COSTS OFF) SELECT a FROM gtt2 WHERE e @> ARRAY[101] ORDER BY a;
SELECT a FROM gtt2 WHERE e @> ARRAY[101] ORDER BY a;
EXPLAIN (COSTS OFF) SELECT count(*) FROM gtt2 WHERE a BETWEEN 100 AND 199;
SELECT count(*) FROM gtt2 WHERE a BETWEEN 100 AND 199;
RESET enable_seqscan;
RESET enable_indexscan;

-- Results must match a sequential scan
SET enable_seqscan = off;
SELECT count(*) FROM (
  (SELECT a FROM gtt1 WHERE b @> 105 OR d ~= point(7, 7) OR e @> ARRAY[42]
   EXCEPT ALL
   SELECT a FROM gtt2 WHERE b @> 105 OR d ~= point(7, 7) OR e @> ARRAY[42])
  UNION ALL
  (SELECT a FROM gtt2 WHERE b @> 105 OR d ~= point(7, 7) OR e @> ARRAY[42]
   EXCEPT ALL
   SELECT a FROM gtt1 WHERE b @> 105 OR d ~= point(7, 7) OR e @> ARRAY[42])
) s;
RESET enable_seqscan;
DROP TABLE gtt1, gtt2;

-- Concurrent index operations are not supported
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
CREATE INDEX CONCURRENTLY gtt1_b_idx ON gtt1 (b); -- fail
CREATE INDEX gtt1_b_idx ON gtt1 (b);
DROP INDEX CONCURRENTLY gtt1_b_idx; -- fail
REINDEX INDEX CONCURRENTLY gtt1_pkey; -- fail
REINDEX TABLE CONCURRENTLY gtt1; -- fail
REINDEX SCHEMA CONCURRENTLY global_temp_tests; -- OK, gtt1 has no data
INSERT INTO gtt1 VALUES (1, 'x');
REINDEX SCHEMA CONCURRENTLY global_temp_tests; -- skips with a warning

-- REINDEX only changes the relfilenode in this session
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
REINDEX INDEX gtt1_b_idx;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
REINDEX TABLE gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
SELECT c.relname, c.relfilenode = c.oid AS default_relfilenode
  FROM pg_class c WHERE c.relname ~ '^gtt1' ORDER BY 1;
SET enable_seqscan = off;
SELECT * FROM gtt1 WHERE b = 'x';
RESET enable_seqscan;

-- REINDEX SCHEMA skips global temporary tables with no data in this
-- session, since there is nothing to rebuild
DROP TABLE gtt1;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY);
CREATE GLOBAL TEMP TABLE gtt2 (a int PRIMARY KEY);
INSERT INTO gtt1 VALUES (1);
SELECT * FROM gtt2;
REINDEX SCHEMA global_temp_tests;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt2', 'gtt2_pkey');
DROP TABLE gtt1, gtt2;

-- pg_global_temp_index_info() reports the effective state of an index in
-- this session, even if it has not been opened yet
CREATE GLOBAL TEMP TABLE gtt1 (a int);
CREATE INDEX gtt1_idx ON gtt1 (a);
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM pg_global_temp_index_info('gtt1_idx');
SELECT * FROM gtt_state('gtt1', 'gtt1_idx');
SELECT * FROM pg_global_temp_index_info('gtt1_idx');
SELECT * FROM pg_global_temp_index_info('gtt1'); -- not an index
SELECT * FROM gtt1;
SELECT * FROM pg_global_temp_index_info('gtt1'); -- still not an index
SELECT * FROM pg_global_temp_index_info('pg_class_oid_index'); -- not global temp
SELECT * FROM pg_global_temp_index_info(0); -- does not exist
SELECT * FROM pg_global_temp_relation_info('pg_class'); -- not global temp
SELECT * FROM pg_global_temp_relation_info(0); -- does not exist
DROP TABLE gtt1;

--
-- Partitioning and inheritance
--

-- Partitions of a global temporary table must be global temporary, and
-- partitions of other kinds of table cannot be global temporary
CREATE TABLE perm_parted (a int) PARTITION BY LIST (a);
CREATE TEMP TABLE temp_parted (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_parted (a int) PARTITION BY LIST (a);

CREATE TABLE perm_part PARTITION OF gtt_parted FOR VALUES IN (1); -- fail
CREATE TEMP TABLE temp_part PARTITION OF gtt_parted FOR VALUES IN (1); -- fail
CREATE GLOBAL TEMP TABLE gtt_part1 PARTITION OF gtt_parted FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt_part PARTITION OF perm_parted FOR VALUES IN (1); -- fail
CREATE GLOBAL TEMP TABLE gtt_part PARTITION OF temp_parted FOR VALUES IN (1); -- fail
CREATE TEMP TABLE temp_part PARTITION OF perm_parted FOR VALUES IN (1); -- fail
CREATE TABLE perm_part PARTITION OF temp_parted FOR VALUES IN (1); -- fail

CREATE TABLE perm_part (a int);
CREATE TEMP TABLE temp_part (a int);
CREATE GLOBAL TEMP TABLE gtt_part2 (a int);
CREATE GLOBAL TEMP TABLE gtt_part3 (a int);
ALTER TABLE gtt_parted ATTACH PARTITION perm_part FOR VALUES IN (2); -- fail
ALTER TABLE gtt_parted ATTACH PARTITION temp_part FOR VALUES IN (2); -- fail
ALTER TABLE gtt_parted ATTACH PARTITION gtt_part2 FOR VALUES IN (2);
ALTER TABLE perm_parted ATTACH PARTITION gtt_part3 FOR VALUES IN (2); -- fail
ALTER TABLE temp_parted ATTACH PARTITION gtt_part3 FOR VALUES IN (2); -- fail
ALTER TABLE perm_parted ATTACH PARTITION temp_part FOR VALUES IN (2); -- fail
ALTER TABLE temp_parted ATTACH PARTITION perm_part FOR VALUES IN (2); -- fail

-- Inheritance children of global temporary and permanent tables may be of
-- any kind, but children of local temporary tables must be local temporary
CREATE TABLE perm_child () INHERITS (gtt_parted); -- fail (partitioned)
CREATE TABLE perm_parent (a int);
CREATE TEMP TABLE temp_parent (a int);
CREATE GLOBAL TEMP TABLE gtt_parent (a int);
CREATE TABLE perm_child1 () INHERITS (gtt_parent);
CREATE TEMP TABLE temp_child1 () INHERITS (gtt_parent);
CREATE GLOBAL TEMP TABLE gtt_child1 () INHERITS (gtt_parent);
CREATE GLOBAL TEMP TABLE gtt_child2 () INHERITS (perm_parent);
CREATE GLOBAL TEMP TABLE gtt_child3 () INHERITS (temp_parent); -- fail
CREATE TABLE perm_child2 () INHERITS (temp_parent); -- fail
CREATE TABLE perm_child3 (a int);
ALTER TABLE perm_child3 INHERIT gtt_parent;
CREATE GLOBAL TEMP TABLE gtt_child3 (a int);
ALTER TABLE gtt_child3 INHERIT perm_parent;
ALTER TABLE gtt_child3 INHERIT temp_parent; -- fail

-- Data in a partitioned global temporary table is session-local
INSERT INTO gtt_parted VALUES (1), (2);
INSERT INTO gtt_parent VALUES (0);
INSERT INTO perm_child1 VALUES (1);
INSERT INTO temp_child1 VALUES (2);
INSERT INTO gtt_child1 VALUES (3);
INSERT INTO perm_parent VALUES (10);
INSERT INTO gtt_child2 VALUES (11);
SELECT tableoid::regclass, * FROM gtt_parted ORDER BY a;
SELECT tableoid::regclass, * FROM gtt_parent ORDER BY a;
SELECT tableoid::regclass, * FROM perm_parent ORDER BY a;
SELECT * FROM gtt_state('gtt_parted', 'gtt_part1', 'gtt_part2', 'gtt_parent');
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT tableoid::regclass, * FROM gtt_parted ORDER BY a;
SELECT tableoid::regclass, * FROM gtt_parent ORDER BY a;
SELECT tableoid::regclass, * FROM perm_parent ORDER BY a;

ALTER TABLE gtt_parted DETACH PARTITION gtt_part2;
DROP TABLE perm_parted, gtt_parted, gtt_part2, gtt_part3, perm_part,
           perm_parent, gtt_parent CASCADE;

-- Partitioned indexes: a session-local copy of indisvalid is kept, and
-- updated together with pg_index when a partitioned index becomes valid
CREATE GLOBAL TEMP TABLE gtt1 (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES IN (2);
CREATE INDEX gtt1_a_idx ON ONLY gtt1 (a);
CREATE VIEW gtt1_index_info AS
  SELECT c.relname, i.indisvalid AS global_valid, i.indisready AS global_ready,
         t.indisvalid AS local_valid, t.indisready AS local_ready
    FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
         LATERAL pg_global_temp_index_info(c.oid) t
   WHERE c.relname ~ '^gtt1(_p\d)?_a_idx$';
SELECT * FROM gtt1_index_info ORDER BY 1;
CREATE INDEX gtt1_p1_a_idx ON gtt1_p1 (a);
ALTER INDEX gtt1_a_idx ATTACH PARTITION gtt1_p1_a_idx;
SELECT * FROM gtt1_index_info ORDER BY 1;
CREATE INDEX gtt1_p2_a_idx ON gtt1_p2 (a);
ALTER INDEX gtt1_a_idx ATTACH PARTITION gtt1_p2_a_idx;
SELECT * FROM gtt1_index_info ORDER BY 1;
\d gtt1_a_idx
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt1_index_info ORDER BY 1;
DROP INDEX gtt1_a_idx;
CREATE INDEX gtt1_a_idx ON gtt1 (a); -- creates and attaches partition indexes
SELECT * FROM gtt1_index_info ORDER BY 1;
\d gtt1
DROP VIEW gtt1_index_info;
DROP TABLE gtt1;

-- pg_index.indisvalid for a partitioned index reflects whether it has a
-- complete set of child indexes, which is the same in all sessions, so a
-- partitioned index created ON ONLY is invalid in pg_index, and in new
-- sessions, until all its partitions have attached indexes.  A partitioned
-- index attaching such an index is invalid in pg_index too.
CREATE GLOBAL TEMP TABLE gtt1 (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1, 2)
  PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1_1 PARTITION OF gtt1_p1 FOR VALUES IN (1);
CREATE INDEX gtt1_p1_a_idx ON ONLY gtt1_p1 (a);
CREATE INDEX gtt1_a_idx ON gtt1 (a);
SELECT c.relname, i.indisvalid AS global_valid, t.indisvalid AS local_valid
  FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
       LATERAL pg_global_temp_index_info(c.oid) t
 WHERE c.relname ~ '^gtt1' ORDER BY 1;
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT c.relname, i.indisvalid AS global_valid, t.indisvalid AS local_valid
  FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
       LATERAL pg_global_temp_index_info(c.oid) t
 WHERE c.relname ~ '^gtt1' ORDER BY 1;
CREATE UNIQUE INDEX gtt1_p1_a_key ON ONLY gtt1_p1 (a);
CREATE GLOBAL TEMP TABLE gtt1_fk (a int REFERENCES gtt1_p1 (a)); -- fails
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
\d gtt1_p1
CREATE GLOBAL TEMP TABLE gtt1_fk (a int REFERENCES gtt1_p1 (a)); -- fails
DROP INDEX gtt1_p1_a_key;
CREATE INDEX gtt1_p1_1_a_idx ON gtt1_p1_1 (a);
ALTER INDEX gtt1_p1_a_idx ATTACH PARTITION gtt1_p1_1_a_idx;
SELECT c.relname, i.indisvalid AS global_valid, t.indisvalid AS local_valid
  FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid,
       LATERAL pg_global_temp_index_info(c.oid) t
 WHERE c.relname ~ '^gtt1' ORDER BY 1;
DROP TABLE gtt1;

--
-- Constraints
--

-- Foreign keys between global temporary tables and other kinds of table
CREATE TABLE perm_pk (a int PRIMARY KEY);
CREATE TEMP TABLE temp_pk (a int PRIMARY KEY);
CREATE GLOBAL TEMP TABLE gtt_pk (a int PRIMARY KEY);
CREATE TABLE fk (a int REFERENCES gtt_pk); -- fail
CREATE TEMP TABLE fk (a int REFERENCES gtt_pk); -- fail
CREATE GLOBAL TEMP TABLE fk (a int REFERENCES perm_pk); -- fail
CREATE GLOBAL TEMP TABLE fk (a int REFERENCES temp_pk); -- fail
CREATE GLOBAL TEMP TABLE fk (a int REFERENCES gtt_pk);
ALTER TABLE fk ADD FOREIGN KEY (a) REFERENCES perm_pk; -- fail
CREATE TABLE perm_fk (a int);
ALTER TABLE perm_fk ADD FOREIGN KEY (a) REFERENCES gtt_pk; -- fail

-- Foreign keys are enforced against this session's data only
INSERT INTO gtt_pk VALUES (1);
INSERT INTO fk VALUES (1);
INSERT INTO fk VALUES (2); -- fail
DELETE FROM gtt_pk WHERE a = 1; -- fail
ALTER TABLE fk DROP CONSTRAINT fk_a_fkey;
INSERT INTO fk VALUES (2);
ALTER TABLE fk ADD FOREIGN KEY (a) REFERENCES gtt_pk ON DELETE CASCADE; -- fail
DELETE FROM fk WHERE a = 2;
ALTER TABLE fk ADD FOREIGN KEY (a) REFERENCES gtt_pk ON DELETE CASCADE;
DELETE FROM gtt_pk WHERE a = 1;
SELECT * FROM fk;
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
INSERT INTO gtt_pk VALUES (1);
INSERT INTO fk VALUES (1);
INSERT INTO fk VALUES (2); -- fail
DROP TABLE perm_pk, gtt_pk, fk, perm_fk CASCADE;

-- With no other sessions using the table, constraints can be added, and are
-- validated against this session's data
CREATE GLOBAL TEMP TABLE gtt1 (a int, b int, c box);
INSERT INTO gtt1 VALUES (1, 1, box '((0,0),(1,1))'), (2, NULL, box '((2,2),(3,3))');
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_a_check CHECK (a > 1); -- fail
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_a_check CHECK (a > 0);
ALTER TABLE gtt1 ALTER COLUMN b SET NOT NULL; -- fail
ALTER TABLE gtt1 ALTER COLUMN a SET NOT NULL;
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_b_nn NOT NULL b NOT VALID;
ALTER TABLE gtt1 VALIDATE CONSTRAINT gtt1_b_nn; -- fail
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_b_check CHECK (b > 1) NOT VALID;
ALTER TABLE gtt1 VALIDATE CONSTRAINT gtt1_b_check; -- fail
UPDATE gtt1 SET b = 2;
ALTER TABLE gtt1 VALIDATE CONSTRAINT gtt1_b_nn;
ALTER TABLE gtt1 VALIDATE CONSTRAINT gtt1_b_check;
ALTER TABLE gtt1 ADD PRIMARY KEY (b); -- fail
ALTER TABLE gtt1 ADD PRIMARY KEY (a);
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_b_key UNIQUE (b); -- fail
CREATE UNIQUE INDEX gtt1_a_b_idx ON gtt1 (a, b);
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_a_b_key UNIQUE USING INDEX gtt1_a_b_idx;
ALTER TABLE gtt1 ADD CONSTRAINT gtt1_c_excl EXCLUDE USING gist (c WITH &&);
INSERT INTO gtt1 VALUES (3, 3, box '((0,0),(5,5))'); -- fail
\d gtt1
DROP TABLE gtt1;

-- Domain constraints are validated against this session's data
CREATE DOMAIN gtt_dom AS int;
CREATE GLOBAL TEMP TABLE gtt1 (a gtt_dom);
INSERT INTO gtt1 VALUES (-1), (NULL);
ALTER DOMAIN gtt_dom ADD CONSTRAINT gtt_dom_check CHECK (VALUE > 0); -- fail
ALTER DOMAIN gtt_dom SET NOT NULL; -- fail
DELETE FROM gtt1;
ALTER DOMAIN gtt_dom ADD CONSTRAINT gtt_dom_check CHECK (VALUE > 0);
ALTER DOMAIN gtt_dom SET NOT NULL;
INSERT INTO gtt1 VALUES (-1); -- fail
DROP TABLE gtt1;
DROP DOMAIN gtt_dom;

--
-- Read-only transactions can write to global temporary tables, as they can
-- to local temporary tables, but not run other commands
--
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
CREATE GLOBAL TEMP TABLE gtt2 (a int REFERENCES gtt1) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt2_p1 PARTITION OF gtt2 DEFAULT;
CREATE TABLE perm (a int);
BEGIN READ ONLY;
INSERT INTO gtt1 VALUES (1, 'x'), (2, 'y'), (3, 'z');
COPY gtt1 FROM stdin;
4	copied
\.
INSERT INTO gtt2 VALUES (1), (4);
UPDATE gtt1 SET b = 'updated' WHERE a = 1;
DELETE FROM gtt1 WHERE a = 3;
MERGE INTO gtt1 USING (VALUES (2)) v(a) ON gtt1.a = v.a
  WHEN MATCHED THEN UPDATE SET b = 'merged';
WITH ins AS (INSERT INTO gtt1 VALUES (5, 'cte') RETURNING *) SELECT * FROM ins;
SELECT * FROM gtt1 ORDER BY a FOR UPDATE;
SAVEPOINT sp;
INSERT INTO gtt2 VALUES (3); -- fail (foreign key)
ROLLBACK TO sp;
INSERT INTO perm SELECT a FROM gtt1; -- fail
ROLLBACK TO sp;
WITH ins AS (INSERT INTO perm VALUES (1) RETURNING *)
  INSERT INTO gtt1 SELECT a + 10 FROM ins; -- fail
ROLLBACK TO sp;
TRUNCATE gtt1; -- fail
ROLLBACK TO sp;
CREATE INDEX ON gtt1 (b); -- fail
ROLLBACK TO sp;
COMMIT;
SELECT * FROM gtt1 ORDER BY a;
SELECT * FROM gtt2 ORDER BY a;
DROP TABLE gtt1, gtt2, perm;

--
-- ALTER TABLE
--

-- Commands that don't rewrite the table are allowed
CREATE GLOBAL TEMP TABLE gtt1 (a int, b varchar(10), c text);
INSERT INTO gtt1 VALUES (1, 'x', 'y');
ALTER TABLE gtt1 RENAME COLUMN c TO cc;
ALTER TABLE gtt1 ADD COLUMN d int DEFAULT 42;
ALTER TABLE gtt1 DROP COLUMN cc;
ALTER TABLE gtt1 ALTER COLUMN b TYPE varchar(20);
ALTER TABLE gtt1 ALTER COLUMN a SET STATISTICS 50;
ALTER TABLE gtt1 SET (fillfactor = 70);
ALTER TABLE gtt1 SET ACCESS METHOD heap;
ALTER TABLE gtt1 RENAME TO gtt2;
SELECT * FROM gtt2;
SELECT * FROM gtt_state('gtt2');

-- Changing the logged status is not allowed
ALTER TABLE gtt2 SET LOGGED; -- fail
ALTER TABLE gtt2 SET UNLOGGED; -- fail
DROP TABLE gtt2;

-- Changing a column's type without rewriting the table recreates its indexes,
-- reusing their existing storage
CREATE FUNCTION gtt1_check(OUT heap_rows bigint, OUT pkey_rows bigint,
                           OUT b_idx_rows bigint, OUT pkey_ok bool,
                           OUT b_idx_ok bool)
LANGUAGE plpgsql SET enable_bitmapscan = off AS
$$
BEGIN
  SET LOCAL enable_seqscan = on;
  SET LOCAL enable_indexscan = off;
  SET LOCAL enable_indexonlyscan = off;
  EXECUTE 'SELECT count(*) FROM gtt1' INTO heap_rows;
  SET LOCAL enable_seqscan = off;
  SET LOCAL enable_indexscan = on;
  EXECUTE $q$SELECT count(*) FROM gtt1 WHERE a > ''$q$ INTO pkey_rows;
  EXECUTE $q$SELECT count(*) FROM gtt1 WHERE b > ''$q$ INTO b_idx_rows;
  SELECT indisvalid AND indisready INTO pkey_ok
    FROM pg_global_temp_index_info('gtt1_pkey');
  SELECT indisvalid AND indisready INTO b_idx_ok
    FROM pg_global_temp_index_info('gtt1_b_idx');
END
$$;
CREATE GLOBAL TEMP TABLE gtt1 (a varchar(10) PRIMARY KEY, b varchar(10));
CREATE INDEX gtt1_b_idx ON gtt1 (b);
INSERT INTO gtt1 SELECT x, x FROM generate_series(1, 1000) x;
SELECT pg_relation_filepath('gtt1_pkey') AS pkey_path,
       pg_relation_filepath('gtt1_b_idx') AS b_idx_path \gset
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(20),
                 ALTER COLUMN b TYPE varchar(20);
SELECT pg_relation_filepath('gtt1_pkey') = :'pkey_path' AS pkey_reused,
       pg_relation_filepath('gtt1_b_idx') = :'b_idx_path' AS b_idx_reused;
SELECT * FROM gtt1_check();
INSERT INTO gtt1 VALUES ('5'); -- fail

-- Rolled back, on its own, and after using the new indexes
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(30);
ROLLBACK;
SELECT * FROM gtt1_check();
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(30);
INSERT INTO gtt1 VALUES ('1001', '1001');
SELECT * FROM gtt1_check();
ROLLBACK;
SELECT * FROM gtt1_check();
INSERT INTO gtt1 VALUES ('5'); -- fail

-- Repeatedly, in nested subtransactions
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(30);
SAVEPOINT sp1;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(40);
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(50);
SAVEPOINT sp2;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(60);
INSERT INTO gtt1 VALUES ('1001', '1001');
SELECT * FROM gtt1_check();
RELEASE sp2;
SELECT * FROM gtt1_check();
ROLLBACK TO sp1;
SELECT * FROM gtt1_check();
SAVEPOINT sp2;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(40);
INSERT INTO gtt1 VALUES ('1002', '1002');
RELEASE sp2;
COMMIT;
SELECT * FROM gtt1_check();
INSERT INTO gtt1 VALUES ('5'); -- fail

-- Reusing an index that was itself rebuilt in the same transaction
BEGIN;
REINDEX TABLE gtt1;
SAVEPOINT sp1;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(50);
SELECT * FROM gtt1_check();
ROLLBACK TO sp1;
SELECT * FROM gtt1_check();
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(50);
SELECT * FROM gtt1_check();
ROLLBACK;
SELECT * FROM gtt1_check();

-- Dropping the table afterwards
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(50);
DROP TABLE gtt1;
ROLLBACK;
SELECT * FROM gtt1_check();
ALTER TABLE gtt1 ALTER COLUMN a TYPE varchar(50);
DROP TABLE gtt1;
DROP FUNCTION gtt1_check;

-- Commands that rewrite the table are allowed if no other session has data
-- in it (see global-temp-rewrite.spec).  They give the table, its indexes,
-- and its TOAST table new session-local storage, without changing pg_class.
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text, c text);
CREATE INDEX gtt1_b_idx ON gtt1 (b);
INSERT INTO gtt1
  SELECT x, 'Row ' || x,
         (SELECT string_agg(md5(x || '-' || y), '') FROM generate_series(1, 200) y)
    FROM generate_series(1, 5) x;
SELECT string_agg(c.relfilenode::text, ',' ORDER BY c.oid) AS old_relfilenodes
  FROM pg_class c JOIN pg_class t ON c.oid IN (t.oid, t.reltoastrelid)
 WHERE t.oid = 'gtt1'::regclass \gset
ALTER TABLE gtt1 ADD COLUMN d float8 DEFAULT random() * 0 + 42;
ALTER TABLE gtt1 ALTER COLUMN a TYPE bigint;
ALTER TABLE gtt1 ADD COLUMN e int GENERATED ALWAYS AS (a * 10) STORED;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
SELECT initialized, has_data, relfilenode
  FROM gtt_state((SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)::regclass);
SELECT string_agg(c.relfilenode::text, ',' ORDER BY c.oid) AS new_relfilenodes
  FROM pg_class c JOIN pg_class t ON c.oid IN (t.oid, t.reltoastrelid)
 WHERE t.oid = 'gtt1'::regclass \gset
SELECT :'old_relfilenodes' = :'new_relfilenodes' AS same_pg_class_relfilenodes;
SELECT a, pg_typeof(a), b, length(c), d, e FROM gtt1 ORDER BY a;
RESET ROLE;
SELECT * FROM frozen_xids_check();
SET ROLE regress_global_temp_user;
-- The indexes still work
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT a FROM gtt1 WHERE b = 'Row 3';
SELECT a FROM gtt1 WHERE b = 'Row 3';
RESET enable_seqscan;
INSERT INTO gtt1 VALUES (1, 'Dup', 'Dup'); -- fail
-- The rewrite checks this session's data
ALTER TABLE gtt1 ALTER COLUMN b TYPE varchar(4); -- fail
ALTER TABLE gtt1 ADD COLUMN f int DEFAULT random() * 0 + 1 CHECK (f > a); -- fail
DELETE FROM gtt1 WHERE a > 1;
ALTER TABLE gtt1 ADD COLUMN f int DEFAULT random() * 0 + 2 CHECK (f > a);
SELECT a, b, length(c), d, e, f FROM gtt1 ORDER BY a;
DROP TABLE gtt1;

-- Rewrites are rolled back with the (sub)transaction that did them
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
INSERT INTO gtt1 VALUES (1, 'Row 1'), (2, 'Row 2');
SELECT relfilenode AS old_relfilenode
  FROM pg_global_temp_relation_info('gtt1') \gset
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN a TYPE numeric;
SELECT relfilenode <> :old_relfilenode AS new_relfilenode
  FROM pg_global_temp_relation_info('gtt1');
ROLLBACK;
SELECT relfilenode = :old_relfilenode AS old_relfilenode
  FROM pg_global_temp_relation_info('gtt1');
SELECT a, pg_typeof(a), b FROM gtt1 ORDER BY a;
BEGIN;
SAVEPOINT sp;
ALTER TABLE gtt1 ALTER COLUMN a TYPE numeric;
INSERT INTO gtt1 VALUES (3.5, 'Row 3.5');
ROLLBACK TO sp;
ALTER TABLE gtt1 ALTER COLUMN a TYPE bigint;
INSERT INTO gtt1 VALUES (3, 'Row 3');
COMMIT;
SELECT a, pg_typeof(a), b FROM gtt1 ORDER BY a;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
DROP TABLE gtt1;

-- A rewrite that needs a TOAST table creates one, and a rewrite of a table
-- whose TOAST table hasn't been used in this session initializes it
CREATE FUNCTION gtt_toastable(x int) RETURNS text
LANGUAGE sql AS
$$ SELECT string_agg(md5(x || '-' || y), '') FROM generate_series(1, 200) y $$;
CREATE GLOBAL TEMP TABLE gtt1 (a int, b int);
INSERT INTO gtt1 VALUES (1, 1), (2, 2);
SELECT reltoastrelid = 0 AS no_toast FROM pg_class WHERE oid = 'gtt1'::regclass;
ALTER TABLE gtt1 ALTER COLUMN b TYPE text USING gtt_toastable(b);
SELECT initialized, has_data, relfilenode
  FROM gtt_state((SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)::regclass);
SELECT a, length(b) FROM gtt1 ORDER BY a;
DISCARD GLOBAL TEMP;
INSERT INTO gtt1 VALUES (1, 'Row 1'), (2, 'Row 2');
SELECT initialized
  FROM gtt_state((SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)::regclass);
ALTER TABLE gtt1 ALTER COLUMN a TYPE bigint;
SELECT initialized, has_data, relfilenode
  FROM gtt_state((SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)::regclass);
SELECT * FROM gtt1 ORDER BY a;
DROP TABLE gtt1;
DROP FUNCTION gtt_toastable(int);

-- SET ACCESS METHOD changes pg_class, for all sessions
RESET ROLE;
CREATE ACCESS METHOD regress_gtt_heap2 TYPE TABLE HANDLER heap_tableam_handler;
SET ROLE regress_global_temp_user;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
INSERT INTO gtt1 VALUES (1, repeat('x', 5000)), (2, 'Row 2');
BEGIN;
ALTER TABLE gtt1 SET ACCESS METHOD regress_gtt_heap2;
SELECT CASE WHEN c.relkind = 't' THEN 'toast' ELSE c.relname END, a.amname
  FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.oid IN ('gtt1'::regclass,
                 (SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)) ORDER BY 1;
ROLLBACK;
SELECT a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.oid = 'gtt1'::regclass;
ALTER TABLE gtt1 SET ACCESS METHOD regress_gtt_heap2;
SELECT a.amname FROM pg_class c JOIN pg_am a ON a.oid = c.relam
 WHERE c.oid = 'gtt1'::regclass;
SELECT pg_describe_object(refclassid, refobjid, refobjsubid)
  FROM pg_depend
 WHERE classid = 'pg_class'::regclass AND objid = 'gtt1'::regclass AND
       refclassid = 'pg_am'::regclass;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT a, length(b) FROM gtt1 ORDER BY a;
INSERT INTO gtt1 VALUES (3, 'Row 3');
SELECT a, length(b) FROM gtt1 ORDER BY a;
DROP TABLE gtt1;
RESET ROLE;
DROP ACCESS METHOD regress_gtt_heap2;
SET ROLE regress_global_temp_user;

-- Partitioned tables: each partition is rewritten
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES IN (2);
INSERT INTO gtt1 VALUES (1, 'p1'), (2, 'p2');
ALTER TABLE gtt1 ALTER COLUMN b TYPE varchar(10);
SELECT * FROM gtt_state('gtt1_p1', 'gtt1_p1_pkey', 'gtt1_p2', 'gtt1_p2_pkey');
SELECT a, b, pg_typeof(b) FROM gtt1 ORDER BY a;
DROP TABLE gtt1;

-- Changing tablespace moves this session's storage, and sets the tablespace
-- in pg_class, which future sessions use.  Other sessions using the table
-- keep their storage in the old tablespace (see global-temp-rewrite.spec).
CREATE FUNCTION gtt_tablespaces(tbl regclass)
RETURNS TABLE (rel text, global_tablespace name, local_tablespace name)
LANGUAGE sql AS
$$
  SELECT CASE WHEN c.oid = t.reltoastrelid THEN 'toast'
              WHEN c.relnamespace = 'pg_toast'::regnamespace THEN 'toast index'
              ELSE c.relname::text END,
         coalesce(gs.spcname, 'pg_default'),
         CASE WHEN l.relfilenode IS NOT NULL
              THEN coalesce(ls.spcname, 'pg_default') END
    FROM pg_class t
         JOIN pg_class c
           ON c.oid IN (t.oid, t.reltoastrelid) OR
              c.oid IN (SELECT indexrelid FROM pg_index
                         WHERE indrelid IN (t.oid, t.reltoastrelid))
         LEFT JOIN pg_tablespace gs ON gs.oid = c.reltablespace
         LEFT JOIN LATERAL pg_global_temp_relation_info(c.oid) l ON true
         LEFT JOIN pg_tablespace ls ON ls.oid = l.reltablespace
   WHERE t.oid = tbl
   ORDER BY 1
$$;
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text, c text);
CREATE INDEX gtt1_b_idx ON gtt1 (b);
INSERT INTO gtt1
  SELECT x, 'Row ' || x,
         (SELECT string_agg(md5(x || '-' || y), '') FROM generate_series(1, 200) y)
    FROM generate_series(1, 5) x;
SELECT relfilenode AS old_relfilenode
  FROM pg_global_temp_relation_info('gtt1') \gset
ALTER TABLE gtt1 SET TABLESPACE regress_global_temp_tblspc;
SELECT * FROM gtt_tablespaces('gtt1');
SELECT relfilenode <> :old_relfilenode AS new_relfilenode
  FROM pg_global_temp_relation_info('gtt1');
SELECT pg_relation_filepath('gtt1') ~ '^pg_tblspc/\d+/PG_[^/]+/\d+/t\d+_\d+$' AS local_path;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
SELECT a, b, length(c) FROM gtt1 ORDER BY a;
-- Rolled back with the (sub)transaction
BEGIN;
ALTER INDEX gtt1_pkey SET TABLESPACE regress_global_temp_tblspc;
SAVEPOINT sp;
ALTER INDEX gtt1_b_idx SET TABLESPACE regress_global_temp_tblspc;
SELECT * FROM gtt_tablespaces('gtt1');
ROLLBACK TO sp;
SELECT * FROM gtt_tablespaces('gtt1');
ROLLBACK;
SELECT * FROM gtt_tablespaces('gtt1');
-- REINDEX can move the indexes
REINDEX (TABLESPACE regress_global_temp_tblspc) TABLE gtt1;
SELECT * FROM gtt_tablespaces('gtt1');
REINDEX (TABLESPACE pg_default) INDEX gtt1_b_idx;
SELECT * FROM gtt_tablespaces('gtt1');
-- The table and indexes still work
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT a FROM gtt1 WHERE b = 'Row 3';
SELECT a FROM gtt1 WHERE b = 'Row 3';
RESET enable_seqscan;
INSERT INTO gtt1 VALUES (1, 'Dup', 'Dup'); -- fail
-- A new session uses the new tablespace from pg_class
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt_tablespaces('gtt1');
INSERT INTO gtt1 VALUES (1, 'Row 1', 'Row 1');
SELECT * FROM gtt_tablespaces('gtt1');
-- Moving the table to the same tablespace again does nothing
SELECT relfilenode AS old_relfilenode
  FROM pg_global_temp_relation_info('gtt1') \gset
ALTER TABLE gtt1 SET TABLESPACE regress_global_temp_tblspc;
SELECT relfilenode = :old_relfilenode AS same_relfilenode
  FROM pg_global_temp_relation_info('gtt1');
ALTER TABLE gtt1 SET TABLESPACE pg_default;
ALTER INDEX gtt1_pkey SET TABLESPACE pg_default;
SELECT * FROM gtt_tablespaces('gtt1');
SELECT * FROM gtt1;
DROP TABLE gtt1;

-- Partitioned tables and indexes have no storage, so only pg_class changes
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1);
INSERT INTO gtt1 VALUES (1);
ALTER TABLE gtt1 SET TABLESPACE regress_global_temp_tblspc;
ALTER INDEX gtt1_pkey SET TABLESPACE regress_global_temp_tblspc;
SELECT * FROM gtt_tablespaces('gtt1');
SELECT * FROM gtt_tablespaces('gtt1_p1');
-- New partitions use the parent's tablespace
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES IN (2);
SELECT * FROM gtt_tablespaces('gtt1_p2');
DROP TABLE gtt1_p2;

-- REINDEX SCHEMA and ALTER TABLE ALL IN TABLESPACE also move global
-- temporary relations with storage
REINDEX (TABLESPACE regress_global_temp_tblspc) SCHEMA global_temp_tests;
SELECT * FROM gtt_tablespaces('gtt1_p1');
CREATE TABLE perm1 (a int);
ALTER TABLE ALL IN TABLESPACE pg_default OWNED BY regress_global_temp_user
  SET TABLESPACE regress_global_temp_tblspc;
SELECT * FROM gtt_tablespaces('gtt1_p1');
SELECT relname, reltablespace <> 0 AS moved FROM pg_class
 WHERE relname IN ('gtt1', 'gtt1_pkey', 'gtt1_p1', 'gtt1_p1_pkey', 'perm1')
 ORDER BY 1;
SELECT * FROM gtt1;
DROP TABLE gtt1, perm1;

-- A rewriting ALTER TABLE can change the tablespace too.  As with SET
-- TABLESPACE on its own, it is set in pg_class, as well as locally.
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
INSERT INTO gtt1 VALUES (1, repeat('x', 5000)), (2, 'Row 2');
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN a TYPE bigint,
  SET TABLESPACE regress_global_temp_tblspc;
SELECT * FROM gtt_tablespaces('gtt1');
ROLLBACK;
SELECT * FROM gtt_tablespaces('gtt1');
ALTER TABLE gtt1 ALTER COLUMN a TYPE bigint,
  SET TABLESPACE regress_global_temp_tblspc;
SELECT * FROM gtt_tablespaces('gtt1');
SELECT a, length(b) FROM gtt1 ORDER BY a;
ALTER TABLE gtt1 ALTER COLUMN a TYPE int, SET TABLESPACE pg_default;
SELECT * FROM gtt_tablespaces('gtt1');
SELECT a, length(b) FROM gtt1 ORDER BY a;
DROP TABLE gtt1;
DROP FUNCTION gtt_tablespaces(regclass);

-- Global temporary tables can be created in other tablespaces, which then
-- cannot be dropped while the table exists, even if no session has storage
-- there
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY USING INDEX TABLESPACE regress_global_temp_tblspc)
  TABLESPACE regress_global_temp_tblspc;
INSERT INTO gtt1 VALUES (1);
SELECT pg_relation_filepath('gtt1') ~ '^pg_tblspc/\d+/PG_[^/]+/\d+/t\d+_\d+$' AS local_path;
SELECT t.reltablespace = c.reltablespace AS same_tablespace
  FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
 WHERE c.oid = 'gtt1'::regclass;
\c
SET search_path = global_temp_tests;
RESET ROLE;
DROP TABLESPACE regress_global_temp_tblspc; -- fail
SET ROLE regress_global_temp_user;

-- DISCARD of a relation in a non-default tablespace
INSERT INTO gtt1 VALUES (1);
BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt1;
INSERT INTO gtt1 VALUES (2);
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
DISCARD GLOBAL TEMP;
COMMIT;
SELECT * FROM gtt1;
DROP TABLE gtt1;

--
-- TRUNCATE
--

-- Relation locks held by this session on the objects in this schema (and
-- their TOAST tables and indexes)
CREATE VIEW gtt_locks AS
  SELECT CASE WHEN c.relnamespace = 'pg_toast'::regnamespace
              THEN 'toast of ' ||
                   (SELECT t.relname FROM pg_class t
                     WHERE c.oid IN (t.reltoastrelid,
                                     (SELECT indexrelid FROM pg_index
                                       WHERE indrelid = t.reltoastrelid)))
              ELSE c.relname::text END AS rel,
         c.relkind, l.mode
    FROM pg_locks l JOIN pg_class c ON c.oid = l.relation
   WHERE l.locktype = 'relation' AND l.pid = pg_backend_pid()
     AND l.mode <> 'AccessShareLock'
     AND (c.relnamespace = 'global_temp_tests'::regnamespace OR
          c.oid IN (SELECT reltoastrelid FROM pg_class
                     WHERE relnamespace = 'global_temp_tests'::regnamespace) OR
          c.oid IN (SELECT i.indexrelid FROM pg_index i, pg_class t
                     WHERE i.indrelid = t.reltoastrelid
                       AND t.relnamespace = 'global_temp_tests'::regnamespace));

-- TRUNCATE gives the table, its indexes, and its TOAST table new, empty
-- session-local storage, taking only RowExclusiveLock on each
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
INSERT INTO gtt1 SELECT x, repeat('x', 5000) FROM generate_series(1, 10) x;
ANALYZE gtt1;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT * FROM gtt_stats('gtt1', 'gtt1_pkey');
SELECT relfrozenxid <> 0 AS has_frozenxid
  FROM pg_global_temp_relation_info('gtt1');
BEGIN;
TRUNCATE gtt1;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
SELECT * FROM gtt1;
-- (has_data is only cleared at commit)
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
COMMIT;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
SELECT * FROM gtt_stats('gtt1', 'gtt1_pkey');
SELECT relfrozenxid <> 0 AS has_frozenxid
  FROM pg_global_temp_relation_info('gtt1');
SELECT * FROM frozen_xids_check();
-- The indexes still work
INSERT INTO gtt1 VALUES (1, 'Row 1'), (2, 'Row 2');
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT * FROM gtt1 WHERE a = 2;
SELECT * FROM gtt1 WHERE a = 2;
RESET enable_seqscan;
INSERT INTO gtt1 VALUES (1, 'Dup'); -- fail

-- TRUNCATE is rolled back with the (sub)transaction that did it
BEGIN;
TRUNCATE gtt1;
ROLLBACK;
SELECT * FROM gtt1 ORDER BY a;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey');
BEGIN;
SAVEPOINT sp;
TRUNCATE gtt1;
INSERT INTO gtt1 VALUES (3, 'Row 3');
ROLLBACK TO sp;
SELECT * FROM gtt1 ORDER BY a;
TRUNCATE gtt1;
INSERT INTO gtt1 VALUES (3, 'Row 3');
COMMIT;
SELECT * FROM gtt1 ORDER BY a;

-- A second TRUNCATE in the same (sub)transaction, or of a table created in
-- it, truncates the new storage in place
BEGIN;
TRUNCATE gtt1;
SELECT relfilenode AS first_relfilenode
  FROM pg_global_temp_relation_info('gtt1') \gset
INSERT INTO gtt1 VALUES (4, 'Row 4');
TRUNCATE gtt1;
SELECT relfilenode = :first_relfilenode AS same_storage
  FROM pg_global_temp_relation_info('gtt1');
SELECT * FROM gtt1;
CREATE GLOBAL TEMP TABLE gtt2 (a int PRIMARY KEY);
INSERT INTO gtt2 VALUES (1);
TRUNCATE gtt2;
SELECT * FROM gtt_state('gtt2', 'gtt2_pkey');
COMMIT;
SELECT * FROM gtt2;
DROP TABLE gtt2;

-- ON COMMIT DELETE ROWS tables can be truncated too
CREATE GLOBAL TEMP TABLE gtt2 (a int) ON COMMIT DELETE ROWS;
BEGIN;
INSERT INTO gtt2 VALUES (1);
TRUNCATE gtt2;
SELECT * FROM gtt2;
COMMIT;
DROP TABLE gtt2;

-- Partitioned tables: all partitions are global temporary, and are locked
-- with RowExclusiveLock
CREATE GLOBAL TEMP TABLE gtt2 (a int, b text) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt2_p1 PARTITION OF gtt2 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt2_p2 PARTITION OF gtt2 FOR VALUES IN (2);
INSERT INTO gtt2 VALUES (1, 'p1'), (2, 'p2');
TRUNCATE ONLY gtt2; -- fail
BEGIN;
TRUNCATE gtt2;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
COMMIT;
SELECT * FROM gtt2;
INSERT INTO gtt2 VALUES (1, 'p1'), (2, 'p2');
TRUNCATE gtt2_p1;
SELECT * FROM gtt2;
DROP TABLE gtt2;

-- Inheritance: children are locked according to their own persistence if the
-- parent is global temporary, otherwise they all get AccessExclusiveLock
CREATE GLOBAL TEMP TABLE gtt2 (a int);
CREATE GLOBAL TEMP TABLE gtt2_c1 () INHERITS (gtt2);
CREATE TABLE perm2_c2 () INHERITS (gtt2);
CREATE TABLE perm3 (a int);
CREATE GLOBAL TEMP TABLE gtt3_c1 () INHERITS (perm3);
INSERT INTO gtt2 VALUES (1);
INSERT INTO gtt2_c1 VALUES (2);
INSERT INTO perm2_c2 VALUES (3);
INSERT INTO gtt3_c1 VALUES (4);
BEGIN;
TRUNCATE gtt2;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
SELECT * FROM gtt2;
ROLLBACK;
BEGIN;
TRUNCATE ONLY gtt2;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
SELECT tableoid::regclass, * FROM gtt2 ORDER BY a;
ROLLBACK;
BEGIN;
TRUNCATE perm3;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
SELECT * FROM perm3;
ROLLBACK;
DROP TABLE gtt2, perm3 CASCADE;

-- Foreign keys: TRUNCATE CASCADE also uses RowExclusiveLock on the
-- referencing global temporary tables
CREATE GLOBAL TEMP TABLE gtt2 (a int REFERENCES gtt1);
INSERT INTO gtt1 VALUES (3, 'Row 3');
INSERT INTO gtt2 VALUES (3);
TRUNCATE gtt1; -- fail
BEGIN;
TRUNCATE gtt1 CASCADE;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
COMMIT;
SELECT * FROM gtt1;
SELECT * FROM gtt2;
TRUNCATE gtt1, gtt2 RESTART IDENTITY;
DROP TABLE gtt2;

-- TRUNCATE doesn't change pg_class or pg_index
SELECT count(*) FROM pg_class c, pg_global_temp_relation_info(c.oid) t
 WHERE c.relname ~ '^gtt1' AND c.relfilenode = t.relfilenode;
SELECT c.relname, i.indisvalid, i.indisready, i.indcheckxmin
  FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
 WHERE c.relname ~ '^gtt1';

DROP TABLE gtt1;

--
-- REPACK, CLUSTER, and VACUUM FULL
--

-- Rewriting a global temporary table gives the table, its indexes, and its
-- TOAST table new session-local storage, taking only ShareUpdateExclusiveLock
-- on the table and its TOAST table, and RowExclusiveLock on the indexes
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text, c text);
CREATE INDEX gtt1_b_idx ON gtt1 (b);
INSERT INTO gtt1
  SELECT x, 'Row ' || x,
         (SELECT string_agg(md5(x || '-' || y), '') FROM generate_series(1, 200) y)
    FROM generate_series(1, 10) x;
DELETE FROM gtt1 WHERE a > 5;
SELECT pg_relation_filenode('gtt1') AS old_relfilenode \gset
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
SELECT initialized, has_data, relfilenode
  FROM gtt_state((SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)::regclass);
BEGIN;
REPACK gtt1;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
COMMIT;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');
SELECT initialized, has_data, relfilenode
  FROM gtt_state((SELECT reltoastrelid FROM pg_class
                   WHERE oid = 'gtt1'::regclass)::regclass);
SELECT * FROM gtt_stats('gtt1');
SELECT a, b, length(c) FROM gtt1 ORDER BY a;
RESET ROLE;
SELECT * FROM frozen_xids_check();
SET ROLE regress_global_temp_user;
-- The indexes still work
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT a FROM gtt1 WHERE b = 'Row 3';
SELECT a FROM gtt1 WHERE b = 'Row 3';
RESET enable_seqscan;
INSERT INTO gtt1 VALUES (1, 'Dup', 'Dup'); -- fail

-- VACUUM FULL and CLUSTER work the same way.  CLUSTER marks the index as
-- clustered in pg_index, for all sessions.
VACUUM FULL gtt1;
VACUUM (FULL, ANALYZE) gtt1;
SELECT * FROM gtt_stats('gtt1');
BEGIN;
CLUSTER gtt1 USING gtt1_b_idx;
SELECT * FROM gtt_locks ORDER BY 1, 2, 3;
COMMIT;
SELECT indexrelid::regclass, indisclustered FROM pg_index
 WHERE indrelid = 'gtt1'::regclass ORDER BY 1;
REPACK gtt1 USING INDEX;
CLUSTER gtt1;
SELECT a, b, length(c) FROM gtt1 ORDER BY a;

-- Rewrites are rolled back with the (sub)transaction that did them
SELECT relfilenode AS old_relfilenode
  FROM pg_global_temp_relation_info('gtt1') \gset
BEGIN;
REPACK gtt1;
SELECT relfilenode <> :old_relfilenode AS new_relfilenode
  FROM pg_global_temp_relation_info('gtt1');
ROLLBACK;
SELECT relfilenode = :old_relfilenode AS old_relfilenode
  FROM pg_global_temp_relation_info('gtt1');
BEGIN;
SAVEPOINT sp;
CLUSTER gtt1;
INSERT INTO gtt1 VALUES (6, 'Row 6', 'Row 6');
ROLLBACK TO sp;
REPACK gtt1;
INSERT INTO gtt1 VALUES (7, 'Row 7', 'Row 7');
COMMIT;
SELECT a, b, length(c) FROM gtt1 ORDER BY a;
SELECT * FROM gtt_state('gtt1', 'gtt1_pkey', 'gtt1_b_idx');

-- Rewriting doesn't change pg_class or pg_index, and doesn't clear missing
-- attribute values from pg_attribute, since other sessions may still have
-- rows that need them
ALTER TABLE gtt1 ADD COLUMN d int DEFAULT 42;
VACUUM FULL gtt1;
SELECT attname, atthasmissing FROM pg_attribute
 WHERE attrelid = 'gtt1'::regclass AND attnum > 0 ORDER BY attnum;
SELECT a, b, d FROM gtt1 ORDER BY a;
SELECT c.relname, c.relfilenode = t.relfilenode AS default_relfilenode,
       c.relpages, c.reltuples, c.relfrozenxid = 0 AS no_global_frozenxid
  FROM pg_class c, pg_global_temp_relation_info(c.oid) t
 WHERE c.relname ~ '^gtt1' ORDER BY 1;
SELECT c.relname, i.indisvalid, i.indisready, i.indcheckxmin
  FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
 WHERE c.relname ~ '^gtt1' ORDER BY 1;
DROP TABLE gtt1;

-- The TOAST table is kept, even if it is no longer needed, since other
-- sessions may still be using it
CREATE GLOBAL TEMP TABLE gtt1 (a int, b text);
INSERT INTO gtt1 VALUES (1, repeat('x', 5000));
ALTER TABLE gtt1 DROP COLUMN b;
SELECT reltoastrelid AS old_reltoastrelid FROM pg_class
 WHERE oid = 'gtt1'::regclass \gset
VACUUM FULL gtt1;
SELECT reltoastrelid = :old_reltoastrelid AS same_toast FROM pg_class
 WHERE oid = 'gtt1'::regclass;
SELECT * FROM gtt1;
DROP TABLE gtt1;

-- Partitioned tables: each partition is rewritten in its own transaction
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES IN (2);
INSERT INTO gtt1 VALUES (1, 'p1'), (2, 'p2');
REPACK gtt1;
CLUSTER gtt1 USING gtt1_pkey;
VACUUM FULL gtt1;
SELECT * FROM gtt_state('gtt1_p1', 'gtt1_p1_pkey', 'gtt1_p2', 'gtt1_p2_pkey');
SELECT * FROM gtt1 ORDER BY a;
DROP TABLE gtt1;

DROP VIEW gtt_locks;

-- Autovacuum ignores global temporary tables
CREATE GLOBAL TEMP TABLE gtt1 (a int);
CREATE TABLE perm1 (a int);
SELECT relname FROM pg_stat_autovacuum_scores
 WHERE schemaname = 'global_temp_tests' ORDER BY 1;
DROP TABLE gtt1, perm1;

--
-- Views, materialized views, and functions using global temporary tables
-- are not temporary, because global temporary tables are never dropped
-- automatically
--
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 VALUES (1);
CREATE VIEW gtt1_view AS SELECT * FROM gtt1;
CREATE MATERIALIZED VIEW gtt1_mv AS SELECT * FROM gtt1;
CREATE FUNCTION gtt1_count() RETURNS bigint
  BEGIN ATOMIC SELECT count(*) FROM gtt1; END;
SELECT c.relname, c.relpersistence, n.nspname = 'global_temp_tests' AS in_schema
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relname IN ('gtt1_view', 'gtt1_mv') ORDER BY 1;
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt1_view;
SELECT * FROM gtt1_mv;
SELECT gtt1_count();
INSERT INTO gtt1 VALUES (2), (3);
SELECT * FROM gtt1_view;
SELECT gtt1_count();
REFRESH MATERIALIZED VIEW gtt1_mv;
SELECT * FROM gtt1_mv;
DROP TABLE gtt1 CASCADE;

--
-- Relation statistics are session-local
--

-- CREATE INDEX, ANALYZE and VACUUM update the session-local stats, not
-- pg_class
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 SELECT * FROM generate_series(1, 100);
SELECT * FROM gtt_stats('gtt1');
CREATE INDEX gtt1_a_idx ON gtt1 (a);
SELECT * FROM gtt_stats('gtt1', 'gtt1_a_idx');
INSERT INTO gtt1 SELECT * FROM generate_series(101, 300);
ANALYZE gtt1;
SELECT * FROM gtt_stats('gtt1', 'gtt1_a_idx');
DELETE FROM gtt1 WHERE a % 2 = 0;
VACUUM gtt1;
SELECT * FROM gtt_stats('gtt1', 'gtt1_a_idx');
SELECT row_estimate('SELECT * FROM gtt1');
SELECT relallvisible > 0 AS all_visible
  FROM pg_global_temp_relation_info('gtt1');

-- A new session starts with no stats
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt_stats('gtt1', 'gtt1_a_idx');
INSERT INTO gtt1 VALUES (1);
SELECT * FROM gtt_stats('gtt1', 'gtt1_a_idx');
DROP TABLE gtt1;

-- ANALYZE updates stats in place (non-transactionally), unless they have
-- already been updated in the current transaction
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 VALUES (0);
ANALYZE gtt1;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
BEGIN;
INSERT INTO gtt1 SELECT * FROM generate_series(1, 100);
ANALYZE gtt1;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
ROLLBACK;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
SELECT row_estimate('SELECT * FROM gtt1');

BEGIN;
SAVEPOINT sp;
INSERT INTO gtt1 SELECT * FROM generate_series(1, 100);
ANALYZE gtt1;
ROLLBACK TO sp;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
COMMIT;

BEGIN;
DISCARD GLOBAL TEMP; -- transactional update
INSERT INTO gtt1 SELECT * FROM generate_series(1, 50);
ANALYZE gtt1;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
ROLLBACK;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');

BEGIN;
CREATE INDEX gtt1_a_idx ON gtt1 (a); -- in-place, as for permanent tables
INSERT INTO gtt1 SELECT * FROM generate_series(1, 50);
ANALYZE gtt1;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
ROLLBACK;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1');
DROP TABLE gtt1;

-- Stats for partitioned tables
CREATE GLOBAL TEMP TABLE gtt1 (a int) PARTITION BY RANGE (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES FROM (0) TO (100);
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES FROM (100) TO (200);
INSERT INTO gtt1 SELECT * FROM generate_series(0, 149);
ANALYZE gtt1;
SELECT * FROM gtt_stats('gtt1', 'gtt1_p1', 'gtt1_p2');
-- DISCARD resets the stats
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_stats('gtt1', 'gtt1_p1', 'gtt1_p2');
-- but if the partitioned table is analyzed again in the same transaction,
-- its stats are kept
BEGIN;
DISCARD GLOBAL TEMP;
INSERT INTO gtt1 SELECT * FROM generate_series(0, 9);
ANALYZE gtt1;
SELECT * FROM gtt_stats('gtt1', 'gtt1_p1', 'gtt1_p2');
COMMIT;
SELECT * FROM gtt_stats('gtt1', 'gtt1_p1', 'gtt1_p2');
DROP TABLE gtt1;

-- Setting relation stats manually
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 SELECT * FROM generate_series(1, 10);
ANALYZE gtt1;
SELECT pg_restore_relation_stats(
  'schemaname', 'global_temp_tests',
  'relname', 'gtt1',
  'relpages', 5,
  'reltuples', 150::real,
  'relallvisible', 4,
  'relallfrozen', 3);
SELECT relpages, reltuples, relallvisible, relallfrozen
  FROM pg_class WHERE oid = 'gtt1'::regclass;
SELECT relpages, reltuples, relallvisible, relallfrozen
  FROM pg_global_temp_relation_info('gtt1');
SELECT row_estimate('SELECT * FROM gtt1');
SELECT pg_clear_relation_stats('global_temp_tests', 'gtt1');
SELECT relpages, reltuples, relallvisible, relallfrozen
  FROM pg_class WHERE oid = 'gtt1'::regclass;
SELECT relpages, reltuples, relallvisible, relallfrozen
  FROM pg_global_temp_relation_info('gtt1');
BEGIN;
SELECT pg_restore_relation_stats(
  'schemaname', 'global_temp_tests',
  'relname', 'gtt1',
  'reltuples', 99::real);
ROLLBACK;
SELECT reltuples FROM pg_global_temp_relation_info('gtt1'); -- transactional
DROP TABLE gtt1;

-- ANALYZE of a permanent table does not sample global temporary children
CREATE TABLE perm_parent (a int);
CREATE GLOBAL TEMP TABLE gtt1 () INHERITS (perm_parent);
INSERT INTO perm_parent SELECT generate_series(1, 10);
INSERT INTO gtt1 SELECT generate_series(1, 100);
ANALYZE perm_parent;
SELECT count(*) FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'perm_parent' AND inherited;
SELECT max(x) FROM (SELECT unnest(histogram_bounds::text::int[]) x FROM pg_stats
                     WHERE schemaname = 'global_temp_tests' AND tablename = 'perm_parent'
                       AND inherited) s;
DROP TABLE perm_parent CASCADE;

--
-- Frozen XIDs: global_temp_frozenxid and global_temp_minmxid in
-- pg_stat_activity
--
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 VALUES (1);

-- Only visible with suitable privileges
SELECT global_temp_frozenxid, global_temp_minmxid
  FROM pg_stat_activity WHERE pid = pg_backend_pid();
RESET ROLE;
GRANT pg_read_all_stats TO regress_global_temp_user;
SET ROLE regress_global_temp_user;
SELECT * FROM frozen_xids_check();
DROP TABLE gtt1;

-- They are lowered immediately when a relation acquires data, but only
-- advanced at the end of the transaction
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
CREATE VIEW my_frozen_xids AS
  SELECT global_temp_frozenxid IS NOT NULL AS has_xid,
         global_temp_minmxid IS NOT NULL AS has_mxid
    FROM pg_stat_activity WHERE pid = pg_backend_pid();
SELECT * FROM my_frozen_xids;

BEGIN;
CREATE GLOBAL TEMP TABLE gtt1 (a int);
SELECT * FROM my_frozen_xids; -- no data yet
INSERT INTO gtt1 VALUES (1);
SELECT * FROM my_frozen_xids;
ROLLBACK;
SELECT * FROM my_frozen_xids;

BEGIN;
SAVEPOINT sp;
CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 VALUES (1);
SELECT * FROM my_frozen_xids;
ROLLBACK TO sp;
SELECT * FROM my_frozen_xids;
COMMIT;
SELECT * FROM my_frozen_xids;

CREATE GLOBAL TEMP TABLE gtt1 (a int);
INSERT INTO gtt1 VALUES (1);
SELECT * FROM my_frozen_xids;
SELECT * FROM frozen_xids_check();

BEGIN;
SAVEPOINT sp;
DROP TABLE gtt1;
ROLLBACK TO sp;
COMMIT;
SELECT * FROM frozen_xids_check();

BEGIN;
DELETE FROM gtt1;
VACUUM gtt1; -- fail (in transaction block)
ROLLBACK;
DELETE FROM gtt1;
VACUUM gtt1;
SELECT * FROM my_frozen_xids;

INSERT INTO gtt1 VALUES (1);
SELECT * FROM my_frozen_xids;
DISCARD GLOBAL TEMP;
SELECT * FROM my_frozen_xids;

INSERT INTO gtt1 VALUES (1);
DROP TABLE gtt1;
SELECT * FROM my_frozen_xids;
DROP VIEW my_frozen_xids;

--
-- DISCARD
--
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
CREATE GLOBAL TEMP TABLE gtt2 (a int PRIMARY KEY, b text) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt2_p1 PARTITION OF gtt2 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt2_p2 PARTITION OF gtt2 FOR VALUES IN (2);
CREATE VIEW gtt_list AS
  SELECT c.relname, t.has_data, t.relfilenode = c.relfilenode AS default_relfilenode
    FROM pg_global_temp_relations() t JOIN pg_class c ON c.oid = t.oid
   WHERE c.relnamespace = 'global_temp_tests'::regnamespace;
CREATE FUNCTION gtt_fill() RETURNS void
LANGUAGE sql AS
$$
  INSERT INTO gtt1 VALUES (1, 'Row 1'), (2, 'Row 2');
  INSERT INTO gtt2 VALUES (1, 'Row 1'), (2, 'Row 2');
$$;

-- DISCARD GLOBAL TEMP removes all data and storage
SELECT gtt_fill();
SELECT * FROM gtt_list ORDER BY 1;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_list ORDER BY 1;
SELECT relname, pg_relation_size(oid) FROM pg_class
 WHERE relname ~ '^gtt[12]' AND relkind = 'r' ORDER BY 1;
SELECT * FROM gtt1;
SELECT * FROM gtt2;
SELECT * FROM gtt_list ORDER BY 1; -- reopened with default relfilenodes

-- DISCARD GLOBAL TEMPORARY and DISCARD ALL do the same, DISCARD TEMP doesn't
SELECT gtt_fill();
DISCARD TEMP;
SELECT count(*) FROM gtt1;
DISCARD GLOBAL TEMPORARY;
SELECT count(*) FROM gtt1;
SELECT gtt_fill();
DISCARD ALL;
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT count(*) FROM gtt1;
SELECT * FROM gtt_list ORDER BY 1;

-- Reopening in the same transaction gives new relfilenodes
SELECT gtt_fill();
BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt1;
SELECT gtt_fill();
SELECT * FROM gtt_list ORDER BY 1;
COMMIT;
SELECT * FROM gtt1;
SELECT * FROM gtt2;
SELECT * FROM gtt_list ORDER BY 1;

-- Rollback of DISCARD
BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_list ORDER BY 1;
ROLLBACK;
SELECT * FROM gtt1;

BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt1;
ROLLBACK;
SELECT * FROM gtt1;

BEGIN;
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt1;
ROLLBACK TO sp;
SELECT * FROM gtt1;
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
RELEASE sp;
SELECT * FROM gtt1;
ROLLBACK;
SELECT * FROM gtt1;

BEGIN;
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
RELEASE sp;
COMMIT;
SELECT * FROM gtt1;
SELECT * FROM gtt_list ORDER BY 1;

-- Repeated DISCARD at different subtransaction levels
SELECT gtt_fill();
BEGIN;
DISCARD GLOBAL TEMP;
SELECT gtt_fill();
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_list ORDER BY 1;
RELEASE sp;
SELECT gtt_fill();
COMMIT;
SELECT * FROM gtt1;
SELECT * FROM gtt_list ORDER BY 1;
DISCARD GLOBAL TEMP;

-- DISCARD is not allowed if any relation is in use by an active query or an
-- open cursor, or has pending trigger events
CREATE FUNCTION gtt_discard() RETURNS int
LANGUAGE plpgsql AS
$$
BEGIN
  DISCARD GLOBAL TEMP;
  RETURN 1;
END;
$$;
SELECT gtt_fill();
SELECT gtt_discard() FROM gtt1; -- fail
UPDATE gtt1 SET a = a + gtt_discard(); -- fail
INSERT INTO gtt1 SELECT x + gtt_discard() FROM generate_series(10, 20) x; -- fail
SELECT gtt_discard() FROM gtt2 WHERE a = 2; -- fail
BEGIN;
DECLARE c CURSOR FOR SELECT * FROM gtt1 ORDER BY a;
FETCH c;
SAVEPOINT sp;
DISCARD GLOBAL TEMP; -- fail
ROLLBACK TO sp;
FETCH c;
CLOSE c;
COMMIT;
CREATE GLOBAL TEMP TABLE gtt3 (a int REFERENCES gtt1 DEFERRABLE INITIALLY DEFERRED);
BEGIN;
INSERT INTO gtt3 VALUES (1);
SAVEPOINT sp;
DISCARD GLOBAL TEMP; -- fail
ROLLBACK TO sp;
SET CONSTRAINTS ALL IMMEDIATE;
DISCARD GLOBAL TEMP;
COMMIT;
SELECT * FROM gtt1;
SELECT gtt_fill();
SELECT gtt_discard();
SELECT * FROM gtt1;
-- DISCARD ALL closes any cursors first
SELECT gtt_fill();
DECLARE c CURSOR WITH HOLD FOR SELECT * FROM gtt1 ORDER BY a;
DISCARD ALL;
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt1;
DROP TABLE gtt3;
DROP FUNCTION gtt_discard();

-- DISCARD skips relations dropped in the current transaction
SELECT gtt_fill();
BEGIN;
DROP TABLE gtt2;
DISCARD GLOBAL TEMP;
ROLLBACK;
SELECT * FROM gtt2;
BEGIN;
SAVEPOINT sp;
DROP TABLE gtt2;
DISCARD GLOBAL TEMP;
ROLLBACK TO sp;
SELECT * FROM gtt2;
COMMIT;

DROP VIEW gtt_list;
DROP FUNCTION gtt_fill();
DROP TABLE gtt1, gtt2;

--
-- System views
--

-- pg_global_temp_tables lists global temporary tables, including partitioned
-- tables and partitions (but not indexes or TOAST tables), with their
-- session-local state
CREATE GLOBAL TEMP TABLE gtt1 (a int PRIMARY KEY, b text);
CREATE GLOBAL TEMP TABLE gtt2 (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt2_p1 PARTITION OF gtt2 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt3 (a int) TABLESPACE regress_global_temp_tblspc;
CREATE TABLE perm1 (a int PRIMARY KEY);
CREATE VIEW gtt_tables AS
  SELECT tablename, tableowner, tablespace, initialized, has_data
    FROM pg_global_temp_tables
   WHERE schemaname = 'global_temp_tests';
-- Initialized in the creating session
SELECT * FROM gtt_tables ORDER BY 1;
-- Not initialized in a new session, until used
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt_tables ORDER BY 1;
INSERT INTO gtt1 VALUES (1, 'Row 1');
SELECT * FROM gtt2;
SELECT * FROM gtt_tables ORDER BY 1;
INSERT INTO gtt2 VALUES (1);
SELECT * FROM gtt_tables ORDER BY 1;
-- DISCARD makes them uninitialized again, on commit
BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_tables ORDER BY 1;
COMMIT;
SELECT * FROM gtt_tables ORDER BY 1;

-- pg_effective_class has the same rows as pg_class, and differs only in the
-- session-local columns of global temporary relations used in this session
CREATE VIEW gtt_class_diffs AS
  SELECT c.relname,
         nullif(e.relfilenode <> c.relfilenode, false) AS relfilenode,
         nullif(e.reltablespace <> c.reltablespace, false) AS reltablespace,
         nullif(e.relpages <> c.relpages, false) AS relpages,
         nullif(e.reltuples <> c.reltuples, false) AS reltuples,
         nullif(e.relallvisible <> c.relallvisible, false) AS relallvisible,
         nullif(e.relfrozenxid <> c.relfrozenxid, false) AS relfrozenxid,
         nullif(e.relminmxid <> c.relminmxid, false) AS relminmxid
    FROM pg_class c JOIN pg_effective_class e ON e.oid = c.oid
   WHERE c.relnamespace = 'global_temp_tests'::regnamespace
     AND (e.relfilenode, e.reltablespace, e.relpages, e.reltuples,
          e.relallvisible, e.relallfrozen, e.relfrozenxid, e.relminmxid)
         IS DISTINCT FROM
         (c.relfilenode, c.reltablespace, c.relpages, c.reltuples,
          c.relallvisible, c.relallfrozen, c.relfrozenxid, c.relminmxid);
SELECT (SELECT count(*) FROM pg_class) =
       (SELECT count(*) FROM pg_effective_class) AS same_count;
-- Uninitialized global temporary tables have their pg_class values
SELECT * FROM gtt_class_diffs ORDER BY 1;
-- Initialized and empty: no XIDs yet
SELECT * FROM gtt1;
SELECT * FROM gtt_class_diffs ORDER BY 1;
-- With data, analyzed, and with a rebuilt index
INSERT INTO gtt1 SELECT x, 'Row ' || x FROM generate_series(1, 100) x;
ANALYZE gtt1;
REINDEX TABLE gtt1;
SELECT * FROM gtt_class_diffs ORDER BY 1;
SELECT relpages > 0 AS relpages, reltuples
  FROM pg_effective_class WHERE oid = 'gtt1'::regclass;
-- Other relations' rows are unchanged, in every column (only check this
-- schema's relations, since other tests running concurrently may update
-- other rows in place, between reading pg_class and pg_effective_class)
SELECT count(*) AS checked, count(*) FILTER (WHERE c::text <> e::text) AS diffs
  FROM pg_class c JOIN pg_effective_class e ON e.oid = c.oid
 WHERE c.relpersistence <> 'g'
   AND c.relnamespace = 'global_temp_tests'::regnamespace;

-- pg_effective_index has the same rows as pg_index, and differs only in the
-- session-local columns of global temporary indexes
CREATE INDEX gtt2_a_idx ON ONLY gtt2 (a);
CREATE INDEX gtt2_p1_a_idx ON gtt2_p1 (a);
SELECT (SELECT count(*) FROM pg_index) =
       (SELECT count(*) FROM pg_effective_index) AS same_count;
SELECT e.indexrelid::regclass, i.indisvalid AS global_valid,
       e.indisvalid AS local_valid, e.indisready AS local_ready
  FROM pg_index i JOIN pg_effective_index e ON e.indexrelid = i.indexrelid
 WHERE i.indrelid::regclass::text ~ '^gtt'
 ORDER BY 1;
ALTER INDEX gtt2_a_idx ATTACH PARTITION gtt2_p1_a_idx;
SELECT e.indexrelid::regclass, i.indisvalid AS global_valid,
       e.indisvalid AS local_valid, e.indisready AS local_ready
  FROM pg_index i JOIN pg_effective_index e ON e.indexrelid = i.indexrelid
 WHERE i.indrelid::regclass::text ~ '^gtt'
 ORDER BY 1;
SELECT count(*) AS checked, count(*) FILTER (WHERE i::text <> e::text) AS diffs
  FROM pg_index i JOIN pg_effective_index e ON e.indexrelid = i.indexrelid
       JOIN pg_class c ON c.oid = i.indexrelid
 WHERE c.relpersistence <> 'g'
   AND c.relnamespace = 'global_temp_tests'::regnamespace;

DROP VIEW gtt_tables, gtt_class_diffs;
DROP TABLE gtt1, gtt2, gtt3, perm1;

--
-- Global temporary sequences
--

-- The definition is shared, but the state is session-local, starting from
-- the start value in each session
CREATE GLOBAL TEMP SEQUENCE gtt_seq START 10 INCREMENT 5;
\d gtt_seq
SELECT nextval('gtt_seq'), nextval('gtt_seq'), currval('gtt_seq'), lastval();
SELECT * FROM gtt_seq;
SELECT * FROM gtt_state('gtt_seq');
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT * FROM gtt_state('gtt_seq');
SELECT currval('gtt_seq'); -- fail
SELECT * FROM gtt_seq;
SELECT * FROM gtt_state('gtt_seq');
SELECT nextval('gtt_seq');

-- Initializing the sequence in a new session is not undone by rollback, so,
-- as with permanent sequences, values are never reissued after rollback
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
BEGIN;
SELECT nextval('gtt_seq'), nextval('gtt_seq');
ROLLBACK;
SELECT * FROM gtt_state('gtt_seq');
SELECT nextval('gtt_seq');
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
BEGIN;
SAVEPOINT sp;
SELECT nextval('gtt_seq');
ROLLBACK TO sp;
SELECT nextval('gtt_seq');
COMMIT;
SELECT nextval('gtt_seq');

-- However, if the initialization itself fails, it is undone, so that it can
-- be retried.  Make it fail by using cursors to pin all the local buffers.
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SET temp_buffers = 100;
CREATE TEMP TABLE pin_test (a int, b text) WITH (fillfactor = 10);
INSERT INTO pin_test SELECT x, repeat('x', 1000) FROM generate_series(1, 100) x;
CREATE FUNCTION pin_buffers() RETURNS void
LANGUAGE plpgsql AS
$$
DECLARE
  c refcursor;
  r record;
BEGIN
  FOR i IN 0 .. 99 LOOP
    c := 'c' || i;
    OPEN c FOR EXECUTE format('SELECT * FROM pin_test WHERE ctid = %L',
                              format('(%s,1)', i));
    FETCH c INTO r;
  END LOOP;
END;
$$;
BEGIN;
SELECT pin_buffers();
SAVEPOINT sp;
SELECT nextval('gtt_seq'); -- fail
ROLLBACK TO sp;
SELECT * FROM gtt_state('gtt_seq');
COMMIT;
SELECT nextval('gtt_seq');
BEGIN;
SELECT nextval('gtt_seq');
ROLLBACK;
SELECT nextval('gtt_seq');
DROP TABLE pin_test;
DROP FUNCTION pin_buffers();

-- Sequence functions and ALTER SEQUENCE RESTART only affect this session's
-- state.  Global temporary sequences can be used in read-only transactions.
SELECT setval('gtt_seq', 100);
SELECT nextval('gtt_seq');
ALTER SEQUENCE gtt_seq RESTART;
SELECT nextval('gtt_seq');
SELECT last_value FROM pg_sequences WHERE sequencename = 'gtt_seq';
SELECT pg_sequence_last_value('gtt_seq');
BEGIN READ ONLY;
SELECT nextval('gtt_seq');
SELECT setval('gtt_seq', 50, false);
SELECT nextval('gtt_seq');
COMMIT;
-- Cached values are session-local too
ALTER SEQUENCE gtt_seq CACHE 10;
SELECT nextval('gtt_seq');
SELECT last_value FROM gtt_seq;
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
SELECT nextval('gtt_seq');
SELECT last_value FROM gtt_seq;

-- DISCARD resets the sequence, but not the currval() state, like TRUNCATE ...
-- RESTART IDENTITY.  If rolled back, the sequence's previous state is
-- restored, and any cached values are discarded.
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_state('gtt_seq');
SELECT currval('gtt_seq'), lastval();
SELECT nextval('gtt_seq');
BEGIN;
DISCARD GLOBAL TEMP;
SELECT nextval('gtt_seq');
ROLLBACK;
SELECT nextval('gtt_seq');

-- Persistence can't be changed
ALTER SEQUENCE gtt_seq SET LOGGED; -- fail
ALTER SEQUENCE gtt_seq SET UNLOGGED; -- fail
DROP SEQUENCE gtt_seq;

-- Serial and identity columns of global temporary tables use global
-- temporary sequences
CREATE GLOBAL TEMP TABLE gtt1 (a serial, b int GENERATED ALWAYS AS IDENTITY,
                               c text);
ALTER TABLE gtt1 ADD COLUMN d bigserial;
ALTER TABLE gtt1 ADD COLUMN e int GENERATED BY DEFAULT AS IDENTITY (START 100);
SELECT relname, relpersistence FROM pg_class
 WHERE relname ~ '^gtt1_' AND relkind = 'S' ORDER BY 1;
INSERT INTO gtt1 (c) VALUES ('Row 1'), ('Row 2');
SELECT * FROM gtt1 ORDER BY a;
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
INSERT INTO gtt1 (c) VALUES ('Row 1');
SELECT * FROM gtt1 ORDER BY a;
CREATE GLOBAL TEMP TABLE gtt2 (a int GENERATED ALWAYS AS IDENTITY (LOGGED)); -- fail
CREATE GLOBAL TEMP TABLE gtt2 (a int GENERATED ALWAYS AS IDENTITY (UNLOGGED)); -- fail

-- TRUNCATE ... RESTART IDENTITY only resets the sequences in this session,
-- so it only needs RowExclusiveLock on them, as on the table
INSERT INTO gtt1 (c) VALUES ('Row 2');
BEGIN;
TRUNCATE gtt1 RESTART IDENTITY;
SELECT relation::regclass, mode FROM pg_locks
 WHERE pid = pg_backend_pid() AND relation::regclass::text ~ '^gtt1'
 ORDER BY relation::regclass::text;
INSERT INTO gtt1 (c) VALUES ('Row 1');
SELECT * FROM gtt1 ORDER BY a;
ROLLBACK;
INSERT INTO gtt1 (c) VALUES ('Row 3');
SELECT * FROM gtt1 ORDER BY a;
BEGIN;
SAVEPOINT sp;
TRUNCATE gtt1 RESTART IDENTITY;
ROLLBACK TO sp;
TRUNCATE gtt1 CONTINUE IDENTITY;
INSERT INTO gtt1 (c) VALUES ('Row 4');
COMMIT;
SELECT * FROM gtt1 ORDER BY a;
TRUNCATE gtt1 RESTART IDENTITY;
INSERT INTO gtt1 (c) VALUES ('Row 1');
SELECT * FROM gtt1 ORDER BY a;

-- Partitions share the partitioned table's identity sequence
CREATE GLOBAL TEMP TABLE gtt2 (a int GENERATED ALWAYS AS IDENTITY, b int)
  PARTITION BY LIST (b);
CREATE GLOBAL TEMP TABLE gtt2_p1 PARTITION OF gtt2 FOR VALUES IN (1);
CREATE GLOBAL TEMP TABLE gtt2_p2 PARTITION OF gtt2 FOR VALUES IN (2);
INSERT INTO gtt2 (b) VALUES (1), (2), (1);
INSERT INTO gtt2_p2 (b) VALUES (2);
SELECT tableoid::regclass, * FROM gtt2 ORDER BY a;
DROP TABLE gtt1, gtt2;

--
-- Column and extended statistics
--

-- These are stored in the global temporary catalogs pg_global_temp_statistic
-- and pg_global_temp_statistic_ext_data, so they are session-local.  Like
-- pg_statistic and pg_statistic_ext_data, ordinary users can't read them.
SELECT relname, relkind, relpersistence FROM pg_class
 WHERE relname LIKE 'pg_global_temp_statistic%' ORDER BY 1;
SELECT has_table_privilege('pg_global_temp_statistic', 'SELECT'),
       has_table_privilege('pg_global_temp_statistic_ext_data', 'SELECT');

-- Number of rows for a table in pg_stats, pg_stats_ext, and
-- pg_stats_ext_exprs (ignoring rows with no data in the latter)
CREATE FUNCTION gtt_stats_count(tbl text,
                                OUT stats int, OUT stats_ext int,
                                OUT stats_ext_exprs int)
LANGUAGE sql AS
$$
  SELECT (SELECT count(*) FROM pg_stats
           WHERE schemaname = 'global_temp_tests' AND tablename = tbl),
         (SELECT count(*) FROM pg_stats_ext
           WHERE schemaname = 'global_temp_tests' AND tablename = tbl),
         (SELECT count(*) FROM pg_stats_ext_exprs
           WHERE schemaname = 'global_temp_tests' AND tablename = tbl
             AND n_distinct IS NOT NULL)
$$;

CREATE GLOBAL TEMP TABLE gtt1 (a int, b int, c int);
CREATE INDEX gtt1_expr_idx ON gtt1 ((a % 10));
CREATE STATISTICS gtt1_stats (ndistinct, dependencies, mcv) ON b, c FROM gtt1;
CREATE STATISTICS gtt1_expr_stats ON (a % 5), b FROM gtt1;
INSERT INTO gtt1 SELECT x, x % 10, x % 10 FROM generate_series(1, 1000) x;
ANALYZE gtt1;
SELECT * FROM gtt_stats_count('gtt1');
SELECT * FROM gtt_stats_count('gtt1_expr_idx');
SELECT attname, n_distinct, most_common_vals FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
SELECT statistics_name, n_distinct, dependencies FROM pg_stats_ext
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
SELECT statistics_name, expr, n_distinct FROM pg_stats_ext_exprs
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1';

-- The planner uses them
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1'); -- column MCVs
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1 AND c = 1'); -- extended
SELECT row_estimate('SELECT DISTINCT b, c FROM gtt1'); -- ndistinct
SELECT row_estimate('SELECT * FROM gtt1 WHERE a % 10 = 1'); -- index
SELECT row_estimate('SELECT DISTINCT a % 5 FROM gtt1'); -- expression

-- Nothing is stored in pg_statistic or pg_statistic_ext_data
RESET ROLE;
SELECT starelid::regclass, count(*) FROM pg_global_temp_statistic
 GROUP BY 1 ORDER BY 1;
SELECT stxname, stxdinherit
  FROM pg_global_temp_statistic_ext_data JOIN pg_statistic_ext ON oid = stxoid
 ORDER BY 1;
SELECT count(*) FROM pg_statistic
 WHERE starelid IN ('gtt1'::regclass, 'gtt1_expr_idx'::regclass);
SELECT count(*) FROM pg_statistic_ext_data
 WHERE stxoid IN (SELECT oid FROM pg_statistic_ext
                   WHERE stxrelid = 'gtt1'::regclass);
-- pg_global_temp_statistic itself can't be analyzed (silently skipped)
ANALYZE pg_global_temp_statistic;
SET ROLE regress_global_temp_user;

-- A new session has no statistics, until it analyzes the table.  Using the
-- table doesn't cause the global temporary catalogs to be initialized.
\c
SET search_path = global_temp_tests;
SET ROLE regress_global_temp_user;
INSERT INTO gtt1 SELECT x, x % 4, x % 4 FROM generate_series(1, 1000) x;
SELECT count(*) FROM gtt1 WHERE b = 1 AND c = 1;
SELECT count(*) FROM gtt1 x JOIN gtt1 y USING (a) GROUP BY x.b + 1 ORDER BY 1;
SELECT count(*) FROM pg_global_temp_relations() WHERE oid < 16384;
SELECT * FROM gtt_stats_count('gtt1');
ANALYZE gtt1;
SELECT * FROM gtt_stats_count('gtt1');
SELECT attname, n_distinct FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1');

-- ANALYZE is transactional
TRUNCATE gtt1;
INSERT INTO gtt1 SELECT x, x % 20, x % 20 FROM generate_series(1, 1000) x;
BEGIN;
ANALYZE gtt1;
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1');
ROLLBACK;
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1');
BEGIN;
SAVEPOINT sp;
ANALYZE gtt1;
ROLLBACK TO sp;
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1');
ANALYZE gtt1;
COMMIT;
SELECT row_estimate('SELECT * FROM gtt1 WHERE b = 1');

-- Statistics on an index expression
CREATE GLOBAL TEMP TABLE gtt2 (a int);
CREATE INDEX gtt2_brin ON gtt2 USING brin ((a / 100)) WITH (pages_per_range = 1);
CREATE INDEX gtt2_btree ON gtt2 ((a % 10));
INSERT INTO gtt2 SELECT x FROM generate_series(1, 10000) x;
ANALYZE gtt2;
SELECT tablename, attname, n_distinct FROM pg_stats
 WHERE tablename LIKE 'gtt2_%' ORDER BY 1;
SELECT row_estimate('SELECT * FROM gtt2 WHERE a % 10 = 1');
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT count(*) FROM gtt2 WHERE a / 100 = 5;
SELECT count(*) FROM gtt2 WHERE a / 100 = 5;
RESET enable_seqscan;
DROP TABLE gtt2;

-- Setting and clearing statistics manually
SELECT pg_restore_attribute_stats(
  'schemaname', 'global_temp_tests',
  'relname', 'gtt1',
  'attname', 'a',
  'inherited', false,
  'null_frac', 0.5::real);
SELECT null_frac FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1'
   AND attname = 'a';
SELECT pg_clear_attribute_stats('global_temp_tests', 'gtt1', 'a', false);
SELECT pg_restore_extended_stats(
  'schemaname', 'global_temp_tests',
  'relname', 'gtt1',
  'statistics_schemaname', 'global_temp_tests',
  'statistics_name', 'gtt1_stats',
  'inherited', false,
  'n_distinct', '[{"attributes" : [2,3], "ndistinct" : 4}]'::pg_ndistinct);
SELECT statistics_name, n_distinct FROM pg_stats_ext
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
SELECT pg_clear_extended_stats('global_temp_tests', 'gtt1',
                               'global_temp_tests', 'gtt1_stats', false);
SELECT * FROM gtt_stats_count('gtt1');

-- Changing a column's type, dropping a column or statistics object, and
-- dropping the table remove this session's statistics
ANALYZE gtt1;
SELECT * FROM gtt_stats_count('gtt1');
BEGIN;
ALTER TABLE gtt1 ALTER COLUMN b TYPE text;
SELECT attname FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
ROLLBACK;
SELECT attname FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
ALTER TABLE gtt1 ALTER COLUMN b TYPE text;
SELECT attname FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
ALTER TABLE gtt1 DROP COLUMN c;
SELECT attname FROM pg_stats
 WHERE schemaname = 'global_temp_tests' AND tablename = 'gtt1' ORDER BY 1;
ANALYZE gtt1;
SELECT * FROM gtt_stats_count('gtt1');
DROP STATISTICS gtt1_expr_stats;
SELECT * FROM gtt_stats_count('gtt1');
CREATE TEMP TABLE oids AS SELECT 'gtt1'::regclass::oid AS oid;
DROP TABLE gtt1;
RESET ROLE;
SELECT count(*) FROM pg_global_temp_statistic WHERE starelid IN (SELECT oid FROM oids);
SELECT count(*) FROM pg_global_temp_statistic_ext_data;
SET ROLE regress_global_temp_user;
DROP TABLE oids;

-- Statistics survive ON COMMIT DELETE ROWS
CREATE GLOBAL TEMP TABLE gtt1 (a int) ON COMMIT DELETE ROWS;
BEGIN;
INSERT INTO gtt1 SELECT x % 10 FROM generate_series(1, 1000) x;
ANALYZE gtt1;
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
COMMIT;
SELECT * FROM gtt1;
SELECT * FROM gtt_stats_count('gtt1');
DROP TABLE gtt1;

-- Inheritance and partitioning: parents have their own statistics,
-- including the data of all their children in this session
CREATE GLOBAL TEMP TABLE gtt1 (a int) PARTITION BY RANGE (a);
CREATE GLOBAL TEMP TABLE gtt1_p1 PARTITION OF gtt1 FOR VALUES FROM (0) TO (100);
CREATE GLOBAL TEMP TABLE gtt1_p2 PARTITION OF gtt1 FOR VALUES FROM (100) TO (200);
CREATE GLOBAL TEMP TABLE gtt2 (a int);
CREATE GLOBAL TEMP TABLE gtt2_c1 () INHERITS (gtt2);
INSERT INTO gtt1 SELECT x FROM generate_series(0, 149) x;
INSERT INTO gtt2 SELECT x FROM generate_series(0, 49) x;
INSERT INTO gtt2_c1 SELECT x FROM generate_series(50, 99) x;
ANALYZE gtt1, gtt2, gtt2_c1;
SELECT tablename, inherited, n_distinct FROM pg_stats
 WHERE schemaname = 'global_temp_tests'
   AND tablename IN ('gtt1', 'gtt1_p1', 'gtt1_p2', 'gtt2', 'gtt2_c1')
 ORDER BY 1, 2;
DROP TABLE gtt1, gtt2 CASCADE;

-- DISCARD removes all statistics (transactionally)
CREATE GLOBAL TEMP TABLE gtt1 (a int);
CREATE STATISTICS gtt1_stats ON a, (a % 2) FROM gtt1;
INSERT INTO gtt1 SELECT x % 10 FROM generate_series(1, 1000) x;
ANALYZE gtt1;
SELECT * FROM gtt_stats_count('gtt1');
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
BEGIN;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_stats_count('gtt1');
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
ROLLBACK;
SELECT * FROM gtt_stats_count('gtt1');
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
BEGIN;
SAVEPOINT sp;
DISCARD GLOBAL TEMP;
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
ROLLBACK TO sp;
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
COMMIT;
DISCARD GLOBAL TEMP;
SELECT * FROM gtt_stats_count('gtt1');
INSERT INTO gtt1 SELECT x % 10 FROM generate_series(1, 1000) x;
SELECT row_estimate('SELECT * FROM gtt1 WHERE a = 1');
DROP TABLE gtt1;
DROP FUNCTION gtt_stats_count(text);

--
-- Clean up
--
RESET ROLE;
DROP TABLESPACE regress_global_temp_tblspc;
DROP SCHEMA global_temp_tests CASCADE;
DROP OWNED BY regress_global_temp_user;
DROP ROLE regress_global_temp_user;
