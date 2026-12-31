#!/usr/bin/env bash
# Spam pipeline test entrypoint.
#
# Modes:
#   ci    Mocked tests. No Docker daemon, root, network services, or live
#         mail are required. Safe to run anywhere (the default).
#   live  Read-only checks against the deployed pipeline on the mail host,
#         run from this Ansible checkout. Postfix/Dovecot configuration,
#         SpamAssassin lint, Bayes mount/ownership/database state, and DCC
#         map/server state are inspected without modifying them.
#
# Live mode never stops production services, never deletes real mail, and
# never runs learning against real Maildirs. Two checks write data and are
# therefore strictly opt-in:
#
#   SPAM_TEST_BAYES=1
#       Learn test messages into an isolated Bayes database created under
#       the mounted state directory (never the production database), verify
#       it, then remove only that isolated directory.
#   SPAM_TEST_E2E=1 SPAM_TEST_RECIPIENT=spamtest@<domain>
#       Send one clean test message to a dedicated test recipient (the
#       localpart must contain "spamtest" and its Maildir must already
#       exist), verify delivery outside the Spam folder, then remove only
#       the delivered file(s) carrying this run's unique token.
#
# Without those opt-ins, "make spam-test-live" is purely read-only.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  cat <<'EOF'
Usage: tests/spam_pipeline_test.sh [ci|live|--help]

  ci     Mocked CI tests (default). No Docker daemon or root required.
  live   Read-only checks on the mail host, run from the Ansible checkout.

Live-mode opt-ins (never enabled by default):
  SPAM_TEST_BAYES=1                     isolated Bayes learning test
  SPAM_TEST_E2E=1                       end-to-end delivery test
  SPAM_TEST_RECIPIENT=spamtest@domain   dedicated test recipient (required
                                        with SPAM_TEST_E2E=1; the localpart
                                        must contain "spamtest")
Via the Makefile:  make spam-test-ci | make spam-test-live
EOF
}

# ---------------------------------------------------------------------------
# CI mode: mocked learning tests + syntax/YAML/Jinja2/template assertions.
# ---------------------------------------------------------------------------
run_ci() {
  # Not "local": the EXIT trap below references $work after this returns.
  work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/spam-pipeline-test.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  mkdir -p "$work/bin" "$work/mock"

  # Shell/Perl syntax checks (no Docker daemon or root needed).
  bash -n "$repo_root/tests/spam_pipeline_test.sh"
  bash -n "$repo_root/roles/spamassassin_docker/files/learn_spam.sh"
  bash -n "$repo_root/roles/spamassassin_docker/files/run_spamassassin-maint.sh"
  perl -c "$repo_root/roles/spamassassin_docker/files/report_spam.pl" >/dev/null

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
  local vmail="$work/vmail"
  local maildir="$vmail/alice/Maildir"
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
    '.github/workflows/spam-pipeline.yml',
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

# Makefile / workflow wiring for the mode-based entrypoint.
makefile = (root / 'Makefile').read_text()
assert re.search(r'^spam-test-ci:', makefile, re.M), 'Makefile spam-test-ci target missing'
assert re.search(r'^spam-test-live:', makefile, re.M), 'Makefile spam-test-live target missing'
assert 'tests/spam_pipeline_test.sh ci' in makefile
assert 'tests/spam_pipeline_test.sh live' in makefile
workflow = (root / '.github/workflows/spam-pipeline.yml').read_text()
assert 'make spam-test-ci' in workflow
assert '"Makefile"' in workflow, 'workflow path filters must include the Makefile'
assert '"tests/spam_pipeline_test.sh"' in workflow

# Live-mode safety guards must stay in the entrypoint: disruptive checks are
# opt-in only, the isolated Bayes path is token-guarded, and no code path may
# stop/restart production services.
script = (root / 'tests/spam_pipeline_test.sh').read_text()
assert 'SPAM_TEST_BAYES' in script, 'isolated Bayes opt-in guard missing'
assert 'SPAM_TEST_E2E' in script, 'end-to-end opt-in guard missing'
assert 'SPAM_TEST_RECIPIENT' in script, 'dedicated test recipient guard missing'
assert 'spam-pipeline-test' in script, 'isolated Bayes token guard missing'
assert 'bayes-isolated' in script, 'isolated Bayes database path missing'
for forbidden in ('systemctl' + ' stop', 'systemctl' + ' restart',
                  'service spamassassin' + ' stop',
                  'service spamassassin' + ' restart'):
    assert forbidden not in script, f'forbidden service-control command present: {forbidden}'
print('YAML, template, Bayes, and delivery-path checks passed')
PY

  echo "All spam pipeline tests passed (CI mode)."
}

# ---------------------------------------------------------------------------
# Live mode: read-only host checks by default; opt-in isolated Bayes and
# end-to-end delivery checks. See the header for the safety rules.
# ---------------------------------------------------------------------------
live_failures=0
live_passes=0
ISOLATED_TEST_DIR=""

pass() { printf 'PASS: %s\n' "$*"; live_passes=$((live_passes + 1)); }
fail() { printf 'FAIL: %s\n' "$*" >&2; live_failures=$((live_failures + 1)); }
info() { printf 'INFO: %s\n' "$*"; }

# In-container helpers. All SpamAssassin-side work runs as debian-spamd with
# the same HOME the production learning jobs use.
sa_exec() {
  docker exec --user debian-spamd --env HOME=/var/lib/spamassassin \
    "$SPAM_CONTAINER" "$@"
}
sa_exec_i() {
  docker exec -i --user debian-spamd --env HOME=/var/lib/spamassassin \
    "$SPAM_CONTAINER" "$@"
}

check_postfix() {
  local main_cf="$POSTFIX_DIR/main.cf" master_cf="$POSTFIX_DIR/master.cf"
  if [[ -r "$main_cf" && -r "$master_cf" ]]; then
    pass "Postfix configuration readable in $POSTFIX_DIR"
  else
    fail "Postfix configuration not readable in $POSTFIX_DIR (run on the mail host or set POSTFIX_DIR)"
    return 0
  fi
  if grep -q 'content_filter=spamassassin' "$master_cf"; then
    pass "Postfix routes mail through the spamassassin content filter"
  else
    fail "no content_filter=spamassassin in $master_cf"
  fi
  local command
  command="$(sed -n '/^spamassassin/,/^$/p' "$master_cf" | grep -E 'argv=/usr/bin/spamc|/usr/sbin/sendmail' | tr '\n' ' ' || true)"
  case "$command" in
    *"-d 127.0.0.1 -p 783"*"--max-size"*" -x -X"*" -e"*)
      pass "spamc targets 127.0.0.1:783 with -x -X before -e (no safe fallback)" ;;
    *) fail "unexpected spamc invocation: ${command:-<none found>}" ;;
  esac
  case "$command" in
    *"/usr/sbin/sendmail -G -oi -f \${sender} -- \${recipient}"*)
      pass "filtered mail is re-injected with sendmail -G -- \${recipient}" ;;
    *) fail "unexpected sendmail re-injection line: ${command:-<none found>}" ;;
  esac
  local limit cap
  limit="$(sed -n 's/^message_size_limit = \([0-9]*\).*/\1/p' "$main_cf" | head -1 || true)"
  cap="$(printf '%s' "$command" | sed -n 's/.*--max-size \([0-9]*\).*/\1/p' || true)"
  if [[ "$limit" =~ ^[0-9]+$ && "$cap" =~ ^[0-9]+$ && "$cap" -gt "$limit" ]]; then
    pass "spamc --max-size ($cap) exceeds Postfix message_size_limit ($limit)"
  else
    fail "cannot verify scan cap above message limit (cap='${cap:-?}', limit='${limit:-?}')"
  fi
  if grep -q '^virtual_transport = dovecot' "$main_cf"; then
    pass "Postfix delivers via virtual_transport = dovecot"
  else
    fail "virtual_transport = dovecot not found in $main_cf"
  fi
  if grep -q '^spamassassin_destination_recipient_limit = 1' "$main_cf" \
    && grep -q '^spamassassin_destination_concurrency_limit = 5' "$main_cf"; then
    pass "spamassassin pipe recipient/concurrency limits are set"
  else
    fail "spamassassin_destination_* limits missing in $main_cf"
  fi
}

check_dovecot() {
  if [[ -r "$DOVECOT_CONF" ]]; then
    pass "Dovecot configuration readable"
  else
    fail "Dovecot configuration not readable: $DOVECOT_CONF"
  fi
  if command -v doveconf >/dev/null 2>&1; then
    if doveconf -n >/dev/null 2>&1; then
      pass "doveconf -n parses the live Dovecot configuration"
    else
      fail "doveconf -n failed for the live Dovecot configuration"
    fi
  else
    info "doveconf not found; skipping live Dovecot config parse"
  fi
  if grep -q 'Maildir' "$DOVECOT_CONF" 2>/dev/null; then
    pass "Dovecot mail storage is Maildir-based"
  else
    fail "no Maildir storage found in $DOVECOT_CONF"
  fi
  if grep -q 'fileinto "Spam"' "$DOVECOT_SIEVE" 2>/dev/null; then
    pass "global Sieve files X-Spam-Flag mail into Spam"
  else
    fail "global Sieve Spam filing not found in $DOVECOT_SIEVE"
  fi
}

check_container_posture() {
  if ! command -v docker >/dev/null 2>&1; then
    fail "docker CLI not found; container checks require the mail host"
    return 0
  fi
  if [[ "$(docker inspect --format '{{.State.Running}}' "$SPAM_CONTAINER" 2>/dev/null || true)" == "true" ]]; then
    pass "SpamAssassin container $SPAM_CONTAINER is running"
  else
    fail "SpamAssassin container $SPAM_CONTAINER is not running"
    return 0
  fi

  local lint_out
  if lint_out="$(sa_exec spamassassin --lint 2>&1)"; then
    pass "spamassassin --lint succeeds in the container"
  else
    fail "spamassassin --lint failed in the container: $lint_out"
  fi

  if sa_exec sh -c 'grep -q "bayes_path /var/lib/spamassassin/.spamassassin/bayes" /etc/spamassassin/local.cf 2>/dev/null && grep -q "^bayes_auto_learn 0" /etc/spamassassin/local.cf 2>/dev/null'; then
    pass "container config pins bayes_path to the persistent volume, auto-learn off"
  else
    fail "container local.cf does not have the expected bayes_path / bayes_auto_learn 0"
  fi

  if sa_exec sh -c 'grep -h "^OPTIONS=" /etc/default/spamassassin /etc/default/spamd 2>/dev/null | grep -q -- "-D"'; then
    pass "spamd OPTIONS keeps -D debug logging"
  else
    fail "spamd OPTIONS without -D not found (debug logging must be kept)"
  fi

  # dccifd must NOT be started: the image is a client-only DCC build and the
  # "dccifd is not available" log line is expected. Absence is a pass.
  if sa_exec sh -c 'for c in /proc/[0-9]*/comm; do [ -r "$c" ] && [ "$(cat "$c" 2>/dev/null)" = "dccifd" ] && exit 0; done; exit 1' >/dev/null 2>&1; then
    fail "dccifd is running in the container (client-only build; it must not be started)"
  else
    pass "dccifd is not running (expected for the client-only DCC build)"
  fi
}

check_bayes_mount() {
  local state_dir_in_container="/var/lib/spamassassin"
  local host_state="$BAYES_HOST_DIR/.spamassassin"

  if [[ -d "$BAYES_HOST_DIR" ]]; then
    pass "Bayes host mount directory exists ($BAYES_HOST_DIR)"
  else
    fail "Bayes host mount directory missing: $BAYES_HOST_DIR"
  fi

  local mounts=""
  if command -v docker >/dev/null 2>&1; then
    mounts="$(docker inspect --format '{{json .Mounts}}' "$SPAM_CONTAINER" 2>/dev/null || true)"
  fi
  if printf '%s' "$mounts" | grep -qF "\"Source\":\"$BAYES_HOST_DIR\"" \
    && printf '%s' "$mounts" | grep -qF "\"Destination\":\"$state_dir_in_container\""; then
    pass "container mounts $BAYES_HOST_DIR at $state_dir_in_container"
  else
    fail "container mount $BAYES_HOST_DIR -> $state_dir_in_container not found in docker inspect"
  fi

  local expected_uid="${SPAM_BAYES_UID:-996}" expected_gid="${SPAM_BAYES_GID:-996}"
  if command -v docker >/dev/null 2>&1; then
    expected_uid="$(docker exec "$SPAM_CONTAINER" id -u debian-spamd 2>/dev/null || printf '%s' "$expected_uid")"
    expected_gid="$(docker exec "$SPAM_CONTAINER" id -g debian-spamd 2>/dev/null || printf '%s' "$expected_gid")"
  fi
  if [[ -d "$host_state" ]]; then
    local actual
    actual="$(stat -c '%u:%g:%a' "$host_state" 2>/dev/null || true)"
    if [[ "$actual" == "$expected_uid:$expected_gid:700" ]]; then
      pass "Bayes state directory ownership/mode is $expected_uid:$expected_gid:0700"
    else
      fail "Bayes state directory stat is '${actual:-?}', expected $expected_uid:$expected_gid:700"
    fi
  else
    fail "Bayes state directory missing on host: $host_state"
  fi

  local db
  for db in bayes_toks bayes_seen; do
    if [[ -s "$host_state/$db" ]]; then
      pass "production Bayes database file $db exists and is nonempty"
    else
      fail "production Bayes database file $db missing or empty under $host_state"
    fi
  done

  if command -v docker >/dev/null 2>&1; then
    if sa_exec test -s "$state_dir_in_container/.spamassassin/bayes_toks" \
      && sa_exec test -s "$state_dir_in_container/.spamassassin/bayes_seen"; then
      pass "Bayes database files are visible and nonempty inside the container"
    else
      fail "Bayes database files not visible/nonempty inside the container"
    fi
    if sa_exec test -w "$state_dir_in_container/.spamassassin"; then
      pass "Bayes state directory is writable by debian-spamd in the container"
    else
      fail "Bayes state directory is not writable by debian-spamd in the container"
    fi
  fi
}

check_dcc() {
  local map="$DCC_HOST_DIR/map"
  if [[ -s "$map" ]]; then
    pass "DCC map exists and is nonempty ($map)"
  else
    fail "DCC map missing or empty: $map (guarded init should have created it)"
  fi
  if ! command -v docker >/dev/null 2>&1; then
    fail "docker CLI not found; cannot query cdcc in the container"
    return 0
  fi
  if ! sa_exec test -x /usr/local/bin/cdcc || ! sa_exec test -x /usr/local/bin/dccproc; then
    fail "cdcc/dccproc not executable in the container"
    return 0
  fi
  pass "cdcc and dccproc are present in the container (client-only build)"
  # cdcc info is the read-only server check used by the Docker integration
  # test. Preservation is judged by the map still being present/nonempty and
  # reporting the servers below -- never by a raw file checksum comparison,
  # because DCC legitimately updates RTT data in the map during operation.
  local info_out server
  if ! info_out="$(sa_exec /usr/local/bin/cdcc -q -h /var/dcc info 2>&1)"; then
    fail "cdcc info failed in the container: $info_out"
    return 0
  fi
  for server in dcc1.dcc-servers.net dcc2.dcc-servers.net dcc3.dcc-servers.net \
      dcc4.dcc-servers.net dcc5.dcc-servers.net; do
    case "$info_out" in
      *"$server"*) pass "DCC map reports public server $server" ;;
      *) fail "DCC map does not report public server $server" ;;
    esac
  done
}

isolated_cleanup() {
  local d="${ISOLATED_TEST_DIR:-}"
  [[ -n "$d" ]] || return 0
  case "$d" in
    /var/lib/spamassassin/.spamassassin/spam-pipeline-test-*) ;;
    *) echo "refusing isolated-Bayes cleanup of unexpected path: $d" >&2; return 1 ;;
  esac
  docker exec --user debian-spamd "$SPAM_CONTAINER" \
    rm -rf -- "$d" >/dev/null 2>&1 || true
}

check_bayes_isolated() {
  if [[ "${SPAM_TEST_BAYES:-0}" != "1" ]]; then
    info "isolated Bayes test skipped (set SPAM_TEST_BAYES=1 to opt in)"
    return 0
  fi
  if ! command -v docker >/dev/null 2>&1; then
    fail "SPAM_TEST_BAYES=1 but docker CLI not found"
    return 0
  fi
  local token="spam-pipeline-test-$(date +%s)-$$"
  local prod_bayes_path="/var/lib/spamassassin/.spamassassin/bayes"
  ISOLATED_TEST_DIR="/var/lib/spamassassin/.spamassassin/$token"
  local dbpath="$ISOLATED_TEST_DIR/bayes-isolated"
  # Hard safety guards before anything is written: the test database must be
  # token-named, under the Bayes state directory, and must never resolve to
  # the production database path.
  if [[ "$dbpath" == "$prod_bayes_path" || "$dbpath" != *"$token"* \
    || "$ISOLATED_TEST_DIR" != /var/lib/spamassassin/.spamassassin/spam-pipeline-test-* ]]; then
    fail "refusing isolated Bayes test: unsafe dbpath '$dbpath'"
    ISOLATED_TEST_DIR=""
    return 0
  fi
  trap isolated_cleanup EXIT
  info "isolated Bayes test database: $dbpath (production DB untouched)"

  local word="zspamtesttoken$$"
  local spam_msg="From: spamtest-sender@example.invalid
Subject: spam pipeline isolated bayes test $token

This is spam $word viagra lottery winner free money offer only today.
"
  local ham_msg="From: spamtest-sender@example.invalid
Subject: spam pipeline isolated bayes ham test $token

Hello, this is an ordinary ham message about a team lunch meeting.
"
  if ! sa_exec mkdir -p "$ISOLATED_TEST_DIR"; then
    fail "could not create isolated Bayes test directory in the container"
    return 0
  fi
  if printf '%s' "$spam_msg" | sa_exec_i /usr/bin/sa-learn --spam --no-sync --dbpath "$dbpath" >/dev/null 2>&1 \
    && printf '%s' "$ham_msg" | sa_exec_i /usr/bin/sa-learn --ham --no-sync --dbpath "$dbpath" >/dev/null 2>&1 \
    && sa_exec /usr/bin/sa-learn --sync --dbpath "$dbpath" >/dev/null 2>&1; then
    pass "isolated Bayes learning (spam + ham + sync) succeeded"
  else
    fail "isolated Bayes learning failed"
  fi
  if sa_exec test -s "${dbpath}_toks" && sa_exec test -s "${dbpath}_seen"; then
    pass "isolated Bayes database files were created and are nonempty"
  else
    fail "isolated Bayes database files missing or empty"
  fi
  local dump
  dump="$(sa_exec /usr/bin/sa-learn --dumpall --dbpath "$dbpath" 2>/dev/null || true)"
  case "$dump" in
    *"zspamtesttoken"*) pass "isolated Bayes database contains the learned test token" ;;
    *) fail "isolated Bayes database does not contain the learned test token" ;;
  esac
  isolated_cleanup
  trap - EXIT
  ISOLATED_TEST_DIR=""
  info "isolated Bayes test directory removed"
}

check_e2e_delivery() {
  if [[ "${SPAM_TEST_E2E:-0}" != "1" ]]; then
    info "end-to-end delivery test skipped (set SPAM_TEST_E2E=1 and SPAM_TEST_RECIPIENT=spamtest@<domain> to opt in)"
    return 0
  fi
  local recipient="${SPAM_TEST_RECIPIENT:-}"
  if [[ -z "$recipient" || "$recipient" != *@* ]]; then
    fail "SPAM_TEST_E2E=1 requires SPAM_TEST_RECIPIENT=<dedicated test address>"
    return 0
  fi
  local localpart="${recipient%%@*}" domain="${recipient#*@}"
  local localpart_lc
  localpart_lc="$(printf '%s' "$localpart" | tr '[:upper:]' '[:lower:]')"
  case "$localpart_lc" in
    *spamtest*) ;;
    *) fail "refusing end-to-end test for '$recipient': localpart must contain 'spamtest' (dedicated test recipient only)"; return 0 ;;
  esac
  local maildir=""
  local candidate
  for candidate in "$VMAIL_ROOT/$domain/$localpart/Maildir" "$VMAIL_ROOT/$localpart/Maildir"; do
    if [[ -d "$candidate" ]]; then maildir="$candidate"; break; fi
  done
  if [[ -z "$maildir" ]]; then
    fail "test recipient Maildir does not exist (refusing to create it or use another mailbox): $VMAIL_ROOT/$domain/$localpart/Maildir"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    fail "python3 not found; cannot submit the end-to-end test message"
    return 0
  fi

  local token="spam-pipeline-test-$(date +%s)-$$"
  local msgid="<$token@$domain>"
  local port="${SPAM_TEST_SMTP_PORT:-25}"
  info "submitting one clean test message SMTP 127.0.0.1:$port -> $recipient (token $token)"
  if ! python3 - "$recipient" "$domain" "$token" "$msgid" "$port" <<'PY'
import smtplib
import sys

recipient, domain, token, msgid, port = sys.argv[1:6]
message = (
    f"From: spamtest-sender@{domain}\r\n"
    f"To: {recipient}\r\n"
    f"Subject: spam pipeline end-to-end test {token}\r\n"
    f"Message-ID: {msgid}\r\n"
    f"X-Spam-Pipeline-Test: {token}\r\n"
    "\r\n"
    "Hello, this is a clean end-to-end delivery test message from the\n"
    "spam pipeline test entrypoint. It should be delivered to Inbox.\n"
)
try:
    with smtplib.SMTP("127.0.0.1", int(port), timeout=15) as smtp:
        smtp.sendmail(f"spamtest-sender@{domain}", [recipient], message)
except Exception as exc:  # connection refused, SMTP errors, timeouts, ...
    print(f"SMTP submission error: {exc}", file=sys.stderr)
    sys.exit(1)
PY
  then
    fail "SMTP submission of the end-to-end test message failed"
    return 0
  fi
  pass "test message accepted by local SMTP"

  local delivered="" tries=0
  while [[ $tries -lt 15 ]]; do
    delivered="$(grep -rl --fixed-strings -- "$token" \
      "$maildir/new" "$maildir/cur" \
      "$maildir/.Spam/new" "$maildir/.Spam/cur" 2>/dev/null | head -1 || true)"
    [[ -n "$delivered" ]] && break
    tries=$((tries + 1))
    sleep 2
  done
  if [[ -z "$delivered" ]]; then
    fail "test message not delivered to $maildir within ~30s"
    return 0
  fi
  pass "test message delivered: $delivered"
  case "$delivered" in
    *"/.Spam/"*)
      fail "clean test message was filed into the Spam folder by Sieve (expected Inbox)" ;;
    *)
      pass "clean test message delivered to Inbox (outside the Spam folder)" ;;
  esac

  # Remove only this run's test file(s): token-matching files strictly under
  # the dedicated test recipient's Maildir. Real mail never carries the token.
  local f removed=0
  while IFS= read -r f; do
    case "$f" in
      "$maildir"/*)
        if rm -f -- "$f"; then removed=$((removed + 1)); fi ;;
      *) info "ignoring token match outside test Maildir: $f" ;;
    esac
  done < <(grep -rl --fixed-strings -- "$token" \
    "$maildir/new" "$maildir/cur" \
    "$maildir/.Spam/new" "$maildir/.Spam/cur" 2>/dev/null || true)
  info "removed $removed delivered test message file(s) from $maildir"
}

run_live() {
  SPAM_CONTAINER="${SPAMASSASSIN_CONTAINER:-spamassassin}"
  POSTFIX_DIR="${POSTFIX_DIR:-/etc/postfix}"
  DOVECOT_CONF="${DOVECOT_CONF:-/etc/dovecot/dovecot.conf}"
  DOVECOT_SIEVE="${DOVECOT_SIEVE:-/etc/dovecot/sieve/global.sieve}"
  BAYES_HOST_DIR="${BAYES_HOST_DIR:-/docker/spamassassin-bayes}"
  DCC_HOST_DIR="${DCC_HOST_DIR:-/docker/spamassassin-dcc}"
  VMAIL_ROOT="${VMAIL_ROOT:-/home/vmail}"

  echo "Spam pipeline live checks (read-only by default)"
  echo "  container:    $SPAM_CONTAINER"
  echo "  postfix dir:  $POSTFIX_DIR"
  echo "  bayes mount:  $BAYES_HOST_DIR"
  echo "  dcc mount:    $DCC_HOST_DIR"
  echo "  isolated Bayes opt-in: ${SPAM_TEST_BAYES:-0} (SPAM_TEST_BAYES=1)"
  echo "  end-to-end opt-in:     ${SPAM_TEST_E2E:-0} (SPAM_TEST_E2E=1 + SPAM_TEST_RECIPIENT)"
  echo

  check_postfix
  check_dovecot
  check_container_posture
  check_bayes_mount
  check_dcc
  check_bayes_isolated
  check_e2e_delivery

  echo
  echo "Live checks: $live_passes passed, $live_failures failed"
  [[ "$live_failures" -eq 0 ]]
}

mode="${1:-ci}"
case "$mode" in
  ci) run_ci ;;
  live) run_live ;;
  -h | --help | help) usage ;;
  *)
    echo "unknown mode: $mode" >&2
    usage >&2
    exit 2
    ;;
esac
