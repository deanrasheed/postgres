# Test DDL on global temporary tables while another session uses them
#
# Session s1 runs a fixed set of DDL commands (see run_ddl()), each in its own
# subtransaction that is rolled back afterwards, and reports whether each
# command succeeded.  Each permutation first puts session s2 into a different
# state.  Commands that need to check or rebuild existing data (validating a
# constraint, building a unique index for a constraint, or rewriting the
# table) must fail if s2 has data in the table, since s1 cannot see that data.
# Commands that don't need to check existing data must succeed.

setup
{
  CREATE DOMAIN gtt_dom AS int;
  CREATE ACCESS METHOD gtt_heap2 TYPE TABLE HANDLER heap_tableam_handler;
  CREATE GLOBAL TEMP TABLE gtt_ref (a int PRIMARY KEY);
  CREATE GLOBAL TEMP TABLE gtt (a int, b int, c box, d gtt_dom);
  ALTER TABLE gtt ADD CONSTRAINT gtt_b_check CHECK (b > 0) NOT VALID;
  CREATE UNIQUE INDEX gtt_a_uidx ON gtt (a);
  CREATE GLOBAL TEMP TABLE gtt_parted (a int, b int) PARTITION BY LIST (a);
  CREATE GLOBAL TEMP TABLE gtt_part1 PARTITION OF gtt_parted FOR VALUES IN (1);
  CREATE GLOBAL TEMP TABLE gtt_part_def PARTITION OF gtt_parted DEFAULT;
  CREATE GLOBAL TEMP TABLE gtt_new_part (a int, b int);

  CREATE FUNCTION try_ddl(cmd text) RETURNS text
  LANGUAGE plpgsql AS
  $$
  BEGIN
    BEGIN
      EXECUTE cmd;
      RAISE SQLSTATE 'GTTOK';
    EXCEPTION
      WHEN SQLSTATE 'GTTOK' THEN
        RETURN 'ok';
      WHEN OTHERS THEN
        RETURN SQLERRM;
    END;
  END
  $$;

  CREATE FUNCTION run_ddl(OUT cmd text, OUT result text) RETURNS SETOF record
  LANGUAGE sql AS
  $$
    SELECT cmd, try_ddl(cmd) FROM (VALUES
      -- Need to check existing data
      ('ALTER TABLE gtt ADD CHECK (a > 0)'),
      ('ALTER TABLE gtt VALIDATE CONSTRAINT gtt_b_check'),
      ('ALTER TABLE gtt ALTER COLUMN a SET NOT NULL'),
      ('ALTER TABLE gtt ADD PRIMARY KEY (a)'),
      ('ALTER TABLE gtt ADD UNIQUE (b)'),
      ('ALTER TABLE gtt ADD UNIQUE USING INDEX gtt_a_uidx'),
      ('ALTER TABLE gtt ADD EXCLUDE USING gist (c WITH &&)'),
      ('ALTER TABLE gtt ADD FOREIGN KEY (a) REFERENCES gtt_ref'),
      ('ALTER DOMAIN gtt_dom ADD CHECK (VALUE > 0)'),
      ('ALTER DOMAIN gtt_dom SET NOT NULL'),
      ('ALTER TABLE gtt_parted ALTER COLUMN b SET NOT NULL'),
      ('ALTER TABLE gtt_parted ATTACH PARTITION gtt_new_part FOR VALUES IN (2)'),
      -- Need to rewrite the table
      ('ALTER TABLE gtt ALTER COLUMN a TYPE bigint'),
      ('ALTER TABLE gtt ADD COLUMN e float8 DEFAULT random()'),
      ('ALTER TABLE gtt ADD COLUMN e int GENERATED ALWAYS AS (a + b) STORED'),
      ('ALTER TABLE gtt SET ACCESS METHOD gtt_heap2'),
      ('ALTER TABLE gtt_parted ALTER COLUMN b TYPE bigint'),
      -- Don't need to check existing data
      ('ALTER TABLE gtt ADD CHECK (a > 0) NOT VALID'),
      ('ALTER TABLE gtt ADD NOT NULL b NOT VALID'),
      ('ALTER TABLE gtt ADD FOREIGN KEY (a) REFERENCES gtt_ref NOT VALID'),
      ('ALTER TABLE gtt ADD COLUMN e int DEFAULT 0'),
      ('ALTER TABLE gtt DROP COLUMN c'),
      ('CREATE INDEX ON gtt (b)'),
      ('CREATE UNIQUE INDEX ON gtt (b)'),
      ('DROP INDEX gtt_a_uidx'),
      ('DROP TABLE gtt_new_part')
    ) v(cmd)
  $$;

  -- The setup session has initialized the relations; make sure that it
  -- doesn't count as another session using them
  DISCARD GLOBAL TEMP;
}

teardown
{
  DROP FUNCTION run_ddl(), try_ddl(text);
  DROP TABLE gtt, gtt_ref, gtt_parted, gtt_new_part;
  DROP DOMAIN gtt_dom;
  DROP ACCESS METHOD gtt_heap2;
}

session s1
step ddl1 { SELECT * FROM run_ddl(); }

session s2
step sel2 { SELECT * FROM gtt, gtt_parted, gtt_new_part; }
step ins2
{
  INSERT INTO gtt VALUES (1, 1, box '((0,0),(1,1))', 1);
  INSERT INTO gtt_parted VALUES (1, 1);
  INSERT INTO gtt_new_part VALUES (2, 2);
}
step ins2def { INSERT INTO gtt_parted VALUES (2, 2); }
step del2 { DELETE FROM gtt; DELETE FROM gtt_parted; DELETE FROM gtt_new_part; }
step vac2 { VACUUM gtt, gtt_parted, gtt_new_part; }
step disc2 { DISCARD GLOBAL TEMP; }
step b2 { BEGIN; }
step c2 { COMMIT; }
step r2 { ROLLBACK; }

# s2 has not used the tables, or has used them but has no data
permutation ddl1
permutation sel2 ddl1

# s2 has data
permutation ins2 ddl1

# s2 has data only in the default partition (attaching a partition requires
# the default partition to be checked)
permutation ins2def ddl1

# s2 had data, but deleted it (the tables are still non-empty), and then
# VACUUM truncated the tables (the unique index gtt_a_uidx remains non-empty
# in s2, and may be invalid there, so it still cannot be used for a
# constraint)
permutation ins2 del2 ddl1
permutation ins2 del2 vac2 ddl1

# s2 had data, but discarded it
permutation ins2 disc2 ddl1

# s2 adds data in a transaction (ddl1 waits for s2's lock to be released)
permutation b2 ins2 ddl1 c2
permutation b2 ins2 ddl1 r2

# s2 discards its data in a transaction (has_data is only cleared on commit)
permutation ins2 b2 disc2 ddl1 c2
permutation ins2 b2 disc2 ddl1 r2
