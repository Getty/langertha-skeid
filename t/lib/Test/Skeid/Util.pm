package Test::Skeid::Util;
# ABSTRACT: Helpers the Skeid tests share - waiting on the event loop, comparing costs, posting JSON
use strict;
use warnings;
use Exporter 'import';
use Mojo::IOLoop;
use Test::More ();
use Time::HiRes ();

our @EXPORT_OK = qw( settle run_until wait_until near post_json );

=head1 SYNOPSIS

    use FindBin;
    use lib "$FindBin::Bin/lib";
    use Test::Skeid::Util qw( settle run_until wait_until near );

    settle(0.1);                                  # let the loop run for 0.1 s
    ok run_until(sub { @usage >= 1 }), 'the usage event was written';
    ok wait_until(sub { $skeid->client_key_allowed($id) }), 'the fetch ran';
    near($event->{cost_total_usd}, 1000 / 1e6 * 3, 'billed at the input rate');

    my $res = Test::Skeid::Util::post_json($ua, "http://127.0.0.1:$port/v1/messages", $payload);

=head1 DESCRIPTION

One copy of the helpers that were pasted into test after test (skeid k149). Each is the
function the tests already had, under the name they already called it by. Everything stays in
this process and on loopback.

=cut

=func settle

    settle();        # 0.05 s
    settle(0.2);

Runs the event loop for that many seconds, so what a request left behind -- a usage event, a
C<request.finish> -- has happened before the test looks.

=cut

sub settle {
  my ($seconds) = @_;
  my $id = Mojo::IOLoop->timer(($seconds // 0.05) => sub { Mojo::IOLoop->stop });
  Mojo::IOLoop->start;
  Mojo::IOLoop->remove($id);
  return;
}

=func run_until

    my $met = run_until(sub { $client->{closed} }, 2);

Runs the event loop until the condition holds, at most C<$max> seconds (default 3). Returns
whether it held. The loop is stopped from inside a recurring timer, so use it where the test
drives the loop with C<start> / C<stop>.

=cut

sub run_until {
  my ($cond, $max) = @_;
  return 1 if $cond->();
  my $met = 0;
  my $guard = Mojo::IOLoop->timer(($max // 3) => sub { Mojo::IOLoop->stop });
  my $poll = Mojo::IOLoop->recurring(0.005 => sub {
    return unless $cond->();
    $met = 1;
    Mojo::IOLoop->stop;
  });
  Mojo::IOLoop->start;
  Mojo::IOLoop->remove($_) for $guard, $poll;
  return $met;
}

=func wait_until

    my $met = wait_until(sub { $skeid->client_key_allowed($id) }, 3);

Turns the event loop tick by tick until the condition holds, at most C<$max> seconds (default
3). Returns whether it holds. Unlike L</run_until> it never calls C<stop>, so it is the one
to use next to C<Test::Mojo>, which starts and stops the loop itself.

=cut

sub wait_until {
  my ($cond, $max) = @_;
  my $end  = Time::HiRes::time() + ($max // 3);
  my $tick = Mojo::IOLoop->recurring(0.005 => sub { });
  Mojo::IOLoop->one_tick until $cond->() || Time::HiRes::time() > $end;
  Mojo::IOLoop->remove($tick);
  return $cond->() ? 1 : 0;
}

=func near

    near($event->{cost_total_usd}, 1000 / 1e6 * 3, 'billed at the input rate');

One test: the number is defined and within C<1e-12> of the expected one. A cost is a sum of
floating-point products, so C<is> would compare its rounding noise.

=cut

sub near {
  my ($got, $expected, $name) = @_;
  my $ok = defined($got) && abs($got - $expected) < 1e-12;
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  Test::More::ok($ok, $name)
    or Test::More::diag(sprintf('got %s, expected %.10f', $got // 'undef', $expected));
  return $ok;
}

=func post_json

    my $res = Test::Skeid::Util::post_json($ua, $url, $payload);

Posts the payload as JSON with the test's own non-blocking L<Mojo::UserAgent> and runs the loop
until the answer is there, at most 10 seconds. Returns the response. An answer without a
status line is named in a C<diag>, because the status alone reads as C<undef>.

=cut

sub post_json {
  my ($ua, $url, $payload) = @_;
  my $tx;
  my $guard = Mojo::IOLoop->timer(10 => sub { Mojo::IOLoop->stop });
  $ua->post($url => json => $payload => sub {
    (undef, $tx) = @_;
    Mojo::IOLoop->stop;
  });
  Mojo::IOLoop->start;
  Mojo::IOLoop->remove($guard);
  Test::More::diag("POST $url: no answer: " . (($tx->error // {})->{message} // 'unknown'))
    unless defined $tx->res->code;
  return $tx->res;
}

1;
