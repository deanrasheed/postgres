# Test global temporary relations

setup {
  CREATE GLOBAL TEMP TABLE tmp (key int PRIMARY KEY, val text);

  CREATE GLOBAL TEMP TABLE tmp_parted (key int PRIMARY KEY, val text) PARTITION BY LIST (key);
  CREATE GLOBAL TEMP TABLE tmp_p1 PARTITION OF tmp_parted FOR VALUES IN (1);
  CREATE GLOBAL TEMP TABLE tmp_p2 PARTITION OF tmp_parted FOR VALUES IN ((2), (3));
}

teardown {
  DROP TABLE tmp, tmp_parted;
}

session s1
# Transaction control
step b1 { BEGIN; }
step c1 { COMMIT; }
step r1 { ROLLBACK; }
step sp1 { SAVEPOINT sp; }
step rsp1 { ROLLBACK TO SAVEPOINT sp; }
step prep1 { PREPARE TRANSACTION 'tx'; }
step cprep1 { COMMIT PREPARED 'tx'; }

# Test basic effects
step ins1 { INSERT INTO tmp VALUES (1, 's1'); }
step sel1 { SELECT * FROM tmp; }
step ins1p1 { INSERT INTO tmp_parted VALUES (1, 's1 p1'); }
step ins1p2 { INSERT INTO tmp_parted VALUES (2, 's1 p2'); }
step sel1p { SELECT tableoid::regclass, * FROM tmp_parted; }

# Test prevention of ALTER TABLE with rewrite, and of adding constraints, if
# another session has data
step create1 { CREATE GLOBAL TEMP TABLE tmp2 (key int, val text, icol int, bcol box); }
step ins1_2 { INSERT INTO tmp2 VALUES (1, 's1'); }
step alter1a { ALTER TABLE tmp2 ALTER COLUMN key SET DATA TYPE numeric; }
step alter1b { ALTER TABLE tmp2 ALTER COLUMN val SET NOT NULL; }
step alter1c { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_nn NOT NULL key; }
step alter1d { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_chk CHECK (key > 0); }
step alter1e { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_pk PRIMARY KEY (key); }
step alter1f { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_un UNIQUE (val); }
step alter1g { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_fk FOREIGN KEY (icol) REFERENCES tmp; }
step alter1h { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_ex EXCLUDE USING gist (bcol WITH &&); }
step alter1i { ALTER TABLE tmp2 ADD CONSTRAINT tmp2_un_c UNIQUE USING INDEX tmp2_un; }
step seltype1 { SELECT key, pg_typeof(key), val FROM tmp2; }
step drop1 { DROP TABLE tmp2; }
step uniq_idx1 { CREATE UNIQUE INDEX tmp2_un ON tmp2(val); }
step idx_info1 {
  SELECT i.indisvalid AS global_valid, i.indisready AS global_ready,
         t.indisvalid AS local_valid, t.indisready AS local_ready
    FROM pg_index i, LATERAL pg_global_temp_index_info(i.indexrelid) t
   WHERE i.indexrelid = 'tmp2_un'::regclass;
}

# Test concurrent ON COMMIT DELETE ROWS
step create1dr { CREATE GLOBAL TEMP TABLE tmp2 (key int, val text) ON COMMIT DELETE ROWS; }
step sel1_2 { SELECT * FROM tmp2; }

# Test local DISCARD
step disc1 { DISCARD GLOBAL TEMP; }

# Test ALTER DOMAIN validation
step dom_create1 {
  CREATE DOMAIN gtt_dom AS int;
  CREATE GLOBAL TEMP TABLE tmp3 (a gtt_dom);
}
step dom_chk1 { ALTER DOMAIN gtt_dom ADD CONSTRAINT gtt_dom_chk CHECK (VALUE > 0); }
step dom_nn1 { ALTER DOMAIN gtt_dom SET NOT NULL; }
step dom_drop1 { DROP TABLE tmp3; DROP DOMAIN gtt_dom; }

# Test concurrent ANALYZE
step analyze1 { ANALYZE tmp; }

# Test DROP from other backend
step used1 {
  SELECT regexp_replace(oid::regclass::text, '_(\d+)', '_NNN', 'g')
    FROM pg_global_temp_relations()
   ORDER BY 1;
}

# Test val index
step idx1 { CREATE INDEX tmp_val_idx ON tmp(val); }
step sel1_idx {
  SET enable_seqscan = off;
  SET enable_bitmapscan = off;
  EXPLAIN (COSTS OFF)
  SELECT * FROM tmp WHERE val = 's1';
  SELECT * FROM tmp WHERE val = 's1';
}

session s2
# Transaction control
step b2 { BEGIN; }
step c2 { COMMIT; }
step r2 { ROLLBACK; }
step sp2 { SAVEPOINT sp; }
step rsp2 { ROLLBACK TO SAVEPOINT sp; }

# Test basic effects
step ins2 { INSERT INTO tmp VALUES (1, 's2'); }
step sel2 { SELECT * FROM tmp; }
step ins2p1 { INSERT INTO tmp_parted VALUES (1, 's2 p1'); }
step ins2p2 { INSERT INTO tmp_parted VALUES (2, 's2 p2'); }
step sel2p { SELECT tableoid::regclass, * FROM tmp_parted; }

# Test prevention of ALTER TABLE with rewrite, and of adding constraints, if
# another session has data
step ins2_2 { INSERT INTO tmp2 VALUES (1, 's2'); }
step del2_2 { DELETE FROM tmp2; }
step vac2_2 { VACUUM tmp2; }
step seltype2 { SELECT key, pg_typeof(key), val FROM tmp2; }
step uniq_reidx2 { REINDEX INDEX tmp2_un; }
step idx_info2 {
  SELECT i.indisvalid AS global_valid, i.indisready AS global_ready,
         t.indisvalid AS local_valid, t.indisready AS local_ready
    FROM pg_index i, LATERAL pg_global_temp_index_info(i.indexrelid) t
   WHERE i.indexrelid = 'tmp2_un'::regclass;
}

# Test concurrent ON COMMIT DELETE ROWS
step sel2_2 { SELECT * FROM tmp2; }

# Test GTT inval in prepared transaction
step drop2 { DROP TABLE tmp2; }

# Test local DISCARD
step disc2 { DISCARD GLOBAL TEMP; }

# Test ALTER DOMAIN validation
step dom_ins2 { INSERT INTO tmp3 VALUES (-1); }
step dom_ins2null { INSERT INTO tmp3 VALUES (NULL); }

# Test val index
step sel2_idx {
  SET enable_seqscan = off;
  SET enable_bitmapscan = off;
  EXPLAIN (COSTS OFF)
  SELECT * FROM tmp WHERE val = 's2';
  SELECT * FROM tmp WHERE val = 's2';
}
step reidx2 { REINDEX INDEX tmp_val_idx; }
step analyze2 { ANALYZE tmp; }

# Test basic effects
permutation ins1 ins2 sel1 sel2
permutation ins1p1 ins1p2 ins2p1 ins2p2 sel1p sel2p

# Test rollback of GTT initialization
permutation ins1 b2 ins2 sel1 sel2 c2 sel1 sel2
permutation ins1 b2 ins2 sel1 sel2 r2 sel1 sel2
permutation ins1 b2 ins2 sel1 sel2 sp2 r2 sel1 sel2
permutation ins1 b2 sp2 ins2 sel1 sel2 rsp2 sel1 sel2 r2 sel1 sel2
permutation ins1 b2 ins2 sp2 disc2 sel2 rsp2 sel1 sel2 r2 sel1 sel2

# Test prevention of ALTER TABLE with rewrite, and of adding constraints, if
# another session has data
permutation create1 ins1_2
            alter1a alter1b alter1c alter1d alter1e alter1f alter1g alter1h
            ins2_2 seltype1 seltype2 drop1
permutation create1 ins1_2 ins2_2
            alter1a alter1b alter1c alter1d alter1e alter1f alter1g alter1h
            seltype1 seltype2 drop1
permutation create1 ins1_2 ins2_2 del2_2 vac2_2
            alter1a alter1b alter1c alter1d alter1e alter1f alter1g alter1h
            ins2_2 seltype1 seltype2 drop1

# Clearing has_data is deferred until commit, so DISCARD in another session
# only allows constraints to be added once it commits
permutation create1 ins1_2 ins2_2 b2 disc2 alter1d c2 drop1
permutation create1 ins1_2 ins2_2 b2 disc2 alter1d r2 drop1

# Test UNIQUE index creation while in use
permutation create1 ins1_2 ins2_2 uniq_idx1
            idx_info1 idx_info2 uniq_reidx2 idx_info2 ins2_2 drop1
permutation create1 ins1_2 ins2_2 uniq_idx1
            idx_info1 idx_info2 ins2_2 idx_info2 uniq_reidx2 drop1

# Test ADD CONSTRAINT ... USING INDEX: not allowed while another session has
# data in the table, or has opened the index (which may be invalid there, even
# if the table is now empty)
permutation create1 ins1_2 uniq_idx1 alter1i drop1
permutation create1 ins1_2 ins2_2 uniq_idx1 alter1i drop1
permutation create1 ins1_2 ins2_2 uniq_idx1 idx_info2 del2_2 vac2_2 alter1i drop1

# Test concurrent ON COMMIT DELETE ROWS
permutation create1dr b1 b2 ins1_2 ins2_2 sel1_2 sel2_2 c1 c2 sel1_2 sel2_2 drop1

# Test DROP with ON COMMIT DELETE ROWS
permutation create1dr ins1_2 ins2_2 drop1 create1dr ins1_2 ins2_2 drop1

# Test GTT inval in prepared transaction
permutation create1 drop2 b1 prep1 cprep1
permutation create1 ins1_2 b1 drop2 prep1 cprep1
permutation create1 b1 ins1_2 drop2 prep1

# Test local DISCARD, which must not block other sessions
permutation ins1 ins2 disc2 sel1 sel2 ins2 disc1 sel1 sel2 ins1 disc2 sel1 sel2
permutation ins1 ins2 b1 disc1 sel2 c1 sel1 sel2
permutation ins1 ins2 b1 disc1 b2 disc2 c2 c1 sel1 sel2

# Test ALTER DOMAIN validation against other sessions' data
permutation dom_create1 dom_chk1 dom_drop1
permutation dom_create1 dom_ins2 dom_chk1 dom_drop1
permutation dom_create1 dom_ins2null dom_nn1 dom_drop1

# Test DROP from other backend
permutation create1 ins1_2 used1 drop1 used1
permutation create1 ins1_2 used1 drop2 used1
permutation create1 ins1_2 used1 b1 drop2 used1 r1 used1
permutation create1 ins1_2 b1 used1 sp1 drop2 used1 rsp1 used1 r1 used1

# Test val index
permutation ins1 idx1 sel1_idx ins2 sel2_idx
permutation ins1 ins2 idx1 sel1_idx sel2_idx
permutation ins1 ins2 idx1 sel1_idx sel2_idx reidx2 sel2_idx
permutation ins1 ins2 idx1 sel1_idx sel2_idx analyze2 sel2_idx reidx2 sel2_idx

# Test concurrent ANALYZE, which must not block other sessions
permutation ins1 ins2 b1 analyze1 analyze2 c1
