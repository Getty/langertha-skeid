#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use Test::Mojo;
use Mojolicious;
use Mojo::Server::Daemon;
use File::Temp qw(tempdir);
use JSON::MaybeXS qw(decode_json);
use Langertha::Skeid;
use Langertha::Skeid::NodeFiles;
use Langertha::Skeid::Proxy;

# node_kind (skeid k143): a short label a node carries -- set in the config, by a node file or
# through the admin API, `static` when nobody set one -- copied unchanged into every usage event
# that has a node. Skeid gives it no meaning and derives it from nothing, the id least of all.

my $upstream = Mojolicious->new;
$upstream->log->level('fatal');
$upstream->routes->post('/v1/chat/completions' => sub {
  $_[0]->render(json => { id => 'c1', object => 'chat.completion', model => 'm',
    choices => [{ index => 0, message => { role => 'assistant', content => 'hi' }, finish_reason => 'stop' }],
    usage => { prompt_tokens => 1, completion_tokens => 1, total_tokens => 2 } });
});
my $daemon = Mojo::Server::Daemon->new(app => $upstream, listen => ['http://127.0.0.1'], silent => 1);
$daemon->start;
my $UP = 'http://127.0.0.1:' . $daemon->ports->[0] . '/v1';

my @events;
my $nodes = [
  { id => 'gpm-a',          trust => 'internal', url => $UP, model => 'm-gpm', node_kind => 'gpm' },
  { id => 'plain',          trust => 'internal', url => $UP, model => 'm-plain' },
  # The id says forward, the field says nothing: the field wins, the id is never read.
  { id => 'org-skeid-west', trust => 'internal', url => $UP, model => 'm-fwd' },
];
my $skeid = Langertha::Skeid->new(
  config_reload_interval => 0,
  admin_api_key     => 'admin-test-key',
  store_usage_event => sub { push @events, $_[1]; return { ok => 1 } },
  config_loader     => sub { +{ nodes => $nodes } },
);
my $t = Test::Mojo->new(Langertha::Skeid::Proxy->build_app(skeid => $skeid));
$t->app->log->level('fatal');

sub kind_of { my ($id) = @_; my ($n) = grep { $_->{id} eq $id } @{ $skeid->list_nodes }; $n ? $n->{node_kind} : undef }
sub last_event { @events = (); $_[0]->(); return $events[-1] }
my $msgs = [{ role => 'user', content => 'hi' }];

is kind_of('gpm-a'), 'gpm', 'a node_kind from the config is kept on the node';
is kind_of('plain'), 'static', 'a configured node without one is static';
is kind_of('org-skeid-west'), 'static', 'and no id prefix makes it anything else';

my $e = last_event(sub { $t->post_ok('/v1/chat/completions' => json => { model => 'm-gpm', messages => $msgs })->status_is(200) });
is $e->{node_kind}, 'gpm', 'the usage event carries the node\'s kind unchanged';
is $e->{node_id}, 'gpm-a', 'beside its node id';

$e = last_event(sub { $t->post_ok('/v1/messages' => json => { model => 'm-plain', max_tokens => 5, messages => $msgs })->status_is(200) });
is $e->{node_kind}, 'static', 'a configured node\'s events say static, on the Anthropic face too';

$e = last_event(sub { $t->post_ok('/api/chat' => json => { model => 'm-fwd', stream => \0, messages => $msgs })->status_is(200) });
is $e->{node_kind}, 'static', 'and on the Ollama face, whatever the id looks like';

# --- a reload: the new value reaches the node and its events ---
$nodes = [ map { +{ %$_ } } @$nodes ];
$nodes->[2]{node_kind} = 'forward';
$skeid->reload_config;
is kind_of('org-skeid-west'), 'forward', 'a reload sets the new node_kind';
$e = last_event(sub { $t->post_ok('/v1/chat/completions' => json => { model => 'm-fwd', messages => $msgs })->status_is(200) });
is $e->{node_kind}, 'forward', 'and the event follows';

# --- the admin API and nodes.add ---
$t->post_ok('/skeid/nodes' => { Authorization => 'Bearer admin-test-key' }
  => json => { id => 'api-node', url => $UP, model => 'm-api', trust => 'internal', node_kind => 'gpm' })
  ->status_is(200);
is kind_of('api-node'), 'gpm', 'POST /skeid/nodes keeps node_kind';
$e = last_event(sub { $t->post_ok('/v1/chat/completions' => json => { model => 'm-api', messages => $msgs })->status_is(200) });
is $e->{node_kind}, 'gpm', 'and its events carry it';

$skeid->call_function('nodes.add', { id => 'fn-node', url => $UP, trust => 'internal' });
is kind_of('fn-node'), 'static', 'nodes.add without one: static';
$skeid->remove_node('fn-node');   # it has no model, so it would take any request below

# --- no node, no node_kind ---
{
  my @recorded;
  my $s = Langertha::Skeid->new(store_usage_event => sub { push @recorded, $_[1]; { ok => 1 } });
  $s->record_usage(api_key_id => 'k', model => 'm', status_code => 503, ok => 0);
  ok !exists $recorded[-1]{node_kind}, 'an event without a node has no node_kind';
  $s->record_usage(api_key_id => 'k', model => 'm', node_id => 'n', node_kind => 'gpm', status_code => 200, ok => 1);
  is $recorded[-1]{node_kind}, 'gpm', 'record_usage passes it through';
}
$e = last_event(sub { $t->post_ok('/v1/chat/completions' => json => { model => 'no-such-model', messages => $msgs }) });
ok !$e || !exists $e->{node_kind}, 'a request no node took records no node_kind';

# --- what a node_kind may be ---
for my $bad ('has space', 'x' x 65, "a\nb", ['gpm']) {
  my $label = ref($bad) ? 'a list' : length($bad) > 20 ? '65 characters' : "'$bad'";
  ok !eval { Langertha::Skeid->new(config_loader => sub { +{ nodes => [
    { id => 'n', url => $UP, trust => 'internal', node_kind => $bad } ] } }); 1 },
    "a node_kind of $label fails the load";
}
is(Langertha::Skeid->normalize_node_kind(undef), 'static', 'absent is static');
is(Langertha::Skeid->normalize_node_kind(''), 'static', 'empty is static');
is(Langertha::Skeid->normalize_node_kind('GPM.v2_x-1'), 'GPM.v2_x-1', 'otherwise unchanged, case included');

# --- a node file sets it, and a broken one leaves only that node out ---
{
  my $dir = tempdir(CLEANUP => 1);
  my $file = "$dir/gpm.yaml";
  open my $out, '>', $file or die "open $file: $!";
  print {$out} <<'YAML';
nodes:
  - { id: gpm-1, url: 'http://gpu-1.cai-gpm.svc/v1', node_kind: gpm }
  - { id: gpm-2, url: 'http://gpu-2.cai-gpm.svc/v1' }
  - { id: gpm-3, url: 'http://gpu-3.cai-gpm.svc/v1', node_kind: 'not a kind' }
YAML
  close $out or die "close $file: $!";
  local $SIG{__WARN__} = sub { };   # the rejected node is reported, which is expected here
  my $s = Langertha::Skeid->new(config_loader => sub { +{
    nodes      => [],
    node_files => [ { path => $file, allow_url_hosts => ['*.cai-gpm.svc'], trust => 'internal' } ],
  } });
  my %kind = map { ($_->{id} => $_->{node_kind}) } @{ $s->list_nodes };
  is_deeply \%kind, { 'gpm-1' => 'gpm', 'gpm-2' => 'static' }, 'a node file sets node_kind, static by default';
  is_deeply $s->node_files_status->[0]{rejected}, [ { position => 2, rule => 'invalid' } ],
    'a node_kind that is none rejects only that node';
}

# --- the stores ---
SKIP: {
  eval { require DBI; require DBD::SQLite; 1 } or skip 'DBI/DBD::SQLite not available', 3;
  my $dir = tempdir(CLEANUP => 1);
  my $db  = "$dir/old.sqlite";
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
  $dbh->do(q{CREATE TABLE usage_events (id INTEGER PRIMARY KEY AUTOINCREMENT, created_at TEXT NOT NULL,
    request_id TEXT, api_format TEXT, endpoint TEXT, api_key_id TEXT, provider TEXT, engine TEXT,
    model TEXT, node_id TEXT, route_url TEXT, status_code INTEGER, ok INTEGER NOT NULL DEFAULT 0,
    duration_ms INTEGER, input_tokens INTEGER NOT NULL DEFAULT 0, output_tokens INTEGER NOT NULL DEFAULT 0,
    total_tokens INTEGER NOT NULL DEFAULT 0, tool_calls INTEGER NOT NULL DEFAULT 0,
    cost_input_usd REAL NOT NULL DEFAULT 0, cost_output_usd REAL NOT NULL DEFAULT 0,
    cost_total_usd REAL NOT NULL DEFAULT 0, error_type TEXT, error_message TEXT)});
  $dbh->disconnect;

  my $s = Langertha::Skeid->new(usage_store => { backend => 'sqlite', sqlite_path => $db });
  ok $s->call_function('usage.record', { api_key_id => 'k', model => 'm', node_id => 'n', node_kind => 'forward',
    ok => 1, status_code => 200 })->{ok}, 'an event with node_kind writes against an upgraded table';
  $s->call_function('usage.record', { api_key_id => 'k2', model => 'm', ok => 0, status_code => 503 });
  $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
  is $dbh->selectrow_array(q{SELECT node_kind FROM usage_events WHERE api_key_id = 'k'}), 'forward', 'the row carries it';
  my ($none) = $dbh->selectrow_array(q{SELECT node_kind FROM usage_events WHERE api_key_id = 'k2'});
  ok !defined $none, 'and NULL without a node';
}

{
  my $dir = tempdir(CLEANUP => 1);
  my $log = "$dir/usage.jsonl";
  my $s = Langertha::Skeid->new(usage_store => { backend => 'jsonlog', path => $log, mode => 'file' });
  $s->call_function('usage.record', { api_key_id => 'k', model => 'm', node_id => 'n', node_kind => 'gpm', ok => 1, status_code => 200 });
  $s->call_function('usage.record', { api_key_id => 'k2', model => 'm', ok => 0, status_code => 503 });
  open my $in, '<', $log or die "open $log: $!";
  my @rows = map { decode_json($_) } <$in>;
  is $rows[0]{node_kind}, 'gpm', 'jsonlog writes node_kind as it is';
  ok !exists $rows[1]{node_kind}, 'and leaves it out without a node';
}

done_testing;
