#!/bin/bash
# Learn spam and ham for all mail users.
# Learn one message at a time so failures cannot merge messages or cause an
# unlearned message to be removed. Spam is handled here rather than through
# report_spam.pl so the exact learned paths can be retained until after sync.
set -uo pipefail

container="${SPAMASSASSIN_CONTAINER:-spamassassin}"
spamd_user="debian-spamd"
bayes_path="/var/lib/spamassassin/.spamassassin/bayes"
vmail_root="${VMAIL_ROOT:-/home/vmail}"
lock_file="${SPAMASSASSIN_LOCK_FILE:-/run/lock/spamassassin-learn.lock}"
status=0
learned_spam=()

# Do not let overlapping cron runs train the same database concurrently.
if ! command -v flock >/dev/null 2>&1; then
  echo "flock is required to run spamassassin learning safely" >&2
  exit 1
fi
if ! exec 9>"$lock_file"; then
  echo "Cannot open the spamassassin learning lock" >&2
  exit 1
fi
if ! flock -n 9; then
  echo "Another spamassassin learning run is active; skipping this run." >&2
  exit 0
fi

# Include hidden Maildir files and expand an empty directory to an empty array.
shopt -s nullglob dotglob

learn_file() {
  local class="$1"
  local file="$2"

  # The host maildir is not mounted in the container, so stream each message
  # over stdin. Use the same UID, home, and explicit database as spamd.
  docker exec -i --user "$spamd_user" --env HOME=/var/lib/spamassassin \
    "$container" /usr/bin/sa-learn "--$class" --no-sync \
    --dbpath "$bayes_path" <"$file"
}

learn_directory() {
  local class="$1"
  local directory="$2"
  local file
  local files=("$directory"/*)

  for file in "${files[@]}"; do
    [[ -f "$file" ]] || continue
    if learn_file "$class" "$file"; then
      if [[ "$class" == spam ]]; then
        learned_spam+=("$file")
      fi
    else
      printf 'Failed to learn %s as %s; leaving it in place.\n' \
        "$file" "$class" >&2
      status=1
    fi
  done
}

for dir in "$vmail_root"/*/; do
  maildir="${dir%/}/Maildir"
  [[ -d "$maildir" ]] || continue

  for spam_subdir in .Spam/cur .Spam/new; do
    if [[ -d "$maildir/$spam_subdir" ]]; then
      learn_directory spam "$maildir/$spam_subdir"
    fi
  done

  # Inbox messages remain in place; sa-learn tracks already-learned messages.
  if [[ -d "$maildir/cur" ]]; then
    learn_directory ham "$maildir/cur"
  fi
done

# Persist the database before removing any spam. If any learning or sync step
# fails, leave all spam messages in place for a safe retry. The path list also
# protects messages that arrive after the directory was snapshotted.
if docker exec -i --user "$spamd_user" --env HOME=/var/lib/spamassassin \
    "$container" /usr/bin/sa-learn --sync --dbpath "$bayes_path"; then
  if (( status == 0 )); then
    for file in "${learned_spam[@]}"; do
      if [[ -f "$file" ]] && ! rm -f -- "$file"; then
        printf 'Could not remove learned spam %s; leaving it in place.\n' \
          "$file" >&2
        status=1
      fi
    done
  else
    echo "Learning had errors; learned spam messages were left in place for retry." >&2
  fi
else
  echo "Bayes sync failed; learned spam messages were left in place." >&2
  status=1
fi

exit "$status"
