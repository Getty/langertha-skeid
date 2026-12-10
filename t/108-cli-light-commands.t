#!/usr/bin/env perl
# skeid k150: the commands that only print -- keyid, capabilities, usage, usage-purge -- start
# without Langertha::Skeid::Proxy, which pulls in the Langertha engines and most of the start-up
# cost. serve and pack still load it.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use Mojo::File qw(path);

my $bin = "$FindBin::Bin/../bin/skeid";
my $dir = tempdir(CLEANUP => 1);

# Says at the very end of the process whether Proxy was loaded; its END runs after bin/skeid's.
path($dir, 'SkeidProxyLoaded.pm')->spew(<<'PM');
package SkeidProxyLoaded;
END { print STDERR 'PROXY_LOADED=' . ($INC{'Langertha/Skeid/Proxy.pm'} ? 1 : 0) . "\n" }
1;
PM

sub proxy_loaded {
  my (@args) = @_;
  my $out = qx{$^X -Ilib -I$dir -MSkeidProxyLoaded $bin @args 2>&1 </dev/null};
  my ($loaded) = $out =~ /^PROXY_LOADED=(\d)$/m;
  return ($loaded, $out);
}

my $log = "$dir/events";
my $config = "$dir/skeid.yaml";
path($config)->spew("usage_store:\n  log_path: $log\n");

for my $case (
  [ keyid        => 'keyid sk-test' ],
  [ capabilities => 'capabilities' ],
  [ usage        => "usage --jsonlog $log --json" ],
  [ 'usage-purge' => "usage-purge --config $config --dry-run --before 2020-01-01T00:00:00Z" ],
) {
  my ($name, $args) = @$case;
  my ($loaded, $out) = proxy_loaded($args);
  is $loaded, 0, "$name runs without loading Proxy" or diag $out;
}

my ($loaded, $out) = proxy_loaded('keyid sk-test');
like $out, qr/^k_[0-9a-f]{40}$/m, 'keyid still prints the key id';

# serve and pack check their class through Proxy before anything else.
($loaded, $out) = proxy_loaded('serve --class No::Such::Skeid');
is $loaded, 1, 'serve loads Proxy';
like $out, qr/^ERROR: skeid_class 'No::Such::Skeid' not found in \@INC$/m, 'serve reports the class';

($loaded, $out) = proxy_loaded("pack --class No::Such::Skeid -o $dir/packed");
is $loaded, 1, 'pack loads Proxy';
like $out, qr/^ERROR: skeid_class 'No::Such::Skeid' not found in \@INC$/m, 'pack reports the class';

done_testing;
