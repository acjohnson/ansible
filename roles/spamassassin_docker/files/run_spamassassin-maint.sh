#!/bin/bash
set -euo pipefail

# Debian's maintenance script uses root-only runuser/start-stop-daemon
# operations and reloads spamd. It does not learn messages; Bayes learning and
# synchronization are handled by learn_spam.sh as debian-spamd.
exec docker exec -i --user root spamassassin \
  /bin/bash -x /usr/sbin/spamassassin-maint
