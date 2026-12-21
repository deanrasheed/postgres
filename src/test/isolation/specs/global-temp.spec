# Test global temporary tables used by more than one session
#
# See also global-temp-ddl.spec (DDL while another session has data) and
# global-temp-index.spec (indexes created while another session has data).

setup
{
  CREATE GLOBAL TEMP TABLE gtt (key int PRIMARY KEY, val text);
  CREATE GLOBAL TEMP TABLE gtt_parted (key int PRIMARY KEY, val text) PARTITION BY LIST (key);
  CREATE GLOBAL TEMP TABLE gtt_p1 PARTITION OF gtt_parted FOR VALUES IN (1);
  CREATE GLOBAL TEMP TABLE gtt_p2 PARTITION OF gtt_parted FOR VALUES IN (2);
  CREATE GLOBAL TEMP TABLE gtt_delete (key int, val text) ON COMMIT DELETE ROWS;

  -- This session's global temporary relations, without OIDs in the names
  -- (ignoring the global temporary system catalogs)
  CREATE VIEW gtt_used AS
    SELECT regexp_replace(oid::regclass::text, '_\d+', '_NNN', 'g') AS rel, has_data
      FROM pg_global_temp_relations() WHERE oid >= 16384;

  -- The setup session has initialized the relations; make sure that it
  -- doesn't count as another session using them
  DISCARD GLOBAL TEMP;
}

teardown
{
  DROP VIEW gtt_used;
  DROP TABLE IF EXISTS gtt, gtt_parted, gtt_delete;
}

session s1
step b1 { BEGIN; }
step c1 { COMMIT; }
step r1 { ROLLBACK; }
step sp1 { SAVEPOINT sp; }
step rsp1 { ROLLBACK TO SAVEPOINT sp; }
step rel1 { RELEASE SAVEPOINT sp; }
step prep1 { PREPARE TRANSACTION 'gtt'; }
step cprep1 { COMMIT PREPARED 'gtt'; }
step ins1 { INSERT INTO gtt VALUES (1, 's1'); }
step sel1 { SELECT * FROM gtt; }
step ins1b { INSERT INTO gtt VALUES (2, 's1'); }
step insp1 { INSERT INTO gtt_parted VALUES (1, 's1 p1'), (2, 's1 p2'); }
step selp1 { SELECT tableoid::regclass, * FROM gtt_parted ORDER BY key; }
step insd1 { INSERT INTO gtt_delete VALUES (1, 's1'); }
step seld1 { SELECT * FROM gtt_delete; }
step used1 { SELECT * FROM gtt_used ORDER BY rel; }
step disc1 { DISCARD GLOBAL TEMP; }
step analyze1 { ANALYZE gtt; }
step vacuum1 { VACUUM gtt; }
step alter1 { ALTER TABLE gtt ALTER COLUMN val SET STATISTICS 10; }
step drop1 { DROP TABLE gtt; }
step create1 { CREATE GLOBAL TEMP TABLE gtt2 (a int); }
step drop2_1 { DROP TABLE gtt2; }
step flood1
{
  -- Send enough invalidation messages to overflow the shared queue
  DO $$
  BEGIN
    FOR i IN 1..100 LOOP
      EXECUTE format('CREATE TABLE gtt_flood_%s (%s)', i,
                     (SELECT string_agg('c' || x || ' int', ', ')
                        FROM generate_series(1, 100) x));
      EXECUTE format('DROP TABLE gtt_flood_%s', i);
    END LOOP;
  END;
  $$;
}
step trunc1 { TRUNCATE gtt; }
step lock1 { LOCK TABLE gtt IN ACCESS EXCLUSIVE MODE; }
step views1
{
  SELECT tablename, initialized, has_data FROM pg_global_temp_tables
   WHERE tablename IN ('gtt', 'gtt_parted', 'gtt_p1', 'gtt_p2', 'gtt_delete')
   ORDER BY 1;
}

session s2
step b2 { BEGIN; }
step c2 { COMMIT; }
step r2 { ROLLBACK; }
step sp2 { SAVEPOINT sp; }
step rsp2 { ROLLBACK TO SAVEPOINT sp; }
step ins2 { INSERT INTO gtt VALUES (1, 's2'); }
step ins2b { INSERT INTO gtt VALUES (2, 's2'); }
step sel2 { SELECT * FROM gtt; }
step insp2 { INSERT INTO gtt_parted VALUES (1, 's2 p1'), (2, 's2 p2'); }
step selp2 { SELECT tableoid::regclass, * FROM gtt_parted ORDER BY key; }
step insd2 { INSERT INTO gtt_delete VALUES (1, 's2'); }
step seld2 { SELECT * FROM gtt_delete; }
step used2 { SELECT * FROM gtt_used ORDER BY rel; }
step disc2 { DISCARD GLOBAL TEMP; }
step analyze2 { ANALYZE gtt; }
step drop2 { DROP TABLE gtt; }
step dropd2 { DROP TABLE gtt_delete; }
step drop2_2 { DROP TABLE gtt2; }
step trunc2 { TRUNCATE gtt; }
step truncp2 { TRUNCATE gtt_parted; }
step views2
{
  SELECT tablename, initialized, has_data FROM pg_global_temp_tables
   WHERE tablename IN ('gtt', 'gtt_parted', 'gtt_p1', 'gtt_p2', 'gtt_delete')
   ORDER BY 1;
}

# Each session sees only its own data
permutation ins1 ins2 sel1 sel2 used1 used2
permutation insp1 insp2 selp1 selp2

# Rollback of initialization in another session, with and without
# subtransactions, doesn't affect this session
permutation ins1 b2 ins2 sel1 sel2 c2 sel1 sel2
permutation ins1 b2 ins2 sel1 sel2 r2 sel1 sel2 used2
permutation ins1 b2 sp2 ins2 sel1 sel2 rsp2 sel1 sel2 used2 r2 sel1 sel2
permutation ins1 b2 ins2 sp2 disc2 sel2 rsp2 sel1 sel2 r2 sel1 sel2

# ON COMMIT DELETE ROWS deletes only the committing session's rows
permutation b1 b2 insd1 insd2 seld1 seld2 c1 seld1 seld2 c2 seld1 seld2

# A session that has used an ON COMMIT DELETE ROWS table, but has nothing in it
# to delete, isn't blocked at commit by another session dropping it.  This
# includes the case where it only has dead rows from an aborted transaction,
# which are removed by the next transaction to use a temporary table, if it
# can lock the table without waiting.
permutation insd1 b2 dropd2 ins1 c2 sel1 used1
permutation insd1 b1 insd1 r1 b2 dropd2 ins1 c2 sel1 used1
permutation insd1 b1 insd1 r1 b2 dropd2 ins1 r2 used1 sel1 used1

# DISCARD only affects this session, and doesn't block or wait for other
# sessions using the same tables
permutation ins1 ins2 disc2 sel1 sel2 used2 ins2 disc1 sel1 sel2 used1
permutation ins1 ins2 b1 disc1 sel2 ins2b c1 sel1 sel2
permutation ins1 ins2 b1 disc1 b2 disc2 c2 c1 sel1 sel2

# If DISCARD is rolled back, after processing an invalidation message for the
# table from another session, this session's original data is restored
permutation ins2 b2 disc2 alter1 used2 r2 sel2 ins2
permutation ins2 b2 sp2 disc2 alter1 used2 rsp2 sel2 c2 sel2 ins2

# ANALYZE and VACUUM don't block, or wait for, other sessions using the table
permutation ins1 ins2 b1 analyze1 analyze2 c1
permutation ins1 b2 ins2 vacuum1 c2
permutation ins1 b2 ins2 analyze1 c2

# DROP TABLE in another session removes this session's data too, and is
# processed transactionally
permutation ins1 used1 drop2 used1
permutation ins1 used1 b1 drop2 used1 r1 used1
permutation ins1 b1 used1 sp1 drop2 used1 rsp1 used1 r1 used1
permutation ins1 b1 sp1 drop2 used1 rel1 used1 c1 used1
permutation ins1 b1 sel1 drop2 c1 used1

# DISCARD skips relations dropped concurrently by another session, whether
# the DROP commits before DISCARD starts, or while DISCARD waits for a lock
permutation ins1 insd1 b1 sel1 dropd2 disc1 used1 c1 used1
permutation ins1 b2 drop2 disc1 c2 used1

# If a session misses the invalidation message for a dropped table, because the
# queue overflowed, it checks all the tables that it is using
permutation ins2 insd2 insp2 drop1 flood1 used2 selp2 insd2

# DROP TABLE in the same session, rolled back or committed, in
# subtransactions
permutation ins1 b1 sp1 drop1 rsp1 sel1 sp1 drop1 rel1 used1 r1 sel1
permutation ins1 b1 sp1 drop1 rel1 c1 used1

# Two-phase commit is not allowed after using a global temporary table, but
# processing invalidations for a global temporary table dropped by another
# session is OK
permutation create1 drop2_2 b1 prep1 cprep1
permutation create1 b1 drop2_2 prep1 cprep1
permutation create1 b1 drop2_2 sel1 prep1
permutation create1 b1 drop2_1 prep1

# pg_global_temp_tables shows each session's own state of the tables
permutation ins1 views1 views2 insp2 views2 disc1 views1 views2

# TRUNCATE only affects the session's own data, and only takes
# RowExclusiveLock, so it doesn't block, or get blocked by, other sessions
# using the table, or truncating it at the same time
permutation ins1 ins2 b1 sel1 trunc2 sel2 c1 sel1 used2
permutation ins1 ins2 b2 trunc2 ins1b sel1 sel2 c2 sel1 sel2
permutation ins1 ins2 b1 trunc1 b2 trunc2 c1 c2 sel1 sel2
permutation insp1 insp2 b1 selp1 truncp2 selp2 c1 selp1 selp2

# ... but it does conflict with DDL and explicit table locks
permutation ins2 b1 lock1 trunc2 c1 sel2
permutation ins2 b2 trunc2 drop1 c2 used2
