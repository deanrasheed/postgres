# Test global temporary sequences used by more than one session
#
# A global temporary sequence's definition is shared by all sessions, but
# each session has its own state, starting from the sequence's start value.
# Operations that only change this session's state (nextval(), setval(),
# ALTER SEQUENCE ... RESTART, TRUNCATE ... RESTART IDENTITY, and DISCARD) don't
# affect other sessions using the sequence.  Changes to the definition (other
# forms of ALTER SEQUENCE, and DROP SEQUENCE) apply to all sessions.

setup
{
  CREATE GLOBAL TEMP SEQUENCE gtt_seq;
  CREATE GLOBAL TEMP TABLE gtt (id int GENERATED ALWAYS AS IDENTITY, val text);

  -- The setup session has initialized the relations; make sure that it
  -- doesn't count as another session using them
  DISCARD GLOBAL TEMP;
}

teardown
{
  DROP SEQUENCE IF EXISTS gtt_seq;
  DROP TABLE gtt;
}

session s1
step nv1 { SELECT nextval('gtt_seq'); }
step setval1 { SELECT setval('gtt_seq', 100); }
step restart1 { ALTER SEQUENCE gtt_seq RESTART; }
step incr1 { ALTER SEQUENCE gtt_seq INCREMENT 10; }
step drop1 { DROP SEQUENCE gtt_seq; }
step ins1 { INSERT INTO gtt (val) VALUES ('s1'), ('s1'); }
step trunc1 { TRUNCATE gtt RESTART IDENTITY; }
step sel1 { SELECT * FROM gtt ORDER BY id; }

session s2
step b2 { BEGIN; }
step c2 { COMMIT; }
step nv2 { SELECT nextval('gtt_seq'); }
step cv2 { SELECT currval('gtt_seq'); }
step disc2 { DISCARD GLOBAL TEMP; }
step ins2 { INSERT INTO gtt (val) VALUES ('s2'); }
step sel2 { SELECT * FROM gtt ORDER BY id; }

# Each session has its own sequence state
permutation nv1 nv1 nv2 nv1 nv2 setval1 nv1 nv2 restart1 nv1 nv2
permutation nv1 nv2 disc2 nv1 nv2 cv2

# Resetting the sequence in one session with setval() or TRUNCATE ... RESTART
# IDENTITY doesn't block another session in the middle of a transaction using
# it
permutation b2 nv2 nv1 setval1 nv1 nv2 c2
permutation ins1 b2 ins2 trunc1 ins1 sel1 ins2 sel2 c2

# ALTER SEQUENCE waits for other sessions using the sequence in a transaction,
# as for a permanent sequence.  RESTART only resets this session's state, but
# other changes to the definition affect all sessions.
permutation nv1 b2 nv2 restart1 nv2 c2 nv1 nv2
permutation nv1 nv2 b2 nv2 incr1 nv2 c2 nv1 nv2
permutation nv1 nv2 b2 nv2 drop1 c2 nv2
