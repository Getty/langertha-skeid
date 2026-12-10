#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use Test::Mojo;
use Mojolicious;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib";
use Test::Skeid::Util qw( settle run_until );
use Langertha::Skeid;
use Langertha::Skeid::Proxy;

# A node that cannot be reached (skeid k142, ADR 0036): its own connect timeout, a 503 node_down
# in the client's format with Retry-After, the node skipped until a probe reaches it again, and
# a downstream Skeid's node_down passed through unchanged.

# A port nothing listens on: taken from a listener that is closed again.
sub free_port {
  my $id = Mojo::IOLoop->server({ address => '127.0.0.1' } => sub { });
  my $port = Mojo::IOLoop->acceptor($id)->port;
  Mojo::IOLoop->remove($id);
  settle(0.01);
  return $port;
}

my $hits = 0;
my $upstream = Mojolicious->new;
$upstream->log->level('fatal');
$upstream->routes->post('/v1/chat/completions' => sub {
  my ($c) = @_;
  $hits++;
  my $req = $c->req->json;
  if ($req->{model} eq 'm-chained') {
    $c->res->headers->header('Retry-After' => 7);
    return $c->render(status => 503, json => { error => { type => 'model_unavailable', code => 'node_down',
      message => 'model m-deep is unavailable: no reachable node' } });
  }
  return $c->render(status => 503, json => { error => { message => 'busy', type => 'server_error' } })
    if $req->{model} eq 'm-plain503';
  $c->render(json => { id => 'c1', object => 'chat.completion', model => $req->{model},
    choices => [{ index => 0, message => { role => 'assistant', content => 'hi' }, finish_reason => 'stop' }],
    usage => { prompt_tokens => 1, completion_tokens => 1, total_tokens => 2 } });
});
my $daemon = Mojo::Server::Daemon->new(app => $upstream, listen => ['http://127.0.0.1'], silent => 1);
$daemon->start;
my $UP = 'http://127.0.0.1:' . $daemon->ports->[0] . '/v1';

my $dead_port = free_port();
my $DEAD = "http://127.0.0.1:$dead_port/v1";

my @events;
my $routing = { connect_timeout_ms => 1500 };
my $nodes = [
  { id => 'dead',     trust => 'internal', url => $DEAD, model => 'm-dead', connect_timeout_ms => 250 },
  { id => 'live',     trust => 'internal', url => $UP,   model => 'm-live' },
  { id => 'off',      trust => 'internal', url => $UP,   model => 'm-off', healthy => 0 },
  { id => 'chained',  trust => 'internal', url => $UP,   model => 'm-chained' },
  { id => 'plain503', trust => 'internal', url => $UP,   model => 'm-plain503' },
];
my $skeid = Langertha::Skeid->new(
  config_reload_interval => 0,
  reachability_probe_ms  => 100,
  store_usage_event => sub { push @events, $_[1]; return { ok => 1 } },
  config_loader     => sub { +{ routing => $routing, nodes => $nodes } },
);
my $t = Test::Mojo->new(Langertha::Skeid::Proxy->build_app(skeid => $skeid));
$t->app->log->level('fatal');

# The connect timeout each upstream request started with, by host:port.
my %connect_timeout;
$t->app->ua->on(start => sub {
  my ($ua, $tx) = @_;
  $connect_timeout{ $tx->req->url->port } = $ua->connect_timeout;
});

my $msgs = [{ role => 'user', content => 'hi' }];
my $MSG_DEAD = 'model m-dead is unavailable: no reachable node';
sub inflight { $skeid->node_metrics($_[0])->{inflight} }

# --- the connect timeout: the node's, else routing's, else the user agent's ---
$t->post_ok('/v1/chat/completions' => json => { model => 'm-live', messages => $msgs })->status_is(200);
is $connect_timeout{ $daemon->ports->[0] }, 1.5, 'a node without its own takes routing.connect_timeout_ms';
is $t->app->ua->connect_timeout, 10, 'and the user agent keeps its own afterwards';

# --- a refused connect: 503 node_down at once, the slot back, the node skipped ---
@events = ();
$t->post_ok('/v1/chat/completions' => json => { model => 'm-dead', messages => $msgs })
  ->status_is(503)
  ->header_like('Retry-After' => qr/\A[1-9][0-9]*\z/)
  ->json_is('/error/type' => 'model_unavailable')
  ->json_is('/error/code' => 'node_down')
  ->json_is('/error/message' => $MSG_DEAD);
is $connect_timeout{$dead_port}, 0.25, 'the node\'s own connect_timeout_ms was used';
is inflight('dead'), 0, 'the slot is given back';
is $events[-1]{status_code}, 503, 'the usage event says 503';
is $events[-1]{error_type}, 'node_down', 'and node_down';
is $skeid->nodes->[0]{healthy}, 1, 'health is operator state and stays as it was';
ok $skeid->node_unreachable('dead'), 'the node is unreachable';

my $started_before = $skeid->node_metrics('dead')->{started};
$t->post_ok('/v1/chat/completions' => json => { model => 'm-dead', messages => $msgs, stream => \1 })
  ->status_is(503)->json_is('/error/code' => 'node_down')->header_like('Retry-After' => qr/\A\d+\z/);
is $skeid->node_metrics('dead')->{started}, $started_before, 'the next request is answered without trying the node';

$t->post_ok('/api/chat' => json => { model => 'm-dead', messages => $msgs, stream => \0 })
  ->status_is(503)->json_is('/error' => $MSG_DEAD);
$t->post_ok('/v1/messages' => json => { model => 'm-dead', max_tokens => 5, messages => $msgs })
  ->status_is(503)->json_is('/type' => 'error')->json_is('/error/message' => $MSG_DEAD);

# --- the probe: it answers again, it is routed again ---
my $back = Mojo::Server::Daemon->new(app => $upstream, listen => ["http://127.0.0.1:$dead_port"], silent => 1);
$back->start;
ok run_until(sub { !$skeid->node_unreachable('dead') }, 3), 'a probe that connects makes it reachable again';
$t->post_ok('/v1/chat/completions' => json => { model => 'm-dead', messages => $msgs })->status_is(200);
$back->stop;
undef $back;

# --- a stream whose connect fails is a 503 node_down as well ---
$skeid->remove_node('dead');
my $dead2 = free_port();
$skeid->add_node(id => 'dead2', trust => 'internal', url => "http://127.0.0.1:$dead2/v1", model => 'm-dead2');
$t->post_ok('/v1/chat/completions' => json => { model => 'm-dead2', messages => $msgs, stream => \1 })
  ->status_is(503)->json_is('/error/code' => 'node_down');
is inflight('dead2'), 0, 'its slot is given back too';
ok $skeid->node_unreachable('dead2'), 'and the node is marked';
$skeid->remove_node('dead2');
ok !$skeid->node_unreachable('dead2'), 'a removed node is forgotten';

# --- an operator-unhealthy node: the model is down, not unknown ---
$t->post_ok('/v1/chat/completions' => json => { model => 'm-off', messages => $msgs })
  ->status_is(503)->json_is('/error/code' => 'node_down')->header_like('Retry-After' => qr/\A\d+\z/);
$t->post_ok('/v1/chat/completions' => json => { model => 'no-such-model', messages => $msgs })
  ->status_is(503)->json_is('/error/type' => 'model_not_found');
ok !$t->tx->res->headers->header('Retry-After'), 'an unknown model has no Retry-After';

# --- a downstream Skeid's node_down passes through ---
$hits = 0;
$t->post_ok('/v1/chat/completions' => json => { model => 'm-chained', messages => $msgs })
  ->status_is(503)
  ->header_is('Retry-After' => 7)
  ->json_is('/error/type' => 'model_unavailable')
  ->json_is('/error/code' => 'node_down')
  ->json_is('/error/message' => 'model m-deep is unavailable: no reachable node');
is $hits, 1, 'asked once, never retried';
ok !$skeid->node_unreachable('chained'), 'the node answered, so it is not marked';
$t->post_ok('/v1/chat/completions' => json => { model => 'm-chained', messages => $msgs, stream => \1 })
  ->status_is(503)->header_is('Retry-After' => 7)->json_is('/error/code' => 'node_down');
$t->post_ok('/api/chat' => json => { model => 'm-chained', messages => $msgs, stream => \0 })
  ->status_is(503)->json_is('/error' => 'model m-deep is unavailable: no reachable node');

$t->post_ok('/v1/chat/completions' => json => { model => 'm-plain503', messages => $msgs })
  ->status_is(503)->json_is('/error/type' => 'upstream_error');
ok !$skeid->node_unreachable('plain503'), 'any other 503 stays an upstream error and marks nothing';

# --- config ---
for my $bad (0, -5, 'abc', 1.5, [1]) {
  my $label = ref($bad) ? 'a list' : "'$bad'";
  ok !eval { Langertha::Skeid->new(config_loader => sub { +{ nodes => [
    { id => 'n', url => $UP, trust => 'internal', connect_timeout_ms => $bad } ] } }); 1 },
    "a node connect_timeout_ms of $label fails the load";
  ok !eval { Langertha::Skeid->new(config_loader => sub { +{ routing => { connect_timeout_ms => $bad } } }); 1 },
    "a routing.connect_timeout_ms of $label fails the load";
}
$routing = {};
$skeid->reload_config;
ok !defined $skeid->connect_timeout_ms, 'routing.connect_timeout_ms removed from the file is none again';

{
  my $dir = tempdir(CLEANUP => 1);
  my $file = "$dir/gpm.yaml";
  open my $out, '>', $file or die "open $file: $!";
  print {$out} "nodes:\n  - { id: g1, url: 'http://g1.cai-gpm.svc/v1', connect_timeout_ms: 300 }\n";
  close $out or die "close $file: $!";
  my $s = Langertha::Skeid->new(config_loader => sub { +{
    nodes => [], node_files => [ { path => $file, allow_url_hosts => ['*.cai-gpm.svc'], trust => 'internal' } ],
  } });
  is $s->list_nodes->[0]{connect_timeout_ms}, 300, 'a node file may set connect_timeout_ms';
}

done_testing;
