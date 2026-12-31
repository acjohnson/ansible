#!/usr/bin/perl
# Learn spam from a directory of maildir messages, one message at a time.
# Run like: report_spam.pl <spam_directory>
# This is a manual utility: it does not delete messages or sync Bayes. Use
# learn_spam.sh for the locked cron driver and its post-sync cleanup.

use strict;
use warnings;
use diagnostics;
use File::Spec;

my $container = $ENV{SPAMASSASSIN_CONTAINER} || 'spamassassin';
my $bayes_path = '/var/lib/spamassassin/.spamassassin/bayes';

if (!@ARGV || !-d $ARGV[0] || !-r $ARGV[0]) {
   warn "Usage: $0 <spam_directory>\n";
   exit 2;
}

my $path = shift @ARGV;
opendir(my $dh, $path) or die "Cannot read $path: $!\n";
my @files = sort grep {
   $_ ne '.' && $_ ne '..' && -f File::Spec->catfile($path, $_)
} readdir($dh);
closedir($dh);

my $failed = 0;
foreach my $file (@files) {
   my $full_path = File::Spec->catfile($path, $file);
   print "learning $full_path as spam\n";

   my $message;
   if (!open($message, '<', $full_path)) {
      warn "Ignoring unreadable file $full_path: $!\n";
      $failed = 1;
      next;
   }

   my @command = (
      'docker', 'exec', '-i',
      '--user', 'debian-spamd',
      '--env', 'HOME=/var/lib/spamassassin',
      $container, '/usr/bin/sa-learn',
      '--spam', '--no-sync', '--dbpath', $bayes_path,
   );
   # system() inherits file descriptor 0, so save and restore it explicitly.
   # No shell is involved; spaces and shell metacharacters in names are safe.
   my $saved_stdin;
   open($saved_stdin, '<&', \*STDIN) or die "Cannot save stdin: $!\n";
   my $opened = open(STDIN, '<&', $message);
   my $status;
   if ($opened) {
      $status = system { $command[0] } @command;
   }
   open(STDIN, '<&', $saved_stdin) or die "Cannot restore stdin: $!\n";
   close($saved_stdin);
   close($message);

   if (!$opened) {
      warn "Could not redirect $full_path to sa-learn: $!\n";
      $failed = 1;
   } elsif ($status == -1) {
      warn "Could not execute docker for $full_path: $!\n";
      $failed = 1;
   } elsif ($status & 127) {
      warn "docker was terminated by signal " . ($status & 127) .
         " while learning $full_path\n";
      $failed = 1;
   } elsif (($status >> 8) != 0) {
      warn "sa-learn failed for $full_path with exit status " .
         ($status >> 8) . "; leaving the message in place\n";
      $failed = 1;
   }
}

exit($failed ? 1 : 0);
