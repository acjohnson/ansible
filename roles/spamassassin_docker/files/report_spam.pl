#!/usr/bin/perl -w
# Learn spam from a directory of maildir messages.
# Run like: report_spam.pl <spam_directory>
# Each message in the directory is learned as spam via sa-learn.

use strict;
use diagnostics;

my $sa_learn = '/usr/bin/sa-learn';

if(
   ( defined( $ARGV[0] ) ) &&
   ( -d $ARGV[0] ) &&
   ( -r $ARGV[0] ) &&
   ( -x $ARGV[0] )
){
   my $path = $ARGV[0];
   #ensure received path has trailing slash
   $path =~ s|/?$|/|;
   print( "learning messages in $path as spam\n" );
   my @files = `ls -A $path`;
   chomp( @files );
   foreach my $file( @files ){
      if( -r $path . $file ){
         #shell-escape all '=' and ':'
         $file =~ s/([=:])/\\$1/g;
         print( "learning $file\n" );
         system( "docker exec -i spamassassin $sa_learn --spam --no-sync < $path$file" );
      } else {
         print( "Ignoring un-readable file $file\n" );
      }
   }
} else {
   print( "Spam directory is empty or does not exist.\n" );
}
