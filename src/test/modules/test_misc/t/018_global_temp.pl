
# Copyright (c) 2026, PostgreSQL Global Development Group

# Tests for global temporary tables that need control over sessions and the
# server: cleanup of a session's storage and shared state when the session
# exits normally, is terminated, or crashes, and autovacuum's handling of
# global temporary tables.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('global_temp');
$node->init;
$node->append_conf(
	'postgresql.conf', qq(
autovacuum_naptime = 1s
log_autovacuum_min_duration = 0
restart_after_crash = on
));
$node->start;

$node->safe_psql(
	'postgres', q(
CREATE GLOBAL TEMP TABLE gtt (a int PRIMARY KEY, b text);
CREATE TABLE perm (a int);
));

# Start a session that puts data in the global temporary table, and return
# it, together with its backend PID and the paths of its table and index
# files.
sub start_session_with_data
{
	my $session = $node->background_psql('postgres');
	$session->query_safe(
		q(INSERT INTO gtt SELECT x, repeat('x', 1000) FROM generate_series(1, 1000) x;)
	);
	my $pid = $session->query_safe('SELECT pg_backend_pid();');
	my $files = $session->query_safe(
		q(SELECT pg_relation_filepath('gtt') || ' ' || pg_relation_filepath('gtt_pkey');)
	);
	my @paths = map { $node->data_dir . '/' . $_ } split(' ', $files);
	return ($session, $pid, @paths);
}

# Check whether another session can add a constraint, which is only allowed
# if no other session has data in the table.
sub can_add_constraint
{
	my ($ret, $stdout, $stderr) = $node->psql('postgres',
		q(BEGIN; ALTER TABLE gtt ADD CHECK (a > 0); ROLLBACK;));
	return $stderr !~ /being used in another session/;
}

# Wait for the server to have no other client backends (a terminated or
# exited backend's cleanup happens before its PGPROC is released).
sub wait_for_no_other_backends
{
	$node->poll_query_until(
		'postgres',
		q(SELECT count(*) = 0 FROM pg_stat_activity
		   WHERE backend_type = 'client backend' AND pid <> pg_backend_pid();)
	) or die "timed out waiting for other backends to exit";
}

# Normal session exit
my ($session, $pid, @paths) = start_session_with_data();
ok(-f $paths[0] && -f $paths[1], 'session has table and index files');
ok(!can_add_constraint(), 'constraint blocked while session has data');
is( $node->safe_psql(
		'postgres',
		qq(SELECT global_temp_frozenxid IS NOT NULL
		     FROM pg_stat_activity WHERE pid = $pid;)),
	't',
	'session advertises global_temp_frozenxid');
$session->quit;
wait_for_no_other_backends();
ok(!-e $paths[0] && !-e $paths[1], 'files removed at session exit');
ok(can_add_constraint(), 'constraint allowed after session exit');

# Session terminated by pg_terminate_backend()
($session, $pid, @paths) = start_session_with_data();
ok(!can_add_constraint(), 'constraint blocked while session has data');
$node->safe_psql('postgres', "SELECT pg_terminate_backend($pid);");
$session->quit;
wait_for_no_other_backends();
ok(!-e $paths[0] && !-e $paths[1], 'files removed at session termination');
ok(can_add_constraint(), 'constraint allowed after session termination');

# The same, but with the session in the middle of a transaction (or
# subtransaction), which must be aborted before the session's records of the
# relations it was using are removed.  Try this both with data from an earlier
# transaction that has been modified, and with data only from the current
# transaction.
foreach my $terminate (0, 1)
{
	foreach my $sql (
		'BEGIN; DELETE FROM gtt; INSERT INTO gtt VALUES (1);',
		'BEGIN; DISCARD GLOBAL TEMP; SAVEPOINT s; INSERT INTO gtt VALUES (1);',
		'BEGIN; REINDEX TABLE gtt;',
		'BEGIN; SAVEPOINT s; DROP TABLE gtt;')
	{
		my $how = $terminate ? 'termination' : 'exit';

		($session, $pid, @paths) = start_session_with_data();
		$session->query_safe($sql);
		$node->safe_psql('postgres', "SELECT pg_terminate_backend($pid);")
		  if $terminate;
		$session->quit;
		wait_for_no_other_backends();
		ok(!-e $paths[0] && !-e $paths[1],
			"files removed at session $how after: $sql");
		ok(can_add_constraint(),
			"constraint allowed after session $how after: $sql");
	}
}
$session = $node->background_psql('postgres');
$session->query_safe('BEGIN; INSERT INTO gtt VALUES (1);');
$session->quit;
wait_for_no_other_backends();
ok(can_add_constraint(),
	'constraint allowed after session exit in its first transaction');

# Session crash, which makes the postmaster reinitialize shared memory and
# remove temporary files.
($session, $pid, @paths) = start_session_with_data();
ok(!can_add_constraint(), 'constraint blocked while session has data');
my $log_offset = -s $node->logfile;
kill 'KILL', $pid;
$session->quit;
$node->wait_for_log(qr/all server processes terminated; reinitializing/,
	$log_offset);
$node->poll_query_until('postgres', 'SELECT true')
  or die "timed out waiting for crash recovery";
ok(!-e $paths[0] && !-e $paths[1], 'files removed after crash');
ok(can_add_constraint(), 'constraint allowed after crash');
is( $node->safe_psql(
		'postgres',
		q(INSERT INTO gtt VALUES (1, 'x'); SELECT count(*) FROM gtt;)),
	'1',
	'table usable after crash');

# Autovacuum skips global temporary tables: a session leaves lots of dead
# tuples in its copy of the table, while autovacuum processes a permanent
# table with dead tuples.
($session, $pid, @paths) = start_session_with_data();
$session->query_safe(q(DELETE FROM gtt;));
$node->safe_psql(
	'postgres', q(
INSERT INTO perm SELECT generate_series(1, 1000);
DELETE FROM perm;
));
$node->poll_query_until('postgres',
	q(SELECT autovacuum_count > 0 FROM pg_stat_user_tables WHERE relname = 'perm';)
) or die "timed out waiting for autovacuum";
is( $node->safe_psql(
		'postgres',
		q(SELECT autovacuum_count, autoanalyze_count
		    FROM pg_stat_all_tables WHERE relname = 'gtt';)),
	'0|0',
	'autovacuum skipped global temporary table');
is($session->query_safe(q(SELECT count(*) FROM gtt;)),
	'0', 'session can still use its table');
$session->quit;

# Relations that are first opened while their session is in parallel mode are
# initialized by the parallel leader.  Here, the functions are run by the
# leader, above the Gather node.  The function that reads the table is volatile
# and so uses the command counter, which must not have been touched by the
# initialization.
$node->safe_psql(
	'postgres', q(
INSERT INTO perm SELECT generate_series(1, 1000);
CREATE FUNCTION count_rows(rel text) RETURNS bigint
PARALLEL RESTRICTED LANGUAGE plpgsql AS
$$
DECLARE n bigint;
BEGIN
  EXECUTE format('SELECT count(*) FROM %I', rel) INTO n;
  RETURN n;
END;
$$;
CREATE GLOBAL TEMP TABLE gtt_part (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_part1 PARTITION OF gtt_part FOR VALUES IN (1);
));
my $parallel_query = q(
SELECT sum(a), pg_relation_size('gtt'), pg_relation_size('gtt_pkey') > 0,
       count_rows('gtt') FROM perm);
my $parallel_settings = q(
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
);
like(
	$node->safe_psql(
		'postgres', "$parallel_settings EXPLAIN (COSTS OFF) $parallel_query;"
	),
	qr/Gather/,
	'query uses a parallel plan');
is( $node->safe_psql(
		'postgres', qq(
$parallel_settings
$parallel_query;
INSERT INTO gtt VALUES (1, 'x');
SELECT * FROM gtt WHERE a = 1;)),
	"500500|0|t|0\n1|x",
	'table first opened in parallel mode is initialized by the leader');

# Likewise for a partitioned index created by another session, which is invalid
# in a session that already has data.
$session = $node->background_psql('postgres');
$session->query_safe("$parallel_settings INSERT INTO gtt_part VALUES (1);");
$node->safe_psql('postgres', 'CREATE INDEX gtt_part_idx ON gtt_part (a);');
is( $session->query_safe(
		q(SELECT sum(a), pg_relation_size('gtt_part1_a_idx') > 0,
		         count_rows('gtt_part') FROM perm;)),
	'500500|t|1',
	'invalid index first opened in parallel mode');
is( $session->query_safe(
		q(SELECT (pg_global_temp_index_info('gtt_part_idx')).indisvalid,
		         (pg_global_temp_index_info('gtt_part1_a_idx')).indisvalid;)),
	'f|f',
	'partitioned index is invalid in session with data');
$session->quit;

# If a file is left over from a crashed session that had the same ProcNumber,
# it is deleted when a session first creates its own storage for the table.
$node->safe_psql('postgres', 'CREATE GLOBAL TEMP TABLE gtt_left (a int);');
$session = $node->background_psql('postgres');
$session->query_safe('SELECT * FROM gtt;');
my $left_path = $node->data_dir . '/' . $session->query_safe(
	q(SELECT regexp_replace(pg_relation_filepath('gtt'), '\d+$', relfilenode::text)
	    FROM pg_class WHERE relname = 'gtt_left';));
ok(!-e $left_path, 'table has no storage yet');
append_to_file($left_path, 'x' x 8192);
is( $session->query_safe(
		q(INSERT INTO gtt_left VALUES (1); SELECT * FROM gtt_left;)),
	'1',
	'left over file is ignored');
is( $session->query_safe(q(SELECT pg_relation_filepath('gtt_left');)),
	substr($left_path, length($node->data_dir) + 1),
	'table uses the same path as the left over file');
$session->quit;

# If initializing a table fails, it must be retried the next time that the
# table is used.  Make it fail by moving the table's tablespace out of the way.
my $ts_dir = PostgreSQL::Test::Utils::tempdir . '/ts';
mkdir $ts_dir or die "could not create $ts_dir: $!";
$node->safe_psql('postgres',
	qq(CREATE TABLESPACE regress_global_temp_ts LOCATION '$ts_dir';));
$node->safe_psql('postgres',
	q(CREATE GLOBAL TEMP TABLE gtt_ts (a int PRIMARY KEY) TABLESPACE regress_global_temp_ts;)
);
$session = $node->background_psql('postgres', on_error_stop => 0);
rename($ts_dir, "$ts_dir.moved") or die "could not rename $ts_dir: $!";
$session->query('SELECT * FROM gtt_ts;');
like(
	$session->{stderr},
	qr/could not create directory/,
	'initialization fails without tablespace directory');
$session->{stderr} = '';
rename("$ts_dir.moved", $ts_dir) or die "could not rename $ts_dir.moved: $!";
is( $session->query_safe(
		'INSERT INTO gtt_ts VALUES (1); SELECT * FROM gtt_ts;'),
	'1',
	'table is usable after failed initialization');
$session->quit;

# Likewise if creating an index's storage fails, after its table's storage was
# created successfully.
$node->safe_psql(
	'postgres', q(
CREATE GLOBAL TEMP TABLE gtt_ts_idx (a int, b text);
CREATE UNIQUE INDEX gtt_ts_idx_a_idx ON gtt_ts_idx (a)
  TABLESPACE regress_global_temp_ts;));
foreach my $in_xact (0, 1)
{
	my $desc = $in_xact ? 'in subtransaction' : 'in transaction';

	$session = $node->background_psql('postgres', on_error_stop => 0);
	$session->query_safe('SET enable_seqscan = off;');
	$session->query_safe('BEGIN; SAVEPOINT s;') if $in_xact;
	rename($ts_dir, "$ts_dir.moved") or die "could not rename $ts_dir: $!";
	$session->query("INSERT INTO gtt_ts_idx VALUES (1, 'x');");
	like(
		$session->{stderr},
		qr/could not create directory/,
		"index initialization fails $desc");
	$session->{stderr} = '';
	$session->query_safe('ROLLBACK TO s;') if $in_xact;
	rename("$ts_dir.moved", $ts_dir)
	  or die "could not rename $ts_dir.moved: $!";
	is( $session->query_safe(
			q(INSERT INTO gtt_ts_idx VALUES (1, 'y');
			  SELECT * FROM gtt_ts_idx WHERE a = 1;)),
		'1|y',
		"index is usable after initialization fails $desc");
	$session->query_safe('COMMIT;') if $in_xact;
	$session->query("INSERT INTO gtt_ts_idx VALUES (1, 'z');");
	like(
		$session->{stderr},
		qr/duplicate key value violates unique constraint/,
		"index enforces uniqueness after initialization fails $desc");
	$session->{stderr} = '';
	$session->quit;
}

# A session's temporary tables are removed when it exits, even if that also
# involves deleting statistics from the global temporary system catalogs,
# because another session made them stale.
$session = $node->background_psql('postgres');
$session->query_safe(
	q(CREATE TEMP TABLE temp_exit (a int);
	  INSERT INTO gtt VALUES (1, 'x'); ANALYZE gtt; TRUNCATE gtt;));
$log_offset = -s $node->logfile;
$node->safe_psql('postgres',
	'ALTER TABLE gtt ALTER COLUMN b TYPE int USING 1;');
$session->quit;
wait_for_no_other_backends();
is( $node->safe_psql(
		'postgres',
		q(SELECT count(*) FROM pg_class WHERE relname = 'temp_exit';)),
	'0',
	'temporary table removed at session exit');
ok(!$node->log_contains('FATAL', $log_offset), 'no errors at session exit');

$node->stop;
done_testing();
