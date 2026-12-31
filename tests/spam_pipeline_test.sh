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
#   SPAM_TEST_E2E=1 SPAM_TEST_RECIPIENT=<addr> SPAM_TEST_ALLOWED_RECIPIENT=<addr>
#       Send one clean test message to a dedicated test recipient. An
#       explicit operator allowlist is required: the recipient must exactly
#       match SPAM_TEST_ALLOWED_RECIPIENT, or its localpart must be exactly
#       "spamtest" with its domain exactly SPAM_TEST_ALLOWED_DOMAIN. The
#       domain-qualified Maildir must already exist strictly inside the
#       vmail tree; verify delivery outside the Spam folder, then remove
#       only the delivered file(s) carrying this run's unique token.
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
  SPAM_TEST_RECIPIENT=<addr>            dedicated test recipient (required
                                        with SPAM_TEST_E2E=1), plus an exact allowlist:
                                        SPAM_TEST_ALLOWED_RECIPIENT, or localpart exactly "spamtest" with SPAM_TEST_ALLOWED_DOMAIN)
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

  # E2E cleanup substitution regression (extracted functions, no server):
  # a token file replaced by a non-token regular file after enumeration
  # -- at enumeration time (grep override) or at deletion-helper entry,
  # immediately before the unlink path (python3 override) -- must be
  # refused with state retained, never deleted and reported as
  # verified cleanup.
  sed -n '/^resolve_path()/,/^# Single cleanup entry point/{/^# Single cleanup entry point/!p}' \
    "$repo_root/tests/spam_pipeline_test.sh" >"$work/e2e_funcs.sh"
  cat >"$work/subst_harness.sh" <<'EOF'
#!/bin/bash
set -u
pass() { printf 'PASS: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; }
info() { printf 'INFO: %s\n' "$*"; }
ARM_SUBST=0
ARM_SUBST_PY=0
SUBST_PATH=""
# Enumeration-time substitution: after the enumeration grep returns a
# token path, replace its content with a non-token regular file.
grep() {
  local out="" rc=0
  out="$(/usr/bin/grep "$@" 2>/dev/null)" || rc=$?
  if [[ "${ARM_SUBST:-0}" == "1" && -n "$out" && "$out" == *"$SUBST_PATH"* ]]; then
    printf 'substituted non-token content\n' >"$SUBST_PATH"
  fi
  printf '%s' "$out"
  return $rc
}
# Deletion-time substitution: when the contained-deletion helper is
# invoked (immediately before the unlink path), replace the token
# file's content with a non-token regular file first.
python3() {
  if [[ "${1:-}" == "-" ]]; then
    local code=""
    code="$(cat)"
    case "$code" in
      *e2e-remove-contained*)
        if [[ "${ARM_SUBST_PY:-0}" == "1" ]]; then
          printf 'substituted non-token content\n' >"$SUBST_PATH"
          ARM_SUBST_PY=0
        fi ;;
    esac
    printf '%s' "$code" | /usr/bin/python3 "$@"
    return $?
  fi
  exec /usr/bin/python3 "$@"
}
source "$1"
R="$(mktemp -d)"
MD="$R/vmail/example.com/spamtest/Maildir"
mkdir -p "$MD"/{new,cur,.Spam/new,.Spam/cur}
setup_globals() {
  E2E_TEST_MAILDIR="$MD"
  E2E_TEST_MAILDIR_REAL="$(resolve_path "$MD")"
  E2E_TEST_TOKEN="tok123"
}
printf 'tok123\n' >"$MD/cur/realfile"
setup_globals
if e2e_cleanup; then echo "control: cleanup rc=0"; else echo "control: cleanup FAILED"; fi
[[ ! -e "$MD/cur/realfile" ]] && echo "control: token file removed OK"
printf 'tok123\n' >"$MD/cur/realfile"
SUBST_PATH="$MD/cur/realfile"
ARM_SUBST=1
setup_globals
if e2e_cleanup; then echo "subst: cleanup rc=0 BAD"; else echo "subst: cleanup refused OK"; fi
if [[ -e "$MD/cur/realfile" && "$(cat "$MD/cur/realfile")" == "substituted non-token content" ]]; then
  echo "subst: substituted file intact OK"
fi
[[ -n "$E2E_TEST_TOKEN" ]] && echo "subst: state retained OK"
printf 'tok123\n' >"$MD/cur/realfile"
ARM_SUBST=0
ARM_SUBST_PY=1
setup_globals
if e2e_cleanup; then echo "subst2: cleanup rc=0 BAD"; else echo "subst2: cleanup refused OK"; fi
if [[ -e "$MD/cur/realfile" && "$(cat "$MD/cur/realfile")" == "substituted non-token content" ]]; then
  echo "subst2: substituted file intact OK"
fi
[[ -n "$E2E_TEST_TOKEN" ]] && echo "subst2: state retained OK"
rm -rf "$R"
EOF
  subst_out="$(bash "$work/subst_harness.sh" "$work/e2e_funcs.sh" 2>&1)"
  grep -q 'control: cleanup rc=0' <<<"$subst_out"
  grep -q 'control: token file removed OK' <<<"$subst_out"
  grep -q 'subst: cleanup refused OK' <<<"$subst_out"
  grep -q 'subst: substituted file intact OK' <<<"$subst_out"
  grep -q 'subst: state retained OK' <<<"$subst_out"
  grep -q 'refusing deletion' <<<"$subst_out"
  grep -q 'subst2: cleanup refused OK' <<<"$subst_out"
  grep -q 'subst2: substituted file intact OK' <<<"$subst_out"
  grep -q 'subst2: state retained OK' <<<"$subst_out"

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
assert '--dump magic' in script, 'supported dump-magic inspection missing'
assert '--dump' + 'all' not in script, 'unsupported legacy dump flag present'
assert 'tolower($1)' in script, 'case-insensitive directive matching missing'
assert 'E2E_TEST_MAILDIR_REAL' in script, 'canonical validated Maildir path missing'
assert 'SPAM_TEST_ALLOWED_RECIPIENT' in script, 'exact recipient allowlist missing'
assert 'SPAM_TEST_ALLOWED_DOMAIN' in script, 'exact domain allowlist missing'
assert 'could not verify removal' in script
assert 'O_NOFOLLOW' in script, 'no-follow contained deletion missing'
assert 'dir_fd' in script, 'dirfd-based contained deletion missing'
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
# Set to 1 only when spamassassin --lint succeeds in this run; the
# isolated Bayes test refuses to proceed without it.
SPAM_LINT_OK=0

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

resolve_path() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null && return 0
  fi
  readlink -f -- "$1" 2>/dev/null || printf '%s\n' "$1"
}

dump_magic_counter() {
  printf '%s\n' "$1" | awk -v lab="$2" \
    'index($0, "non-token data: " lab) && $NF == lab {print $3; exit}'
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
#   <module>            single distinct configured value
#   (empty)             successfully read, no override (default DBM)
#   __conflicting__     multiple distinct values configured
#   __undeterminable__  configuration could not be fully read
# Callers must fail closed on the sentinel values instead of assuming
# DBM files.
bayes_backend_module() {
  local modules_out="" distinct_count=""
  if modules_out="$(bayes_configured_modules 2>/dev/null)"; then
    distinct_count="$(printf '%s\n' "$modules_out" | grep -v '^$' | sort -u | wc -l | tr -d ' ' || true)"
    if [[ "$distinct_count" -gt 1 ]]; then
      printf '__conflicting__'
    elif [[ "$distinct_count" -eq 1 ]]; then
      printf '%s\n' "$modules_out" | grep -v '^$' | head -1
    else
      printf ''
    fi
    return 0
  fi
  # Container configuration could not be fully read. The container is
  # authoritative for backend detection: never substitute the host
  # mount source, and never present an undeterminable backend as the
  # default DBM. A host-side value is informational only and must not
  # be used as the effective backend; callers fail closed on the
  # __undeterminable__ sentinel instead of assuming DBM files.
  printf '__undeterminable__'
}

# Remove ONLY this run's end-to-end test deliveries: regular, non-symlink
# files strictly under the dedicated test recipient's canonical Maildir
# that carry this run's unique token. Runs from the EXIT trap as well as
# explicitly, so an interrupted test still cleans up its own files and
# never touches real mail (which cannot carry the per-run token).
#
# Containment is pinned at validation time to the canonical (realpath)
# Maildir in E2E_TEST_MAILDIR_REAL. Cleanup revalidates that the Maildir
# and each of its subdirectories still resolve to exactly those stored
# locations BEFORE any grep or deletion, enumerates/verifies only
# under the stored real subdirectories, and deletes via no-follow
# dirfd opens below the stored root, so a Maildir (or subdirectory)
# swapped for a symlink -- before or during cleanup -- is refused
# with state retained instead of deleting token files in the target.
E2E_TEST_MAILDIR=""
E2E_TEST_MAILDIR_REAL=""
E2E_TEST_TOKEN=""

# Require the test Maildir (path $1) to still resolve to the canonical
# path stored at validation time ($2), and each expected subdirectory
# to still resolve to its expected location under it. Any mismatch or
# missing subdirectory is a cleanup failure: record it and return
# nonzero so state is retained for the EXIT trap.
e2e_validate_stored_maildir() {
  local md="$1" stored="$2" md_now="" sub_name="" sub="" sub_real=""
  md_now="$(resolve_path "$md")"
  if [[ "$md_now" != "$stored" ]]; then
    fail "refusing end-to-end cleanup: test Maildir $md now resolves to $md_now, expected validated $stored (possible symlink swap; state retained for EXIT-trap retry)"
    return 1
  fi
  for sub_name in new cur .Spam/new .Spam/cur; do
    sub="$stored/$sub_name"
    if [[ ! -d "$sub" ]]; then
      fail "end-to-end cleanup could not verify removal: expected Maildir subdirectory missing: $sub (state retained for EXIT-trap retry)"
      return 1
    fi
    sub_real="$(resolve_path "$sub")"
    if [[ "$sub_real" != "$sub" ]]; then
      fail "refusing end-to-end cleanup: Maildir subdirectory $sub now resolves to $sub_real, expected $sub (possible symlink swap; state retained for EXIT-trap retry)"
      return 1
    fi
  done
  return 0
}


# Delete the file at relative path $2 below stored root $1 (carrying
# token $3, with enumeration-time stat identity $4 as
# "dev:ino:size:mtime_sec") without following symlinks: every
# component is opened with O_NOFOLLOW relative to a dirfd, the stored
# root fd must still be the validated directory, and the final
# component must still be the very file that was enumerated -- same
# identity and still carrying the token when read through the opened
# fd. The entry is then captured by renaming it (same parent dirfd)
# to an unpredictable quarantine name, the captured inode is
# re-verified (identity + token) through a fresh fd, and only that
# verified quarantine entry is unlinked. A file substituted at any
# point -- before, during, or after the checks -- therefore fails
# verification on the captured inode, is renamed back under its
# original name, and is never deleted; identity/token checks alone
# (without the capture) would leave a check-to-unlink race.
e2e_remove_contained() {
  python3 - "$1" "$2" "$3" "$4" <<'PY'
# e2e-remove-contained: dirfd-based contained deletion (see caller).
import os
import secrets
import stat
import sys

root, rel, token, expected = sys.argv[1:5]
parts = rel.split("/")
if not parts or any(part in ("", ".", "..") for part in parts):
    print("refusing deletion: unsafe relative path", file=sys.stderr)
    sys.exit(3)
try:
    exp = tuple(int(x) for x in expected.split(":"))
except ValueError:
    print("refusing deletion: bad enumeration identity", file=sys.stderr)
    sys.exit(6)

def verified(ffd):
    info = os.fstat(ffd)
    if not stat.S_ISREG(info.st_mode):
        print("refusing deletion: not a regular file", file=sys.stderr)
        return False
    if (info.st_dev, info.st_ino, info.st_size, int(info.st_mtime)) != exp:
        print("refusing deletion: file changed since enumeration", file=sys.stderr)
        return False
    needle = token.encode()
    overlap = b""
    while True:
        chunk = os.read(ffd, 65536)
        if not chunk:
            break
        buf = overlap + chunk
        if needle in buf:
            return True
        overlap = buf[-(len(needle) - 1):] if len(needle) > 1 else b""
    print("refusing deletion: file no longer carries the test token", file=sys.stderr)
    return False

fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    if os.readlink("/proc/self/fd/%d" % fd) != root:
        print("refusing deletion: stored root changed", file=sys.stderr)
        sys.exit(5)
    for part in parts[:-1]:
        next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        os.close(fd)
        fd = next_fd
    try:
        ffd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
    except OSError as exc:
        print("refusing deletion: cannot open enumerated file (%s)" % exc, file=sys.stderr)
        sys.exit(6)
    try:
        if not verified(ffd):
            sys.exit(6)
    finally:
        os.close(ffd)
    # Capture the entry by rename, then verify the captured inode
    # before unlinking it. Whatever was renamed is either verified
    # and deleted (the enumerated token file) or restored under its
    # original name and refused (a substituted file) -- never deleted
    # while unverified.
    while True:
        qname = ".spam-pipeline-quarantine-" + secrets.token_hex(16)
        try:
            os.stat(qname, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            break
    os.rename(parts[-1], qname, src_dir_fd=fd, dst_dir_fd=fd)
    ok = False
    try:
        qfd = os.open(qname, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
        try:
            ok = verified(qfd)
        finally:
            os.close(qfd)
    except OSError:
        ok = False
    if not ok:
        try:
            os.rename(qname, parts[-1], src_dir_fd=fd, dst_dir_fd=fd)
        except OSError:
            print("refusing deletion: could not restore substituted file (left quarantined as %s)" % qname, file=sys.stderr)
        sys.exit(6)
    os.unlink(qname, dir_fd=fd)
finally:
    os.close(fd)
PY
}

e2e_cleanup() {
  local md="${E2E_TEST_MAILDIR:-}" tok="${E2E_TEST_TOKEN:-}"
  [[ -n "$md" && -n "$tok" ]] || return 0
  local stored="${E2E_TEST_MAILDIR_REAL:-}"
  if [[ -z "$stored" ]]; then
    fail "refusing end-to-end cleanup: validated canonical Maildir path (E2E_TEST_MAILDIR_REAL) is not set; state retained for EXIT-trap retry"
    return 1
  fi
  # Revalidate containment BEFORE any grep or deletion. Enumeration and
  # verification below use only the stored real subdirectories.
  if ! e2e_validate_stored_maildir "$md" "$stored"; then
    return 1
  fi
  local -a subs=()
  local sub_name
  for sub_name in new cur .Spam/new .Spam/cur; do
    subs+=("$stored/$sub_name")
  done

  # Enumerate token-bearing files under the stored real subdirectories.
  # grep exit 1 (no matches) is fine; exit >=2 is an inspection failure
  # and fails closed with state retained -- never treated as verified.
  local enum_out="" enum_rc=0
  enum_out="$(grep -rl --fixed-strings -- "$tok" "${subs[@]}" 2>/dev/null)" || enum_rc=$?
  if [[ "$enum_rc" -gt 1 ]]; then
    fail "end-to-end cleanup could not enumerate test deliveries: Maildir inspection failed (grep exit $enum_rc; state retained for EXIT-trap retry)"
    return 1
  fi

  local f="" f_real="" rel="" exp_stat="" removed=0 rc=0
  if [[ -n "$enum_out" ]]; then
    while IFS= read -r f; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      f_real="$(resolve_path "$f")"
      case "$f_real" in
        "$stored"/*)
          rel="${f_real#$stored/}"
          exp_stat="$(stat -c '%d:%i:%s:%Y' "$f_real" 2>/dev/null)" || exp_stat=""
          if [[ -z "$exp_stat" ]]; then
            fail "end-to-end cleanup could not stat enumerated test delivery $f_real (state retained for EXIT-trap retry)"
            rc=1
          elif e2e_remove_contained "$stored" "$rel" "$tok" "$exp_stat"; then
            removed=$((removed + 1))
          else
            fail "end-to-end cleanup failed to remove test delivery $f_real"
            rc=1
          fi ;;
        *)
          fail "end-to-end cleanup refusing to remove token match outside validated test Maildir: $f_real (expected under $stored; state retained for EXIT-trap retry)"
          rc=1 ;;
      esac
    done <<<"$enum_out"
  fi

  # Revalidate before verification: a swap during enumeration/deletion
  # must fail closed, not be grepped through as "verified".
  if ! e2e_validate_stored_maildir "$md" "$stored"; then
    return 1
  fi

  # Verify removal before reporting success. Any token file still present
  # (including a skipped symlink) is a cleanup failure: record it, retain
  # E2E_TEST_* state so the EXIT trap retries, and return nonzero.
  local remaining="" grep_rc=0
  remaining="$(grep -r --fixed-strings -l -- "$tok" "${subs[@]}" 2>/dev/null)" || grep_rc=$?
  if [[ "$grep_rc" -gt 1 ]]; then
    fail "end-to-end cleanup could not verify removal: Maildir inspection failed (grep exit $grep_rc; state retained for EXIT-trap retry)"
    rc=1
  elif [[ "$grep_rc" -eq 0 && -n "$remaining" ]]; then
    fail "end-to-end cleanup left test message file(s) behind in $stored: $remaining"
    rc=1
  fi
  if [[ "$rc" -eq 0 ]]; then
    pass "removed $removed delivered test message file(s) from $stored (verified)"
    E2E_TEST_TOKEN=""
    E2E_TEST_MAILDIR=""
    E2E_TEST_MAILDIR_REAL=""
  fi
  return "$rc"
}

# Single cleanup entry point for both opt-in write tests. Failures are
# already recorded via fail() inside the helpers; this aggregates their
# return codes so callers/traps cannot miss them.
live_optin_cleanup() {
  local rc=0
  isolated_cleanup || rc=1
  e2e_cleanup || rc=1
  return "$rc"
}

# EXIT trap: retry any retained opt-in cleanup state, and make a cleanup
# failure at exit time fail the run (exit 1) instead of silently leaving
# test data behind.
live_exit_trap() {
  trap - EXIT
  if ! live_optin_cleanup; then
    echo "FAIL: opt-in cleanup failed at exit; test data may remain behind" >&2
    exit 1
  fi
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
    SPAM_LINT_OK=1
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
  local backend=""
  backend="$(bayes_backend_module || true)"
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

isolated_cleanup() {
  local d="${ISOLATED_TEST_DIR:-}"
  [[ -n "$d" ]] || return 0
  case "$d" in
    /var/lib/spamassassin/.spamassassin/spam-pipeline-test-*) ;;
    *)
      fail "refusing isolated-Bayes cleanup of unexpected path: $d"
      return 1 ;;
  esac
  local rm_out=""
  if ! rm_out="$(docker exec --user debian-spamd "$SPAM_CONTAINER" rm -rf -- "$d" 2>&1)"; then
    fail "isolated Bayes cleanup failed for $d: $rm_out (state retained for EXIT-trap retry)"
    return 1
  fi
  # Verify removal. A bare nonzero from "test -e" is NOT proof of
  # absence: docker/exec failures also exit nonzero. First prove the
  # exec path itself works, then require test's clean exit 1 with no
  # output (confirmed absent); anything else is a verification error.
  if ! docker exec --user debian-spamd "$SPAM_CONTAINER" true >/dev/null 2>&1; then
    fail "isolated Bayes cleanup could not verify removal of $d (docker exec itself failed; state retained for EXIT-trap retry)"
    return 1
  fi
  local verify_out="" verify_rc=0
  verify_out="$(docker exec --user debian-spamd "$SPAM_CONTAINER" test -e "$d" 2>&1)" || verify_rc=$?
  if [[ "$verify_rc" -eq 0 ]]; then
    fail "isolated Bayes cleanup left $d behind (state retained for EXIT-trap retry)"
    return 1
  elif [[ "$verify_rc" -ne 1 || -n "$verify_out" ]]; then
    fail "isolated Bayes cleanup could not verify removal of $d (verification exit $verify_rc: $verify_out; state retained for EXIT-trap retry)"
    return 1
  fi
  pass "removed isolated Bayes test directory $d (verified)"
  ISOLATED_TEST_DIR=""
  return 0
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
  # A failed lint means the effective configuration is broken; the
  # isolated test must not proceed to any write on top of it.
  if [[ "${SPAM_LINT_OK:-0}" != "1" ]]; then
    fail "refusing isolated Bayes test: spamassassin --lint has not succeeded in this run (broken effective configuration must not reach learning)"
    return 0
  fi
  # Fail closed on the effective backend BEFORE any write (including
  # mkdir): in SpamAssassin 4.0.3, --dbpath only overrides bayes_path.
  # SQL backends use bayes_sql_dsn and Redis uses its own connection
  # settings, so "isolated" learning against them would write to the
  # production database despite the pathname guard. BDB is refused too
  # (vars.db/tokens.db/atime.db/seen.db, not DBM files). Only a
  # successfully read configuration with no override, or a single
  # explicit DBM module value, is safely isolated by --dbpath.
  # Unreadable or conflicting configuration refuses here.
  local modules_out="" backend="" refusal=""
  if ! modules_out="$(bayes_configured_modules)"; then
    refusal="could not read the effective Bayes configuration from the container"
  else
    local distinct_count=""
    distinct_count="$(printf '%s\n' "$modules_out" | grep -v '^$' | sort -u | wc -l | tr -d ' ' || true)"
    if [[ "$distinct_count" -gt 1 ]]; then
      refusal="conflicting bayes_store_module values in effective configuration: $(printf '%s' "$modules_out" | tr '\n' ' ')"
    else
      backend="$(printf '%s\n' "$modules_out" | grep -v '^$' | head -1 || true)"
      local dsn_out=""
      if ! dsn_out="$(bayes_has_sql_dsn)"; then
        refusal="could not read bayes_sql_dsn from the container configuration"
      elif [[ "$dsn_out" == SET* ]]; then
        refusal="bayes_sql_dsn is configured (SQL backend would ignore --dbpath isolation)"
      else
        local redis_out=""
        if ! redis_out="$(bayes_has_redis_config)"; then
          refusal="could not read Redis Bayes settings from the container configuration"
        elif [[ "$redis_out" == SET* ]]; then
          refusal="Redis Bayes settings are configured (Redis would ignore --dbpath isolation)"
        else
          case "$backend" in
            ""|*BayesStore::DBM*) ;;
            *BDB*) refusal="BDB Bayes backend '$backend' is not supported for the isolated test (uses vars.db/tokens.db/atime.db/seen.db, not DBM files)" ;;
            *SQL*|*MySQL*|*PgSQL*|*SQLite*) refusal="SQL Bayes backend '$backend' would ignore --dbpath and write to the production database" ;;
            *Redis*) refusal="Redis Bayes backend '$backend' would ignore --dbpath and write to the production database" ;;
            *) refusal="unsupported Bayes backend '$backend' (only the default DBM backend is safely isolated by --dbpath)" ;;
          esac
        fi
      fi
    fi
  fi
  if [[ -n "$refusal" ]]; then
    fail "refusing isolated Bayes test before any learning: $refusal"
    return 0
  fi
  info "effective Bayes backend: ${backend:-Mail::SpamAssassin::BayesStore::DBM (default)} (isolated by --dbpath)"
  local token="spam-pipeline-test-$(date +%s)-$$"
  local prod_bayes_path="/var/lib/spamassassin/.spamassassin/bayes"
  ISOLATED_TEST_DIR="/var/lib/spamassassin/.spamassassin/$token"
  local dbpath="$ISOLATED_TEST_DIR/bayes-isolated"
  # Hard safety guards before anything is written: the test database must be
  # token-named, under the Bayes state directory, and must never resolve to
  # the production database path. Cleanup runs via the EXIT trap installed
  # by run_live (live_optin_cleanup), so failures still clean up.
  if [[ "$dbpath" == "$prod_bayes_path" || "$dbpath" != *"$token"* \
    || "$ISOLATED_TEST_DIR" != /var/lib/spamassassin/.spamassassin/spam-pipeline-test-* ]]; then
    fail "refusing isolated Bayes test: unsafe dbpath '$dbpath'"
    ISOLATED_TEST_DIR=""
    return 0
  fi
  info "isolated Bayes test database: $dbpath (production DB untouched)"

  local spam_msg="From: spamtest-sender@example.invalid
Subject: spam pipeline isolated bayes test $token

This is spam viagra lottery winner free money offer only today.
"
  local ham_msg="From: spamtest-sender@example.invalid
Subject: spam pipeline isolated bayes ham test $token

Hello, this is an ordinary ham message about a team lunch meeting.
"
  if ! sa_exec mkdir -p "$ISOLATED_TEST_DIR"; then
    fail "could not create isolated Bayes test directory in the container"
    isolated_cleanup || true
    return 0
  fi
  if printf '%s' "$spam_msg" | sa_exec_i /usr/bin/sa-learn --spam --no-sync --dbpath "$dbpath" >/dev/null 2>&1 \
    && printf '%s' "$ham_msg" | sa_exec_i /usr/bin/sa-learn --ham --no-sync --dbpath "$dbpath" >/dev/null 2>&1 \
    && sa_exec /usr/bin/sa-learn --sync --dbpath "$dbpath" >/dev/null 2>&1; then
    pass "isolated Bayes learning (spam + ham + sync) succeeded"
  else
    fail "isolated Bayes learning failed"
  fi

  # Verify with the supported inspection command for SpamAssassin 4.0.3:
  # "sa-learn --dump magic" prints backend-independent counters. Do not
  # suppress failures here, and do not grep the data dump for plaintext
  # tokens (DBM token values are hex-encoded in that output).
  local dump_out=""
  if ! dump_out="$(sa_exec /usr/bin/sa-learn --dump magic --dbpath "$dbpath" 2>&1)"; then
    fail "sa-learn --dump magic failed on the isolated database: $dump_out"
  else
    pass "sa-learn --dump magic succeeded on the isolated database"
    local nspam="" nham="" ntokens=""
    nspam="$(dump_magic_counter "$dump_out" nspam)"
    nham="$(dump_magic_counter "$dump_out" nham)"
    ntokens="$(dump_magic_counter "$dump_out" ntokens)"
    local counters_ok=0
    if [[ "$nspam" =~ ^[0-9]+$ && "$nham" =~ ^[0-9]+$ && "$ntokens" =~ ^[0-9]+$ ]]; then
      if (( nspam >= 1 && nham >= 1 && ntokens > 0 )); then
        counters_ok=1
      fi
    fi
    if [[ "$counters_ok" -eq 1 ]]; then
      pass "isolated Bayes counters after learning: nspam=$nspam nham=$nham ntokens=$ntokens"
    else
      fail "isolated Bayes counters unexpected (nspam='${nspam:-?}' nham='${nham:-?}' ntokens='${ntokens:-?}')"
    fi
  fi

  # Supplementary DBM file assertions (the backend was already proven
  # to be DBM/default above; every other backend was refused before
  # any write, so no DBM fall-through is possible here).
  if sa_exec test -s "${dbpath}_toks" && sa_exec test -s "${dbpath}_seen"; then
    pass "isolated Bayes database files were created and are nonempty (DBM backend)"
  else
    fail "isolated Bayes database files missing or empty (DBM backend)"
  fi

  # isolated_cleanup records failures itself, verifies removal, clears
  # ISOLATED_TEST_DIR only on verified success, and retains state for
  # the EXIT trap retry on failure.
  isolated_cleanup || true
}

check_e2e_delivery() {
  if [[ "${SPAM_TEST_E2E:-0}" != "1" ]]; then
    info "end-to-end delivery test skipped (set SPAM_TEST_E2E=1 and SPAM_TEST_RECIPIENT=<dedicated test address> to opt in)"
    return 0
  fi
  local recipient="${SPAM_TEST_RECIPIENT:-}"
  # Dedicated-recipient guard: well-formed address only, no path tricks.
  if [[ ! "$recipient" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ \
    || "$recipient" == *".."* ]]; then
    fail "SPAM_TEST_E2E=1 requires a well-formed SPAM_TEST_RECIPIENT=<dedicated test address>"
    return 0
  fi
  local localpart="${recipient%%@*}" domain="${recipient#*@}"
  local localpart_lc domain_lc recipient_lc
  localpart_lc="$(printf '%s' "$localpart" | tr '[:upper:]' '[:lower:]')"
  domain_lc="$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')"
  recipient_lc="$localpart_lc@$domain_lc"

  # Dedicated-recipient guard (strict): an explicit operator allowlist
  # is mandatory -- either the recipient must exactly match
  # SPAM_TEST_ALLOWED_RECIPIENT, or the localpart must be exactly
  # "spamtest" AND the domain must exactly match
  # SPAM_TEST_ALLOWED_DOMAIN. "spamtest@<any-domain>" without an
  # allowlist is refused, as are lookalikes such as "notspamtest".
  local allowed_recipient_lc=""
  if [[ -n "${SPAM_TEST_ALLOWED_RECIPIENT:-}" ]]; then
    allowed_recipient_lc="$(printf '%s' "$SPAM_TEST_ALLOWED_RECIPIENT" | tr '[:upper:]' '[:lower:]')"
  fi
  if [[ -n "$allowed_recipient_lc" ]]; then
    if [[ "$recipient_lc" != "$allowed_recipient_lc" ]]; then
      fail "refusing end-to-end test for '$recipient': recipient is not the allowlisted SPAM_TEST_ALLOWED_RECIPIENT ($SPAM_TEST_ALLOWED_RECIPIENT)"
      return 0
    fi
  elif [[ -n "${SPAM_TEST_ALLOWED_DOMAIN:-}" ]]; then
    if [[ "$localpart_lc" != "spamtest" ]]; then
      fail "refusing end-to-end test for '$recipient': localpart must be exactly 'spamtest'"
      return 0
    fi
  else
    fail "refusing end-to-end test for '$recipient': explicit allowlist required — set SPAM_TEST_ALLOWED_RECIPIENT to the exact dedicated test recipient, or set SPAM_TEST_ALLOWED_DOMAIN with localpart exactly 'spamtest'"
    return 0
  fi
  if [[ -n "${SPAM_TEST_ALLOWED_DOMAIN:-}" ]]; then
    local allowed_domain_lc
    allowed_domain_lc="$(printf '%s' "$SPAM_TEST_ALLOWED_DOMAIN" | tr '[:upper:]' '[:lower:]')"
    if [[ "$domain_lc" != "$allowed_domain_lc" ]]; then
      fail "refusing end-to-end test for '$recipient': domain is not the allowlisted SPAM_TEST_ALLOWED_DOMAIN ($SPAM_TEST_ALLOWED_DOMAIN)"
      return 0
    fi
  fi

  # Strict Maildir containment, no fallback: the Dovecot mail path is
  # domain-qualified (<vmail>/<domain>/<user>/Maildir), so only that
  # exact canonical location is accepted. A legacy
  # <vmail>/<user>/Maildir is never used, and a Maildir that resolves
  # (via symlinks) anywhere else is refused. The canonical path is
  # pinned for cleanup (see e2e_cleanup).
  local vroot_real maildir=""
  vroot_real="$(resolve_path "$VMAIL_ROOT")"
  local candidate="$VMAIL_ROOT/$domain_lc/$localpart_lc/Maildir" candidate_real=""
  if [[ -d "$candidate" ]]; then
    candidate_real="$(resolve_path "$candidate")"
    if [[ "$candidate_real" == "$vroot_real/$domain_lc/$localpart_lc/Maildir" ]]; then
      maildir="$candidate"
    else
      fail "test recipient Maildir resolves outside strict containment: $candidate_real (expected $vroot_real/$domain_lc/$localpart_lc/Maildir)"
      return 0
    fi
  fi
  if [[ -z "$maildir" ]]; then
    fail "test recipient Maildir does not exist (refusing to create it, use a fallback, or use another mailbox): $VMAIL_ROOT/$domain_lc/$localpart_lc/Maildir"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    fail "python3 not found; cannot submit the end-to-end test message"
    return 0
  fi

  local token="spam-pipeline-test-$(date +%s)-$$"
  E2E_TEST_MAILDIR="$maildir"
  E2E_TEST_MAILDIR_REAL="$candidate_real"
  E2E_TEST_TOKEN="$token"
  local msgid="<$token@$domain_lc>"
  local port="${SPAM_TEST_SMTP_PORT:-25}"
  info "submitting one clean test message SMTP 127.0.0.1:$port -> $recipient (token $token)"
  if ! python3 - "$recipient" "$domain_lc" "$token" "$msgid" "$port" <<'PY'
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
      "$E2E_TEST_MAILDIR_REAL/new" "$E2E_TEST_MAILDIR_REAL/cur" \
      "$E2E_TEST_MAILDIR_REAL/.Spam/new" "$E2E_TEST_MAILDIR_REAL/.Spam/cur" \
      2>/dev/null | head -1 || true)"
    [[ -n "$delivered" ]] && break
    tries=$((tries + 1))
    sleep 2
  done
  if [[ -z "$delivered" ]]; then
    fail "test message not delivered to $E2E_TEST_MAILDIR_REAL within ~30s"
    return 0
  fi
  pass "test message delivered: $delivered"
  case "$delivered" in
    *"/.Spam/"*)
      fail "clean test message was filed into the Spam folder by Sieve (expected Inbox)" ;;
    *)
      pass "clean test message delivered to Inbox (outside the Spam folder)" ;;
  esac

  # Remove only this run's test file(s) (see e2e_cleanup: containment is
  # revalidated against the stored canonical Maildir, removal is
  # verified, and state is retained for the EXIT trap on failure).
  e2e_cleanup || true
}

run_live() {
  SPAM_CONTAINER="${SPAMASSASSIN_CONTAINER:-spamassassin}"
  POSTFIX_DIR="${POSTFIX_DIR:-/etc/postfix}"
  DOVECOT_CONF="${DOVECOT_CONF:-/etc/dovecot/dovecot.conf}"
  DOVECOT_SIEVE="${DOVECOT_SIEVE:-/etc/dovecot/sieve/global.sieve}"
  BAYES_HOST_DIR="${BAYES_HOST_DIR:-/docker/spamassassin-bayes}"
  DCC_HOST_DIR="${DCC_HOST_DIR:-/docker/spamassassin-dcc}"
  VMAIL_ROOT="${VMAIL_ROOT:-/home/vmail}"
  # Opt-in tests clean up after themselves even on failure/interruption;
  # cleanup failures fail the run (see live_exit_trap).
  trap live_exit_trap EXIT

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
