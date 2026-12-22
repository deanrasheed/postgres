# Test rewriting global temporary tables (REPACK, CLUSTER, VACUUM FULL, SET
# TABLESPACE, and ALTER TABLE) while other sessions are using them
#
# A rewrite only replaces the rewriting session's storage, so other sessions
# keep their own data.  REPACK, CLUSTER, and VACUUM FULL only take
# ShareUpdateExclusiveLock on a global temporary table, so they don't block,
# or get blocked by, other sessions reading and writing the table, but they
# do conflict with VACUUM, another rewrite, and DDL.
#
# ALTER TABLE commands that rewrite the table change its definition for all
# sessions, so they are only allowed if no other session has data in the
# table.

setup
{
  CREATE GLOBAL TEMP TABLE gtt (key int PRIMARY KEY, val text);
  CREATE INDEX gtt_val_idx ON gtt (val);
  CREATE ACCESS METHOD gtt_heap2 TYPE TABLE HANDLER heap_tableam_handler;

  -- This session's global temporary relations
  CREATE VIEW gtt_used AS
    SELECT oid::regclass AS rel, has_data FROM pg_global_temp_relations()
     WHERE oid >= 16384;  -- ignore the global temporary system catalogs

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
  DROP ACCESS METHOD gtt_heap2;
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
step mkts1 { CREATE TABLESPACE regress_gtt_tblspc LOCATION ''; }
step ts1 { ALTER TABLE gtt SET TABLESPACE regress_gtt_tblspc; }
step tsidx1 { ALTER INDEX gtt_pkey SET TABLESPACE regress_gtt_tblspc; }
step tsdef1
{
  ALTER TABLE gtt SET TABLESPACE pg_default;
  ALTER INDEX gtt_pkey SET TABLESPACE pg_default;
}
step dropts1 { DROP TABLESPACE regress_gtt_tblspc; }
step where1 { SELECT * FROM gtt_tablespaces ORDER BY 1; }
step alter1
{
  ALTER TABLE gtt ALTER COLUMN key TYPE bigint,
    ADD COLUMN extra int DEFAULT (random() * 0)::int + 42;
}
step setam1 { ALTER TABLE gtt SET ACCESS METHOD gtt_heap2; }
step altts1
{
  ALTER TABLE gtt ALTER COLUMN key TYPE bigint,
    SET TABLESPACE regress_gtt_tblspc;
}
step pmk1
{
  CREATE GLOBAL TEMP TABLE gttp (a int, b varchar(10)) PARTITION BY LIST (a);
  CREATE INDEX gttp_b_idx ON gttp (b);
}
step pts1
{
  ALTER TABLE gttp SET TABLESPACE regress_gtt_tblspc;
  ALTER INDEX gttp_b_idx SET TABLESPACE regress_gtt_tblspc;
}
step nmk1
{
  CREATE GLOBAL TEMP TABLE gttn (a int, b varchar(10));
  CREATE INDEX gttn_b_idx ON gttn (b);
}
step nts1
{
  ALTER TABLE gttn SET TABLESPACE regress_gtt_tblspc;
  ALTER INDEX gttn_b_idx SET TABLESPACE regress_gtt_tblspc;
}
step cat1
{
  SELECT regexp_replace(c.relname, '\d+', 'NNN') AS relname, t.spcname
    FROM pg_class c LEFT JOIN pg_tablespace t ON t.oid = c.reltablespace
   WHERE c.relname ~ '^gtt[np]' OR
         c.oid IN (SELECT reltoastrelid FROM pg_class WHERE relname ~ '^gtt[np]')
   ORDER BY 1;
}
step pdrop1 { DROP TABLE gttp; }
step ndrop1 { DROP TABLE gttn; }
step disc1 { DISCARD GLOBAL TEMP; }
step def1
{
  SELECT a.attname, format_type(a.atttypid, a.atttypmod), am.amname
    FROM pg_attribute a, pg_class c, pg_am am
   WHERE a.attrelid = 'gtt'::regclass AND a.attnum > 0 AND
         NOT a.attisdropped AND c.oid = a.attrelid AND am.oid = c.relam
   ORDER BY a.attnum;
}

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
step del2 { DELETE FROM gtt; }
step sel2x { SELECT key, pg_typeof(key), val, extra FROM gtt ORDER BY key; }
step popen2 { SELECT * FROM gttp; }
step pmk2
{
  CREATE GLOBAL TEMP TABLE gttp1 PARTITION OF gttp FOR VALUES IN (1);
}
step nins2 { INSERT INTO gttn VALUES (1, 'x'), (2, 'y'); }
step ntoast2 { ALTER TABLE gttn ADD COLUMN c text; }
step ntype2 { ALTER TABLE gttn ALTER COLUMN b TYPE varchar(20); }
step nrew2 { ALTER TABLE gttn ALTER COLUMN a TYPE bigint; }
step nsel2
{
  SET LOCAL enable_seqscan = off;
  SET LOCAL enable_bitmapscan = off;
  SELECT a, b FROM gttn WHERE b = 'x';
}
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

# After the table or an index has been moved by another session, DDL in a
# session that still has its storage in the old tablespace uses the new
# tablespace from pg_class, when creating a partition and its indexes, adding a
# TOAST table, or recreating an index after a column type change
permutation mkts1 pmk1 popen2 pts1 pmk2 cat1 pdrop1 used2 dropts1
permutation mkts1 nmk1 disc1 nins2 nts1 ntoast2 cat1 b2 nsel2 c2 ndrop1
            used2 dropts1
permutation mkts1 nmk1 disc1 nins2 nts1 ntype2 cat1 b2 nsel2 c2 ndrop1
            used2 dropts1

# A rewriting ALTER TABLE fails if another session has data in the table
permutation ins1 ins2 alter1 setam1 def1 sel1 sel2
permutation ins1 ins2 del2 alter1 setam1 def1 sel1 sel2
permutation ins1 b2 ins2 alter1 c2 def1 sel1 sel2

# It succeeds if other sessions have no data in the table, including when they
# have empty storage for it (which isn't rewritten), and those sessions then
# use the new definition
permutation ins1 ins2 del2 vac2 alter1 setam1 def1 sel1 ins2b sel2x
permutation ins1 ins2 disc2 alter1 setam1 def1 sel1 ins2b sel2x

# A session that has only read the table blocks the ALTER TABLE until its
# transaction ends, but doesn't make it fail
permutation ins1 b2 sel2 alter1 c2 def1 sel1 ins2b sel2x

# A rewriting ALTER TABLE that also changes the tablespace sets it in pg_class
# too, so sessions that start using the table later use the new tablespace
permutation mkts1 ins1 altts1 where1 ins2 where2 sel2 tsdef1 where1 disc2 dropts1

# Without that, the tablespace in pg_class is unchanged, even if this session's
# storage is still in the old tablespace
permutation mkts1 nmk1 disc1 nins2 nts1 nrew2 cat1 b2 nsel2 c2 ndrop1 used2
            dropts1
