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
  DROP FUNCTION save_xids, cmp_xids, check_new_xids;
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

# Test that VACUUM advances frozen XIDs
permutation
  create vacdml1 vac1 vacdml2 vac2
  vacdml1 vac1prep vac1 vac1cmp
  vacdml2 vac2prep vac2 vac2cmp
  vacdml1 vac1prep vac1 vac1cmp
  vacdml2 vac2prep vac2 vac2cmp drop
