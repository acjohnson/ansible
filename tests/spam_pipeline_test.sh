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
#       Send one clean and one GTUBE test message to a dedicated test
#       recipient. An explicit allowlist is mandatory: the recipient
#       must exactly match SPAM_TEST_ALLOWED_RECIPIENT, or its localpart
#       must be exactly "spamtest" with its domain exactly matching
#       SPAM_TEST_ALLOWED_DOMAIN. The domain-qualified Maildir must
#       already exist and canonically resolve to exactly
#       <vmail>/<domain>/<user>/Maildir (no fallback). Verify Inbox
#       delivery for the clean message and Spam-folder delivery with
#       spam headers for the GTUBE message, then remove only the
#       delivered files carrying this run's unique token (verified).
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
                                        with SPAM_TEST_E2E=1)
  SPAM_TEST_ALLOWED_RECIPIENT=<addr>    REQUIRED exact recipient allowlist,
                                        or SPAM_TEST_ALLOWED_DOMAIN=<domain>
                                        with localpart exactly "spamtest"
Via the Makefile:  make spam-test-ci | make spam-test-live
EOF
}

# ---------------------------------------------------------------------------
# CI mode: mocked learning tests + syntax/YAML/Jinja2/template assertions.
# ---------------------------------------------------------------------------
run_ci() {
  # Not "local": the EXIT trap below references $work after this returns.
  work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/spam-pipeline-test.XXXXXX")"
  smtp_pid=""
  trap '[[ -n "${smtp_pid:-}" ]] && kill "$smtp_pid" 2>/dev/null; rm -rf "$work"' EXIT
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

  # Regression: dump_magic_counter against the exact SpamAssassin 4.0.3
  # --dump magic format (counter is the third field, label trails after
  # "non-token data:"). Extracts and exercises the real function.
  eval "$(sed -n '/^dump_magic_counter()/,/^}/p' "$repo_root/tests/spam_pipeline_test.sh")"
  dump_sample='    0.000          0          1          0  non-token data: nspam
    0.000          0          2          0  non-token data: nham
    0.000          0         42          0  non-token data: ntokens'
  [[ "$(dump_magic_counter "$dump_sample" nspam)" == 1 ]]
  [[ "$(dump_magic_counter "$dump_sample" nham)" == 2 ]]
  [[ "$(dump_magic_counter "$dump_sample" ntokens)" == 42 ]]

  # --- Live-mode fixture tests -------------------------------------------------
  # Exercise the live branches deterministically without a mail host: stub
  # docker/postconf/postfix binaries emulate the container and effective-
  # config tools against a fixture filesystem, and a fixture SMTP server
  # simulates the Postfix->spamd->Sieve downstream segment (GTUBE mail is
  # stamped and filed into Spam) for the dedicated test recipient only.
  fixture="$work/live-fixture"
  mkdir -p "$fixture"/{postfix,dovecot/sieve,etc-spamassassin,default,bayes/.spamassassin,dcc,stubstate,bin} \
    "$fixture"/vmail/example.com/spamtest/Maildir/{new,cur,.Spam/new,.Spam/cur}
  cat >"$fixture/postfix/main.cf" <<'EOF'
message_size_limit = 61440000
virtual_transport = dovecot
spamassassin_destination_recipient_limit = 1
spamassassin_destination_concurrency_limit = 5
EOF
  cat >"$fixture/postfix/master.cf" <<'EOF'
smtp      inet  n       -       n       -       -       smtpd
        -o content_filter=spamassassin

spamassassin unix -     n       n       -       -       pipe
  flags=Rq user=debian-spamd null_sender=
  argv=/usr/bin/spamc -d 127.0.0.1 -p 783 --max-size 67108864 --connect-timeout 10 --timeout 120 -x -X -e
  /usr/sbin/sendmail -G -oi -f ${sender} -- ${recipient}

dovecot unix    -       n       n       -       -       pipe
   flags=DRhu user=vmail:mail argv=/usr/lib/dovecot/deliver -d $recipient
EOF
  cp "$repo_root/roles/dovecot/templates/global.sieve.j2" "$fixture/dovecot/sieve/global.sieve"
  printf 'mail_path = /home/vmail/example.com/spamtest/Maildir\n' >"$fixture/dovecot/dovecot.conf"
  cat >"$fixture/etc-spamassassin/local.cf" <<'EOF'
use_bayes 1
bayes_path /var/lib/spamassassin/.spamassassin/bayes
bayes_auto_learn 0
EOF
  printf '# fixture .pre (comment only)\n' >"$fixture/etc-spamassassin/50-user_prefs.pre"
  printf 'OPTIONS="-D --max-children 5"\n' >"$fixture/default/spamassassin"
  printf 'stub-toks\n' >"$fixture/bayes/.spamassassin/bayes_toks"
  printf 'stub-seen\n' >"$fixture/bayes/.spamassassin/bayes_seen"
  chmod 700 "$fixture/bayes/.spamassassin"
  cat >"$fixture/dcc/map" <<'EOF'
dcc1.dcc-servers.net RTT+1000 ms anon
dcc2.dcc-servers.net RTT+1000 ms anon
dcc3.dcc-servers.net RTT+1000 ms anon
dcc4.dcc-servers.net RTT+1000 ms anon
dcc5.dcc-servers.net RTT+1000 ms anon
EOF
  printf 'real mail sentinel - do not touch\n' >"$fixture/vmail/example.com/spamtest/Maildir/cur/real-sentinel"
  printf 'real spam sentinel - do not touch\n' >"$fixture/vmail/example.com/spamtest/Maildir/.Spam/cur/real-spam-sentinel"
  # Guard-test fixtures: allowlisted variant mailbox, a legacy
  # domain-less Maildir (must never be used as a fallback), and a
  # symlinked Maildir escaping strict containment.
  mkdir -p "$fixture"/vmail/example.com/spamtest-alerts/Maildir/{new,cur,.Spam/new,.Spam/cur} \
    "$fixture"/vmail/spamtest/Maildir/{new,cur}
  mkdir -p "$fixture/vmail/evil.org"
  ln -s ../example.com/spamtest "$fixture/vmail/evil.org/spamtest"
  for counter in nspam nham ntokens; do echo 0 >"$fixture/stubstate/$counter"; done
  printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/cdcc"
  printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/dccproc"
  chmod +x "$fixture/bin/cdcc" "$fixture/bin/dccproc"
  # rm failure-injection stub (fixture PATH only): delegates to the real
  # rm unless LIVE_STUB_RM_FAIL=1. The docker stub's rm branch resolves
  # rm through this PATH too, so one env var drives both cleanup paths.
  cat >"$fixture/bin/rm" <<'EOF'
#!/bin/bash
if [[ "${LIVE_STUB_RM_FAIL:-0}" == "1" ]]; then
  echo "stub rm: simulated failure" >&2
  exit 1
fi
exec /bin/rm "$@"
EOF
  chmod +x "$fixture/bin/rm"
  # Targeted grep failure injection for the e2e cleanup *verification*
  # grep only (invoked as: grep -r --fixed-strings -l -- <token> <dirs>).
  # Delivery polling uses "grep -rl --fixed-strings" and is unaffected.
  cat >"$fixture/bin/grep" <<'EOF'
#!/bin/bash
# Targeted failure/swap injection for e2e cleanup greps only.
# Verification grep (grep -r --fixed-strings -l -- <token> ...) can be
# made to error with LIVE_STUB_GREP_FAIL=1. The cleanup enumeration grep
# (grep -rl --fixed-strings -- <bare-token> ...) can be made to swap the
# top-level Maildir for a symlink with LIVE_STUB_SWAP_MAILDIR=1, planting
# a token file in the outside target first; delivery polls use
# <token>-ham/<token>-spam and never trigger the swap.
if [[ "${LIVE_STUB_GREP_FAIL:-0}" == "1" ]]; then
  case " $* " in
    *" -r --fixed-strings -l "*)
      echo "stub grep: simulated verification error" >&2; exit 2 ;;
  esac
fi
if [[ "${LIVE_STUB_SWAP_MAILDIR:-0}" == "1" && -n "${LIVE_FIXTURE_ROOT:-}" ]]; then
  case " $* " in
    *" -rl --fixed-strings "*)
      swap_token="" prev_arg=""
      for arg in "$@"; do
        if [[ "$prev_arg" == "--" ]]; then swap_token="$arg"; break; fi
        prev_arg="$arg"
      done
      if [[ "$swap_token" =~ ^spam-pipeline-test-[0-9]+-[0-9]+$ ]]; then
        swap_maildir="$LIVE_FIXTURE_ROOT/vmail/example.com/spamtest/Maildir"
        swap_target="$LIVE_FIXTURE_ROOT/outside-swap"
        if [[ -d "$swap_maildir" && ! -L "$swap_maildir" && ! -e "$swap_maildir.pre-swap" ]]; then
          mkdir -p "$swap_target/new" "$swap_target/cur" "$swap_target/.Spam/new" "$swap_target/.Spam/cur"
          printf '%s\n' "$swap_token" >"$swap_target/cur/planted-token-file"
          mv "$swap_maildir" "$swap_maildir.pre-swap"
          ln -s "$swap_target" "$swap_maildir"
        fi
      fi ;;
  esac
fi
exec /usr/bin/grep "$@"
EOF
  chmod +x "$fixture/bin/grep"
  # python3 removal-failure stub (fixture PATH only): e2e cleanup deletes
  # via a dirfd-based python helper (marker: e2e-remove-contained); fail
  # only that helper when LIVE_STUB_RM_FAIL=1 and delegate every other
  # python3 invocation (realpath resolution, SMTP submission) unchanged.
  cat >"$fixture/bin/python3" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "-" && "${LIVE_STUB_RM_FAIL:-0}" == "1" ]]; then
  stub_input="$(cat)"
  case "$stub_input" in
    *e2e-remove-contained*)
      echo "stub python3: simulated removal failure" >&2; exit 1 ;;
  esac
  printf '%s' "$stub_input" | exec /usr/bin/python3 "$@"
fi
exec /usr/bin/python3 "$@"
EOF
  chmod +x "$fixture/bin/python3"

  cat >"$fixture/bin/docker" <<'EOF'
#!/bin/bash
# Fixture docker stub: emulates only the container commands live mode uses.
set -u
printf '%s\n' "$*" >>"$LIVE_STUB_STATE/calls.log"
map_path() {
  case "$1" in
    /var/lib/spamassassin*) printf '%s%s' "$LIVE_FIXTURE_BAYES" "${1#/var/lib/spamassassin}" ;;
    /var/dcc*) printf '%s%s' "$LIVE_FIXTURE_DCC" "${1#/var/dcc}" ;;
    /etc/spamassassin*) printf '%s%s' "$LIVE_FIXTURE_ETC_SPAM" "${1#/etc/spamassassin}" ;;
    /etc/default/*) printf '%s/%s' "$LIVE_FIXTURE_DEFAULT" "${1##*/}" ;;
    /usr/local/bin/*) printf '%s/bin/%s' "$LIVE_FIXTURE_ROOT" "${1##*/}" ;;
    *) printf '%s' "$1" ;;
  esac
}
backend_allows_dbm_files() {
  local mod=""
  mod="$(sed -n 's/^bayes_store_module[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$LIVE_FIXTURE_ETC_SPAM/local.cf" | head -1)"
  [[ -z "$mod" || "$mod" == *BayesStore::DBM* ]]
}
cmd="${1:-}"; [[ $# -gt 0 ]] && shift
case "$cmd" in
  inspect)
    fmt=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --format|-f) fmt="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    case "$fmt" in
      *State.Running*) echo true ;;
      *Mounts*) printf '[{"Source":"%s","Destination":"/var/lib/spamassassin"}]\n' "$LIVE_FIXTURE_BAYES" ;;
      *) echo '{}' ;;
    esac
    ;;
  exec)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --user|--env) shift 2 ;;
        -i|-t|-it|-ti|--interactive|--tty|-d|--detach) shift ;;
        *) break ;;
      esac
    done
    shift # container name
    exec_cmd="${1##*/}"
    case "$exec_cmd" in
      id)
        case " $* " in
          *" -u "*) id -u ;;
          *" -g "*) id -g ;;
          *) printf 'uid=%s gid=%s\n' "$(id -u)" "$(id -g)" ;;
        esac
        ;;
      test)
        shift
        if [[ "${1:-}" == "-e" && "${LIVE_STUB_VERIFY_FAIL:-0}" == "1" ]]; then
          echo "stub: simulated docker verification error" >&2; exit 125
        fi
        mapped="$(map_path "$2")"
        test "$1" "$mapped"
        ;;
      stat)
        shift
        fmt=""
        if [[ "${1:-}" == "-c" ]]; then fmt="$2"; shift 2; fi
        mapped="$(map_path "$1")"
        stat -c "$fmt" "$mapped"
        ;;
      spamassassin)
        if [[ "${LIVE_STUB_LINT_FAIL:-0}" == "1" ]]; then
          echo "stub: simulated lint failure" >&2; exit 1
        fi
        exit 0 ;;
      true)
        exit 0 ;;
      cdcc)
        printf '%s\n' \
          'dcc1.dcc-servers.net RTT+1000 ms anon' \
          'dcc2.dcc-servers.net RTT+1000 ms anon' \
          'dcc3.dcc-servers.net RTT+1000 ms anon' \
          'dcc4.dcc-servers.net RTT+1000 ms anon' \
          'dcc5.dcc-servers.net RTT+1000 ms anon'
        ;;
      sa-learn)
        bad_opt="--dump"all
        case " $* " in
          *" $bad_opt "*|*" $bad_opt")
            echo "stub: unsupported option" >&2; exit 64 ;;
        esac
        dbpath="" prev=""
        for a in "$@"; do [[ "$prev" == "--dbpath" ]] && dbpath="$a"; prev="$a"; done
        case " $* " in
          *" --spam "*|*" --spam")
            cat >"$LIVE_STUB_STATE/last-learn-input"
            n=$(cat "$LIVE_STUB_STATE/nspam"); echo $((n + 1)) >"$LIVE_STUB_STATE/nspam"
            n=$(cat "$LIVE_STUB_STATE/ntokens"); echo $((n + 10)) >"$LIVE_STUB_STATE/ntokens" ;;
          *" --ham "*|*" --ham")
            cat >"$LIVE_STUB_STATE/last-learn-input"
            n=$(cat "$LIVE_STUB_STATE/nham"); echo $((n + 1)) >"$LIVE_STUB_STATE/nham"
            n=$(cat "$LIVE_STUB_STATE/ntokens"); echo $((n + 10)) >"$LIVE_STUB_STATE/ntokens" ;;
        esac
        case " $* " in
          *" --dump "*|*" --dump")
            if [[ "${LIVE_STUB_DUMP_FAIL:-0}" == "1" ]]; then
              echo "stub: simulated dump failure" >&2; exit 3
            fi
            printf '    0.000          0          %s          0  non-token data: nspam\n' "$(cat "$LIVE_STUB_STATE/nspam")"
            printf '    0.000          0          %s          0  non-token data: nham\n' "$(cat "$LIVE_STUB_STATE/nham")"
            printf '    0.000          0          %s          0  non-token data: ntokens\n' "$(cat "$LIVE_STUB_STATE/ntokens")" ;;
        esac
        case " $* " in
          *" --sync"*)
            if [[ -n "$dbpath" ]]; then
              mapped="$(map_path "$dbpath")"
              mkdir -p "$(dirname "$mapped")"
              if backend_allows_dbm_files; then
                printf 'stub tokens\n' >"${mapped}_toks"
                printf 'stub seen\n' >"${mapped}_seen"
              fi
            fi ;;
        esac
        ;;
      mkdir)
        shift
        while [[ $# -gt 0 ]]; do
          case "$1" in -p|--parents) shift ;; --) shift; break ;; *) break ;; esac
        done
        mkdir -p "$(map_path "$1")" ;;
      rm)
        shift
        while [[ $# -gt 0 ]]; do
          case "$1" in -r|-f|-rf|-fr|--recursive|--force) shift ;; --) shift; break ;; *) break ;; esac
        done
        rm -rf -- "$(map_path "$1")" ;;
      sh)
        shift
        [[ "${1:-}" == "-c" ]] && shift
        script="${1:-}"
        case "$script" in
          *bayes_sql_dsn*|*bayes_redis*|*bayes_store_module*)
            if [[ "${LIVE_STUB_CONFIG_UNREADABLE:-0}" == "1" ]]; then
              echo "stub: simulated config read error" >&2; exit 2
            fi
            # Execute the helper's own sh -c script faithfully against
            # the fixture filesystem (path-mapped), so case-insensitive
            # key matching and user_prefs permission handling run for
            # real instead of a lowercase-only stub simulation.
            mapped="${script//\/etc\/spamassassin/$LIVE_FIXTURE_ETC_SPAM}"
            mapped="${mapped//\/var\/lib\/spamassassin\/.spamassassin\/user_prefs/$LIVE_FIXTURE_BAYES/.spamassassin/user_prefs}"
            exec sh -c "$mapped" ;;
          *bayes_path*)
            grep -q 'bayes_path /var/lib/spamassassin/.spamassassin/bayes' \
              "$LIVE_FIXTURE_ETC_SPAM/local.cf" \
              && grep -q '^bayes_auto_learn 0' "$LIVE_FIXTURE_ETC_SPAM/local.cf" ;;
          *OPTIONS*)
            grep -h '^OPTIONS=' "$LIVE_FIXTURE_DEFAULT"/* 2>/dev/null | grep -q -- '-D' ;;
          *dccifd*)
            exit 1 ;;
          *) echo "stub docker: unhandled sh -c: $script" >&2; exit 99 ;;
        esac
        ;;
      *)
        echo "stub docker: unhandled exec command: $*" >&2; exit 99 ;;
    esac
    ;;
  *)
    echo "stub docker: unhandled command: $cmd" >&2; exit 99 ;;
esac
EOF
  chmod +x "$fixture/bin/docker"

  cat >"$fixture/bin/postconf" <<'EOF'
#!/bin/bash
# Fixture postconf stub: serves -n/-M/-h from the fixture configuration.
set -u
dir="" mode="" param=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c) dir="$2"; shift 2 ;;
    -n) mode="n"; shift ;;
    -M|-m) mode="M"; shift ;;
    -h) mode="h"; param="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "$mode" in
  M) cat "$dir/master.cf" ;;
  h) sed -n "s/^${param} = //p" "$dir/main.cf" | head -1 ;;
  *) cat "$dir/main.cf" ;;
esac
EOF
  printf '#!/bin/bash\nexit "${LIVE_STUB_POSTFIX_CHECK:-0}"\n' >"$fixture/bin/postfix"
  chmod +x "$fixture/bin/postconf" "$fixture/bin/postfix"

  cat >"$fixture/fixture_smtp.py" <<'PYEOF'
# Minimal SMTP fixture simulating Postfix+spamd+Sieve downstream of the
# test script's submission: GTUBE mail gets X-Spam headers prepended and
# is filed into the Spam folder; other mail goes to Inbox.
import socketserver
import sys
import threading
import time

MAILDIR = sys.argv[1]
PORTFILE = sys.argv[2]
counter = [0]
lock = threading.Lock()


class Handler(socketserver.StreamRequestHandler):
    def send(self, text):
        self.wfile.write((text + "\r\n").encode())

    def deliver(self, data):
        msg = "\n".join(data) + "\n"
        if "XJS*C4-04-28" in msg:
            msg = ("X-Spam-Flag: YES\n"
                   "X-Spam-Status: Yes, score=1000.0 tests=GTUBE\n" + msg)
            dest = MAILDIR + "/.Spam/cur"
        else:
            dest = MAILDIR + "/cur"
        with lock:
            counter[0] += 1
            name = f"fixture-{int(time.time())}-{counter[0]}"
        with open(f"{dest}/{name}", "w") as fh:
            fh.write(msg)

    def handle(self):
        self.send("220 fixture ESMTP")
        data = []
        in_data = False
        while True:
            line = self.rfile.readline()
            if not line:
                break
            text = line.decode("utf-8", "replace").rstrip("\r\n")
            if in_data:
                if text == ".":
                    in_data = False
                    self.deliver(data)
                    self.send("250 OK delivered")
                else:
                    data.append(text)
                continue
            upper = text.upper()
            if upper.startswith(("HELO", "EHLO")):
                self.send("250 fixture")
            elif upper == "DATA":
                in_data = True
                data = []
                self.send("354 End data with <CR><LF>.")
            elif upper == "QUIT":
                self.send("221 Bye")
                break
            else:
                self.send("250 OK")


with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler) as server:
    server.daemon_threads = True
    with open(PORTFILE, "w") as fh:
        fh.write(str(server.server_address[1]))
    server.serve_forever()
PYEOF

  run_live_fixture() {
    env PATH="$fixture/bin:$PATH" \
      POSTFIX_DIR="$fixture/postfix" \
      DOVECOT_CONF="$fixture/dovecot/dovecot.conf" \
      DOVECOT_SIEVE="$fixture/dovecot/sieve/global.sieve" \
      BAYES_HOST_DIR="$fixture/bayes" \
      DCC_HOST_DIR="$fixture/dcc" \
      SPAM_ETC_HOST_DIR="$fixture/etc-spamassassin" \
      SPAM_BAYES_UID="$(id -u)" SPAM_BAYES_GID="$(id -g)" \
      VMAIL_ROOT="$fixture/vmail" \
      LIVE_FIXTURE_ROOT="$fixture" \
      LIVE_FIXTURE_BAYES="$fixture/bayes" \
      LIVE_FIXTURE_DCC="$fixture/dcc" \
      LIVE_FIXTURE_ETC_SPAM="$fixture/etc-spamassassin" \
      LIVE_FIXTURE_DEFAULT="$fixture/default" \
      LIVE_STUB_STATE="$fixture/stubstate" \
      "$@" bash "$repo_root/tests/spam_pipeline_test.sh" live
  }
  fixture_prod_hash() {
    cat "$fixture/bayes/.spamassassin/bayes_toks" \
      "$fixture/bayes/.spamassassin/bayes_seen" "$fixture/dcc/map" | sha256sum
  }
  prod_hash_before="$(fixture_prod_hash)"
  assert_sentinels_intact() {
    [[ -f "$fixture/vmail/example.com/spamtest/Maildir/cur/real-sentinel" ]]
    [[ -f "$fixture/vmail/example.com/spamtest/Maildir/.Spam/cur/real-spam-sentinel" ]]
    [[ "$(fixture_prod_hash)" == "$prod_hash_before" ]]
  }

  # Read-only default: no opt-ins, everything passes against the fixture,
  # production fixture data untouched, opt-in tests explicitly skipped.
  live_rc=0
  live_out="$(run_live_fixture 2>&1)" || live_rc=$?
  if [[ $live_rc -ne 0 ]]; then
    echo "fixture live (read-only default) failed:" >&2
    printf '%s\n' "$live_out" >&2
    exit 1
  fi
  grep -q 'postconf -n parses' <<<"$live_out"
  grep -q 'postconf -M parses' <<<"$live_out"
  grep -q 'postfix check reports no problems' <<<"$live_out"
  grep -q 'dcc5.dcc-servers.net' <<<"$live_out"
  grep -q 'isolated Bayes test skipped' <<<"$live_out"
  grep -q 'end-to-end delivery test skipped' <<<"$live_out"
  assert_sentinels_intact

  # Opt-in guards refuse before anything is sent or written.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'requires a well-formed SPAM_TEST_RECIPIENT' <<<"$live_out"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_ALLOWED_DOMAIN=example.com SPAM_TEST_RECIPIENT=alice@example.com 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q "localpart must be exactly 'spamtest'" <<<"$live_out"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_ALLOWED_DOMAIN=example.com SPAM_TEST_RECIPIENT=notspamtest@example.com 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q "localpart must be exactly 'spamtest'" <<<"$live_out"
  # No allowlist at all: even an exact "spamtest" localpart is refused.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_RECIPIENT=spamtest@missing.org 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'explicit allowlist required' <<<"$live_out"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_ALLOWED_DOMAIN=example.com SPAM_TEST_RECIPIENT=spamtest@missing.org 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'not the allowlisted SPAM_TEST_ALLOWED_DOMAIN' <<<"$live_out"
  # No legacy fallback: vmail/spamtest/Maildir exists in the fixture, but
  # without the domain-qualified Maildir the recipient is still refused.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_ALLOWED_DOMAIN=missing.org SPAM_TEST_RECIPIENT=spamtest@missing.org 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'does not exist (refusing to create it' <<<"$live_out"
  # Symlinked Maildir escaping strict containment is refused.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_ALLOWED_DOMAIN=evil.org SPAM_TEST_RECIPIENT=spamtest@evil.org 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'outside strict containment' <<<"$live_out"
  # Exact allowlist path: the guard accepts the allowlisted recipient
  # and proceeds to submission (which then fails here: no SMTP server).
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_ALLOWED_RECIPIENT=spamtest-alerts@example.com SPAM_TEST_RECIPIENT=spamtest-alerts@example.com 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'submitting clean test message' <<<"$live_out"
  if grep -q 'refusing end-to-end test' <<<"$live_out"; then
    echo "allowlisted recipient was refused by the guard" >&2
    exit 1
  fi

  # Isolated Bayes success: dump-magic counters asserted, directory removed.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  if [[ $live_rc -ne 0 ]]; then
    echo "fixture isolated Bayes run failed:" >&2
    printf '%s\n' "$live_out" >&2
    exit 1
  fi
  grep -q 'isolated Bayes counters after learning: nspam=1 nham=1' <<<"$live_out"
  grep -q 'removed isolated Bayes test directory' <<<"$live_out"
  grep -q '(verified)' <<<"$live_out"
  [[ -z "$(find "$fixture/bayes/.spamassassin" -maxdepth 1 -name 'spam-pipeline-test-*')" ]]
  assert_sentinels_intact

  # Isolated Bayes dump failure: reported (not suppressed), still cleaned up.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 LIVE_STUB_DUMP_FAIL=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'sa-learn --dump magic failed on the isolated database' <<<"$live_out"
  [[ -z "$(find "$fixture/bayes/.spamassassin" -maxdepth 1 -name 'spam-pipeline-test-*')" ]]
  assert_sentinels_intact

  # End-to-end ham + GTUBE spam delivery through the fixture SMTP server.
  python3 "$fixture/fixture_smtp.py" \
    "$fixture/vmail/example.com/spamtest/Maildir" "$fixture/smtp.port" &
  smtp_pid=$!
  for _ in {1..50}; do
    [[ -s "$fixture/smtp.port" ]] && break
    sleep 0.1
  done
  smtp_port="$(cat "$fixture/smtp.port")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 \
    SPAM_TEST_ALLOWED_RECIPIENT=spamtest@example.com \
    SPAM_TEST_RECIPIENT=spamtest@example.com \
    SPAM_TEST_SMTP_PORT="$smtp_port" 2>&1)" || live_rc=$?
  kill "$smtp_pid" 2>/dev/null || true
  wait "$smtp_pid" 2>/dev/null || true
  smtp_pid=""
  if [[ $live_rc -ne 0 ]]; then
    echo "fixture end-to-end run failed:" >&2
    printf '%s\n' "$live_out" >&2
    exit 1
  fi
  grep -q 'clean test message delivered to Inbox' <<<"$live_out"
  grep -q 'GTUBE spam message delivered to the Spam folder' <<<"$live_out"
  grep -q 'GTUBE message carries X-Spam-Flag: YES' <<<"$live_out"
  grep -q 'GTUBE message carries an X-Spam-Status header' <<<"$live_out"
  if grep -rl 'X-Spam-Pipeline-Test: spam-pipeline-test-' "$fixture/vmail" >/dev/null 2>&1; then
    echo "end-to-end test files were not cleaned up from the fixture Maildir" >&2
    exit 1
  fi
  assert_sentinels_intact

  # Cleanup failure injection (isolated Bayes): rm fails, the run must
  # fail, the isolated directory must remain (state retained for retry),
  # and production fixture data must be untouched.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 LIVE_STUB_RM_FAIL=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'isolated Bayes cleanup failed' <<<"$live_out"
  [[ -n "$(find "$fixture/bayes/.spamassassin" -maxdepth 1 -name 'spam-pipeline-test-*')" ]]
  rm -rf "$fixture"/bayes/.spamassassin/spam-pipeline-test-*
  assert_sentinels_intact

  # Cleanup failure injection (end-to-end): deliveries succeed but rm
  # fails, so the run must fail and the token files must remain.
  python3 "$fixture/fixture_smtp.py" \
    "$fixture/vmail/example.com/spamtest/Maildir" "$fixture/smtp2.port" &
  smtp_pid=$!
  for _ in {1..50}; do
    [[ -s "$fixture/smtp2.port" ]] && break
    sleep 0.1
  done
  smtp_port2="$(cat "$fixture/smtp2.port")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 \
    SPAM_TEST_ALLOWED_RECIPIENT=spamtest@example.com \
    SPAM_TEST_RECIPIENT=spamtest@example.com \
    SPAM_TEST_SMTP_PORT="$smtp_port2" \
    LIVE_STUB_RM_FAIL=1 2>&1)" || live_rc=$?
  kill "$smtp_pid" 2>/dev/null || true
  wait "$smtp_pid" 2>/dev/null || true
  smtp_pid=""
  [[ $live_rc -ne 0 ]]
  grep -q 'end-to-end cleanup' <<<"$live_out"
  grep -rl 'X-Spam-Pipeline-Test: spam-pipeline-test-' "$fixture/vmail" >/dev/null
  assert_sentinels_intact

  # Non-DBM backend refusal: the isolated opt-in must refuse BEFORE any
  # learning/sync/mkdir command reaches the stub docker. Production
  # read-only checks (including dump-magic for SQL) still run.
  assert_no_learn_calls() {
    local before="$1"
    tail -n +$((before + 1)) "$fixture/stubstate/calls.log" \
      >"$fixture/stubstate/new-calls"
    if grep -Eq -- '--spam|--ham|--sync|spam-pipeline-test-' \
        "$fixture/stubstate/new-calls"; then
      echo "learning/mkdir invoked despite backend refusal:" >&2
      cat "$fixture/stubstate/new-calls" >&2
      exit 1
    fi
  }
  set_fixture_backend() {
    sed -i '/^bayes_store_module/d' "$fixture/etc-spamassassin/local.cf"
    printf 'bayes_store_module %s\n' "$1" >>"$fixture/etc-spamassassin/local.cf"
  }

  set_fixture_backend Mail::SpamAssassin::BayesStore::SQL
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'refusing isolated Bayes test before any learning: SQL Bayes backend' <<<"$live_out"
  grep -q 'answers --dump magic with ntokens=' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact

  for bdb_file in vars.db tokens.db atime.db seen.db; do
    printf 'stub bdb\n' >"$fixture/bayes/.spamassassin/$bdb_file"
  done
  set_fixture_backend Mail::SpamAssassin::BayesStore::BDB
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'refusing isolated Bayes test before any learning: BDB Bayes backend' <<<"$live_out"
  grep -q 'production BDB Bayes file vars.db exists and is nonempty' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact

  set_fixture_backend Mail::SpamAssassin::BayesStore::Redis
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'refusing isolated Bayes test before any learning: Redis Bayes backend' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact

  # Lint gate: a failed spamassassin --lint must block the isolated
  # test before any learning.
  sed -i '/^bayes_store_module/d' "$fixture/etc-spamassassin/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 LIVE_STUB_LINT_FAIL=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'spamassassin --lint has not succeeded' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact

  # Unreadable effective configuration: fail closed, never assume DBM.
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 LIVE_STUB_CONFIG_UNREADABLE=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'could not read the effective Bayes configuration' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact

  # Conflicting configuration: two distinct bayes_store_module values
  # are ambiguous and must refuse, not silently pick the first.
  printf 'bayes_store_module Mail::SpamAssassin::BayesStore::DBM\n' \
    >>"$fixture/etc-spamassassin/local.cf"
  printf 'bayes_store_module Mail::SpamAssassin::BayesStore::SQL\n' \
    >>"$fixture/etc-spamassassin/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'conflicting bayes_store_module values' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  sed -i '/^bayes_store_module/d' "$fixture/etc-spamassassin/local.cf"

  # Round-4 backend-detection regressions: case-insensitive keys,
  # unreadable user_prefs permissions, no host fallback for the
  # authoritative backend, and host cross-check read failures must
  # all refuse before mkdir/learning/sync.
  cp "$fixture/etc-spamassassin/local.cf" "$fixture/etc-spamassassin/local.cf.round4base"
  restore_fixture_etc() {
    cp "$fixture/etc-spamassassin/local.cf.round4base" "$fixture/etc-spamassassin/local.cf"
  }

  # F1: uppercase SQL module must refuse before any learning.
  printf 'BAYES_STORE_MODULE Mail::SpamAssassin::BayesStore::SQL\n' \
    >>"$fixture/etc-spamassassin/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'refusing isolated Bayes test before any learning: SQL Bayes backend' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  restore_fixture_etc

  # F1: mixed-case bayes_sql_dsn must refuse (SQL backend hidden behind
  # an otherwise default-DBM module configuration).
  printf 'Bayes_SQL_Dsn dbi:SQLite:dbname=fixture\n' \
    >>"$fixture/etc-spamassassin/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'bayes_sql_dsn is configured' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  restore_fixture_etc

  # F1: uppercase Redis setting must refuse.
  printf 'BAYES_REDIS_HOST 127.0.0.1\n' >>"$fixture/etc-spamassassin/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'Redis Bayes settings are configured' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  restore_fixture_etc

  # F2: real permission fixture (runs as the CI user, no root and no
  # docker-level simulation): an existing user_prefs that the runtime
  # user cannot read must be undeterminable, never silently skipped.
  printf 'bayes_store_module Mail::SpamAssassin::BayesStore::SQL\nbayes_sql_dsn dbi:SQLite:dbname=fixture\n' \
    >"$fixture/bayes/.spamassassin/user_prefs"
  chmod 000 "$fixture/bayes/.spamassassin/user_prefs"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'could not read the effective Bayes configuration' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  # Readable control: the same user_prefs is now detected (DSN refusal).
  chmod 644 "$fixture/bayes/.spamassassin/user_prefs"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'bayes_sql_dsn is configured' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  rm -f "$fixture/bayes/.spamassassin/user_prefs"

  # F3: container config unreadable (docker-level) plus a readable host
  # DBM local.cf must fail closed as undeterminable in the read-only
  # production check -- no DBM file assertions -- and the isolated
  # opt-in must refuse.
  printf 'bayes_store_module Mail::SpamAssassin::BayesStore::DBM\n' \
    >>"$fixture/etc-spamassassin/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 LIVE_STUB_CONFIG_UNREADABLE=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'cannot determine the effective Bayes backend (__undeterminable__)' <<<"$live_out"
  grep -q 'could not read the effective Bayes configuration' <<<"$live_out"
  if grep -q 'production Bayes database file bayes_toks exists' <<<"$live_out"; then
    echo "undeterminable backend produced DBM file assertions" >&2
    exit 1
  fi
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  restore_fixture_etc

  # F1(host): uppercase host-only BDB against the container default
  # must be caught by the cross-check (host parser is case-insensitive
  # and tolerates the value the old anchored sed missed).
  mkdir -p "$fixture/host-etc-bdb"
  printf 'BAYES_STORE_MODULE Mail::SpamAssassin::BayesStore::BDB\n' \
    >"$fixture/host-etc-bdb/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 SPAM_ETC_HOST_DIR="$fixture/host-etc-bdb" 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'host and container bayes_store_module disagree' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  rm -rf "$fixture/host-etc-bdb"

  # F4: host local.cf exists as a directory (non-regular) must refuse,
  # never be masked into an empty cross-check module.
  mkdir -p "$fixture/host-etc-dir/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 SPAM_ETC_HOST_DIR="$fixture/host-etc-dir" 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'host Bayes configuration' <<<"$live_out"
  grep -q 'exists but could not be read' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  rm -rf "$fixture/host-etc-dir"

  # F4: host local.cf exists but is permission-unreadable must refuse.
  mkdir -p "$fixture/host-etc-unreadable"
  printf 'bayes_store_module Mail::SpamAssassin::BayesStore::DBM\n' \
    >"$fixture/host-etc-unreadable/local.cf"
  chmod 000 "$fixture/host-etc-unreadable/local.cf"
  calls_before="$(wc -l <"$fixture/stubstate/calls.log")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 SPAM_ETC_HOST_DIR="$fixture/host-etc-unreadable" 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'exists but could not be read' <<<"$live_out"
  assert_no_learn_calls "$calls_before"
  assert_sentinels_intact
  chmod 644 "$fixture/host-etc-unreadable/local.cf"
  rm -rf "$fixture/host-etc-unreadable"

  # F4 explicit missing-host case: no host local.cf remains supported;
  # the fully-read container configuration alone authorizes the test.
  mkdir -p "$fixture/host-etc-missing"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 SPAM_ETC_HOST_DIR="$fixture/host-etc-missing" 2>&1)" || live_rc=$?
  if [[ $live_rc -ne 0 ]]; then
    echo "missing-host-local.cf isolated run failed:" >&2
    printf '%s\n' "$live_out" >&2
    exit 1
  fi
  grep -Eq 'isolated Bayes counters after learning: nspam=[0-9]+ nham=[0-9]+ ntokens=[0-9]+' <<<"$live_out"
  grep -q 'no host local.cf' <<<"$live_out"
  assert_sentinels_intact
  rm -rf "$fixture/host-etc-missing"

  # Cleanup verification failure (isolated): the verification command
  # itself fails with a docker-style error; that must not be treated as
  # confirmed absence.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 LIVE_STUB_VERIFY_FAIL=1 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'could not verify removal' <<<"$live_out"
  assert_sentinels_intact

  # Cleanup verification failure (end-to-end): the verification grep
  # errors (exit 2); that must not be treated as verified removal.
  python3 "$fixture/fixture_smtp.py" \
    "$fixture/vmail/example.com/spamtest/Maildir" "$fixture/smtp3.port" &
  smtp_pid=$!
  for _ in {1..50}; do
    [[ -s "$fixture/smtp3.port" ]] && break
    sleep 0.1
  done
  smtp_port3="$(cat "$fixture/smtp3.port")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 \
    SPAM_TEST_ALLOWED_RECIPIENT=spamtest@example.com \
    SPAM_TEST_RECIPIENT=spamtest@example.com \
    SPAM_TEST_SMTP_PORT="$smtp_port3" \
    LIVE_STUB_GREP_FAIL=1 2>&1)" || live_rc=$?
  kill "$smtp_pid" 2>/dev/null || true
  wait "$smtp_pid" 2>/dev/null || true
  smtp_pid=""
  [[ $live_rc -ne 0 ]]
  grep -q 'could not verify removal: Maildir inspection failed' <<<"$live_out"
  assert_sentinels_intact

  # Cleanup symlink-swap regression: the grep stub swaps the top-level
  # Maildir for a symlink at cleanup-enumeration time and plants a token
  # file in the outside target. Cleanup must refuse with state retained:
  # the outside file and the real deliveries must remain intact and the
  # run must fail (previously the outside file was deleted and removal
  # was falsely reported verified).
  python3 "$fixture/fixture_smtp.py" \
    "$fixture/vmail/example.com/spamtest/Maildir" "$fixture/smtp4.port" &
  smtp_pid=$!
  for _ in {1..50}; do
    [[ -s "$fixture/smtp4.port" ]] && break
    sleep 0.1
  done
  smtp_port4="$(cat "$fixture/smtp4.port")"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 \
    SPAM_TEST_ALLOWED_RECIPIENT=spamtest@example.com \
    SPAM_TEST_RECIPIENT=spamtest@example.com \
    SPAM_TEST_SMTP_PORT="$smtp_port4" \
    LIVE_STUB_SWAP_MAILDIR=1 2>&1)" || live_rc=$?
  kill "$smtp_pid" 2>/dev/null || true
  wait "$smtp_pid" 2>/dev/null || true
  smtp_pid=""
  [[ $live_rc -ne 0 ]]
  grep -q 'now resolves to' <<<"$live_out"
  [[ -f "$fixture/outside-swap/cur/planted-token-file" ]]
  [[ -n "$(grep -rl 'X-Spam-Pipeline-Test: spam-pipeline-test-' \
      "$fixture/vmail/example.com/spamtest/Maildir.pre-swap" 2>/dev/null)" ]]
  # Restore the fixture Maildir and clear the swap-test deliveries.
  rm -f "$fixture/vmail/example.com/spamtest/Maildir"
  mv "$fixture/vmail/example.com/spamtest/Maildir.pre-swap" \
    "$fixture/vmail/example.com/spamtest/Maildir"
  grep -rl 'X-Spam-Pipeline-Test: spam-pipeline-test-' \
    "$fixture/vmail/example.com/spamtest/Maildir" | xargs -r rm -f
  rm -rf "$fixture/outside-swap"
  assert_sentinels_intact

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

# Bayes inspection must use the supported --dump magic counters, never the
# unsupported legacy flag, and never grep plaintext tokens from the dump.
assert '--dump magic' in script, 'sa-learn --dump magic missing'
assert '--dump' + 'all' not in script, 'unsupported dump flag present'
assert 'ntokens' in script and 'nspam' in script and 'nham' in script
assert 'bayes_store_module' in script, 'configured-backend detection missing'
# Effective Postfix validation must be present, not grep-only.
assert 'postconf' in script and 'postfix check' in script
assert 'doveconf -n' in script
# End-to-end spam case and containment/cleanup hardening.
assert 'GTUBE' in script and 'XJS*C4-04-28' in script
assert 'X-Spam-Flag: YES' in script and 'X-Spam-Status:' in script
assert 'live_optin_cleanup' in script, 'opt-in EXIT cleanup trap missing'
assert 'live_exit_trap' in script, 'exit-time cleanup failure propagation missing'
assert 'resolve_path' in script, 'Maildir containment resolution missing'
# Real SA 4.0.3 dump-magic format and fail-closed backend refusal.
assert 'non-token data' in script, 'real dump-magic counter format parser missing'
assert 'refusing isolated Bayes test before any learning' in script
assert 'would ignore --dbpath' in script
assert 'SPAM_TEST_ALLOWED_RECIPIENT' in script, 'exact recipient allowlist guard missing'
assert 'SPAM_TEST_ALLOWED_DOMAIN' in script, 'exact domain allowlist guard missing'
assert 'outside strict containment' in script
# Host Bayes stat is informational only; container UID is authoritative
# and a hard-coded fallback must not be treated as proof of ownership.
assert 'informational only' in script
assert 'refusing to assume a fallback UID' in script
# Fail-closed backend detection: no masked pipeline reads, conflicts
# and unreadable config refuse, and a failed lint gates isolated writes.
assert 'bayes_configured_modules' in script
assert 'conflicting bayes_store_module values' in script
assert 'could not read the effective Bayes configuration' in script
assert 'SPAM_LINT_OK' in script
assert 'spamassassin --lint has not succeeded' in script
# Cleanup verification must distinguish absence from inspection errors.
assert 'could not verify removal' in script
assert 'could not verify removal: Maildir inspection failed' in script
assert 'explicit allowlist required' in script
assert 'tolower($1)' in script, 'case-insensitive directive matching missing'
assert 'E2E_TEST_MAILDIR_REAL' in script, 'canonical validated Maildir path missing'
assert 'e2e-remove-contained' in script, 'dirfd-based contained deletion missing'
assert 'O_NOFOLLOW' in script
assert 'now resolves to' in script, 'Maildir symlink-swap refusal missing'
assert ('fall' + ' back to the host mount') not in script, 'host fallback for authoritative backend must be removed'
assert ('host_module="$(bayes_host_module ||' + ' true)"') not in script, 'host read errors must not be masked'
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

# Resolve a path's canonical location (symlinks resolved) for containment
# checks. Falls back to readlink -f, then the literal path.
resolve_path() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null && return 0
  fi
  readlink -f -- "$1" 2>/dev/null || printf '%s\n' "$1"
}

# Extract one counter from SpamAssassin 4.0.3 "sa-learn --dump magic"
# output. Real format (counter is the THIRD whitespace-separated field;
# the label trails after "non-token data:"):
#     0.000          0          1          0  non-token data: nspam
# Usage: dump_magic_counter "$dump_output" nspam|nham|ntokens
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

# Host-side configured module (mount source of /etc/spamassassin), used
# only as a cross-check against the container-effective value. Uses the
# same case-insensitive key matching as the container helpers. Returns:
#   0 + value(s)   local.cf exists and was read (empty = no override)
#   0 + empty      local.cf is absent (explicitly supported separate
#                  case: the cross-check simply has nothing to compare)
#   nonzero        local.cf exists but is non-regular/unreadable, or
#                  the read itself failed. Callers must fail closed --
#                  never mask this as an empty module.
bayes_host_module() {
  local host_cf="$SPAM_ETC_HOST_DIR/local.cf"
  if [[ ! -e "$host_cf" && ! -L "$host_cf" ]]; then
    return 0
  fi
  if [[ ! -f "$host_cf" || ! -r "$host_cf" ]]; then
    return 2
  fi
  awk '{ if (tolower($1) == "bayes_store_module") print $2 }' "$host_cf"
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
# locations BEFORE any grep or deletion; a top-level (or subdirectory)
# symlink swap is refused with state retained. Files are enumerated and
# verified under the stored real subdirectories only, and deletion uses
# dirfd-based no-follow opens below the stored root so a swapped path
# component cannot redirect the unlink outside the validated Maildir.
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

# Delete $2 (a relative path below stored root $1) without following
# symlinks: every component is opened with O_NOFOLLOW relative to a
# dirfd, the stored root fd must still be the validated directory, and
# the final component must be a regular file. A swapped component
# anywhere below the root aborts the deletion instead of unlinking
# outside the validated Maildir.
e2e_remove_contained() {
  python3 - "$1" "$2" <<'PY'
# e2e-remove-contained: dirfd-based contained deletion (see caller).
import os
import stat
import sys

root, rel = sys.argv[1], sys.argv[2]
parts = rel.split("/")
if not parts or any(part in ("", ".", "..") for part in parts):
    sys.exit(3)
fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    if os.readlink("/proc/self/fd/%d" % fd) != root:
        sys.exit(5)
    for part in parts[:-1]:
        next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        os.close(fd)
        fd = next_fd
    info = os.stat(parts[-1], dir_fd=fd, follow_symlinks=False)
    if not stat.S_ISREG(info.st_mode):
        sys.exit(4)
    os.unlink(parts[-1], dir_fd=fd)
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

  local f="" f_real="" rel="" removed=0 rc=0
  if [[ -n "$enum_out" ]]; then
    while IFS= read -r f; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      f_real="$(resolve_path "$f")"
      case "$f_real" in
        "$stored"/*)
          rel="${f_real#$stored/}"
          if e2e_remove_contained "$stored" "$rel"; then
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

  # Effective configuration via postconf when available; static file
  # assertions remain only as fallback/cross-checks.
  local effective_master=""
  local limit="" virtual_transport="" eff_recipient_limit="" eff_concurrency_limit=""
  if command -v postconf >/dev/null 2>&1; then
    if postconf -c "$POSTFIX_DIR" -n >/dev/null 2>&1; then
      pass "postconf -n parses the effective Postfix configuration"
    else
      fail "postconf -n failed for $POSTFIX_DIR"
    fi
    if effective_master="$(postconf -c "$POSTFIX_DIR" -M 2>/dev/null)"; then
      pass "postconf -M parses the effective master.cf"
      case "$effective_master" in
        *spamassassin*spamc*) pass "effective master.cf defines the spamassassin spamc pipe service" ;;
        *) fail "effective master.cf (postconf -M) has no spamassassin/spamc service" ;;
      esac
    else
      fail "postconf -M failed for $POSTFIX_DIR"
      effective_master=""
    fi
    local param value
    for param in message_size_limit virtual_transport \
        spamassassin_destination_recipient_limit \
        spamassassin_destination_concurrency_limit; do
      value="$(postconf -c "$POSTFIX_DIR" -h "$param" 2>/dev/null | head -1 | sed 's/^ *//; s/ *$//' || true)"
      case "$param" in
        message_size_limit) limit="$value" ;;
        virtual_transport) virtual_transport="$value" ;;
        spamassassin_destination_recipient_limit) eff_recipient_limit="$value" ;;
        spamassassin_destination_concurrency_limit) eff_concurrency_limit="$value" ;;
      esac
    done
    if command -v postfix >/dev/null 2>&1; then
      local postfix_check_out=""
      if postfix_check_out="$(postfix check 2>&1)"; then
        pass "postfix check reports no problems"
      else
        fail "postfix check failed: $postfix_check_out"
      fi
    fi
  else
    info "postconf not available; falling back to static configuration-file assertions"
  fi
  [[ -n "$effective_master" ]] || effective_master="$(cat "$master_cf")"
  [[ -n "$limit" ]] || limit="$(sed -n 's/^message_size_limit = \([0-9]*\).*/\1/p' "$main_cf" | head -1 || true)"
  [[ -n "$virtual_transport" ]] || virtual_transport="$(sed -n 's/^virtual_transport = //p' "$main_cf" | head -1 | sed 's/ *$//' || true)"
  [[ -n "$eff_recipient_limit" ]] || eff_recipient_limit="$(sed -n 's/^spamassassin_destination_recipient_limit = //p' "$main_cf" | head -1 | sed 's/ *$//' || true)"
  [[ -n "$eff_concurrency_limit" ]] || eff_concurrency_limit="$(sed -n 's/^spamassassin_destination_concurrency_limit = //p' "$main_cf" | head -1 | sed 's/ *$//' || true)"

  if grep -q 'content_filter=spamassassin' "$master_cf"; then
    pass "Postfix routes mail through the spamassassin content filter"
  else
    fail "no content_filter=spamassassin in $master_cf"
  fi
  local command
  command="$(printf '%s\n' "$effective_master" | sed -n '/^spamassassin/,/^$/p' | grep -E 'argv=/usr/bin/spamc|/usr/sbin/sendmail' | tr '\n' ' ' || true)"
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
  local cap
  cap="$(printf '%s' "$command" | sed -n 's/.*--max-size \([0-9]*\).*/\1/p' || true)"
  if [[ "$limit" =~ ^[0-9]+$ && "$cap" =~ ^[0-9]+$ && "$cap" -gt "$limit" ]]; then
    pass "spamc --max-size ($cap) exceeds Postfix message_size_limit ($limit)"
  else
    fail "cannot verify scan cap above message limit (cap='${cap:-?}', limit='${limit:-?}')"
  fi
  if [[ "$virtual_transport" == "dovecot" ]]; then
    pass "effective virtual_transport = dovecot"
  else
    fail "effective virtual_transport is '${virtual_transport:-?}', expected dovecot"
  fi
  if [[ "$eff_recipient_limit" == "1" && "$eff_concurrency_limit" == "5" ]]; then
    pass "effective spamassassin pipe recipient/concurrency limits are 1/5"
  else
    fail "effective spamassassin_destination limits are recipient='${eff_recipient_limit:-?}' concurrency='${eff_concurrency_limit:-?}', expected 1/5"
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
  if command -v sievec >/dev/null 2>&1 && [[ -r "$DOVECOT_SIEVE" ]]; then
    if sievec "$DOVECOT_SIEVE" /dev/null >/dev/null 2>&1; then
      pass "sievec compiles the global Sieve script"
    else
      fail "sievec failed to compile $DOVECOT_SIEVE"
    fi
  else
    info "sievec not available; skipping Sieve compile check"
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

  # Ownership reconciliation: the authoritative UID/GID is the *container's*
  # debian-spamd account, queried dynamically from the running container.
  # The host bootstrap (roles/spamassassin_docker/tasks/bootstrap.yml)
  # creates a host user debian-spamd with UID 111 / GID 118, but the
  # bind-mounted directories are owned numerically by the container UID.
  # Those are deliberately different accounts; never conflate them, and
  # never treat a hard-coded fallback UID as proof of ownership: if the
  # container UID/GID cannot be queried, the ownership check fails
  # closed. SPAM_BAYES_UID/SPAM_BAYES_GID, when set, are only a
  # cross-check that must agree with the container value.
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
  info "container debian-spamd uid:gid = ${container_uid:-?}:${container_gid:-?} (image account, queried dynamically; host bootstrap user is 111:118 and is not used for these directories)"
  # Host-side stat is informational only (the host view of the bind
  # mount); the container-side stat below is the authoritative assertion.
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

  # Database verification follows the *effective configured* Bayes
  # backend rather than assuming DBM files: bayes_toks/bayes_seen
  # assertions apply only to the default DBM backend (or an explicit
  # DBM module). BDB uses vars.db/tokens.db/atime.db/seen.db instead.
  # For SQL/Redis/other backends the read-only --dump magic counter
  # parse (real SpamAssassin 4.0.3 format) is the verification.
  local backend=""
  backend="$(bayes_backend_module || true)"
  case "$backend" in
    __conflicting__*|__undeterminable__*)
      fail "cannot determine the effective Bayes backend ($backend); refusing to assume DBM file assertions"
      ;;
    *BDB*)
      info "configured Bayes backend '$backend' is Berkeley DB based; checking BDB files instead of bayes_toks/bayes_seen"
      local bdb_file
      for bdb_file in vars.db tokens.db atime.db seen.db; do
        if [[ -s "$host_state/$bdb_file" ]]; then
          pass "production BDB Bayes file $bdb_file exists and is nonempty"
        else
          fail "production BDB Bayes file $bdb_file missing or empty under $host_state"
        fi
      done
      ;;
    *SQL*|*MySQL*|*PgSQL*|*SQLite*|*Redis*)
      info "configured Bayes backend '$backend' is not file based; skipping bayes_toks/bayes_seen file assertions"
      if command -v docker >/dev/null 2>&1; then
        local prod_dump="" prod_ntokens=""
        if prod_dump="$(sa_exec /usr/bin/sa-learn --dump magic --dbpath "$state_dir_in_container/.spamassassin/bayes" 2>&1)"; then
          prod_ntokens="$(dump_magic_counter "$prod_dump" ntokens)"
          if [[ "$prod_ntokens" =~ ^[0-9]+$ ]]; then
            pass "production Bayes database answers --dump magic with ntokens=$prod_ntokens ($backend backend)"
          else
            fail "production --dump magic output has no parseable ntokens counter"
          fi
        else
          fail "production sa-learn --dump magic failed ($backend backend): $prod_dump"
        fi
      fi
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
      if command -v docker >/dev/null 2>&1; then
        local prod_dump="" prod_ntokens=""
        if prod_dump="$(sa_exec /usr/bin/sa-learn --dump magic --dbpath "$state_dir_in_container/.spamassassin/bayes" 2>&1)"; then
          prod_ntokens="$(dump_magic_counter "$prod_dump" ntokens)"
          if [[ "$prod_ntokens" =~ ^[0-9]+$ ]]; then
            pass "production Bayes database answers --dump magic with ntokens=$prod_ntokens ($backend backend)"
          else
            fail "production --dump magic output has no parseable ntokens counter"
          fi
        else
          fail "production sa-learn --dump magic failed ($backend backend): $prod_dump"
        fi
      fi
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
  if [[ -z "$refusal" ]]; then
    local host_cf="$SPAM_ETC_HOST_DIR/local.cf" host_module=""
    if [[ -e "$host_cf" || -L "$host_cf" ]]; then
      # Host local.cf exists: it must be readable, and read failures
      # propagate as a refusal -- never masked into an empty module
      # (which would silently skip the cross-check).
      if ! host_module="$(bayes_host_module)"; then
        refusal="host Bayes configuration $host_cf exists but could not be read"
      elif [[ -n "$host_module" && "$host_module" != "$backend" ]]; then
        refusal="host and container bayes_store_module disagree (host='$host_module' container='$backend')"
      fi
    else
      # Explicitly supported separate case: no host local.cf on the
      # mount source. The container-effective configuration (already
      # fully read above) is authoritative and there is nothing to
      # cross-check against.
      info "no host local.cf at $host_cf; using container-effective Bayes configuration alone"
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

send_e2e_message() {
  # kind token -- submit one test message via local SMTP. The spam kind
  # carries the standard GTUBE test string so production spamd (via the
  # Postfix content filter) scores it as spam; this script never adds
  # X-Spam headers itself.
  local kind="$1" token="$2" port="${SPAM_TEST_SMTP_PORT:-25}"
  python3 - "$kind" "$E2E_TEST_RECIPIENT" "$E2E_TEST_DOMAIN" "$token" "$port" <<'PY'
import smtplib
import sys

kind, recipient, domain, token, port = sys.argv[1:6]
if kind == "spam":
    subject = f"spam pipeline end-to-end gtube test {token}"
    body = (
        "XJS*C4-04-28*Y(5234)21384*3*U*0*H*1*S*\n"
        f"This GTUBE message ({token}) must be scored as spam and filed\n"
        "into the Spam folder by Sieve.\n"
    )
else:
    subject = f"spam pipeline end-to-end test {token}"
    body = (
        "Hello, this is a clean end-to-end delivery test message from the\n"
        "spam pipeline test entrypoint. It should be delivered to Inbox.\n"
    )
message = (
    f"From: spamtest-sender@{domain}\r\n"
    f"To: {recipient}\r\n"
    f"Subject: {subject}\r\n"
    f"Message-ID: <{token}@{domain}>\r\n"
    f"X-Spam-Pipeline-Test: {token}\r\n"
    "\r\n"
    + body.replace("\n", "\r\n")
)
try:
    with smtplib.SMTP("127.0.0.1", int(port), timeout=15) as smtp:
        smtp.sendmail(f"spamtest-sender@{domain}", [recipient], message)
except Exception as exc:  # connection refused, SMTP errors, timeouts, ...
    print(f"SMTP submission error: {exc}", file=sys.stderr)
    sys.exit(1)
PY
}

wait_for_delivery() {
  # token -- print the delivered file path (under the test Maildir) or
  # nothing on timeout. Read-only polling of the test recipient only.
  local token="$1" delivered="" tries=0
  while [[ $tries -lt 15 ]]; do
    delivered="$(grep -rl --fixed-strings -- "$token" \
      "$E2E_TEST_MAILDIR/new" "$E2E_TEST_MAILDIR/cur" \
      "$E2E_TEST_MAILDIR/.Spam/new" "$E2E_TEST_MAILDIR/.Spam/cur" \
      2>/dev/null | head -1 || true)"
    [[ -n "$delivered" ]] && break
    tries=$((tries + 1))
    sleep 2
  done
  printf '%s' "$delivered"
}

check_e2e_delivery() {
  if [[ "${SPAM_TEST_E2E:-0}" != "1" ]]; then
    info "end-to-end delivery test skipped (set SPAM_TEST_E2E=1 and SPAM_TEST_RECIPIENT=spamtest@<domain> to opt in)"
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

  # Dedicated-recipient guard (strict, explicit confirmation required):
  # an operator allowlist is mandatory -- either the recipient must
  # exactly match SPAM_TEST_ALLOWED_RECIPIENT, or the localpart must be
  # exactly "spamtest" AND the domain must exactly match
  # SPAM_TEST_ALLOWED_DOMAIN. "spamtest@<any-domain>" without an
  # allowlist is refused, as are lookalikes such as "notspamtest".
  # This is the operator's explicit confirmation that the mailbox is a
  # dedicated test mailbox, not a real user's.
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
  # (via symlinks) anywhere else is refused.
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
    fail "python3 not found; cannot submit the end-to-end test messages"
    return 0
  fi

  local run_token="spam-pipeline-test-$(date +%s)-$$"
  E2E_TEST_MAILDIR="$maildir"
  E2E_TEST_MAILDIR_REAL="$candidate_real"
  E2E_TEST_TOKEN="$run_token"
  E2E_TEST_RECIPIENT="$recipient"
  E2E_TEST_DOMAIN="$domain_lc"
  local port="${SPAM_TEST_SMTP_PORT:-25}"

  # --- Ordinary message: must arrive in Inbox with no YES spam flag. ---
  local ham_token="$run_token-ham" delivered=""
  info "submitting clean test message SMTP 127.0.0.1:$port -> $recipient (token $ham_token)"
  if send_e2e_message ham "$ham_token"; then
    pass "clean test message accepted by local SMTP"
    delivered="$(wait_for_delivery "$ham_token")"
    if [[ -z "$delivered" ]]; then
      fail "clean test message not delivered to $maildir within ~30s"
    else
      pass "clean test message delivered: $delivered"
      case "$delivered" in
        *"/.Spam/"*) fail "clean test message was filed into the Spam folder by Sieve (expected Inbox)" ;;
        *) pass "clean test message delivered to Inbox (outside the Spam folder)" ;;
      esac
      if grep -q '^X-Spam-Flag: YES' "$delivered" 2>/dev/null; then
        fail "clean test message carries an X-Spam-Flag: YES header"
      else
        pass "clean test message has no X-Spam-Flag: YES header"
      fi
    fi
  else
    fail "SMTP submission of the clean test message failed"
  fi

  # --- GTUBE spam message: must arrive in Spam with spam headers. ---
  local spam_token="$run_token-spam" spam_delivered=""
  info "submitting GTUBE test message SMTP 127.0.0.1:$port -> $recipient (token $spam_token)"
  if send_e2e_message spam "$spam_token"; then
    pass "GTUBE test message accepted by local SMTP"
    spam_delivered="$(wait_for_delivery "$spam_token")"
    if [[ -z "$spam_delivered" ]]; then
      fail "GTUBE test message not delivered to $maildir within ~30s"
    else
      pass "GTUBE test message delivered: $spam_delivered"
      case "$spam_delivered" in
        *"/.Spam/"*) pass "GTUBE spam message delivered to the Spam folder" ;;
        *) fail "GTUBE spam message was NOT filed into the Spam folder (delivered: $spam_delivered)" ;;
      esac
      if grep -q '^X-Spam-Flag: YES' "$spam_delivered" 2>/dev/null; then
        pass "GTUBE message carries X-Spam-Flag: YES"
      else
        fail "GTUBE message has no X-Spam-Flag: YES header"
      fi
      if grep -q '^X-Spam-Status:' "$spam_delivered" 2>/dev/null; then
        pass "GTUBE message carries an X-Spam-Status header"
      else
        fail "GTUBE message has no X-Spam-Status header"
      fi
      if grep -qF "X-Spam-Pipeline-Test: $spam_token" "$spam_delivered" 2>/dev/null; then
        pass "GTUBE message retains the per-run test token header"
      else
        fail "GTUBE message lost the per-run test token header"
      fi
    fi
  else
    fail "SMTP submission of the GTUBE test message failed"
  fi

  # Remove only this run's files (both cases share the run token).
  # e2e_cleanup verifies removal, records failures via fail(), clears
  # E2E_TEST_* only on verified success, and retains state for the
  # EXIT-trap retry otherwise.
  e2e_cleanup || true
}

run_live() {
  SPAM_CONTAINER="${SPAMASSASSIN_CONTAINER:-spamassassin}"
  POSTFIX_DIR="${POSTFIX_DIR:-/etc/postfix}"
  DOVECOT_CONF="${DOVECOT_CONF:-/etc/dovecot/dovecot.conf}"
  DOVECOT_SIEVE="${DOVECOT_SIEVE:-/etc/dovecot/sieve/global.sieve}"
  BAYES_HOST_DIR="${BAYES_HOST_DIR:-/docker/spamassassin-bayes}"
  DCC_HOST_DIR="${DCC_HOST_DIR:-/docker/spamassassin-dcc}"
  SPAM_ETC_HOST_DIR="${SPAM_ETC_HOST_DIR:-/docker/spamassassin}"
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

  # Final cleanup sweep before summarising, so retained opt-in state is
  # retried and counted in the result below. Failures have already been
  # recorded by fail() inside the cleanup helpers.
  live_optin_cleanup || true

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
