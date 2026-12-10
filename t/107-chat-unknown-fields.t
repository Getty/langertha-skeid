#!/usr/bin/env perl
use strict;
use warnings;
use utf8;
use Test::More;
use Test::Mojo;
use FindBin;
use lib "$FindBin::Bin/lib";
use JSON::MaybeXS ();
use Langertha::Skeid;
use Langertha::Skeid::Proxy;
use Test::Skeid::Filter;
use Test::Skeid::Util qw( settle );

# A top-level chat field Skeid has no name for -- chat_template_kwargs, which vLLM and SGLang read
# to switch a model's thinking off -- is the node's business, not Skeid's (k144). It must reach
# the node as the client spelled it, on /v1/chat/completions, answered as JSON and as a stream,
# and an active request filter, which only ever touches message texts, must leave it alone too.

my $JSON = JSON::MaybeXS->new(utf8 => 1, canonical => 1);
my $KWARGS = '"chat_template_kwargs":{"enable_thinking":false}';

my @upstream;

sub harness {
  my ($class) = @_;
  my $skeid = $class->new(store_usage_event => sub { return { ok => 1 } });
  my $app = Langertha::Skeid::Proxy->build_app(skeid => $skeid);
  $app->log->level('fatal');
  $app->mode('production');
  $app->routes->post('/__up/v1/chat/completions' => sub {
    my ($c) = @_;
    my $body = $c->req->json || {};
    push @upstream, { bytes => $c->req->body, body => $body };
    if ($body->{stream}) {
      $c->res->headers->content_type('text/event-stream');
      return $c->render(data => 'data: ' . $JSON->encode({ id => 'c', choices => [{ index => 0, delta => { content => 'hi' } }] })
        . "\n\ndata: [DONE]\n\n");
    }
    return $c->render(json => { id => 'c', object => 'chat.completion', model => 'm',
      choices => [{ index => 0, message => { role => 'assistant', content => 'hi' }, finish_reason => 'stop' }],
      usage => { prompt_tokens => 1, completion_tokens => 1, total_tokens => 2 } });
  });
  my $t = Test::Mojo->new($app);
  my $url = $t->ua->server->nb_url->clone;
  $url->path('/__up/v1');
  $skeid->add_node(id => 'cloud', trust => 'internal', url => "$url", engine => 'openai',
    healthy => 1, max_conns => 2, model => 'm', tags => ['cloud']);
  return ($t, $skeid);
}

sub unknown_fields_arrive {
  my ($t, $name, %opt) = @_;
  for my $stream (0, 1) {
    @upstream = ();
    my $mode = $stream ? 'stream' : 'JSON';
    my $bytes = '{"model":"m",' . ($stream ? '"stream":true,' : '')
      . qq("messages":[{"role":"user","content":"$opt{text}"}],$KWARGS,"x_vendor_flag":[1,{"deep":null}]});
    $t->post_ok('/v1/chat/completions' => { 'Content-Type' => 'application/json' } => $bytes)->status_is(200);
    my $sent = $upstream[-1] or fail("$name, $mode: the node was never called") and next;
    is_deeply $sent->{body}{chat_template_kwargs}, { enable_thinking => JSON::MaybeXS::false() },
      "$name, $mode: chat_template_kwargs reached the node with its value, false still a JSON false";
    like $sent->{bytes}, qr/\Q$KWARGS\E/,
      "$name, $mode: and spelled as the client spelled it";
    is_deeply $sent->{body}{x_vendor_flag}, [1, { deep => undef }],
      "$name, $mode: any other unknown top-level field is passed on whole, not only this one";
    is $sent->{body}{model}, 'm', "$name, $mode: the model field is still the served model";
    is $sent->{body}{messages}[0]{content}, $opt{sent_text},
      "$name, $mode: the message text is $opt{text_claim}" if $opt{sent_text};
  }
}

subtest 'no filter: an unknown top-level chat field reaches the node unchanged, JSON and stream' => sub {
  my ($t, $skeid) = harness('Langertha::Skeid');
  unknown_fields_arrive($t, 'no filter', text => 'hello', sent_text => 'hello', text_claim => 'as sent');
  settle(0.1);
  my @busy = grep { $_->{inflight} } map { $skeid->node_metrics($_->{id}) } @{$skeid->list_nodes};
  ok !@busy, 'no node holds a slot afterwards';
};

subtest 'active request filter: it replaces a message text and leaves top-level non-text fields alone' => sub {
  my ($t, $skeid) = harness('Test::Skeid::Filter');
  $skeid->filter_config($skeid->_load_filter({ url => 'http://127.0.0.1:9/never' }));
  ok $skeid->filters_requests, 'the filter is active';
  unknown_fields_arrive($t, 'filter', text => 'I am Max Mustermann',
    sent_text => "I am \x{27E6}PERSON_1\x{27E7}", text_claim => 'replaced, so the filter really ran');
  is_deeply [ map { $_->{id} } @{$skeid->contexts->[-1]{texts}} ], ['$.messages[0].content'],
    'the filter was handed the message text only, never chat_template_kwargs';
  settle(0.1);
  my @busy = grep { $_->{inflight} } map { $skeid->node_metrics($_->{id}) } @{$skeid->list_nodes};
  ok !@busy, 'no node holds a slot afterwards';
};

done_testing;
