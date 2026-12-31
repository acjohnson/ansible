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
#       Send one clean and one GTUBE test message to a dedicated test
#       recipient (the localpart must contain "spamtest", its Maildir must
#       already exist and canonically resolve under the vmail root),
#       verify Inbox delivery for the clean message and Spam-folder
#       delivery with spam headers for the GTUBE message, then remove
#       only the delivered files carrying this run's unique token.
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
  for counter in nspam nham ntokens; do echo 0 >"$fixture/stubstate/$counter"; done
  printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/cdcc"
  printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/dccproc"
  chmod +x "$fixture/bin/cdcc" "$fixture/bin/dccproc"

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
backend_is_sql() {
  grep -qE '^bayes_store_module[[:space:]].*SQL' "$LIVE_FIXTURE_ETC_SPAM/local.cf" 2>/dev/null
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
            printf 'Bayes magic:\nversion 3\nnspam %s\nnham %s\nntokens %s\n' \
              "$(cat "$LIVE_STUB_STATE/nspam")" \
              "$(cat "$LIVE_STUB_STATE/nham")" \
              "$(cat "$LIVE_STUB_STATE/ntokens")" ;;
        esac
        case " $* " in
          *" --sync"*)
            if [[ -n "$dbpath" ]]; then
              mapped="$(map_path "$dbpath")"
              mkdir -p "$(dirname "$mapped")"
              if ! backend_is_sql; then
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
          *bayes_store_module*)
            sed -n 's/^bayes_store_module[[:space:]]*\([^[:space:]#]*\).*/\1/p' \
              "$LIVE_FIXTURE_ETC_SPAM/local.cf" | head -1 ;;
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
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_RECIPIENT=alice@example.com 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q "localpart must contain 'spamtest'" <<<"$live_out"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_E2E=1 SPAM_TEST_RECIPIENT=spamtest@missing.org 2>&1)" || live_rc=$?
  [[ $live_rc -ne 0 ]]
  grep -q 'does not exist (refusing to create it' <<<"$live_out"

  # Isolated Bayes success: dump-magic counters asserted, directory removed.
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  if [[ $live_rc -ne 0 ]]; then
    echo "fixture isolated Bayes run failed:" >&2
    printf '%s\n' "$live_out" >&2
    exit 1
  fi
  grep -q 'isolated Bayes counters after learning: nspam=1 nham=1' <<<"$live_out"
  grep -q 'isolated Bayes test directory removed' <<<"$live_out"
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

  # SQL backend variant: file assertions are skipped in favour of
  # backend-aware dump-magic verification, for both production and the
  # isolated test database.
  printf 'bayes_store_module Mail::SpamAssassin::BayesStore::SQL\n' \
    >>"$fixture/etc-spamassassin/local.cf"
  live_rc=0
  live_out="$(run_live_fixture SPAM_TEST_BAYES=1 2>&1)" || live_rc=$?
  if [[ $live_rc -ne 0 ]]; then
    echo "fixture SQL-backend run failed:" >&2
    printf '%s\n' "$live_out" >&2
    exit 1
  fi
  grep -q 'is not DBM-file based; skipping bayes_toks/bayes_seen file assertions' <<<"$live_out"
  grep -q 'answers --dump magic with an ntokens counter' <<<"$live_out"
  grep -q 'isolated Bayes counters after learning' <<<"$live_out"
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
assert 'resolve_path' in script, 'Maildir containment resolution missing'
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

# Resolve a path's canonical location (symlinks resolved) for containment
# checks. Falls back to readlink -f, then the literal path.
resolve_path() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null && return 0
  fi
  readlink -f -- "$1" 2>/dev/null || printf '%s\n' "$1"
}

# Print the configured Bayes store module, or nothing when SpamAssassin's
# default (DBM file backend) is in effect. Callers must not assume the DBM
# bayes_toks/bayes_seen files exist for SQL-style backends; use this to
# decide which assertions apply and let --dump magic counters be the
# backend-independent verification.
bayes_backend_module() {
  if [[ -r "$SPAM_ETC_HOST_DIR/local.cf" ]]; then
    sed -n 's/^bayes_store_module[[:space:]]*\([^[:space:]#]*\).*/\1/p' \
      "$SPAM_ETC_HOST_DIR/local.cf" | head -1
    return 0
  fi
  if command -v docker >/dev/null 2>&1; then
    sa_exec sh -c 'sed -n "s/^bayes_store_module[[:space:]]*\([^[:space:]#]*\).*/\1/p" /etc/spamassassin/local.cf 2>/dev/null | head -1' 2>/dev/null || true
  fi
}

# Remove ONLY this run's end-to-end test deliveries: regular, non-symlink
# files strictly under the dedicated test recipient's canonical Maildir
# that carry this run's unique token. Runs from the EXIT trap as well as
# explicitly, so an interrupted test still cleans up its own files and
# never touches real mail (which cannot carry the per-run token).
E2E_TEST_MAILDIR=""
E2E_TEST_TOKEN=""
e2e_cleanup() {
  local md="${E2E_TEST_MAILDIR:-}" tok="${E2E_TEST_TOKEN:-}"
  [[ -n "$md" && -n "$tok" ]] || return 0
  local md_real
  md_real="$(resolve_path "$md")"
  local f f_real removed=0
  while IFS= read -r f; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    f_real="$(resolve_path "$f")"
    case "$f_real" in
      "$md_real"/*)
        if rm -f -- "$f_real"; then removed=$((removed + 1)); fi ;;
      *) info "ignoring token match outside test Maildir: $f_real" ;;
    esac
  done < <(grep -rl --fixed-strings -- "$tok" \
    "$md/new" "$md/cur" "$md/.Spam/new" "$md/.Spam/cur" 2>/dev/null || true)
  [[ "$removed" -gt 0 ]] && info "removed $removed delivered test message file(s) from $md_real"
  return 0
}

# Single EXIT-trap entry point for both opt-in write tests.
live_optin_cleanup() {
  isolated_cleanup
  e2e_cleanup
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
      elif [[ "$(id -u)" -eq 0 ]]; then
        fail "postfix check failed: $postfix_check_out"
      else
        info "postfix check inconclusive as non-root (output: $postfix_check_out)"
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

  # Ownership reconciliation: the authoritative UID/GID is the *container's*
  # debian-spamd account (queried dynamically below). The host bootstrap
  # (roles/spamassassin_docker/tasks/bootstrap.yml) creates a host user
  # debian-spamd with UID 111 / GID 118, but the bind-mounted directories
  # are owned numerically by the container UID (996 in the current image).
  # Those are deliberately different accounts; never conflate them. The
  # SPAM_BAYES_UID/SPAM_BAYES_GID fallback (default 996) is the container
  # UID, used only when the container cannot be queried.
  local container_uid="${SPAM_BAYES_UID:-996}" container_gid="${SPAM_BAYES_GID:-996}"
  if command -v docker >/dev/null 2>&1; then
    container_uid="$(docker exec "$SPAM_CONTAINER" id -u debian-spamd 2>/dev/null || printf '%s' "$container_uid")"
    container_gid="$(docker exec "$SPAM_CONTAINER" id -g debian-spamd 2>/dev/null || printf '%s' "$container_gid")"
  fi
  info "container debian-spamd uid:gid = $container_uid:$container_gid (image account; host bootstrap user is 111:118 and is not used for these directories)"
  if [[ -d "$host_state" ]]; then
    local actual
    actual="$(stat -c '%u:%g:%a' "$host_state" 2>/dev/null || true)"
    if [[ "$actual" == "$container_uid:$container_gid:700" ]]; then
      pass "host Bayes state directory ownership/mode is $container_uid:$container_gid:0700 (container UID)"
    else
      fail "host Bayes state directory stat is '${actual:-?}', expected $container_uid:$container_gid:700"
    fi
  else
    fail "Bayes state directory missing on host: $host_state"
  fi
  if command -v docker >/dev/null 2>&1; then
    local container_actual=""
    container_actual="$(sa_exec stat -c '%u:%g:%a' "$state_dir_in_container/.spamassassin" 2>/dev/null || true)"
    if [[ "$container_actual" == "$container_uid:$container_gid:700" ]]; then
      pass "container-side Bayes state directory ownership/mode matches host ($container_uid:$container_gid:0700)"
    else
      fail "container-side Bayes state directory stat is '${container_actual:-?}', expected $container_uid:$container_gid:700"
    fi
  fi

  # Database verification follows the *configured* Bayes backend rather
  # than assuming DBM files: bayes_toks/bayes_seen assertions apply only
  # to the default DBM backend (or an explicit DBM/DB_File module). For
  # SQL-style backends the read-only --dump magic counter parse below is
  # the verification instead.
  local backend=""
  backend="$(bayes_backend_module || true)"
  case "$backend" in
    *SQL*|*MySQL*|*PgSQL*|*SQLite*)
      info "configured Bayes backend '$backend' is not DBM-file based; skipping bayes_toks/bayes_seen file assertions"
      if command -v docker >/dev/null 2>&1; then
        local prod_dump=""
        if prod_dump="$(sa_exec /usr/bin/sa-learn --dump magic --dbpath "$state_dir_in_container/.spamassassin/bayes" 2>&1)"; then
          if printf '%s\n' "$prod_dump" | grep -Eq 'ntokens[^0-9]*[0-9]+'; then
            pass "production Bayes database answers --dump magic with an ntokens counter ($backend backend)"
          else
            fail "production --dump magic output has no parseable ntokens counter"
          fi
        else
          fail "production sa-learn --dump magic failed ($backend backend): $prod_dump"
        fi
      fi
      ;;
    *)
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
    isolated_cleanup
    ISOLATED_TEST_DIR=""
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
    nspam="$(printf '%s\n' "$dump_out" | sed -n 's/^nspam[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -1)"
    nham="$(printf '%s\n' "$dump_out" | sed -n 's/^nham[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -1)"
    ntokens="$(printf '%s\n' "$dump_out" | sed -n 's/^ntokens[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -1)"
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

  # File assertions are supplementary and backend-dependent: only the
  # default DBM backend (or an explicit DBM module) creates
  # bayes_toks/bayes_seen-style files next to the dbpath.
  local backend=""
  backend="$(bayes_backend_module || true)"
  case "$backend" in
    *SQL*|*MySQL*|*PgSQL*|*SQLite*)
      info "configured Bayes backend '$backend' is not DBM-file based; skipping database file assertions (dump-magic counters above are authoritative)" ;;
    *)
      info "configured Bayes backend: ${backend:-Mail::SpamAssassin::BayesStore::DBM (default)}"
      if sa_exec test -s "${dbpath}_toks" && sa_exec test -s "${dbpath}_seen"; then
        pass "isolated Bayes database files were created and are nonempty (DBM backend)"
      else
        fail "isolated Bayes database files missing or empty (DBM backend)"
      fi
      ;;
  esac

  isolated_cleanup
  ISOLATED_TEST_DIR=""
  info "isolated Bayes test directory removed"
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
  local localpart_lc domain_lc
  localpart_lc="$(printf '%s' "$localpart" | tr '[:upper:]' '[:lower:]')"
  domain_lc="$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')"
  case "$localpart_lc" in
    *spamtest*) ;;
    *) fail "refusing end-to-end test for '$recipient': localpart must contain 'spamtest' (dedicated test recipient only)"; return 0 ;;
  esac

  # Maildir containment: the recipient's Maildir must already exist and
  # must canonically resolve to exactly the expected path under the
  # canonical vmail root. A symlinked or otherwise escaping Maildir is
  # refused, so test cleanup can never wander into production mail.
  local vroot_real maildir="" candidate candidate_real
  vroot_real="$(resolve_path "$VMAIL_ROOT")"
  for candidate in "$VMAIL_ROOT/$domain_lc/$localpart_lc/Maildir" \
      "$VMAIL_ROOT/$localpart_lc/Maildir"; do
    [[ -d "$candidate" ]] || continue
    candidate_real="$(resolve_path "$candidate")"
    case "$candidate_real" in
      "$vroot_real/$domain_lc/$localpart_lc/Maildir" | "$vroot_real/$localpart_lc/Maildir")
        maildir="$candidate" ;;
      *)
        fail "test recipient Maildir resolves outside expected containment: $candidate_real (expected under $vroot_real)"
        return 0 ;;
    esac
    break
  done
  if [[ -z "$maildir" ]]; then
    fail "test recipient Maildir does not exist (refusing to create it or use another mailbox): $VMAIL_ROOT/$domain_lc/$localpart_lc/Maildir"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    fail "python3 not found; cannot submit the end-to-end test messages"
    return 0
  fi

  local run_token="spam-pipeline-test-$(date +%s)-$$"
  E2E_TEST_MAILDIR="$maildir"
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

  # Remove only this run's files (both cases share the run token). The
  # EXIT trap would do this too; doing it here keeps the summary honest.
  e2e_cleanup
  E2E_TEST_TOKEN=""
  E2E_TEST_MAILDIR=""
  info "end-to-end test delivery files removed"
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
  # Opt-in tests clean up after themselves even on failure/interruption.
  trap live_optin_cleanup EXIT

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
