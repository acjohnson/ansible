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
# Live mode is purely read-only: it never stops production services,
# never deletes or delivers mail, and never runs learning -- against
# real Maildirs or an isolated database. Live write-path checks
# (Bayes learning, end-to-end delivery through Postfix/spamc/spamd/
# Dovecot) are intentionally not part of this entrypoint; they remain
# separate manual on-host validation, unproven by CI.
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

  # Backend resolver regression (extracted functions, mocked readers
  # and docker, no server): the resolver must consult all three config
  # readers with explicit status checks, and check_bayes_mount must
  # run DBM file assertions ONLY for default/explicit DBM. Every
  # non-DBM or undeterminable scenario proves DBM assertions skipped.
  sed -n '/^sa_exec()/,/^check_dcc()/{/^check_dcc()/!p}' \
    "$repo_root/tests/spam_pipeline_test.sh" >"$work/backend_funcs.sh"
  cat >"$work/backend_harness.sh" <<'EOF'
#!/bin/bash
set -u
pass() { printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; }
info() { printf 'INFO: %s\n' "$*"; }
source "$1"
# Mock docker: inspect (mounts) + exec id/stat/test used by the caller.
docker() {
  if [[ "${1:-}" == "inspect" ]]; then
    printf '{"Source":"%s","Destination":"/var/lib/spamassassin"}\n' "$BAYES_HOST_DIR"
    return 0
  fi
  case "$*" in
    *"id -u"*) echo 996 ;;
    *"id -g"*) echo 996 ;;
    *"stat -c"*) echo "996:996:700" ;;
  esac
  return 0
}
# Mock the three config readers (scenario-driven output + status). A
# nonzero reader status is exactly how a container read failure --
# including an existing-but-unreadable user_prefs -- surfaces.
bayes_configured_modules() { printf '%s' "$MOCK_MODULES"; return "$MOCK_MODULES_RC"; }
bayes_has_sql_dsn() { printf '%s' "$MOCK_SQL"; return "$MOCK_SQL_RC"; }
bayes_has_redis_config() { printf '%s' "$MOCK_REDIS"; return "$MOCK_REDIS_RC"; }
SPAM_CONTAINER="spamassassin"
R="$(mktemp -d)"
BAYES_HOST_DIR="$R/bayes-host"
mkdir -p "$BAYES_HOST_DIR/.spamassassin"
printf 'toks\n' >"$BAYES_HOST_DIR/.spamassassin/bayes_toks"
printf 'seen\n' >"$BAYES_HOST_DIR/.spamassassin/bayes_seen"
run_scenario() {
  local name="$1" out="" b="" brc=0 dbm="skipped" kind="other"
  b="$(bayes_backend_module 2>/dev/null)" || brc=$?
  out="$(check_bayes_mount 2>&1)"
  case "$out" in
    *"production Bayes database file bayes_toks"*) dbm="ran" ;;
  esac
  case "$out" in
    *"backend (__undeterminable__)"*) kind="undeterminable" ;;
    *"backend (__conflicting__)"*) kind="conflicting" ;;
    *"is not DBM-file based"*) kind="non_dbm_skip" ;;
    *"configured Bayes backend:"*) kind="dbm" ;;
  esac
  printf 'RESULT %s resolver=[%s] rc=%s dbm_assertions=%s kind=%s\n' \
    "$name" "$b" "$brc" "$dbm" "$kind"
}
DBM="Mail::SpamAssassin::BayesStore::DBM"
SQLM="Mail::SpamAssassin::BayesStore::SQL"
REDISM="Mail::SpamAssassin::BayesStore::Redis"
MOCK_MODULES="" MOCK_MODULES_RC=0 MOCK_SQL="" MOCK_SQL_RC=0 MOCK_REDIS="" MOCK_REDIS_RC=0
run_scenario default-dbm
MOCK_MODULES="$DBM"
run_scenario explicit-dbm
MOCK_MODULES="" MOCK_SQL="SET"
run_scenario sql-no-module
MOCK_SQL="" MOCK_REDIS="SET"
run_scenario redis-no-module
MOCK_MODULES="$SQLM" MOCK_REDIS=""
run_scenario explicit-sql
MOCK_MODULES="$REDISM"
run_scenario explicit-redis
MOCK_MODULES="$DBM
$SQLM"
run_scenario conflicting-modules
MOCK_MODULES="$DBM" MOCK_MODULES_RC=1 MOCK_SQL="" MOCK_REDIS=""
run_scenario readfail-modules
MOCK_MODULES_RC=0 MOCK_SQL_RC=1
run_scenario readfail-sql
MOCK_SQL_RC=0 MOCK_REDIS_RC=1
run_scenario readfail-redis
# Unreadable user_prefs: every reader fails to fully read config.
MOCK_MODULES_RC=1 MOCK_SQL_RC=1 MOCK_REDIS_RC=1
run_scenario unreadable-userprefs
MOCK_MODULES_RC=0 MOCK_SQL_RC=0 MOCK_REDIS_RC=0 MOCK_MODULES="$DBM" MOCK_SQL="SET" MOCK_REDIS=""
run_scenario dbm-module-with-sql-dsn
rm -rf "$R"
EOF
  backend_out="$(bash "$work/backend_harness.sh" "$work/backend_funcs.sh" 2>&1)"
  grep -q 'RESULT default-dbm resolver=\[\] rc=0 dbm_assertions=ran kind=dbm' <<<"$backend_out"
  grep -q 'RESULT explicit-dbm .*dbm_assertions=ran kind=dbm' <<<"$backend_out"
  grep -q 'RESULT sql-no-module resolver=\[__undeterminable__\] rc=0 dbm_assertions=skipped kind=undeterminable' <<<"$backend_out"
  grep -q 'RESULT redis-no-module resolver=\[__undeterminable__\] rc=0 dbm_assertions=skipped kind=undeterminable' <<<"$backend_out"
  grep -q 'RESULT explicit-sql .*dbm_assertions=skipped kind=non_dbm_skip' <<<"$backend_out"
  grep -q 'RESULT explicit-redis .*dbm_assertions=skipped kind=non_dbm_skip' <<<"$backend_out"
  grep -q 'RESULT conflicting-modules resolver=\[__conflicting__\] rc=0 dbm_assertions=skipped kind=conflicting' <<<"$backend_out"
  grep -q 'RESULT readfail-modules resolver=\[__undeterminable__\] rc=0 dbm_assertions=skipped kind=undeterminable' <<<"$backend_out"
  grep -q 'RESULT readfail-sql resolver=\[__undeterminable__\] rc=0 dbm_assertions=skipped kind=undeterminable' <<<"$backend_out"
  grep -q 'RESULT readfail-redis resolver=\[__undeterminable__\] rc=0 dbm_assertions=skipped kind=undeterminable' <<<"$backend_out"
  grep -q 'RESULT unreadable-userprefs resolver=\[__undeterminable__\] rc=0 dbm_assertions=skipped kind=undeterminable' <<<"$backend_out"
  grep -q 'RESULT dbm-module-with-sql-dsn resolver=\[__conflicting__\] rc=0 dbm_assertions=skipped kind=conflicting' <<<"$backend_out"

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
assert 'tolower($1)' in script, 'case-insensitive directive matching missing'
assert 'bayes_backend_module' in script, 'read-only Bayes backend detection missing'
assert 'backend_rc' in script, 'explicit resolver status capture missing'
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

# Collect every bayes_store_module value from the container's effective
# SpamAssassin configuration (all /etc/spamassassin/*.cf and *.pre -- the
# files spamd/sa-learn actually load -- plus the debian-spamd user_prefs,
# which is loaded last and can override). One value per line, unsorted,
# duplicates preserved so callers can detect conflicts.
#
# SpamAssassin configuration keys are case-insensitive, so directives are
# matched on tolower($1) (mawk-compatible) rather than a lowercase-only
# pattern. Exit status is meaningful and must not be masked by pipelines:
#   0 = configuration fully read (zero lines = no override, i.e. the
#       SpamAssassin default DBM backend; an absent user_prefs is fine)
#   nonzero = configuration could not be fully read (docker exec failure,
#       unreadable/non-regular config file, or an existing user_prefs
#       that is unreadable or non-regular) -> caller must fail closed.
# awk is used instead of grep|sed|head so a read error on any file is
# fatal to the command rather than hidden by downstream pipeline stages.
bayes_configured_modules() {
  sa_exec sh -c 'up=/var/lib/spamassassin/.spamassassin/user_prefs; awk "{ if (tolower(\$1)==\"bayes_store_module\") print \$2 }" /etc/spamassassin/*.cf /etc/spamassassin/*.pre 2>/dev/null; s1=$?; s2=0; if [ -e "$up" ] || [ -L "$up" ]; then if [ -f "$up" ] && [ -r "$up" ]; then awk "{ if (tolower(\$1)==\"bayes_store_module\") print \$2 }" "$up" 2>/dev/null; s2=$?; else s2=2; fi; fi; [ "$s1" -eq 0 ] && [ "$s2" -eq 0 ]'
}

# Print SET when a bayes_sql_dsn directive is present in the container
# configuration (key matched case-insensitively), nothing when
# successfully read and absent. Nonzero exit = configuration could not
# be fully read (undeterminable); an existing unreadable user_prefs
# counts as could-not-be-read, while an absent one is fine.
bayes_has_sql_dsn() {
  sa_exec sh -c 'up=/var/lib/spamassassin/.spamassassin/user_prefs; awk "{ if (tolower(\$1)==\"bayes_sql_dsn\") {print \"SET\"; exit} }" /etc/spamassassin/*.cf /etc/spamassassin/*.pre 2>/dev/null; s1=$?; s2=0; if [ -e "$up" ] || [ -L "$up" ]; then if [ -f "$up" ] && [ -r "$up" ]; then awk "{ if (tolower(\$1)==\"bayes_sql_dsn\") {print \"SET\"; exit} }" "$up" 2>/dev/null; s2=$?; else s2=2; fi; fi; [ "$s1" -eq 0 ] && [ "$s2" -eq 0 ]'
}

# Print SET when Redis Bayes settings are present in the container
# configuration (key matched case-insensitively), nothing when
# successfully read and absent. Nonzero exit = configuration could not
# be fully read (undeterminable).
bayes_has_redis_config() {
  sa_exec sh -c 'up=/var/lib/spamassassin/.spamassassin/user_prefs; awk "{ if (tolower(\$1) ~ /^bayes_redis/) {print \"SET\"; exit} }" /etc/spamassassin/*.cf /etc/spamassassin/*.pre 2>/dev/null; s1=$?; s2=0; if [ -e "$up" ] || [ -L "$up" ]; then if [ -f "$up" ] && [ -r "$up" ]; then awk "{ if (tolower(\$1) ~ /^bayes_redis/) {print \"SET\"; exit} }" "$up" 2>/dev/null; s2=$?; else s2=2; fi; fi; [ "$s1" -eq 0 ] && [ "$s2" -eq 0 ]'
}

# Effective backend for read-only production checks. Prints:
#   <module>            single distinct configured value (DBM, SQL,
#                       Redis, BDB, or other -- caller branches on it)
#   (empty)             successfully read, no module override and no
#                       SQL/Redis directives (default DBM)
#   __conflicting__     multiple distinct module values, or a DBM
#                       module contradicted by SQL/Redis directives
#   __undeterminable__  any configuration read failed, or SQL/Redis
#                       directives present with no explicit module
#                       (effective backend cannot be proven DBM)
# All three readers must succeed; each status is checked explicitly.
# The container is authoritative: no host-side fallback is consulted.
# Handled failures always emit a sentinel and return 0, so a caller
# can never mistake a read failure for the empty default-DBM value;
# callers should still capture the exit status explicitly (see
# check_bayes_mount) rather than masking it with "|| true".
bayes_backend_module() {
  local modules_out="" sql_out="" redis_out="" distinct_count="" module=""
  if ! modules_out="$(bayes_configured_modules 2>/dev/null)"; then
    printf '__undeterminable__'
    return 0
  fi
  if ! sql_out="$(bayes_has_sql_dsn 2>/dev/null)"; then
    printf '__undeterminable__'
    return 0
  fi
  if ! redis_out="$(bayes_has_redis_config 2>/dev/null)"; then
    printf '__undeterminable__'
    return 0
  fi
  distinct_count="$(printf '%s\n' "$modules_out" | grep -v '^$' | sort -u | wc -l | tr -d ' ' || true)"
  if [[ "$distinct_count" -gt 1 ]]; then
    printf '__conflicting__'
    return 0
  fi
  if [[ "$distinct_count" -eq 1 ]]; then
    module="$(printf '%s\n' "$modules_out" | grep -v '^$' | head -1 || true)"
    case "$module" in
      *DBM*)
        if [[ "$sql_out" == SET* || "$redis_out" == SET* ]]; then
          printf '__conflicting__'
        else
          printf '%s' "$module"
        fi ;;
      *)
        printf '%s' "$module" ;;
    esac
    return 0
  fi
  # No explicit module: SQL/Redis directives alone mean the effective
  # backend cannot be proven to be the default DBM -- fail closed.
  if [[ "$sql_out" == SET* || "$redis_out" == SET* ]]; then
    printf '__undeterminable__'
  else
    printf ''
  fi
  return 0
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

  # Database verification follows the effective configured backend
  # (container-authoritative; undeterminable/conflicting fails closed
  # instead of assuming DBM files).
  local backend="" backend_rc=0
  backend="$(bayes_backend_module 2>/dev/null)" || backend_rc=$?
  if [[ "$backend_rc" -ne 0 ]]; then
    fail "cannot determine the effective Bayes backend (resolver exit $backend_rc); refusing to assume DBM file assertions"
    backend="__undeterminable__"
  fi
  case "$backend" in
    __conflicting__*|__undeterminable__*)
      fail "cannot determine the effective Bayes backend ($backend); refusing to assume DBM file assertions"
      ;;
    *BDB*)
      local bdb_file
      for bdb_file in vars.db tokens.db atime.db seen.db; do
        if [[ -s "$host_state/$bdb_file" ]]; then
          pass "production BDB Bayes file $bdb_file exists and is nonempty"
        else
          fail "production BDB Bayes file $bdb_file missing or empty under $host_state"
        fi
      done
      ;;
    ""|*DBM*)
      info "configured Bayes backend: ${backend:-Mail::SpamAssassin::BayesStore::DBM (default)}"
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
      fi
      ;;
    *)
      info "configured Bayes backend '$backend' is not DBM-file based; skipping bayes_toks/bayes_seen file assertions"
      ;;
  esac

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

run_live() {
  SPAM_CONTAINER="${SPAMASSASSIN_CONTAINER:-spamassassin}"
  POSTFIX_DIR="${POSTFIX_DIR:-/etc/postfix}"
  DOVECOT_CONF="${DOVECOT_CONF:-/etc/dovecot/dovecot.conf}"
  DOVECOT_SIEVE="${DOVECOT_SIEVE:-/etc/dovecot/sieve/global.sieve}"
  BAYES_HOST_DIR="${BAYES_HOST_DIR:-/docker/spamassassin-bayes}"
  DCC_HOST_DIR="${DCC_HOST_DIR:-/docker/spamassassin-dcc}"
  echo "Spam pipeline live checks (read-only)"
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
