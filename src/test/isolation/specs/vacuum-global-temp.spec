# Test vacuuming global temporary relations

setup {
  CREATE VIEW xids AS
    SELECT
      (SELECT min(t.relfrozenxid::text::bigint)
         FROM pg_class c, LATERAL pg_global_temp_relation_info(c.oid) t
        WHERE c.relpersistence = 'g'
          AND t.relfrozenxid != 0) AS local_xid,
      (SELECT min(c.relfrozenxid::text::bigint)
         FROM pg_class c
        WHERE c.relfrozenxid != 0) AS global_xid,
      (SELECT datfrozenxid::text::bigint
         FROM pg_database
        WHERE datname = current_database()) AS db_xid,
      (SELECT a.global_temp_frozenxid::text::bigint
         FROM pg_stat_activity a
        WHERE a.pid = pg_backend_pid()) AS proc_xid;

  CREATE TABLE saved_xids(local_xid bigint,
                          global_xid bigint,
                          db_xid bigint,
                          proc_xid bigint);

  CREATE FUNCTION save_xids() RETURNS void
  BEGIN ATOMIC
    DELETE FROM saved_xids;
    INSERT INTO saved_xids SELECT * FROM xids x;
  END;

  CREATE FUNCTION cmp_xids(xid1 bigint, xid2 bigint) RETURNS text
  BEGIN ATOMIC
    SELECT CASE
             WHEN xid1 < xid2 THEN 'older'
             WHEN xid1 > xid2 THEN 'younger'
             ELSE 'same'
           END;
  END;

  -- Multixact test: a table for creating multixacts, a saved copy of a
  -- session's global_temp_minmxid, and functions to save it, and to compare
  -- the database's datminmxid and the newest relminmxid of any permanent
  -- table with it
  CREATE TABLE mxtest (a int);
  INSERT INTO mxtest VALUES (1);
  CREATE TABLE saved_mxid (mxid bigint);

  CREATE FUNCTION save_mxid() RETURNS void
  BEGIN ATOMIC
    DELETE FROM saved_mxid;
    INSERT INTO saved_mxid
      SELECT min(a.global_temp_minmxid::text::bigint) FROM pg_stat_activity a;
  END;

  CREATE FUNCTION check_mxids(OUT db_mxid text, OUT newest_rel_mxid text)
  BEGIN ATOMIC
    SELECT cmp_xids(d.datminmxid::text::bigint, s.mxid),
           cmp_xids((SELECT max(c.relminmxid::text::bigint) FROM pg_class c
                      WHERE c.relminmxid != 0), s.mxid)
      FROM pg_database d, saved_mxid s
     WHERE d.datname = current_database();
  END;

  CREATE FUNCTION check_new_xids(OUT local_xid text,
                                 OUT global_xid text,
                                 OUT db_xid text,
                                 OUT proc_xid text)
  BEGIN ATOMIC
    SELECT cmp_xids(x.local_xid, s.local_xid),
           cmp_xids(x.global_xid, s.global_xid),
           cmp_xids(x.db_xid, s.db_xid),
           cmp_xids(x.proc_xid, s.proc_xid)
    FROM saved_xids s, xids x;
  END;
}

teardown {
  DROP FUNCTION save_xids, save_mxid, check_mxids, cmp_xids, check_new_xids;
  DROP TABLE mxtest, saved_mxid;
  DROP TABLE saved_xids;
  DROP VIEW xids;
}

session s1
step create { CREATE GLOBAL TEMP TABLE vactest (a int); }
step vacdml1 {
  INSERT INTO vactest SELECT * FROM generate_series(1, 10);
  DELETE FROM vactest WHERE a % 2 = 0;
  INSERT INTO vactest SELECT a * 2 FROM vactest;
}
step vac1prep { SELECT save_xids(); }
step vac1 { VACUUM (FREEZE); }
step vac1cmp { SELECT * FROM check_new_xids(); }
step drop { DROP TABLE vactest; }

session s2
step vacdml2 {
  INSERT INTO vactest SELECT * FROM generate_series(1, 10);
  UPDATE vactest SET a = a * 2 WHERE a % 2 = 1;
}
step vac2prep { SELECT save_xids(); }
step vac2 { VACUUM (FREEZE); }
step vac2cmp { SELECT * FROM check_new_xids(); }
step mxlock2 { BEGIN; SELECT * FROM mxtest FOR SHARE; }
step mxc2 { COMMIT; }
step mxsave2 { SELECT save_mxid(); }
step mxcheck2 { SELECT * FROM check_mxids(); }

session s3
step mxlock3 { BEGIN; SELECT * FROM mxtest FOR SHARE; }
step mxc3 { COMMIT; }

# Test that VACUUM advances frozen XIDs
permutation
  create vacdml1 vac1 vacdml2 vac2
  vacdml1 vac1prep vac1 vac1cmp
  vacdml2 vac2prep vac2 vac2cmp
  vacdml1 vac1prep vac1 vac1cmp
  vacdml2 vac2prep vac2 vac2cmp drop

# Test that a session's global_temp_minmxid holds back datminmxid: s1 inserts
# into its global temporary table, then s2 and s3 create a multixact, and
# VACUUM (FREEZE) advances the relminmxid of every permanent table past s1's
# value.  datminmxid stays at s1's value, until s1 freezes its table.
permutation
  create vacdml1 mxsave2 mxlock2 mxlock3 mxc2 mxc3
  vac2 mxcheck2 vac1 vac2 mxcheck2 drop
