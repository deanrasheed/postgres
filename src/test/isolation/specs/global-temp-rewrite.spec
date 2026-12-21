# Test rewriting global temporary tables (REPACK, CLUSTER, VACUUM FULL, and
# SET TABLESPACE) while other sessions are using them
#
# A rewrite only replaces the rewriting session's storage, so other sessions
# keep their own data.  REPACK, CLUSTER, and VACUUM FULL only take
# ShareUpdateExclusiveLock on a global temporary table, so they don't block,
# or get blocked by, other sessions reading and writing the table, but they
# do conflict with VACUUM, another rewrite, and DDL.

setup
{
  CREATE GLOBAL TEMP TABLE gtt (key int PRIMARY KEY, val text);
  CREATE INDEX gtt_val_idx ON gtt (val);

  -- This session's global temporary relations
  CREATE VIEW gtt_used AS
    SELECT oid::regclass AS rel, has_data FROM pg_global_temp_relations();

  -- The catalog and session-local tablespaces of gtt and its primary key
  CREATE VIEW gtt_tablespaces AS
    SELECT c.relname,
           coalesce(gs.spcname, 'pg_default') AS global_tablespace,
           CASE WHEN l.relfilenode IS NOT NULL
                THEN coalesce(ls.spcname, 'pg_default') END AS local_tablespace
      FROM pg_class c
           LEFT JOIN pg_tablespace gs ON gs.oid = c.reltablespace
           LEFT JOIN LATERAL pg_global_temp_relation_info(c.oid) l ON true
           LEFT JOIN pg_tablespace ls ON ls.oid = l.reltablespace
     WHERE c.relname IN ('gtt', 'gtt_pkey');

  -- The setup session has initialized the relations; make sure that it
  -- doesn't count as another session using them
  DISCARD GLOBAL TEMP;
}

teardown
{
  DROP VIEW gtt_used, gtt_tablespaces;
  DROP TABLE gtt;
}

session s1
setup { SET allow_in_place_tablespaces = true; }
step b1 { BEGIN; }
step c1 { COMMIT; }
step ins1 { INSERT INTO gtt VALUES (1, 's1 row 1'), (2, 's1 row 2'); }
step sel1 { SELECT * FROM gtt ORDER BY key; }
step repack1 { REPACK gtt; }
step vacfull1 { VACUUM FULL gtt; }
step clus1 { CLUSTER gtt USING gtt_val_idx; }
step mkts1 { CREATE TABLESPACE gtt_tblspc LOCATION ''; }
step ts1 { ALTER TABLE gtt SET TABLESPACE gtt_tblspc; }
step tsidx1 { ALTER INDEX gtt_pkey SET TABLESPACE gtt_tblspc; }
step tsdef1
{
  ALTER TABLE gtt SET TABLESPACE pg_default;
  ALTER INDEX gtt_pkey SET TABLESPACE pg_default;
}
step dropts1 { DROP TABLESPACE gtt_tblspc; }
step where1 { SELECT * FROM gtt_tablespaces ORDER BY 1; }

session s2
step b2 { BEGIN; }
step c2 { COMMIT; }
step ins2 { INSERT INTO gtt VALUES (1, 's2 row 1'), (2, 's2 row 2'); }
step ins2b { INSERT INTO gtt VALUES (3, 's2 row 3'); }
step sel2 { SELECT * FROM gtt ORDER BY key; }
step vac2 { VACUUM gtt; }
step repack2 { REPACK gtt; }
step vacfull2 { VACUUM FULL gtt; }
step addcol2 { ALTER TABLE gtt ADD COLUMN extra int DEFAULT 42; }
step clusall2 { CLUSTER; }
step used2 { SELECT * FROM gtt_used ORDER BY rel; }
step disc2 { DISCARD GLOBAL TEMP; }
step where2 { SELECT * FROM gtt_tablespaces ORDER BY 1; }
step tsdef2
{
  ALTER TABLE gtt SET TABLESPACE pg_default;
  ALTER INDEX gtt_pkey SET TABLESPACE pg_default;
}

# Each session's rewrite only affects its own data
permutation ins1 ins2 repack1 sel1 sel2 vacfull2 sel1 sel2 clus1 sel1 sel2

# A rewrite doesn't block, or get blocked by, other sessions reading and
# writing the table, but it does conflict with VACUUM and rewrites in other
# sessions
permutation ins1 ins2 b1 repack1 ins2b sel2 vac2 c1 sel1 sel2
permutation ins1 ins2 b1 clus1 repack2 c1 sel1 sel2
permutation ins1 ins2 b2 ins2b vacfull1 c2 sel1 sel2

# Missing attribute values are kept, since other sessions may still need them
permutation ins1 ins2 addcol2 vacfull2 sel1 sel2

# A database-wide CLUSTER skips global temporary tables with no data in this
# session (s2 doesn't initialize gtt)
permutation ins1 clus1 clusall2 used2 ins2 clusall2 sel1 sel2

# SET TABLESPACE moves this session's storage, and changes the tablespace in
# pg_class, but another session using the table keeps its storage in the old
# tablespace.  A session that starts using the table later uses the new
# tablespace.
permutation mkts1 ins2 ins1 ts1 tsidx1 where1 where2 ins2b sel1 sel2 tsdef1 where1 dropts1

# The tablespace cannot be dropped while another session still has storage
# there
permutation mkts1 ts1 tsidx1 ins2 where2 tsdef1 where1 dropts1 disc2 dropts1

# Moving the table back to its original tablespace, in a session that still
# has its storage there, changes the tablespace in pg_class too
permutation mkts1 ins1 ins2 ts1 tsidx1 tsdef2 where1 where2 sel2 dropts1 tsdef1 where1 dropts1
