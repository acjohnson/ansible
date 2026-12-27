#!/bin/bash
# Learn spam and ham for all mail users
set -euo pipefail

for dir in /home/vmail/*/; do
  user=$(basename "$dir")
  maildir="$dir/Maildir"

  # Learn spam
  if [ -d "$maildir/.Spam/cur" ]; then
    /opt/report_spam.pl "$maildir/.Spam/cur/"
    rm -rf "$maildir/.Spam/cur/"*
  fi
  if [ -d "$maildir/.Spam/new" ]; then
    /opt/report_spam.pl "$maildir/.Spam/new/"
    rm -rf "$maildir/.Spam/new/"*
  fi

  # Learn ham from Inbox (sa-learn tracks already-learned messages)
  if [ -d "$maildir/cur" ]; then
    cat "$maildir/cur"/* 2>/dev/null | \
      docker exec -i spamassassin /usr/bin/sa-learn --ham --no-sync
  fi
done

# Sync Bayes database once at the end
docker exec -i spamassassin /usr/bin/sa-learn --sync
