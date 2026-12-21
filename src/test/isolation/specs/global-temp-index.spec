# Test indexes on global temporary tables created while another session
# uses the table
#
# When an index is created, other sessions that already have data in the
# table get an empty index that is marked invalid and not ready (so it is not
# used for queries, and not maintained by inserts), until they REINDEX.
# Other sessions with no data in the table get a valid, empty index.

setup
{
  CREATE GLOBAL TEMP TABLE gtt (a int, b text);
  CREATE GLOBAL TEMP TABLE gtt_parted (a int, b text) PARTITION BY LIST (a);
  CREATE GLOBAL TEMP TABLE gtt_part1 PARTITION OF gtt_parted FOR VALUES IN (1);
  CREATE GLOBAL TEMP TABLE gtt_part2 PARTITION OF gtt_parted FOR VALUES IN (2);
  CREATE GLOBAL TEMP TABLE gtt_part3 (a int, b text);
  CREATE GLOBAL TEMP TABLE gtt_reuse (a varchar(10) PRIMARY KEY);

  -- Index state in pg_index and in this session, and the number of rows
  -- found by an index scan using it (NULL if it can't be used)
  CREATE FUNCTION idx_state(idx regclass,
                            OUT global_valid bool, OUT global_ready bool,
                            OUT local_valid bool, OUT local_ready bool)
  LANGUAGE sql AS
  $$
    SELECT i.indisvalid, i.indisready, t.indisvalid, t.indisready
      FROM pg_index i, pg_global_temp_index_info(i.indexrelid) t
     WHERE i.indexrelid = idx
  $$;

  DISCARD GLOBAL TEMP;
}

teardown
{
  DROP FUNCTION idx_state(regclass);
  DROP TABLE gtt, gtt_parted, gtt_part3, gtt_reuse;
}

session s1
setup { SET enable_seqscan = off; SET enable_bitmapscan = off; }
step ins1 { INSERT INTO gtt SELECT x, 's1 row ' || x FROM generate_series(1, 10) x; }
step idx1 { CREATE INDEX gtt_b_idx ON gtt (b); }
step uidx1 { CREATE UNIQUE INDEX gtt_a_uidx ON gtt (a); }
step trunc1 { TRUNCATE gtt; }
step pk1 { ALTER TABLE gtt ADD CONSTRAINT gtt_pkey PRIMARY KEY (a); }
step dropidx1 { DROP INDEX gtt_b_idx; }
step sel1 { SELECT * FROM gtt WHERE b = 's1 row 5'; }
step state1 { SELECT * FROM idx_state('gtt_b_idx'); }
step pidx1 { CREATE INDEX gtt_part1_a_idx ON gtt_part1 (a); }
step ppidx1 { CREATE INDEX gtt_parted_a_idx ON gtt_parted (a); }
step p3idx1 { CREATE INDEX gtt_part3_a_idx ON gtt_part3 (a); }
step ponly1 { CREATE INDEX gtt_parted_a_idx ON ONLY gtt_parted (a); }
step pidx1b { CREATE INDEX gtt_part2_a_idx ON gtt_part2 (a); }
step pattach1
{
  ALTER INDEX gtt_parted_a_idx ATTACH PARTITION gtt_part1_a_idx;
  ALTER INDEX gtt_parted_a_idx ATTACH PARTITION gtt_part2_a_idx;
}
step pstate1
{
  SELECT 'gtt_parted_a_idx' AS idx, * FROM idx_state('gtt_parted_a_idx')
  UNION ALL
  SELECT 'gtt_part1_a_idx', * FROM idx_state('gtt_part1_a_idx')
  UNION ALL
  SELECT 'gtt_part2_a_idx', * FROM idx_state('gtt_part2_a_idx');
}
step b1 { BEGIN; }
step c1 { COMMIT; }
step ridx1 { CREATE INDEX gtt_reuse_a_idx ON gtt_reuse (a varchar_pattern_ops); }
step altype1 { ALTER TABLE gtt_reuse ALTER COLUMN a TYPE varchar(20); }

session s2
setup { SET enable_seqscan = off; SET enable_bitmapscan = off; }
step b2 { BEGIN; }
step c2 { COMMIT; }
step ins2 { INSERT INTO gtt SELECT x, 's2 row ' || x FROM generate_series(1, 10) x; }
step ins2more { INSERT INTO gtt VALUES (11, 's2 row 11'); }
step ins2dup { INSERT INTO gtt VALUES (1, 's2 dup'); }
step deldup2 { DELETE FROM gtt WHERE b = 's2 dup'; }
step r2 { ROLLBACK; }
step open2 { SELECT count(*) FROM gtt; }
step pkstate2 { SELECT * FROM idx_state('gtt_pkey'); }
step ropen2 { SELECT count(*) FROM gtt_reuse; }
step rins2 { INSERT INTO gtt_reuse VALUES ('x'); }
step rsel2 { SELECT * FROM gtt_reuse WHERE a = 'x'; }
step raltype2 { ALTER TABLE gtt_reuse ALTER COLUMN a TYPE varchar(20); }
step rsel2b { SELECT * FROM gtt_reuse WHERE a LIKE 'x%'; }
step state2 { SELECT * FROM idx_state('gtt_b_idx'); }
step ustate2 { SELECT * FROM idx_state('gtt_a_uidx'); }
step plan2 { EXPLAIN (COSTS OFF) SELECT * FROM gtt WHERE b = 's2 row 5'; }
step sel2 { SELECT * FROM gtt WHERE b IN ('s2 row 5', 's2 row 11') ORDER BY a; }
step reidx2 { REINDEX INDEX gtt_b_idx; }
step ureidx2 { REINDEX INDEX gtt_a_uidx; }
step reidxt2 { REINDEX TABLE gtt; }
step del2 { DELETE FROM gtt; }
step vac2 { VACUUM gtt; }
step disc2 { DISCARD GLOBAL TEMP; }
step trunc2 { TRUNCATE gtt; }
step repack2 { REPACK gtt; }
step clus2 { CLUSTER gtt USING gtt_b_idx; }
step effidx2
{
  SELECT indexrelid::regclass AS idx, indisvalid, indisready
    FROM pg_effective_index
   WHERE indrelid IN ('gtt'::regclass, 'gtt_parted'::regclass,
                     'gtt_part1'::regclass, 'gtt_part2'::regclass)
   ORDER BY 1;
}
step pins2 { INSERT INTO gtt_parted VALUES (1, 's2 p1'), (2, 's2 p2'); }
step pidx2 { CREATE INDEX gtt_parted_a_idx ON gtt_parted (a); }
step pstate2
{
  SELECT 'gtt_parted_a_idx' AS idx, * FROM idx_state('gtt_parted_a_idx')
  UNION ALL
  SELECT 'gtt_part1_a_idx', * FROM idx_state('gtt_part1_a_idx')
  UNION ALL
  SELECT 'gtt_part2_a_idx', * FROM idx_state('gtt_part2_a_idx');
}
step preidx2 { REINDEX INDEX gtt_part1_a_idx; }
step preidx2b { REINDEX INDEX gtt_part2_a_idx; }
step popen2 { SELECT pg_relation_size('gtt_parted_a_idx'); }
step pattach2 { ALTER INDEX gtt_parted_a_idx ATTACH PARTITION gtt_part1_a_idx; }
step p3ins2 { INSERT INTO gtt_part3 VALUES (3, 's2 p3'); }
step p3attach2 { ALTER TABLE gtt_parted ATTACH PARTITION gtt_part3 FOR VALUES IN (3); }
step p3reidx2 { REINDEX INDEX gtt_part3_a_idx; }
step p3attachidx2 { ALTER INDEX gtt_parted_a_idx ATTACH PARTITION gtt_part3_a_idx; }
step p3state2
{
  SELECT c.relname AS idx, s.*
    FROM pg_class c, idx_state(c.oid) s
   WHERE c.relname ~ '^gtt_part(ed|3)_a_idx' ORDER BY 1;
}

# s2 has no data when the index is created: it gets a valid empty index,
# maintained by later inserts
permutation idx1 state2 ins2 state2 plan2 sel2
permutation ins1 idx1 ins2 sel1 sel2

# s2 has data when the index is created: the index is invalid and not ready
# in s2 (even before s2 opens it), until s2 rebuilds it
permutation ins2 ins1 idx1 state1 state2 plan2 sel2 ins2more sel2
            reidx2 state2 plan2 sel2
permutation ins2 idx1 ins2more reidxt2 state2 plan2 sel2

# ... or until s2 no longer has data
permutation ins2 idx1 del2 state2 vac2 state2 disc2 state2 ins2 state2 sel2

# s2 adds data in a transaction (CREATE INDEX waits for it to commit)
permutation b2 ins2 idx1 c2 state2 sel2

# Unique index: not enforced in s2 until rebuilt, and the rebuild fails if
# s2's data is not unique
permutation ins2 uidx1 ustate2 ins2dup ureidx2 deldup2 ureidx2 ustate2 ins2dup

# Dropping an index that is invalid in another session
permutation ins2 idx1 state2 dropidx1 plan2 sel2

# Partitioned indexes: s1 creates an index on a partition while s2 has data
# in it, so it is invalid in s2.  If s2 then creates a partitioned index that
# attaches it, the partitioned index is only marked invalid in s2, not in
# pg_index or in other sessions.  Unlike permanent tables, rebuilding the
# partition's index makes the partitioned index valid again in s2, since a
# partitioned index's validity in a session is derived from pg_index and the
# validity of its leaf indexes in that session.  Attaching the partition's
# index again is then a no-op.
permutation pins2 pidx1 pidx2 pstate1 pstate2 preidx2 pstate2 pattach2 pstate2

# Attaching a partition whose index is only invalid in s2 (because s2 had
# data when s1 built it) reuses that index rather than creating a new one
# visible to all sessions, and the partitioned index becomes invalid in s2
# only, until s2 rebuilds the partition's index and attaches it again.
permutation p3ins2 ppidx1 p3idx1 p3attach2 p3state2 pstate1 p3reidx2
            p3attachidx2 p3state2

# s1 creates a partitioned index while s2 has data in the partitions: the
# partitions' indexes are invalid in s2, and so is the partitioned index,
# both before and after s2 opens it, until s2 rebuilds all the partitions'
# indexes
permutation pins2 ppidx1 pstate2 popen2 pstate2 preidx2 pstate2 preidx2b
            pstate2

# s2 opens a partitioned index while it is incomplete (invalid in pg_index),
# then s1 completes it: it becomes valid in s2 (which has no data), but stays
# invalid in s2 if it has data in a partition
permutation ponly1 popen2 pidx1 pidx1b pattach1 pstate1 pstate2
permutation pins2 ponly1 popen2 pidx1 pidx1b pattach1 pstate1 pstate2
            preidx2 pstate2

# pg_effective_index shows indexes as invalid in s2 if s2 had data when they
# were created, even before s2 has opened them
permutation ins2 idx1 effidx2 reidx2 effidx2
permutation pins2 ppidx1 effidx2

# TRUNCATE in s2 rebuilds its (now empty) copy of the index, so it becomes
# valid in s2
permutation ins2 idx1 state2 trunc2 state2 ins2more plan2 sel2

# REPACK in s2 rebuilds all its indexes, so the index becomes valid in s2.
# CLUSTER cannot use the index while it is invalid in s2.
permutation ins2 idx1 clus2 repack2 state2 plan2 sel2 clus2 state2

# s2 has opened the table, but has no data, when s1 adds a primary key, and s2
# then first uses the index in a transaction that rolls back: the index
# remains valid in s2, and uniqueness is enforced, even though s2's copy of
# the table is no longer empty (it contains dead tuples)
permutation open2 pk1 b2 ins2 r2 pkstate2 ins2 ins2dup

# As above, but s2 does have data when s1 creates the index, and s2 first uses
# the index in a transaction that discards and then restores that data: the
# index must be invalid in s2
permutation ins2 idx1 b2 disc2 ins2more state2 r2 state2 sel2

# Likewise if the index had already been marked invalid in this session, and
# for any partitioned index that it belongs to
permutation ins2 idx1 ins2more state2 b2 disc2 ins2more state2 sel2 r2 state2
            sel2
permutation pins2 ppidx1 pins2 pstate2 b2 disc2 pins2 pstate2 r2 pstate2
permutation pins2 ppidx1 pins2 pstate2 b2 disc2 pins2 c2 pstate2

# s1 changes a column's type without a rewrite, recreating the index, while s2
# has opened the table, but has no data in it, and is waiting to insert
permutation ropen2 b1 altype1 rins2 c1 rsel2 rins2

# s1 creates an index while s2 has data, and then s2 changes the column's type
# without a rewrite, before it has opened the index: s2 must rebuild the index,
# rather than reuse its storage
permutation rins2 ridx1 raltype2 rsel2b

# s2 rebuilds an invalid index, and then inserts more data in the same
# transaction, which must be added to the index
permutation ins2 idx1 b2 reidx2 ins2more c2 state2 sel2

# s2 discards its data, and then receives an invalidation message for the
# table's indexes from s1, before it reopens the table in the same transaction
permutation idx1 ins2 b2 disc2 trunc1 ins2 sel2 c2 state2 sel2
