#!/usr/bin/env bash
# Spam pipeline test entrypoint.
#
# Modes:
#   ci    Mocked tests. No Docker daemon, root, network services, or live
#         mail are required. Safe to run anywhere (the default).
#   live  Read-only checks against the deployed pipeline on the mail host,
#         run from this Ansible checkout. Postfix/Dovecot configuration,
#         SpamAssassin lint, Bayes mount/ownership/database state, and DCC
#         map/server state are inspected without modifying them. The one
#         exception is the DCC debug scan described below.
#
# Live mode never stops production services, never deletes or delivers
# mail, and never runs learning -- against real Maildirs or an isolated
# database. Live write-path checks (Bayes learning, end-to-end delivery
# through Postfix/spamc/spamd/Dovecot) are intentionally not part of
# this entrypoint; they remain separate manual on-host validation,
# unproven by CI.
#
# The DCC debug scan (check_dcc_debug, run by the operator's explicit
# live run) feeds the GTUBE fixture tests/fixtures/known-spam.eml to
# "spamassassin -t -D dcc" inside the container and requires debug
# evidence that DCC actually responded. Test mode prevents learning or
# reporting the message, but the scan may contact DCC servers and may
# update DCC map RTT data even with -t; it is not zero-network-contact
# and not necessarily state-read-only. A response proves only that DCC
# answered this scan -- not mail delivery, Bayes learning, or DCC
# effectiveness.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  cat <<'EOF'
Usage: tests/spam_pipeline_test.sh [ci|live|--help]

  ci     Mocked CI tests (default). No Docker daemon or root required.
  live   Read-only checks on the mail host, run from the Ansible checkout.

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

  # DCC debug scan regression (extracted real functions, stub docker;
  # no DCC contact): invocation must be docker exec -i as debian-spamd
  # with HOME=/var/lib/spamassassin running spamassassin -t -D dcc on
  # the GTUBE fixture via stdin, and PASS requires the debug
  # "responded with 'X-DCC" evidence line -- not exit status alone and
  # not a final X-DCC header in the scanned output.
  grep -Fq 'GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL' \
    "$repo_root/tests/fixtures/known-spam.eml"
  grep -Fq 'Subject: GTUBE integration test' \
    "$repo_root/tests/fixtures/known-spam.eml"
  sed -n '/^sa_exec_i()/,/^}/p' \
    "$repo_root/tests/spam_pipeline_test.sh" >"$work/dcc_funcs.sh"
  sed -n '/^check_dcc_debug()/,/^}/p' \
    "$repo_root/tests/spam_pipeline_test.sh" >>"$work/dcc_funcs.sh"
  cat >"$work/dcc_harness.sh" <<'EOF'
#!/bin/bash
set -u
pass() { printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; }
info() { printf 'INFO: %s\n' "$*"; }
source "$1"
repo_root="$2"
SPAM_CONTAINER="spamassassin"
MOCK_DOCKER_ARGS="$3.args"
MOCK_STDIN_FILE="$3.stdin"
docker() {
  printf '%s\n' "$*" >"$MOCK_DOCKER_ARGS"
  cat >"$MOCK_STDIN_FILE"
  printf '%s' "$MOCK_SCAN_OUT"
  return "$MOCK_SCAN_RC"
}
run_case() {
  local name="$1"
  check_dcc_debug
  echo "CASE $name done"
  if grep -q 'spamassassin -t -D dcc' "$MOCK_DOCKER_ARGS"; then echo "ARGS $name scan-ok"; else echo "ARGS $name MISMATCH"; fi
  if grep -q -- '--user debian-spamd' "$MOCK_DOCKER_ARGS" && grep -q 'HOME=/var/lib/spamassassin' "$MOCK_DOCKER_ARGS" && grep -q 'exec -i' "$MOCK_DOCKER_ARGS"; then echo "ARGS $name exec-ok"; else echo "ARGS $name exec-MISMATCH"; fi
  if cmp -s "$MOCK_STDIN_FILE" "$repo_root/tests/fixtures/known-spam.eml"; then echo "STDIN $name fixture-ok"; else echo "STDIN $name MISMATCH"; fi
}
# Evidence present (scan exit 1 on purpose: exit status must not decide).
MOCK_SCAN_OUT="debug: DCC: dccproc responded with 'X-DCC-MARK: --nospam-0-dynamic--'
X-DCC used 1 requests reported 0 checksum 0
"
MOCK_SCAN_RC=1
run_case responded
# Final X-DCC header only, exit 0: must FAIL (header alone is not proof).
MOCK_SCAN_OUT="X-DCC: dcc.example.net 1234
X-Spam-Status: Yes
"
MOCK_SCAN_RC=0
run_case header-only
# Scan cannot run: nonzero exit, diagnostics must be surfaced, FAIL.
MOCK_SCAN_OUT="docker: container is not running
"
MOCK_SCAN_RC=1
run_case cannot-run
EOF
  dcc_out="$(bash "$work/dcc_harness.sh" "$work/dcc_funcs.sh" "$repo_root" "$work/dcc" 2>&1)"
  grep -q "PASS: DCC debug scan received an actual DCC response" <<<"$dcc_out"
  grep -q 'ARGS responded scan-ok' <<<"$dcc_out"
  grep -q 'ARGS responded exec-ok' <<<"$dcc_out"
  grep -q 'STDIN responded fixture-ok' <<<"$dcc_out"
  grep -q 'ARGS header-only scan-ok' <<<"$dcc_out"
  grep -q 'ARGS cannot-run scan-ok' <<<"$dcc_out"
  dcc_fail_count="$(grep -c 'FAIL: DCC debug scan produced no evidence' <<<"$dcc_out" || true)"
  [[ "$dcc_fail_count" == 2 ]]
  grep -q 'DCC debug scan diagnostics' <<<"$dcc_out"
  grep -q 'docker: container is not running' <<<"$dcc_out"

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

# Live-mode safety guards must stay in the entrypoint: live mode is
# read-only validation only (no Bayes-learning or E2E-delivery write
# opt-ins), and no code path may stop/restart production services.
# Concatenated literals avoid matching the assertions' own source text.
script = (root / 'tests/spam_pipeline_test.sh').read_text()
assert 'SPAM_TEST_' + 'BAYES' not in script, 'isolated Bayes write opt-in present'
assert 'SPAM_TEST_' + 'E2E' not in script, 'E2E delivery write opt-in present'
assert 'check_bayes_' + 'isolated' not in script, 'isolated Bayes write check present'
assert 'check_e2e_' + 'delivery' not in script, 'E2E delivery check present'
assert '--dump' + 'all' not in script, 'unsupported legacy dump flag present'
assert 'bayes_backend_' + 'module' not in script, 'generalized backend resolver present'
assert 'bayes_has_' + 'sql_dsn' not in script, 'SQL backend reader present'
assert 'bayes_has_' + 'redis_config' not in script, 'Redis backend reader present'
assert 'bayes_toks' in script, 'expected DBM file assertions missing'
assert 'os.' + 'unlink' not in script, 'automatic unlink present'
assert 'os.' + 'rename' not in script, 'automatic rename present'
for forbidden in ('systemctl' + ' stop', 'systemctl' + ' restart',
                  'service spamassassin' + ' stop',
                  'service spamassassin' + ' restart'):
    assert forbidden not in script, f'forbidden service-control command present: {forbidden}'
print('YAML, template, Bayes, and delivery-path checks passed')
PY

  echo "All spam pipeline tests passed (CI mode)."
}

# ---------------------------------------------------------------------------
# Live mode: read-only host checks only. See the header for the safety rules.
# ---------------------------------------------------------------------------
live_failures=0
live_passes=0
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
    *) fail "unexpected spamc invocation (expected argv=/usr/bin/spamc -d 127.0.0.1 -p 783 --max-size above message_size_limit -x -X -e per roles/postfix/templates/master.cf.j2; if deployed master.cf differs, reapply playbook_postfix.yml): ${command:-<none found>}" ;;
  esac
  case "$command" in
    *"/usr/sbin/sendmail -G -oi -f \${sender} -- \${recipient}"*)
      pass "filtered mail is re-injected with sendmail -G -- \${recipient}" ;;
    *) fail "unexpected sendmail re-injection line (expected /usr/sbin/sendmail -G -oi -f \${sender} -- \${recipient} per roles/postfix/templates/master.cf.j2): ${command:-<none found>}" ;;
  esac
  local limit cap
  limit="$(sed -n 's/^message_size_limit = \([0-9]*\).*/\1/p' "$main_cf" | head -1 || true)"
  cap="$(printf '%s' "$command" | sed -n 's/.*--max-size \([0-9]*\).*/\1/p' || true)"
  if [[ "$limit" =~ ^[0-9]+$ && "$cap" =~ ^[0-9]+$ && "$cap" -gt "$limit" ]]; then
    pass "spamc --max-size ($cap) exceeds Postfix message_size_limit ($limit)"
  else
    fail "spamc --max-size does not exceed message_size_limit (cap='${cap:-?}', limit='${limit:-?}'; template uses --max-size 67108864 with message_size_limit 61440000 so all accepted mail is scanned)"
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
    fail "spamassassin_destination_* limits missing in $main_cf (expected spamassassin_destination_recipient_limit = 1 and spamassassin_destination_concurrency_limit = 5 per roles/postfix/templates/main.cf.j2)"
  fi
}

check_dovecot() {
  if [[ -r "$DOVECOT_CONF" ]]; then
    pass "Dovecot configuration readable"
  else
    fail "Dovecot configuration not readable: $DOVECOT_CONF"
  fi
  # doveconf reads its default config path; only use it when DOVECOT_CONF
  # is that default, otherwise it would validate the wrong configuration.
  if [[ "$DOVECOT_CONF" != "/etc/dovecot/dovecot.conf" ]]; then
    info "doveconf skipped for non-default DOVECOT_CONF=$DOVECOT_CONF"
  elif command -v doveconf >/dev/null 2>&1; then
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

  # Ownership: the container's debian-spamd UID/GID (queried dynamically)
  # is authoritative for the bind-mounted state directory. The host stat
  # is informational only, and no hard-coded fallback UID is ever treated
  # as proof of ownership.
  local container_uid="" container_gid=""
  if command -v docker >/dev/null 2>&1; then
    container_uid="$(docker exec "$SPAM_CONTAINER" id -u debian-spamd 2>/dev/null || true)"
    container_gid="$(docker exec "$SPAM_CONTAINER" id -g debian-spamd 2>/dev/null || true)"
  fi
  if [[ -n "${SPAM_BAYES_UID:-}" && -n "$container_uid" && "$SPAM_BAYES_UID" != "$container_uid" ]]; then
    fail "SPAM_BAYES_UID=$SPAM_BAYES_UID disagrees with container debian-spamd uid $container_uid"
  fi
  if [[ -n "${SPAM_BAYES_GID:-}" && -n "$container_gid" && "$SPAM_BAYES_GID" != "$container_gid" ]]; then
    fail "SPAM_BAYES_GID=$SPAM_BAYES_GID disagrees with container debian-spamd gid $container_gid"
  fi
  if [[ -d "$host_state" ]]; then
    info "host-side Bayes state directory stat (informational only): $(stat -c '%u:%g:%a' "$host_state" 2>/dev/null || echo unknown)"
  fi
  if [[ "$container_uid" =~ ^[0-9]+$ && "$container_gid" =~ ^[0-9]+$ ]] \
    && command -v docker >/dev/null 2>&1; then
    local container_actual=""
    container_actual="$(sa_exec stat -c '%u:%g:%a' "$state_dir_in_container/.spamassassin" 2>/dev/null || true)"
    if [[ "$container_actual" == "$container_uid:$container_gid:700" ]]; then
      pass "container-side Bayes state directory ownership/mode is $container_uid:$container_gid:0700"
    else
      fail "container-side Bayes state directory stat is '${container_actual:-?}', expected $container_uid:$container_gid:700"
    fi
  else
    fail "cannot determine container debian-spamd uid/gid; refusing to assume a fallback UID as proof of ownership"
  fi

  # Database verification is DBM-only: this role does not configure
  # SQL, Redis, or another non-DBM Bayes backend -- it uses the
  # default DBM bayes_path setup (bayes_toks/bayes_seen under the
  # persistent state volume, pinned in local.cf and checked in
  # check_container_posture). Assert exactly those expected files.
  local db
  for db in bayes_toks bayes_seen; do
    if [[ -s "$host_state/$db" ]]; then
      pass "production Bayes DBM database file $db exists and is nonempty"
    else
      fail "production Bayes DBM database file $db missing or empty under $host_state"
    fi
  done
  if command -v docker >/dev/null 2>&1; then
    if sa_exec test -s "$state_dir_in_container/.spamassassin/bayes_toks" \
      && sa_exec test -s "$state_dir_in_container/.spamassassin/bayes_seen"; then
      pass "Bayes DBM database files are visible and nonempty inside the container"
    else
      fail "Bayes DBM database files not visible/nonempty inside the container"
    fi
  fi

  if command -v docker >/dev/null 2>&1; then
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

# Live DCC debug scan: feed the GTUBE fixture to the scanner inside the
# container (spamassassin -t -D dcc, the Docker integration test's
# behavioral reference) and require debug evidence of an actual DCC
# response -- a "dccproc responded with 'X-DCC..." (or dccifd) line in
# the debug output. Neither the scanner exit status alone nor a final
# X-DCC header in the scanned output counts as proof. The scan may
# contact DCC servers and update map RTT data even with -t (see header);
# it never delivers mail, learns, or starts dccifd.
check_dcc_debug() {
  local fixture="$repo_root/tests/fixtures/known-spam.eml"
  if [[ ! -s "$fixture" ]]; then
    fail "DCC debug scan fixture missing or empty: $fixture (cannot run scan)"
    return 0
  fi
  if ! command -v docker >/dev/null 2>&1; then
    fail "docker CLI not found; cannot run DCC debug scan in container $SPAM_CONTAINER"
    return 0
  fi
  local out="" rc=0 evidence=""
  out="$(sa_exec_i spamassassin -t -D dcc <"$fixture" 2>&1)" || rc=$?
  evidence="$(printf '%s\n' "$out" | grep -E "dcc(proc|ifd) responded with 'X-DCC" | head -1 || true)"
  if [[ -n "$evidence" ]]; then
    info "DCC debug response evidence: $evidence"
    pass "DCC debug scan received an actual DCC response (dccproc/dccifd responded with X-DCC) for the GTUBE fixture"
  else
    fail "DCC debug scan produced no evidence of an actual DCC response (expected debug line matching dcc(proc|ifd) responded with 'X-DCC'; scanner exit $rc; exit status or a final X-DCC header alone is not proof)"
    info "DCC debug scan diagnostics (last 20 lines of combined stdout/stderr):"
    printf '%s\n' "$out" | tail -n 20 | while IFS= read -r line; do info "  $line"; done || true
  fi
  return 0
}

run_live() {
  SPAM_CONTAINER="${SPAMASSASSIN_CONTAINER:-spamassassin}"
  POSTFIX_DIR="${POSTFIX_DIR:-/etc/postfix}"
  DOVECOT_CONF="${DOVECOT_CONF:-/etc/dovecot/dovecot.conf}"
  DOVECOT_SIEVE="${DOVECOT_SIEVE:-/etc/dovecot/sieve/global.sieve}"
  BAYES_HOST_DIR="${BAYES_HOST_DIR:-/docker/spamassassin-bayes}"
  DCC_HOST_DIR="${DCC_HOST_DIR:-/docker/spamassassin-dcc}"
  echo "Spam pipeline live checks (read-only, plus DCC debug scan)"
  echo "  container:    $SPAM_CONTAINER"
  echo "  postfix dir:  $POSTFIX_DIR"
  echo "  bayes mount:  $BAYES_HOST_DIR"
  echo "  dcc mount:    $DCC_HOST_DIR"
  echo

  check_postfix
  check_dovecot
  check_container_posture
  check_bayes_mount
  check_dcc
  check_dcc_debug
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
