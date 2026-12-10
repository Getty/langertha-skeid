#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use Test::Mojo;
use Mojo::Promise;
use Langertha::Skeid;
use Langertha::Skeid::Proxy;

# A filter whose promise is rejected refuses the request (503 filter_unavailable), and the
# warning names why: the rejection's text, capped at 200 characters, else 'rejected'. Langertha
# core throws Langertha::Error objects that stringify to the text a failure always had (skeid
# k153); such an object counts as its text, any other reference stays 'rejected'. Core is not
# required for that: the stand-in below only claims to be a Langertha::Error, which is all the
# check asks.

# An installed core older than Langertha::Error: the parent has to exist for method lookup on
# the stand-in, so an empty package stands in for it.
unless (eval { require Langertha::Error; 1 }) {
  package Langertha::Error;
  our $STAND_IN = 1;
}

{
  package Test::Skeid::StandInError;
  our @ISA = ('Langertha::Error');
  use overload '""' => sub { $_[0]{message} }, bool => sub { 1 }, fallback => 1;
  sub new { my ($class, %args) = @_; return bless {%args}, $class }
}

{
  package Test::Skeid::RejectingFilter;
  use Moo;
  extends 'Langertha::Skeid';
  has rejection => (is => 'rw');
  sub filter_request_p { return Mojo::Promise->reject($_[0]->rejection) }
}

my $skeid = Test::Skeid::RejectingFilter->new(store_usage_event => sub { return { ok => 1 } });
my $app = Langertha::Skeid::Proxy->build_app(skeid => $skeid);
$app->mode('production');
$app->log->level('warn');
my @warned;
$app->log->unsubscribe('message');
$app->log->on(message => sub {
  my ($log, $level, @lines) = @_;
  push @warned, join('', @lines) if $level eq 'warn';
});
$app->routes->post('/__up/v1/chat/completions' => sub {
  $_[0]->render(json => { id => 'c', object => 'chat.completion', model => 'm',
    choices => [{ index => 0, message => { role => 'assistant', content => 'hi' }, finish_reason => 'stop' }] });
});
my $t = Test::Mojo->new($app);
my $url = $t->ua->server->nb_url->clone;
$url->path('/__up/v1');
$skeid->add_node(id => 'cloud', trust => 'internal', url => "$url", engine => 'openai', healthy => 1, max_conns => 2, model => 'm');

my $long = 'x' x 201;
for my $case (
  ['a Langertha::Error counts as its text', Test::Skeid::StandInError->new(message => 'quota exhausted at Foo.pm line 3.'),
    'quota exhausted at Foo.pm line 3.'],
  ['a long Langertha::Error is still capped', Test::Skeid::StandInError->new(message => $long), 'rejected'],
  ['a plain string is its text',               'the filter service timed out',                     'the filter service timed out'],
  ['a long string is capped',                  $long,                                              'rejected'],
  ['another reference stays rejected',         { message => 'secret-looking text' },               'rejected'],
  ['another object stays rejected',            bless({}, 'Some::Other::Error'),                     'rejected'],
  ['nothing at all stays rejected',            undef,                                              'rejected'],
) {
  my ($name, $rejection, $reason) = @$case;
  @warned = ();
  $skeid->rejection($rejection);
  $t->post_ok('/v1/chat/completions' => json => { model => 'm', messages => [{ role => 'user', content => 'x' }] })
    ->status_is(503, "$name: refused")->json_is('/error/type' => 'filter_unavailable');
  my @refused = grep { /^Filter refused a request/ } @warned;
  is scalar(@refused), 1, "$name: one warning";
  like $refused[0] // '', qr/: \Q$reason\E\z/, "$name: the warning names '$reason'";
  is $skeid->node_metrics('cloud')->{inflight}, 0, "$name: the slot is free";
}

done_testing;
