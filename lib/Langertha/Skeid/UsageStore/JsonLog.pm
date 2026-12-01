package Langertha::Skeid::UsageStore::JsonLog;
our $VERSION = '0.006';
# ABSTRACT: Append-only JSON usage store - one file per event, or one line per event
use Moo;
use POSIX qw(strftime);
use IO::Handle;
use Fcntl qw(O_WRONLY O_CREAT O_EXCL LOCK_EX);
use Errno qw(EEXIST EINTR ENOENT ENOTEMPTY);
use Digest::SHA qw(sha256_hex);
use Time::HiRes ();
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use JSON::MaybeXS qw(encode_json decode_json);
use Langertha::Skeid::UsageStore;
use namespace::clean;

=head1 DESCRIPTION

The recommended usage store. Writing an event is an append, so it cannot block the event loop
on a database round-trip the way the DBI backends can, and an append-only file is the easiest
thing to reconcile after an incident.

Reporting reads and aggregates the whole log in memory. That is fine for the volumes this is
meant for and deliberately not optimised — if a deployment outgrows it, the answer is a real
database, not an index on a directory of JSON files.

=attr path

Required. Directory (C<mode> C<dir>) or file (C<mode> C<file>) the events are written to.

=attr mode

C<dir> (the default) writes one C<< <id>.json >> per event, created exclusively, which never needs
a lock and is safe with several writers. The files go into a directory per UTC day,
C<< <path>/YYYY-MM-DD/<id>.json >>, the day of the time in the event's id (when it was written;
C<created_at> may say otherwise). A day directory is made when its first event is written; a
store remembers the last one it made, so an event costs no extra system call. Reports and purges
also read the C<< <path>/*.json >> files of a store from before the day directories, which need
no migration. C<file> appends one JSON line per event under an
exclusive C<flock>; any value other than C<dir> behaves as C<file>. The event id --
UTC time, process id, a per-process random nonce and a sequence number -- is stored in the event
as C<id>.

=cut

has path => (is => 'ro', required => 1);
has mode => (is => 'ro', default => sub { 'dir' });

=attr fsync

When true, an event's bytes are flushed and C<fsync>'d to disk before C<store> returns, at a
throughput cost. Default off: ADR 0004 already accepts that one in-flight event is lost on a
crash, and the kernel's own writeback covers the rest under normal operation. Opt in where a
crash losing an already-answered request's event is unacceptable.

=cut

has fsync => (is => 'ro', default => sub { 0 });

# The day directory (YYYY-MM-DD) this store last made or found, so the write path skips mkdir.
has _ready_day => (is => 'rw', init_arg => undef);

=method backend

Returns C<jsonlog>.

=cut

sub backend { 'jsonlog' }

=method prepare

Creates the target directory (or the file's parent directory). Called when the store is
configured, not when an event is written.

=cut

sub prepare {
  my ($self) = @_;
  my $path = $self->path;
  if ($self->mode eq 'dir') {
    make_path($path) unless -d $path;
  } else {
    my $dir = dirname($path);
    make_path($dir) if length($dir) && $dir ne '.' && !-d $dir;
  }
  return 1;
}

=method disconnect

No-op — nothing is held open between writes.

=cut

sub disconnect { return }

our %EVENT_ID_STATE;
my $CREATE_ATTEMPTS = 16;
my $PROCESS_NONCE_BYTES = 16;

sub _new_process_nonce {
  my $random = '';
  if (open my $fh, '<:raw', '/dev/urandom') {
    while (length($random) < $PROCESS_NONCE_BYTES) {
      my $chunk = '';
      my $read = sysread($fh, $chunk, $PROCESS_NONCE_BYTES - length($random));
      if (!defined $read) {
        next if $! == EINTR;
        last;
      }
      last unless $read;
      $random .= $chunk;
    }
    close $fh;
  }
  return unpack('H*', $random) if length($random) == $PROCESS_NONCE_BYTES;

  # /dev/urandom is present on supported service platforms. Keep a portable
  # best-effort fallback for other Perl targets without reseeding the process'
  # global PRNG, which belongs to the application as a whole.
  my $marker = {};
  my @entropy = ($$, Time::HiRes::time(), "$marker", map { rand() } 1 .. 4);
  return substr(sha256_hex(join("\0", @entropy)), 0, $PROCESS_NONCE_BYTES * 2);
}

# The clock of an event id and the name of its day directory, as subs of their own:
# POSIX::strftime is swept from this package by namespace::clean, so a test that freezes the
# time or pins the day replaces these. Both take the same $now, so id and directory agree.
sub _event_time_stamp {
  my ($now) = @_;
  return strftime('%Y%m%d-%H%M%S', gmtime($now // time));
}

sub _event_day {
  my ($now) = @_;
  return strftime('%Y-%m-%d', gmtime $now);
}

sub _event_id {
  my ($now) = @_;
  my $pid = $$;
  if (!defined($EVENT_ID_STATE{pid}) || $EVENT_ID_STATE{pid} != $pid) {
    %EVENT_ID_STATE = (
      pid => $pid,
      nonce => _new_process_nonce(),
      sequence => 0,
    );
  }
  my $sequence = ++$EVENT_ID_STATE{sequence};
  my $ts = _event_time_stamp($now);
  return sprintf('%s-%d-%s-%010d', $ts, $pid, $EVENT_ID_STATE{nonce}, $sequence);
}

sub _io_error {
  my ($operation, $path, $reason) = @_;
  $reason = 'unknown I/O error' unless defined($reason) && length($reason);
  return "Cannot $operation $path: $reason";
}

sub _write_and_close {
  my ($self, $fh, $path, $json, $operation) = @_;
  my $error;

  unless (print {$fh} $json, "\n") {
    $error = _io_error($operation, $path, "$!");
  }
  if (!$error && $self->fsync) {
    unless ($fh->flush) {
      $error = _io_error('flush', $path, "$!");
    }
    unless ($error || $fh->sync) {
      $error = _io_error('sync', $path, "$!");
    }
  }
  unless (close $fh) {
    $error ||= _io_error('close', $path, "$!");
  }

  return $error;
}

# Whether $fh, locked, is still the file at $path: stat names a file by device and inode. perl
# before 5.34 on Windows reports no inode there, and a handle's device differs from its path's,
# so stat cannot tell -- but Windows refuses to rename over a file held open, so nothing can
# have replaced it.
sub _holds_file_at {
  my ( $self, $fh, $path ) = @_;
  my @now = stat $path;
  return 0 unless @now;
  my @held = stat $fh;
  return 1 if $^O eq 'MSWin32' && !$held[1] && !$now[1];
  return $held[0] == $now[0] && $held[1] == $now[1];
}

# The day directory for $day, made unless this store already made or found it.
sub _day_dir {
  my ( $self, $day ) = @_;
  my $dir = File::Spec->catdir($self->path, $day);
  return $dir if ($self->_ready_day // '') eq $day;
  mkdir $dir or $! == EEXIST or return (undef, "Cannot create $dir: $!");
  $self->_ready_day($day);
  return $dir;
}

# The event files in dir mode, oldest id first -- the day directories' and the flat ones a store
# before them wrote -- each as [ $file, $day_dir ] ($day_dir undef for a flat file), and the day
# directories. readdir, not glob: a glob splits a path with a space in it.
sub _event_files {
  my ( $self ) = @_;
  my ( @files, @days );
  opendir(my $dh, $self->path) or return ( [], [] );
  for my $name (readdir $dh) {
    next if $name =~ /\A\./;
    if ($name =~ /\A\d{4}-\d\d-\d\d\z/) {
      my $day = File::Spec->catdir($self->path, $name);
      opendir(my $ddh, $day) or next;
      push @days, $day;
      push @files, map { [ $_, File::Spec->catfile($day, $_), $day ] } grep { /\.json\z/ && !/\A\./ } readdir $ddh;
      closedir $ddh;
    } elsif ($name =~ /\.json\z/) {
      push @files, [ $name, File::Spec->catfile($self->path, $name), undef ];
    }
  }
  closedir $dh;
  return ( [ map { [ $_->[1], $_->[2] ] } sort { $a->[0] cmp $b->[0] } @files ], [ sort @days ] );
}

=method store

  my $res = $store->store($event);

Writes one event and returns C<< { ok => 1, id => $id } >>, or C<< { ok => 0, error => … } >>.
A write failure is reported, never thrown: losing a usage event must not also fail the request
that was already served. The proxy logs such an answer at C<error> level as a lost usage event.

=cut

sub store {
  my ($self, $event) = @_;

  if ($self->mode eq 'dir') {
    for (1 .. $CREATE_ATTEMPTS) {
      my $now = time;
      my ($dir, $mkdir_error) = $self->_day_dir(_event_day($now));
      return { ok => 0, error => $mkdir_error } unless defined $dir;
      my $id = _event_id($now);
      my $json = encode_json({ %$event, id => $id });
      my $file = File::Spec->catfile($dir, "${id}.json");
      my $fh;
      unless (sysopen $fh, $file, O_WRONLY | O_CREAT | O_EXCL, 0666) {
        next if $! == EEXIST;
        # A purge removed the day directory it emptied: make it again.
        if ($! == ENOENT) { $self->_ready_day(undef); next }
        return { ok => 0, error => "Cannot write $file: $!" };
      }
      my $error = _write_and_close($self, $fh, $file, $json, 'write');
      if ($error) {
        unlink $file;
        return { ok => 0, error => $error };
      }
      return { ok => 1, id => $id };
    }
    return {
      ok => 0,
      error => "Cannot store usage event: event id collisions exhausted $CREATE_ATTEMPTS attempts",
    };
  }

  my $id = _event_id();
  my $json = encode_json({ %$event, id => $id });
  my $path = $self->path;
  my $fh;
  # A purge replaces the file by renaming a rewritten copy over it, under this same lock. An
  # append that opened the old file and waited for the lock would write into the replaced file
  # and be lost, so after the lock it checks that it still holds the file at $path.
  for (1 .. $CREATE_ATTEMPTS) {
    open $fh, '>>', $path or return { ok => 0, error => "Cannot append $path: $!" };
    unless (flock($fh, LOCK_EX)) {
      my $error = _io_error('lock', $path, "$!");
      close $fh;
      return { ok => 0, error => $error };
    }
    last if $self->_holds_file_at($fh, $path);
    close $fh;
    undef $fh;
  }
  return { ok => 0, error => "Cannot append $path: it was replaced while waiting for the lock" } unless $fh;
  my $error = _write_and_close($self, $fh, $path, $json, 'append');
  return { ok => 0, error => $error } if $error;

  return { ok => 1, id => $id };
}

=method purge

  my $result = $store->purge({ api_key_ids => [ 'k_...' ], dry_run => 1 });

Deletes the events a request from L<Langertha::Skeid::UsageStore/purge_request> matches; see
L<Langertha::Skeid::UsageStore/The store contract> for the answer. In directory mode each
matching event's file is removed, in the day directories and among the flat files alike, and a
day directory the purge leaves without events is removed too -- unless a writer put an event
into it meanwhile; a writer whose day directory a purge removed makes it again. In file mode
the file is rewritten without them under the same lock appends take, to a temporary file renamed over it, so no event appended meanwhile is
lost and a crash leaves either the old file or the new one. Windows refuses to rename over a
file held open: there the kept events are written back into the locked file itself once the
temporary file holds them, and a crash meanwhile leaves that copy, F<PATH.purge-PID>. An
unreadable line is kept.

=cut

sub purge {
  my ($self, $request) = @_;
  my $matches = sub {
    my ($ev) = @_;
    return 0 unless ref($ev) eq 'HASH';
    if (my $ids = $request->{api_key_ids}) {
      my $id = $ev->{api_key_id} // '';
      return 0 unless grep { $_ eq $id } @$ids;
    }
    return 0 if defined($request->{before}) && !(($ev->{created_at} // '') lt $request->{before});
    return 1;
  };

  if ($self->mode eq 'dir') {
    my ($matched, $deleted, %kept) = (0, 0);
    my ($files, $days) = $self->_event_files;
    for my $entry (@$files) {
      my ($file, $day) = @$entry;
      my $text = eval { Langertha::Skeid::UsageStore::read_text_file($file) };
      my $ev = defined($text) ? eval { decode_json($text) } : undef;
      unless ($matches->($ev)) { $kept{$day}++ if defined $day; next }
      $matched++;
      if ($request->{dry_run}) { $kept{$day}++ if defined $day; next }
      unlink($file) or return { ok => 0, error => "Cannot remove $file: $!", matched => $matched, deleted => $deleted };
      $deleted++;
    }
    # A day directory the purge left without events goes too. A writer may have put an event
    # into it meanwhile: then it is not empty, and stays.
    unless ($request->{dry_run}) {
      for my $day (grep { !$kept{$_} } @$days) {
        next if rmdir($day) || $! == ENOTEMPTY || $! == EEXIST || $! == ENOENT;
        return { ok => 0, error => "Cannot remove $day: $!", matched => $matched, deleted => $deleted };
      }
    }
    return { ok => 1, matched => $matched, deleted => $deleted };
  }

  my $path = $self->path;
  return { ok => 1, matched => 0, deleted => 0 } unless -e $path;
  # The lock must be on the file at $path: another purge may have renamed a rewritten copy over
  # it while this one waited, and a lock on the replaced file guards nothing.
  my $lock;
  for (1 .. $CREATE_ATTEMPTS) {
    open $lock, '+>>', $path or return { ok => 0, error => "Cannot open $path: $!" };
    flock($lock, LOCK_EX) or return { ok => 0, error => _io_error('lock', $path, "$!") };
    last if $self->_holds_file_at($lock, $path);
    close $lock;
    undef $lock;
  }
  return { ok => 0, error => "Cannot purge $path: it kept being replaced" } unless $lock;
  my $mode = (stat $lock)[2] & 07777;
  # Read through the locked handle: on Windows the lock keeps every other handle from reading.
  seek($lock, 0, 0) or return { ok => 0, error => "Cannot read $path: $!" };
  my ($matched, @keep) = (0);
  while (my $line = <$lock>) {
    my $text = $line;
    chomp $text;
    my $ev = length($text) ? eval { decode_json($text) } : undef;
    if ($matches->($ev)) { $matched++; next }
    push @keep, $line;
  }
  return { ok => 1, matched => $matched, deleted => 0 } if $request->{dry_run} || !$matched;

  my $tmp = "$path.purge-$$";
  # The rewritten file keeps the old one's permissions: a 0600 usage log stays 0600.
  sysopen(my $out, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600)
    or return { ok => 0, error => "Cannot write $tmp: $!" };
  chmod $mode, $tmp;
  my $error;
  print {$out} @keep or $error = _io_error('write', $tmp, "$!");
  if (!$error && $self->fsync) {
    ($out->flush && $out->sync) or $error = _io_error('sync', $tmp, "$!");
  }
  close($out) or $error ||= _io_error('close', $tmp, "$!");
  if ($error) { unlink $tmp; return { ok => 0, error => $error } }
  if ($^O eq 'MSWin32') {
    # Windows refuses to rename over a file held open, and an append would land in the old file
    # once the lock is let go: the kept lines go back into the locked file. The copy stays until
    # they are written.
    (truncate($lock, 0) && seek($lock, 0, 0))
      or return { ok => 0, error => _io_error('truncate', $path, "$!") };
    print {$lock} @keep or return { ok => 0, error => _io_error('write', $path, "$!") };
    if ($self->fsync) {
      ($lock->flush && $lock->sync) or return { ok => 0, error => _io_error('sync', $path, "$!") };
    }
    close($lock) or return { ok => 0, error => _io_error('close', $path, "$!") };
    unlink $tmp;
    return { ok => 1, matched => $matched, deleted => $matched };
  }
  unless (rename $tmp, $path) {
    my $err = "Cannot replace $path: $!";
    unlink $tmp;
    return { ok => 0, error => $err };
  }
  close $lock;
  return { ok => 1, matched => $matched, deleted => $matched };
}

=method report

  my $report = $store->report(\%filters);

Reads every event -- in directory mode those of the day directories and the flat files of a
store from before them, ordered by id -- applies the C<since> / C<api_key_id> / C<model>
filters, and aggregates totals plus per-key and per-model breakdowns, the C<audio_seconds> of the audio routes and the
C<documents> of the rerank and documents routes and the C<pages> of the documents routes
among them. C<recent> holds the newest C<limit> events
(default 20). Unreadable files and lines are skipped. The shape is described in
L<Langertha::Skeid::UsageStore/The store contract>.

=cut

sub report {
  my ($self, $filters) = @_;
  $filters ||= {};
  my $num = \&Langertha::Skeid::UsageStore::num;

  my @events;
  if ($self->mode eq 'dir') {
    my ($files) = $self->_event_files;
    for my $file (map { $_->[0] } @$files) {
      my $text = eval { Langertha::Skeid::UsageStore::read_text_file($file) };
      next unless defined $text;
      my $ev = eval { decode_json($text) };
      push @events, $ev if ref($ev) eq 'HASH';
    }
  } else {
    if (open my $fh, '<', $self->path) {
      while (my $line = <$fh>) {
        chomp $line;
        next unless length $line;
        my $ev = eval { decode_json($line) };
        push @events, $ev if ref($ev) eq 'HASH';
      }
      close $fh;
    }
  }

  if (defined $filters->{since} && length $filters->{since}) {
    @events = grep { ($_->{created_at} // '') ge $filters->{since} } @events;
  }
  if (defined $filters->{api_key_id} && length $filters->{api_key_id}) {
    @events = grep { ($_->{api_key_id} // '') eq $filters->{api_key_id} } @events;
  }
  if (defined $filters->{model} && length $filters->{model}) {
    @events = grep { ($_->{model} // '') eq $filters->{model} } @events;
  }

  my %totals = (requests => 0, input_tokens => 0, output_tokens => 0, total_tokens => 0, cached_tokens => 0, cache_write_tokens => 0, tool_calls => 0, audio_seconds => 0, documents => 0, pages => 0, total_cost_usd => 0);
  my (%by_key, %by_model);
  for my $ev (@events) {
    $totals{requests}++;
    $totals{input_tokens}  += $num->($ev->{input_tokens});
    $totals{output_tokens} += $num->($ev->{output_tokens});
    $totals{total_tokens}  += $num->($ev->{total_tokens});
    # Old events predate the field and read undef; num() treats that as zero (k27).
    $totals{cached_tokens} += $num->($ev->{cached_tokens});
    $totals{cache_write_tokens} += $num->($ev->{cache_write_tokens});
    $totals{tool_calls}    += $num->($ev->{tool_calls});
    # Only an audio route's event carries it (skeid k91); every other event adds nothing.
    $totals{audio_seconds} += $num->($ev->{audio_seconds});
    # Likewise the documents of a rerank event (skeid k92).
    $totals{documents}     += $num->($ev->{documents});
    # And the pages a documents event read off its answer (skeid k94).
    $totals{pages}         += $num->($ev->{pages});
    $totals{total_cost_usd} += $num->($ev->{cost_total_usd});

    my $kid = $ev->{api_key_id} // '';
    $by_key{$kid}{requests}++;
    $by_key{$kid}{total_tokens}   += $num->($ev->{total_tokens});
    $by_key{$kid}{audio_seconds}  += $num->($ev->{audio_seconds});
    $by_key{$kid}{documents}      += $num->($ev->{documents});
    $by_key{$kid}{pages}          += $num->($ev->{pages});
    $by_key{$kid}{total_cost_usd} += $num->($ev->{cost_total_usd});

    my $mid = $ev->{model} // '';
    $by_model{$mid}{requests}++;
    $by_model{$mid}{total_tokens}   += $num->($ev->{total_tokens});
    $by_model{$mid}{audio_seconds}  += $num->($ev->{audio_seconds});
    $by_model{$mid}{documents}      += $num->($ev->{documents});
    $by_model{$mid}{pages}          += $num->($ev->{pages});
    $by_model{$mid}{total_cost_usd} += $num->($ev->{cost_total_usd});
  }

  my $limit = $filters->{limit} // 20;
  my @recent = reverse @events;
  @recent = @recent[0 .. $limit - 1] if @recent > $limit;

  return {
    ok      => 1,
    enabled => 1,
    backend  => 'jsonlog',
    log_path => $self->path,
    since    => ($filters->{since} // ''),
    totals  => \%totals,
    by_key  => [ map {
      +{ api_key_id => $_, requests => $by_key{$_}{requests}, total_tokens => $by_key{$_}{total_tokens}, audio_seconds => $by_key{$_}{audio_seconds}, documents => $by_key{$_}{documents}, pages => $by_key{$_}{pages}, total_cost_usd => $by_key{$_}{total_cost_usd} }
    } sort { ($by_key{$b}{total_cost_usd} || 0) <=> ($by_key{$a}{total_cost_usd} || 0) or $a cmp $b } keys %by_key ],
    by_model => [ map {
      +{ model => $_, requests => $by_model{$_}{requests}, total_tokens => $by_model{$_}{total_tokens}, audio_seconds => $by_model{$_}{audio_seconds}, documents => $by_model{$_}{documents}, pages => $by_model{$_}{pages}, total_cost_usd => $by_model{$_}{total_cost_usd} }
    } sort { ($by_model{$b}{total_cost_usd} || 0) <=> ($by_model{$a}{total_cost_usd} || 0) or $a cmp $b } keys %by_model ],
    recent  => [ map {
      +{
        id => ($_->{id} // ''), created_at => ($_->{created_at} // ''), api_format => ($_->{api_format} // ''),
        endpoint => ($_->{endpoint} // ''), api_key_id => ($_->{api_key_id} // ''), model => ($_->{model} // ''),
        requested_model => ($_->{requested_model} // $_->{model} // ''),
        (defined($_->{routed_model}) && length($_->{routed_model}) ? (routed_model => $_->{routed_model}) : ()),
        node_id => ($_->{node_id} // ''), status_code => $num->($_->{status_code}), ok => ($_->{ok} ? 1 : 0),
        input_tokens => $num->($_->{input_tokens}), output_tokens => $num->($_->{output_tokens}),
        total_tokens => $num->($_->{total_tokens}), cached_tokens => $num->($_->{cached_tokens}),
        cache_write_tokens => $num->($_->{cache_write_tokens}),
        tool_calls => $num->($_->{tool_calls}),
        cost_total_usd => $num->($_->{cost_total_usd}),
      }
    } @recent ],
  };
}

=seealso

L<Langertha::Skeid::UsageStore>, L<Langertha::Skeid::UsageStore::DBI>

=cut

1;
