#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/spam-pipeline-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/mock"

cat >"$work/bin/docker" <<'EOF'
#!/bin/bash
set -u
n=0
if [[ -f "$MOCK_DIR/count" ]]; then n=$(cat "$MOCK_DIR/count"); fi
n=$((n + 1))
printf '%s\n' "$n" >"$MOCK_DIR/count"
printf '%s\n' "$@" >"$MOCK_DIR/args.$n"
cat >"$MOCK_DIR/input.$n"
if [[ " $* " == *' --sync '* ]]; then
  exit "${MOCK_SYNC_STATUS:-0}"
fi
if grep -q 'FAIL_LEARN' "$MOCK_DIR/input.$n"; then
  exit 1
fi
EOF
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" MOCK_DIR="$work/mock"

reset_mock() {
  rm -rf "$MOCK_DIR"
  mkdir -p "$MOCK_DIR"
}

# The manual reporter must stream nonempty, separate messages and propagate
# failures without interpreting filenames through a shell.
mkdir -p "$work/report dir"
printf 'first message\n' >"$work/report dir/one message.eml"
printf 'second;=dollar\n' >"$work/report dir/two;=dollar.eml"
perl "$repo_root/roles/spamassassin_docker/files/report_spam.pl" \
  "$work/report dir" >/dev/null
[[ $(cat "$MOCK_DIR/count") == 2 ]]
grep -q 'first message' "$MOCK_DIR/input.1"
grep -q 'second;=dollar' "$MOCK_DIR/input.2"
grep -q -- 'debian-spamd' "$MOCK_DIR/args.1"
grep -q -- '/var/lib/spamassassin/.spamassassin/bayes' "$MOCK_DIR/args.1"
printf 'FAIL_LEARN\n' >"$work/report dir/fail"
if perl "$repo_root/roles/spamassassin_docker/files/report_spam.pl" \
    "$work/report dir" >/dev/null 2>&1; then
  echo "report_spam.pl did not propagate a learning failure" >&2
  exit 1
fi
[[ -f "$work/report dir/fail" ]]

# A successful cron run learns each message separately, syncs, and removes only
# spam. Inbox messages remain in place.
reset_mock
vmail="$work/vmail"
maildir="$vmail/alice/Maildir"
mkdir -p "$maildir/.Spam/cur" "$maildir/.Spam/new" "$maildir/cur"
printf 'spam one\n' >"$maildir/.Spam/cur/one"
printf 'spam two\n' >"$maildir/.Spam/cur/two with spaces"
printf 'spam new\n' >"$maildir/.Spam/new/three"
printf 'ham one\n' >"$maildir/cur/ham"
VMAIL_ROOT="$vmail" SPAMASSASSIN_LOCK_FILE="$work/lock" \
  bash "$repo_root/roles/spamassassin_docker/files/learn_spam.sh" >/dev/null
[[ $(cat "$MOCK_DIR/count") == 5 ]]
[[ ! -e "$maildir/.Spam/cur/one" ]]
[[ ! -e "$maildir/.Spam/cur/two with spaces" ]]
[[ ! -e "$maildir/.Spam/new/three" ]]
[[ -f "$maildir/cur/ham" ]]
grep -q -- '--ham' "$MOCK_DIR/args.4"
grep -q -- '--sync' "$MOCK_DIR/args.5"

# Any learning error preserves all spam for a safe retry.
reset_mock
printf 'spam one\n' >"$maildir/.Spam/cur/one"
printf 'FAIL_LEARN\n' >"$maildir/.Spam/cur/two"
if VMAIL_ROOT="$vmail" SPAMASSASSIN_LOCK_FILE="$work/lock" \
    bash "$repo_root/roles/spamassassin_docker/files/learn_spam.sh" \
    >/dev/null 2>&1; then
  echo "learn_spam.sh did not propagate a learning failure" >&2
  exit 1
fi
[[ -f "$maildir/.Spam/cur/one" ]]
[[ -f "$maildir/.Spam/cur/two" ]]

# A sync error also preserves spam.
reset_mock
rm -f "$maildir/.Spam/cur/one" "$maildir/.Spam/cur/two"
printf 'spam one\n' >"$maildir/.Spam/cur/one"
if VMAIL_ROOT="$vmail" SPAMASSASSIN_LOCK_FILE="$work/lock" MOCK_SYNC_STATUS=1 \
    bash "$repo_root/roles/spamassassin_docker/files/learn_spam.sh" \
    >/dev/null 2>&1; then
  echo "learn_spam.sh did not propagate a sync failure" >&2
  exit 1
fi
[[ -f "$maildir/.Spam/cur/one" ]]

# Empty maildirs still perform a safe sync rather than failing on a glob.
reset_mock
mkdir -p "$work/empty-vmail/empty/Maildir/cur"
VMAIL_ROOT="$work/empty-vmail" SPAMASSASSIN_LOCK_FILE="$work/empty-lock" \
  bash "$repo_root/roles/spamassassin_docker/files/learn_spam.sh" >/dev/null
grep -q -- '--sync' "$MOCK_DIR/args.1"

# Validate YAML, rendered templates, and the final delivery path. The workflow
# installs PyYAML and Jinja2 before invoking this script.
python3 - "$repo_root" <<'PY'
from pathlib import Path
import re
import sys
import yaml
from jinja2 import Environment, StrictUndefined

root = Path(sys.argv[1])
for name in (
    'roles/spamassassin_docker/tasks/bootstrap.yml',
    'roles/spamassassin_docker/tasks/main.yml',
    'roles/postfix/tasks/main.yml',
):
    yaml.safe_load((root / name).read_text())

values = {
    'postfix_ssl_cert_file': '/tmp/cert.pem',
    'postfix_ssl_key_file': '/tmp/key.pem',
    'postfix_ssl_ca_file': '/tmp/ca.pem',
    'postfix_hostname': 'mail.example.test',
    'postfix_domain': 'example.test',
    'postfix_virtual_alias_domains': 'example.test',
}
env = Environment(undefined=StrictUndefined)
master = env.from_string(
    (root / 'roles/postfix/templates/master.cf.j2').read_text()
).render(**values)
main = env.from_string(
    (root / 'roles/postfix/templates/main.cf.j2').read_text()
).render(**values)
command = ' '.join(
    line.strip() for line in master.splitlines()
    if line.strip().startswith(('argv=/usr/bin/spamc', '/usr/sbin/sendmail'))
)
assert 'flags=Rq user=debian-spamd null_sender=' in master
assert '-d 127.0.0.1 -p 783' in command
assert command.index('-x -X') < command.index('-e')
assert '/usr/sbin/sendmail -G -oi -f ${sender} -- ${recipient}' in command
assert 'spamassassin_destination_recipient_limit = 1' in main
assert 'spamassassin_destination_concurrency_limit = 5' in main
message_limit = int(re.search(
    r'^message_size_limit = (\d+)$', main, re.M
).group(1))
scan_cap = int(re.search(r'--max-size (\d+)', command).group(1))
assert scan_cap > message_limit
assert 'virtual_transport = dovecot' in main
assert 'argv=/usr/lib/dovecot/deliver -d $recipient' in master
assert 'fileinto "Spam"' in (
    root / 'roles/dovecot/templates/global.sieve.j2'
).read_text()

local_cf = (root / 'roles/configure_container/templates/spamassassin/local.cf.j2').read_text()
assert 'bayes_path /var/lib/spamassassin/.spamassassin/bayes' in local_cf
assert 'bayes_auto_learn 0' in local_cf
v310 = (root / 'roles/configure_container/templates/spamassassin/v310.pre').read_text()
assert 'Mail::SpamAssassin::Plugin::WelcomeListSubject' in v310
assert 'Mail::SpamAssassin::Plugin::WhiteListSubject' not in v310
print('YAML, template, Bayes, and delivery-path checks passed')
PY

echo "All spam pipeline tests passed."
