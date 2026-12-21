# Test column and extended statistics on global temporary tables used by more
# than one session
#
# Each session's statistics are stored in its own private contents of the
# global temporary catalogs pg_global_temp_statistic and
# pg_global_temp_statistic_ext_data, so ANALYZE in one session doesn't affect
# another session's statistics, and sessions can ANALYZE the same table
# concurrently.  When another session drops a table or statistics object, it
# can't delete this session's statistics, so this session deletes them itself.
# Likewise, when another session changes the type of a column, this session's
# statistics for the table become stale, so it ignores and deletes them.

# Note: c is wide enough for its estimated width, and hence the row estimates
# made without statistics, not to depend on the database encoding.

setup
{
  CREATE GLOBAL TEMP TABLE gtt (a int, b int, c varchar(1000));
  CREATE STATISTICS gtt_stats ON a, b FROM gtt;
  CREATE GLOBAL TEMP TABLE gtt_parted (a int, b int) PARTITION BY LIST (a);
  CREATE GLOBAL TEMP TABLE gtt_p1 PARTITION OF gtt_parted FOR VALUES IN (1);
  CREATE GLOBAL TEMP TABLE gtt_p2 PARTITION OF gtt_parted FOR VALUES IN (2);

  -- This session's statistics for gtt, as seen in pg_stats and pg_stats_ext
  CREATE VIEW gtt_stats_view AS
    SELECT attname AS name, n_distinct::text, most_common_vals::text
      FROM pg_stats WHERE tablename = 'gtt'
    UNION ALL
    SELECT statistics_name, n_distinct::text, NULL
      FROM pg_stats_ext WHERE tablename = 'gtt';

  -- Number of rows in this session's statistics catalogs
  CREATE VIEW gtt_stats_rows AS
    SELECT (SELECT count(*) FROM pg_global_temp_statistic) AS stats,
           (SELECT count(*) FROM pg_global_temp_statistic_ext_data) AS ext_data;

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

  -- The setup session has initialized the relations; make sure that it
  -- doesn't count as another session using them
  DISCARD GLOBAL TEMP;
}

teardown
{
  DROP VIEW gtt_stats_view, gtt_stats_rows;
  DROP FUNCTION row_estimate(text);
  DROP TABLE IF EXISTS gtt, gtt_parted;
}

session s1
step b1 { BEGIN; }
step c1 { COMMIT; }
step ins1 { INSERT INTO gtt SELECT x % 4, x % 4, x % 4 FROM generate_series(1, 100) x; }
step an1 { ANALYZE gtt; }
step trunc1 { TRUNCATE gtt; }
step stats1 { SELECT * FROM gtt_stats_view ORDER BY 1; }
step est1 { SELECT row_estimate('SELECT * FROM gtt WHERE a = ''1'''); }
step rows1 { SELECT * FROM gtt_stats_rows; }
step disc1 { DISCARD GLOBAL TEMP; }
step r1 { ROLLBACK; }
step prep1 { PREPARE TRANSACTION 'gtt_stats'; }
step cprep1 { COMMIT PREPARED 'gtt_stats'; }
step rprep1 { ROLLBACK PREPARED 'gtt_stats'; }
step parted1
{
  INSERT INTO gtt_parted SELECT x % 2 + 1, x FROM generate_series(1, 100) x;
  ANALYZE gtt_parted;
  TRUNCATE gtt_parted;
}
step partedstats1
{
  SELECT tablename, attname, inherited FROM pg_stats
   WHERE tablename LIKE 'gtt_p%' ORDER BY 1, 2, 3;
}

session s2
step b2 { BEGIN; }
step c2 { COMMIT; }
step r2 { ROLLBACK; }
step ins2 { INSERT INTO gtt SELECT x % 10, x % 10, x % 10 FROM generate_series(1, 100) x; }
step an2 { ANALYZE gtt; }
step stats2 { SELECT * FROM gtt_stats_view ORDER BY 1; }
step est2 { SELECT row_estimate('SELECT * FROM gtt WHERE a = ''1'''); }
step dropstats2 { DROP STATISTICS gtt_stats; }
step drop2 { DROP TABLE gtt; }
step type2 { ALTER TABLE gtt ALTER COLUMN a TYPE text; }
step typemod2 { ALTER TABLE gtt ALTER COLUMN c TYPE varchar(2000); }
step addcol2 { ALTER TABLE gtt ADD COLUMN d float8 DEFAULT random(); }
step parteddrop2 { DROP TABLE gtt_parted; }
step partedtype2 { ALTER TABLE gtt_parted ALTER COLUMN b TYPE text; }

# Each session has its own statistics, used by its own planner
permutation ins1 an1 stats2 ins2 an2 stats1 stats2 est1 est2

# Sessions can ANALYZE the same table concurrently (only AccessShareLock is
# needed), and rollback only affects the session's own statistics
permutation ins1 ins2 b2 an2 an1 stats1 stats2 c2 stats2
permutation ins1 ins2 an1 b2 an2 stats2 est2 c2 stats1
permutation ins1 an1 ins2 b2 an2 r2 stats2 stats1

# Dropping the table in another session deletes this session's statistics
permutation ins1 an1 rows1 drop2 rows1

# Dropping a statistics object in another session hides this session's data
# for it, which is deleted when a global temporary table is next dropped
permutation ins1 an1 rows1 dropstats2 stats1 rows1 drop2 rows1

# DROP STATISTICS waits for an ANALYZE in progress in another session
# (which holds a lock on the statistics object), and ANALYZE waits for a DROP
# STATISTICS in progress, and then skips the dropped object.  Either way, no
# orphaned extended statistics data is left behind.
permutation ins1 b2 ins2 an2 dropstats2 an1 c2 rows1 stats1
permutation ins2 b1 ins1 an1 dropstats2 c1 rows1 stats1

# Changing the type of a column in another session makes this session's
# statistics for the table stale.  They are ignored by the planner, and
# deleted at the start of the next command.  If that deletion is rolled back,
# it is redone.  The table can then be analyzed again.
permutation ins1 an1 trunc1 est1 type2 est1 stats1 rows1 ins1 an1 stats1
permutation ins1 an1 trunc1 type2 b1 rows1 r1 rows1
permutation ins1 an1 trunc1 b1 rows1 type2 stats1 rows1 r1 rows1 est1

# If the change is seen while planning a query (after waiting for the lock
# on the table), the stale statistics are ignored by that query
permutation ins1 an1 trunc1 est1 b2 type2 est1 c2 rows1

# This also applies to the parent and partitions of a partitioned table
permutation parted1 partedstats1 partedtype2 partedstats1

# Any change to a column's type, even one that doesn't rewrite it, makes the
# statistics stale, since it changes the attribute versions, but adding a
# column doesn't
permutation ins1 an1 trunc1 addcol2 stats1 typemod2 stats1

# A transaction that only reads the statistics catalogs can be prepared, even
# if that is the first time that the session has used them.  Both sessions can
# continue to use the statistics catalogs while it is prepared.
permutation b1 stats1 prep1 ins1 an1 stats1 ins2 an2 stats2 cprep1 stats1
permutation ins1 an1 b1 stats1 prep1 disc1 stats1 drop2 cprep1

# A transaction that has modified them cannot be prepared
permutation ins1 b1 an1 stats1 prep1 stats1
permutation ins1 an1 b1 stats1 disc1 prep1 stats1

# If a transaction that deleted stale statistics is prepared, the statistics
# are still there until it is committed, and are not deleted if it is rolled
# back, but they must still be ignored by the planner.  The table can then be
# analyzed again.
permutation ins1 an1 trunc1 type2 b1 prep1 est1 rprep1 est1 rows1 ins1 an1
            stats1 rows1
permutation ins1 an1 trunc1 type2 b1 prep1 est1 cprep1 est1 rows1

# Likewise, if a transaction that deleted statistics for a dropped table is
# prepared, dropping another table doesn't cause this session to try to delete
# them again, which would have to wait for the prepared transaction
permutation ins1 an1 parted1 drop2 b1 prep1 parteddrop2 rows1 cprep1 rows1
