
# Copyright (c) 2026, PostgreSQL Global Development Group

# Test global temporary tables on a hot standby, where they can be read, but
# not modified, and so are always empty.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->start;
$primary->safe_psql(
	'postgres', q(
CREATE GLOBAL TEMP TABLE gtt (a int PRIMARY KEY, b text);
CREATE GLOBAL TEMP TABLE gtt_delete (a int) ON COMMIT DELETE ROWS;
CREATE GLOBAL TEMP TABLE gtt_drop (a int);
CREATE GLOBAL TEMP TABLE gtt_parted (a int) PARTITION BY LIST (a);
CREATE GLOBAL TEMP TABLE gtt_p1 PARTITION OF gtt_parted FOR VALUES IN (1);
CREATE GLOBAL TEMP SEQUENCE gts;
CREATE TABLE perm AS SELECT x AS a, x % 2 AS b FROM generate_series(1, 10) x;
CREATE STATISTICS perm_stats ON a, (b + 1) FROM perm;
ANALYZE perm;
));

$primary->backup('backup');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'backup', has_streaming => 1);
$standby->start;

# Reading is allowed, but there is nothing to read
is( $standby->safe_psql(
		'postgres', q(
SELECT count(*) FROM gtt;
SELECT count(*) FROM gtt WHERE a = 1;
SELECT count(*) FROM gtt_parted WHERE a = 1;
SELECT count(*) FROM perm LEFT JOIN gtt USING (a) WHERE gtt.a IS NULL;)),
	"0\n0\n0\n10",
	'global temporary tables are empty on standby');
is( $standby->safe_psql(
		'postgres', 'COPY gtt TO STDOUT; COPY gtt_parted TO STDOUT;'),
	'',
	'can use COPY TO on standby');

is( $standby->safe_psql('postgres', 'SELECT last_value, is_called FROM gts;'),
	'1|f', 'global temporary sequence has its initial state on standby');

# The statistics views, which include global temporary system catalogs, show
# the statistics on permanent tables
is( $standby->safe_psql(
		'postgres', q(
SELECT attname FROM pg_stats WHERE tablename = 'perm' ORDER BY attname;
SELECT statistics_name FROM pg_stats_ext WHERE tablename = 'perm';
SELECT expr FROM pg_stats_ext_exprs WHERE tablename = 'perm';)),
	"a\nb\nperm_stats\n(b + 1)",
	'can read statistics views on standby');

# Transactions can commit, after using an ON COMMIT DELETE ROWS table
is( $standby->safe_psql(
		'postgres', q(
BEGIN;
SELECT count(*) FROM gtt_delete;
COMMIT;
SELECT count(*) FROM gtt_delete;)),
	"0\n0",
	'can use ON COMMIT DELETE ROWS table on standby');

# DISCARD is allowed, but has nothing to do
is( $standby->safe_psql(
		'postgres', q(
SELECT count(*) FROM gtt;
DISCARD GLOBAL TEMP;
DISCARD ALL;
SELECT count(*) FROM gtt;)),
	"0\n0",
	'can use DISCARD on standby');

# Nothing can be modified
foreach my $sql (
	"INSERT INTO gtt VALUES (1, 'x')",
	'UPDATE gtt SET a = 2',
	'DELETE FROM gtt',
	'SELECT * FROM gtt FOR UPDATE',
	'COPY gtt FROM STDIN',
	'TRUNCATE gtt',
	q(SELECT nextval('gts')),
	'DROP TABLE gtt')
{
	my ($ret, $stdout, $stderr) = $standby->psql('postgres', $sql);
	like(
		$stderr,
		qr/cannot execute .* (in a read-only transaction|during recovery)/,
		"not allowed on standby: $sql");
}

# A session on the standby sees changes made to a table on the primary
my $session = $standby->background_psql('postgres');
$session->query_safe('SELECT * FROM gtt; SELECT * FROM gtt_drop;');
$primary->safe_psql(
	'postgres', q(
ALTER TABLE gtt ADD COLUMN c int DEFAULT 1;
CREATE INDEX gtt_c_idx ON gtt (c);
DROP TABLE gtt_drop;
));
$primary->wait_for_replay_catchup($standby);
is($session->query_safe('SELECT count(c) FROM gtt WHERE c = 1;'),
	'0', 'standby session sees changes to table definition');
is( $session->query_safe(q(SELECT to_regclass('gtt_drop') IS NULL;)),
	't', 'standby session sees table dropped');

# After promotion, the same session can use the tables normally
$standby->promote;
is( $session->query_safe(
		q(INSERT INTO gtt VALUES (1, 'x'); SELECT * FROM gtt WHERE a = 1;)),
	'1|x|1',
	'standby session can write to table after promotion');
is( $session->query_safe(
		q(BEGIN; INSERT INTO gtt_delete VALUES (1); SELECT * FROM gtt_delete; COMMIT; SELECT count(*) FROM gtt_delete;)
	),
	"1\n0",
	'ON COMMIT DELETE ROWS works after promotion');
is( $session->query_safe(
		q(ANALYZE gtt; SELECT count(*) FROM pg_stats WHERE tablename = 'gtt';)),
	'3',
	'ANALYZE works after promotion');
is($session->query_safe(q(SELECT nextval('gts');)),
	'1', 'sequence usable after promotion');
is($session->query_safe('DISCARD GLOBAL TEMP; SELECT count(*) FROM gtt;'),
	'0', 'DISCARD works after promotion');
$session->quit;

$standby->stop;
$primary->stop;
done_testing();
