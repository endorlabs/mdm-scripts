#!/bin/bash
# Tests for the agent-governance scripts.
#
#   tests/run-tests.sh                 offline: bootstrap behavior + example sync
#   tests/run-tests.sh --network       also assert the download endpoint's contract
#   tests/run-tests.sh --network-full  also do a real resume + install (~300 MB)
#
# The offline suite is the one to run in CI: it needs no network and finishes in
# seconds. It drives download_endorctl.sh under a throwaway HOME with a stubbed
# curl, so every branch - including ones that only happen on a bad network - is
# reachable without waiting on a ~300 MB transfer.
#
# bash rather than POSIX sh: this runs on a maintainer's machine, not on a
# managed endpoint, so the portability rules the shipped scripts follow (see
# README "Prerequisites") do not apply here. The scripts under test are still
# checked with sh -n and dash -n.
set -u
unset CLAUDE_CODE_ENTRYPOINT   # the cowork hooks stand down on it; entry_hook sets it per case

AG=$(cd "$(dirname "$0")/.." && pwd)
BOOT="$AG/scripts/download_endorctl.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/agov-tests.XXXXXX")
STUB="$WORK/stub"
trap 'rm -rf "$WORK"' EXIT

want_network=0; want_full=0
for a in "$@"; do
  case "$a" in
    --network)      want_network=1 ;;
    --network-full) want_network=1; want_full=1 ;;
    -h|--help)      sed -n '2,7p' "$0"; exit 0 ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }
sec() { printf '\n\033[1m== %s\033[0m\n' "$1"; }

# --- fixtures ---------------------------------------------------------------
# Stand-in "endorctl" binaries that answer --version the way the real one does.
mkdir -p "$STUB"
mkfake() { printf '#!/bin/sh\necho "endorctl version %s"\n' "$1" > "$2"; chmod +x "$2"; }
mkfake v1.7.1085 "$WORK/new-bin"; NEWSHA=$(shasum -a 256 "$WORK/new-bin" | awk '{print $1}')
mkfake v1.7.1000 "$WORK/old-bin"

# Stub curl. Reproduces the endpoint's actual range behavior, which the resume
# logic depends on: a closed range (bytes=A-B) is honored with a 206, but an
# open-ended one (bytes=A-) is answered with the whole body - which is why
# `curl -C -` cannot be used here. Body goes to stdout; the caller appends.
cat > "$STUB/curl" <<'STUBEOF'
#!/bin/bash
echo "curl $*" >> "$CURL_LOG"
url=""; head=0; cont=0; range=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -r) range="$2"; shift 2 ;;
    -C) cont=1; shift 2 ;;
    --connect-timeout|--max-time|--speed-limit|--speed-time) shift 2 ;;
    -*I|-I) head=1; shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  */meta/version)
    [ "${STUB_META_FAIL:-}" = 1 ] && exit 7
    printf '{"ClientVersion":"%s","ClientChecksums":{"ARCH_TYPE_MACOS_ARM64":"%s","ARCH_TYPE_MACOS_AMD64":"%s","ARCH_TYPE_LINUX_ARM64":"%s","ARCH_TYPE_LINUX_AMD64":"%s"}}\n' \
      "$STUB_LATEST" "$STUB_SHA" "$STUB_SHA" "$STUB_SHA" "$STUB_SHA"
    ;;
  */download/latest/*)
    total=$(wc -c < "$STUB_DL_BODY" | tr -d ' ')
    if [ "$head" = 1 ]; then printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\n\r\n' "$total"; exit 0; fi
    [ "${STUB_DL_FAIL:-}" = 1 ] && exit 28
    [ -n "${STUB_DL_SLEEP:-}" ] && sleep "$STUB_DL_SLEEP"
    [ "$cont" = 1 ] && exit 33          # open-ended range: what -C - sends, unusable here
    if [ -n "$range" ]; then
      start=${range%-*}; end=${range#*-}
      if [ -z "$end" ]; then cat "$STUB_DL_BODY"
      else dd if="$STUB_DL_BODY" bs=1 skip="$start" count=$((end - start + 1)) 2>/dev/null; fi
    else
      cat "$STUB_DL_BODY"
    fi
    ;;
esac
exit 0
STUBEOF
chmod +x "$STUB/curl"

# Compose bootstrap + audit exactly as render.sh does, then run it.
run() {
  CURL_LOG="$H/curl.log"; export CURL_LOG
  : > "$CURL_LOG"
  { cat "$BOOT"; echo 'echo AUDIT-RAN'; } > "$H/composed.sh"
  ( export HOME="$H" PATH="$STUB:$PATH"; /bin/sh "$H/composed.sh" ) 2>"$H/stderr"
}
newhome() {
  H=$(mktemp -d "$WORK/home.XXXXXX")
  export STUB_LATEST=v1.7.1085 STUB_SHA="$NEWSHA" STUB_DL_BODY="$WORK/new-bin"
  unset STUB_META_FAIL STUB_DL_FAIL STUB_DL_SLEEP
}
settle() { for _ in $(seq 1 60); do [ -d "$H/.endorctl/.update.lock" ] || break; sleep 0.2; done; sleep 0.4; }
have()   { [ -e "$1" ] && echo yes || echo no; }
# A `case` inside $(...) confuses bash's parser, so wrap it.
isnum()  { case "${1:-}" in ''|*[!0-9]*) echo no ;; *) echo yes ;; esac; }
ver()    { "$H/.endorctl/endorctl" --version 2>/dev/null; }
calls()  { c=$(grep -c "$1" "$H/curl.log" 2>/dev/null); echo "${c:-0}"; }
# Body GETs only - the length probe uses -I against the same URL.
gets()   { c=$(grep 'download/latest' "$H/curl.log" 2>/dev/null | grep -vc 'fsSLI'); echo "${c:-0}"; }

sec "syntax"
for s in sh bash dash; do
  command -v "$s" >/dev/null || { echo "  (no $s, skipped)"; continue; }
  for f in "$BOOT" "$AG/scripts/render.sh" "$AG/scripts/render-plist.sh" "$AG/scripts/runner.sh" \
           "$AG/plugins/claude-cowork/scripts/endor-hook.sh"; do
    if $s -n "$f" 2>/dev/null; then ok "$s -n $(basename "$f")"; else bad "$s -n $(basename "$f")"; fi
  done
done

sec "cold machine: no binary, so the session is not audited and the install is backgrounded"
newhome
out=$(run)
chk "audit did not run this session" "$(echo "$out" | grep -c AUDIT-RAN)" "0"
chk "hook returned before the binary existed" "$(have "$H/.endorctl/endorctl")" "no"
settle
chk "background job installed it" "$(ver)" "endorctl version v1.7.1085"
chk "check stamp written" "$(have "$H/.endorctl/.update-check")" "yes"
chk "lock released" "$(have "$H/.endorctl/.update.lock")" "no"
chk "partial cleaned up" "$(have "$H/.endorctl/.endorctl.part")" "no"
chk "digest pin cleaned up" "$(have "$H/.endorctl/.endorctl.sha")" "no"

sec "warm machine: a fresh stamp means no network at all"
out=$(run); settle
chk "audit ran" "$(echo "$out" | grep -c AUDIT-RAN)" "1"
chk "zero curl invocations" "$(wc -l < "$H/curl.log" | tr -d ' ')" "0"

sec "stamp expired but already current: metadata only"
touch -t 202001010000 "$H/.endorctl/.update-check"
out=$(run); settle
chk "audit ran" "$(echo "$out" | grep -c AUDIT-RAN)" "1"
chk "metadata fetched once" "$(calls meta/version)" "1"
chk "no download" "$(gets)" "0"
chk "stamp refreshed" "$(find "$H/.endorctl/.update-check" -mmin +1 | wc -l | tr -d ' ')" "0"

sec "update available: the session audits now, the upgrade lands after"
cp "$WORK/old-bin" "$H/.endorctl/endorctl"
touch -t 202001010000 "$H/.endorctl/.update-check"
out=$(run)
chk "audit ran without waiting" "$(echo "$out" | grep -c AUDIT-RAN)" "1"
chk "old binary still in place when the hook returned" "$(ver)" "endorctl version v1.7.1000"
settle
chk "upgraded in the background" "$(ver)" "endorctl version v1.7.1085"

sec "ENDORCTL_SKIP_UPDATE: no check even with an expired stamp"
cp "$WORK/old-bin" "$H/.endorctl/endorctl"
touch -t 202001010000 "$H/.endorctl/.update-check"
out=$(ENDORCTL_SKIP_UPDATE=1 run); settle
chk "audit ran" "$(echo "$out" | grep -c AUDIT-RAN)" "1"
chk "zero curl invocations" "$(wc -l < "$H/curl.log" | tr -d ' ')" "0"
chk "binary untouched" "$(ver)" "endorctl version v1.7.1000"

sec "custom TTL is honored"
newhome
mkdir -p "$H/.endorctl"; cp "$WORK/old-bin" "$H/.endorctl/endorctl"
touch -t 202001010000 "$H/.endorctl/.update-check"
( export ENDORCTL_UPDATE_TTL_MINUTES=999999999; run >/dev/null ); settle
chk "a TTL longer than the stamp's age suppresses the check" "$(wc -l < "$H/curl.log" | tr -d ' ')" "0"
run >/dev/null; settle
chk "the default TTL does not" "$(calls meta/version)" "1"

sec "digest mismatch: nothing is installed"
newhome
export STUB_DL_BODY="$WORK/old-bin"        # body that does not match the advertised digest
run; settle
chk "binary not installed" "$(have "$H/.endorctl/endorctl")" "no"
chk "bad partial discarded" "$(have "$H/.endorctl/.endorctl.part")" "no"
chk "stamp not written, so the next session retries" "$(have "$H/.endorctl/.update-check")" "no"
chk "lock released" "$(have "$H/.endorctl/.update.lock")" "no"

sec "complete partial from a killed run installs without refetching"
newhome
mkdir -p "$H/.endorctl"
cp "$WORK/new-bin" "$H/.endorctl/.endorctl.part"
printf '%s\n' "$NEWSHA" > "$H/.endorctl/.endorctl.sha"
run; settle
chk "installed" "$(ver)" "endorctl version v1.7.1085"
chk "no download issued" "$(gets)" "0"

sec "short partial is resumed with a closed range, not restarted"
newhome
mkdir -p "$H/.endorctl"
head -c 20 "$WORK/new-bin" > "$H/.endorctl/.endorctl.part"
printf '%s\n' "$NEWSHA" > "$H/.endorctl/.endorctl.sha"
run; settle
chk "one GET" "$(gets)" "1"
chk "it carried a closed range starting at the partial's length" "$(calls ' -r 20-')" "1"
chk "assembled binary is correct" "$(ver)" "endorctl version v1.7.1085"

sec "digest moved while the partial sat on disk: start over"
newhome
mkdir -p "$H/.endorctl"
cp "$WORK/old-bin" "$H/.endorctl/.endorctl.part"
printf '%s\n' "0000000000000000000000000000000000000000000000000000000000000000" > "$H/.endorctl/.endorctl.sha"
run; settle
chk "refetched from scratch" "$(gets)" "1"
chk "correct binary installed" "$(ver)" "endorctl version v1.7.1085"

sec "full-length corrupt partial self-heals instead of wedging"
# Regression: a full-length partial that fails its digest (two racing downloaders
# can produce one) would otherwise re-request a range past the end every session,
# fail, keep the partial, and never install.
newhome
mkdir -p "$H/.endorctl"
tr 'a-z' 'A-Z' < "$WORK/new-bin" > "$H/.endorctl/.endorctl.part"
printf '%s\n' "$NEWSHA" > "$H/.endorctl/.endorctl.sha"
chk "fixture is exactly full length" \
  "$(wc -c < "$H/.endorctl/.endorctl.part" | tr -d ' ')" "$(wc -c < "$WORK/new-bin" | tr -d ' ')"
run; settle
chk "recovered and installed" "$(ver)" "endorctl version v1.7.1085"
chk "lock released" "$(have "$H/.endorctl/.update.lock")" "no"

sec "metadata unreachable: the session still audits, nothing is installed"
newhome
mkdir -p "$H/.endorctl"; cp "$WORK/old-bin" "$H/.endorctl/endorctl"
export STUB_META_FAIL=1
out=$(run); settle
chk "audit ran" "$(echo "$out" | grep -c AUDIT-RAN)" "1"
chk "binary untouched" "$(ver)" "endorctl version v1.7.1000"
chk "stamp not written, so the next session retries" "$(have "$H/.endorctl/.update-check")" "no"

sec "a live lock makes a concurrent session stand down"
newhome
mkdir -p "$H/.endorctl/.update.lock"; echo 99999 > "$H/.endorctl/.update.lock/owner"
run; settle
chk "stood down without touching the network" "$(wc -l < "$H/curl.log" | tr -d ' ')" "0"
chk "the other session's lock survived" "$(have "$H/.endorctl/.update.lock")" "yes"

sec "a slow download does not block the hook"
newhome
export STUB_DL_SLEEP=6
s=$(date +%s); run >/dev/null; e=$(date +%s)
chk "hook returned immediately" "$([ $((e-s)) -le 2 ] && echo fast || echo "blocked $((e-s))s")" "fast"
settle
chk "binary arrived afterwards" "$(have "$H/.endorctl/endorctl")" "yes"

sec "SIGTERM mid-download drains cleanly and the next session finishes"
# A trap does not fire until the running command returns, so a signalled job
# holds its lock until curl drains - correct, curl still owns the partial. What
# matters is that it then cleans up and leaves resumable state behind.
newhome
export STUB_DL_SLEEP=5
run >/dev/null
sleep 1
pid=$(pgrep -f "$H/composed.sh" | head -1)
chk "background job is running" "$([ -n "$pid" ] && echo yes || echo no)" "yes"
chk "lock held while downloading" "$(have "$H/.endorctl/.update.lock")" "yes"
[ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null
for _ in $(seq 1 40); do [ -d "$H/.endorctl/.update.lock" ] || break; sleep 0.5; done
chk "lock released once curl drained" "$(have "$H/.endorctl/.update.lock")" "no"
chk "install aborted by the signal" "$(have "$H/.endorctl/endorctl")" "no"
chk "digest pin kept" "$(have "$H/.endorctl/.endorctl.sha")" "yes"
chk "downloaded bytes kept" "$(have "$H/.endorctl/.endorctl.part")" "yes"
unset STUB_DL_SLEEP
run >/dev/null; settle
chk "next session completes the install" "$(ver)" "endorctl version v1.7.1085"
chk "without re-downloading" "$(gets)" "0"

# --- download host ----------------------------------------------------------
# The stub curl answers any host; its log shows which one was asked.
installed() { for _ in $(seq 1 50); do [ -x "$H/.endorctl/endorctl" ] && break; sleep 0.2; done; settle; }
hosts() { sed -n 's|.*https://\([^/ ]*\)/.*|\1|p' "$H/curl.log" | sort -u | tr '\n' ' '; }
sec "endorctl is downloaded from the tenant's API host"
newhome; run >/dev/null; installed
chk "no API URL in the environment: production" "$(hosts)" "api.endorlabs.com "
newhome; ( export AGENT_HOOK_ENDOR_API=https://api.eu.endorlabs.com; run >/dev/null ); installed
chk "Claude's AGENT_HOOK_ENDOR_API is used for the digest and the binary" "$(hosts)" "api.eu.endorlabs.com "
chk "and the install completes from that host" "$(ver)" "endorctl version v1.7.1085"
newhome; ( export AGENT_HOOK_ENDOR_API=https://api.eu.endorlabs.com/; run >/dev/null ); installed
chk "a trailing slash on the URL is tolerated" \
  "$(grep -c 'https://api.eu.endorlabs.com/meta/version' "$H/curl.log")" "1"
newhome; ( export ENDORCTL_DOWNLOAD_API=https://api.example.test AGENT_HOOK_ENDOR_API=https://api.eu.endorlabs.com; run >/dev/null ); installed
chk "ENDORCTL_DOWNLOAD_API (what render.sh inlines) wins" "$(hosts)" "api.example.test "
newhome; ( export AGENT_HOOK_ENDOR_API=http://api.example.test; run >/dev/null ); installed
chk "a URL that is not https falls back to production" "$(hosts)" "api.endorlabs.com "

sec "render.sh hands a non-default API URL to the bootstrap"
rr() { "$AG/scripts/render.sh" --api-key k --api-secret s --namespace ns -o - "$@" 2>/dev/null; }
EU="https://api.eu.endorlabs.com"
for a in cursor codex copilot; do
  # Cursor's file writes "/" as "\/" (see js_cursor), so undo that before matching.
  chk "$a: --api-url is written in front of the bootstrap" \
    "$(rr --agent $a --api-url $EU | sed 's:\\/:/:g' | grep -c "ENDORCTL_DOWNLOAD_API='$EU'")" "1"
  # The bootstrap itself reads ${ENDORCTL_DOWNLOAD_API:-...}; only an assignment counts.
  chk "$a: the default URL adds nothing" "$(rr --agent $a | grep -c 'ENDORCTL_DOWNLOAD_API=')" "0"
done
chk "claude: nothing is inlined, the env block already carries the URL" \
  "$(rr --agent claude --api-url $EU | grep -c 'ENDORCTL_DOWNLOAD_API=')" "0"
chk "claude: the env block carries it" \
  "$(rr --agent claude --api-url $EU | grep -c "\"AGENT_HOOK_ENDOR_API\": \"$EU\"")" "1"
# End to end: the URL survives the JSON escaping and reaches curl.
if command -v python3 >/dev/null 2>&1; then
  newhome
  rr --agent copilot --api-url $EU | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["hooks"]["SessionStart"][0]["command"])' > "$H/session.cmd"
  ( export HOME="$H" PATH="$STUB:$PATH" CURL_LOG="$H/curl.log"; : > "$CURL_LOG"; /bin/sh -c "$(cat "$H/session.cmd")" </dev/null >/dev/null 2>&1 )
  installed
  chk "a rendered Copilot session hook downloads from --api-url" "$(hosts)" "api.eu.endorlabs.com "
fi

# --- examples ---------------------------------------------------------------
# The checked-in examples/ are generated output. Any change to a script must be
# reflected there, or the samples in the README silently drift from reality.
sec "checked-in examples are in sync with the scripts"
GEN="$WORK/gen"; mkdir -p "$GEN"/cursor "$GEN"/claude "$GEN"/codex "$GEN"/copilot
K=PEPE; S=PAPA; NS=spiderman     # demo credentials the samples were built with
r() { "$AG/scripts/render.sh" --api-key $K --api-secret $S --namespace $NS "$@"; }
{
  r --agent cursor -o "$GEN/cursor/hooks.json"
  r --agent claude -o "$GEN/claude/settings.json"
  r --agent codex  -o "$GEN/codex/requirements.toml"
  r --agent cursor --target-os windows -o "$GEN/cursor/hooks.windows.json"
  r --agent claude --target-os windows -o "$GEN/claude/settings.windows.json"
  r --agent codex  --target-os windows -o "$GEN/codex/requirements.windows.toml"
  r --agent copilot -o "$GEN/copilot/policy.json"
  r --agent copilot --target-os windows -o "$GEN/copilot/policy.windows.json"
  r --agent claude-cowork -o "$GEN/claude-cowork"     # the plugin, as a directory
} >/dev/null 2>&1
if command -v plutil >/dev/null 2>&1; then
  # Placeholder UUIDs, so a regenerated profile stays byte-identical.
  r --agent claude -o - 2>/dev/null | "$AG/scripts/render-plist.sh" \
    --identifier com.endorlabs.ai-governance.claudecode --organization "Endor Labs" \
    --name "Claude Code - Endor AI Governance" \
    --profile-uuid 00000000-0000-0000-0000-AAAAAAAAAAAA \
    --content-uuid 00000000-0000-0000-0000-BBBBBBBBBBBB \
    -o "$GEN/claude/com.anthropic.claudecode.mobileconfig" 2>/dev/null
  r --agent codex -o - 2>/dev/null | "$AG/scripts/render-plist.sh" --style mcx \
    --identifier com.endorlabs.ai-governance.codex --organization "Endor Labs" \
    --name "Codex - Endor AI Governance" \
    --profile-uuid 00000000-0000-0000-0000-CCCCCCCCCCCC \
    --content-uuid 00000000-0000-0000-0000-DDDDDDDDDDDD \
    -o "$GEN/codex/com.openai.codex.mobileconfig" 2>/dev/null
fi
for rel in cursor/hooks.json cursor/hooks.windows.json \
           claude/settings.json claude/settings.windows.json \
           claude/com.anthropic.claudecode.mobileconfig \
           codex/requirements.toml codex/requirements.windows.toml \
           codex/com.openai.codex.mobileconfig \
           copilot/policy.json copilot/policy.windows.json \
           claude-cowork/.claude-plugin/plugin.json claude-cowork/hooks/hooks.json \
           claude-cowork/scripts/endor-hook.sh claude-cowork/scripts/bootstrap.sh \
           claude-cowork/endor.env; do
  if [ ! -f "$GEN/$rel" ]; then echo "  (skipped $rel, needs plutil)"; continue; fi
  if cmp -s "$GEN/$rel" "$AG/examples/$rel"; then ok "examples/$rel"
  else bad "examples/$rel is stale - regenerate it (see README \"Examples\")"; fi
done
# Catches a stray file in the example, which the per-file comparison would miss.
files_in() { (cd "$1" && find . -type f | sort); }
chk "examples/claude-cowork holds exactly the files the build writes" \
  "$(files_in "$AG/examples/claude-cowork")" "$(files_in "$GEN/claude-cowork")"

# The Cursor CLI reads hooks.json as JSONC and removes comments with a regex before
# parsing, inside strings too. One bare "//" in a command breaks the parse, and the
# CLI then runs no hooks from the file.
sec "the Cursor CLI can parse the rendered hooks.json"
if command -v python3 >/dev/null 2>&1; then
  # The values put both comment forms into the POSIX commands. "???" becomes "/" in
  # the Windows base64, which the demo credentials never produce.
  for os in macos linux windows; do
    f="$GEN/cursor/cli.$os.json"
    "$AG/scripts/render.sh" --agent cursor --target-os "$os" --api-key 'k//k' \
      --api-secret '???' --namespace 'a/*b*/c' -o "$f" >/dev/null 2>&1
    if why=$(python3 - "$f" "$os" 2>&1 <<'PY'
import base64, json, re, sys
raw = open(sys.argv[1]).read()
doc = json.loads(raw)
# What cursor-agent's parseJSONC does before JSON.parse.
cli = re.sub(r'/\*[\s\S]*?\*/', '', re.sub(r'//.*$', '', raw, flags=re.M))
try: seen = json.loads(cli)
except ValueError as e: sys.exit(f'the CLI cannot parse the file ({e})')
if seen != doc: sys.exit('the CLI reads a different document')
# The parse above only covers these inputs. No bare "/" covers every input.
if '/' in re.sub(r'\\.', '', raw): sys.exit('a bare "/" is left in the file')
if '\\/' not in raw: sys.exit('the file has no "/" at all, so nothing was tested')
for ev, hooks in doc['hooks'].items():
    cmd = hooks[0]['command']
    if sys.argv[2] == 'windows':
        cmd = base64.b64decode(cmd.split()[-1]).decode('utf-16-le')
    if 'https://' not in cmd: sys.exit(f'{ev}: the command lost its https:// URL')
PY
    ); then ok "cursor $os: parses to the same commands, no bare slash"
    else bad "cursor $os: $why"; fi
  done
else
  echo "  (skipped, needs python3)"
fi

sec "every embedded hook command is valid shell after JSON/TOML escaping"
if command -v python3 >/dev/null 2>&1; then
  python3 - "$AG" "$WORK" <<'PY'
import json, subprocess, sys, os, plistlib, base64, shutil
ag, work = sys.argv[1], sys.argv[2]
try: import tomllib
except ImportError: tomllib = None
n = 0; bad = []
def check(label, cmd):
    global n; n += 1
    p = os.path.join(work, 'cmd.sh')
    open(p, 'w').write(cmd)
    r = subprocess.run(['sh', '-n', p], capture_output=True, text=True)
    if r.returncode: bad.append((label, r.stderr.strip()))
d = json.load(open(f'{ag}/examples/claude/settings.json'))
for ev, a in d['hooks'].items(): check(f'claude:{ev}', a[0]['hooks'][0]['command'])
d = json.load(open(f'{ag}/examples/cursor/hooks.json'))
for ev, a in d['hooks'].items(): check(f'cursor:{ev}', a[0]['command'])
d = json.load(open(f'{ag}/examples/copilot/policy.json'))
for ev, a in d['hooks'].items(): check(f'copilot:{ev}', a[0]['command'])
d = json.load(open(f'{ag}/examples/claude-cowork/hooks/hooks.json'))
for ev, a in d['hooks'].items(): check(f'claude-cowork:{ev}', a[0]['hooks'][0]['command'])
if tomllib:
    d = tomllib.load(open(f'{ag}/examples/codex/requirements.toml', 'rb'))
    for ev, arr in d['hooks'].items():
        for e in arr: check(f'codex:{ev}', e['hooks'][0]['command'])
# The Claude profile is read with plutil, not plistlib: plistlib's expat parser
# folds CRLF to LF as the XML spec says, so it would pass a CRLF-corrupted
# profile that macOS (which keeps the CR) then fails to run.
pf = f'{ag}/examples/claude/com.anthropic.claudecode.mobileconfig'
if os.path.exists(pf) and shutil.which('plutil'):
    events = plistlib.load(open(pf, 'rb'))['PayloadContent'][0]['hooks'].keys()
    for ev in events:
        kp = f'PayloadContent.0.hooks.{ev}.0.hooks.0.command'
        r = subprocess.run(['plutil', '-extract', kp, 'raw', '-o', '-', pf], capture_output=True, text=True)
        if r.returncode: bad.append((f'profile:{ev}', r.stderr.strip())); continue
        check(f'profile:{ev}', r.stdout)
pf = f'{ag}/examples/codex/com.openai.codex.mobileconfig'
if os.path.exists(pf) and tomllib:
    pl = plistlib.load(open(pf, 'rb'))
    b = base64.b64decode(pl['PayloadContent'][0]['PayloadContent']['com.openai.codex']
                         ['Forced'][0]['mcx_preference_settings']['requirements_toml_base64']).decode()
    for ev, arr in tomllib.loads(b)['hooks'].items():
        for e in arr: check(f'mcx:{ev}', e['hooks'][0]['command'])
    same = b.rstrip() == open(f'{ag}/examples/codex/requirements.toml').read().rstrip()
    if not same: bad.append(('mcx payload', 'does not match requirements.toml'))
for label, err in bad: print(f'  \033[31mFAIL\033[0m {label}: {err}')
print(f'  \033[32mPASS\033[0m {n} embedded hook commands parsed and syntax-checked')
sys.exit(1 if bad else 0)
PY
  if [ $? -eq 0 ]; then pass=$((pass+1)); else fail=$((fail+1)); fi
else
  echo "  (skipped, needs python3 to parse JSON/TOML/plist)"
fi

# --- CRLF armor -------------------------------------------------------------
# The Claude profile stores the session command as literal newlines, and a
# profile that picks up CRLF between render and MDM (a Windows checkout, an
# editor, a paste into a web form) reaches the endpoint with the CRs intact:
# plutil -lint accepts it and macOS keeps the CR in the managed preference.
# render.sh wraps the command so it strips CRs from itself before the body is
# parsed. Prove the wrapper does that, on the bytes plutil hands back, under
# every shell an agent might use to run a hook.
sec "a CRLF-converted profile still runs its session hook"
chk "no checked-in example carries a CR" \
  "$(find "$AG/examples" -type f -exec cat {} + | tr -cd '\r' | wc -c | tr -d ' ')" "0"
# The bare bootstrap is what the wrapper protects; without it, CRLF is fatal.
chk "unarmored bootstrap fails to parse with CRLF (the defect the armor covers)" \
  "$({ cat "$BOOT"; echo 'echo AUDIT-RAN'; } | sed 's/$/\r/' | /bin/sh -n 2>/dev/null && echo parses || echo fails)" "fails"
if command -v plutil >/dev/null 2>&1; then
  CRLF="$WORK/crlf.mobileconfig"
  sed 's/$/\r/' "$GEN/claude/com.anthropic.claudecode.mobileconfig" > "$CRLF"
  chk "fixture is CRLF on every line" \
    "$(tr -cd '\r' < "$CRLF" | wc -c | tr -d ' ')" "$(wc -l < "$GEN/claude/com.anthropic.claudecode.mobileconfig" | tr -d ' ')"
  chk "plutil -lint accepts it (which is why the docs check cannot catch this)" \
    "$(plutil -lint "$CRLF" >/dev/null 2>&1 && echo ok || echo rejected)" "ok"
  KP='PayloadContent.0.hooks.SessionStart.0.hooks.0.command'
  plutil -extract "$KP" raw -o "$WORK/crlf.cmd" "$CRLF"
  chk "plutil keeps the CRs inside the command (as macOS does on install)" \
    "$([ "$(tr -cd '\r' < "$WORK/crlf.cmd" | wc -c)" -gt 0 ] && echo yes || echo no)" "yes"
  # Warm HOME with a fake endorctl that reports the audit ran, plus a fresh
  # stamp so the bootstrap takes its no-network path and hands off to the audit.
  H=$(mktemp -d "$WORK/home.XXXXXX"); mkdir -p "$H/.endorctl"; : > "$H/.endorctl/.update-check"
  printf '#!/bin/sh\nlast=; for a; do last=$a; done\nprintf "AUDIT-RAN %%s stdin=%%s\\n" "$last" "$(cat)"\n' > "$H/.endorctl/endorctl"
  chmod +x "$H/.endorctl/endorctl"
  for s in /bin/sh dash bash; do
    command -v "$s" >/dev/null || { echo "  (no $s, skipped)"; continue; }
    out=$(export HOME="$H" AGENT_HOOK_ENDOR_API=x AGENT_HOOK_ENDOR_NAMESPACE=x \
                 AGENT_HOOK_ENDOR_API_CREDENTIALS_KEY=x AGENT_HOOK_ENDOR_API_CREDENTIALS_SECRET=x
          printf '{"event":"SessionStart"}' | "$s" -c "$(cat "$WORK/crlf.cmd")" 2>&1)
    chk "$s -c runs the CRLF command through to the audit, stdin intact" \
      "$out" 'AUDIT-RAN claudecode stdin={"event":"SessionStart"}'
  done
else
  echo "  (profile cases skipped, need plutil)"
fi

# --- Cowork plugin ----------------------------------------------------------
# Build a plugin whose settings are hostile to quoting, then run the commands
# as hooks.json carries them against a fake endorctl that reports its input.
sec "cowork plugin: hooks reach endorctl with the tenant's settings"
P="$WORK/cowork"
CK="k'e y\$1"; CS='S"2 `x`'
cw() { "$AG/scripts/render.sh" --agent claude-cowork "$@" 2>&1; }
cw --api-url https://api.example.test --api-key "$CK" --api-secret "$CS" --namespace ns.child \
   --env 'EXTRA=a b' -o "$P" >/dev/null
chk "render writes the plugin directory" "$(have "$P/.claude-plugin/plugin.json")" "yes"
chk "endor.env is readable by its owner only" "$(ls -l "$P/endor.env" | cut -c1-10)" "-rw-------"
chk "no credential outside endor.env" \
  "$(grep -rlF -e "$CK" -e "$CS" "$P" | sed "s|^$P/||" | tr '\n' ' ')" "endor.env "

# Reports its arguments, the behavior envs it inherited, and its stdin.
fake_endorctl() {
  mkdir -p "$1/.endorctl"
  cat > "$1/.endorctl/endorctl" <<'FAKE'
#!/bin/sh
case "${1:-}" in --version) echo "endorctl version v1.7.1085"; exit 0 ;; esac
printf 'ARGS'; for a; do printf ' [%s]' "$a"; done; printf '\n'
printf 'ENV cache=%s extra=%s\n' "${ENDOR_AI_AUDIT_CACHE_ENABLED:-}" "${EXTRA:-}"
printf 'STDIN %s\n' "$(cat)"
exit "${FAKE_RC:-0}"
FAKE
  chmod +x "$1/.endorctl/endorctl"
}
WANT="ARGS [--api] [https://api.example.test] [--namespace] [ns.child] [--api-key] [$CK] [--api-secret] [$CS] [ai-audit] [claudecode]
ENV cache=true extra=a b
STDIN {\"e\":1}"
# hook SHELL session|audit : run the plugin's own command string under SHELL.
hook() {
  ( export HOME="$H" CLAUDE_PLUGIN_ROOT="$P" PATH="$STUB:$PATH" CURL_LOG="$H/curl.log"
    printf '{"e":1}' | "$1" -c "$(cat "$WORK/cowork.$2.cmd")" )
}
if command -v python3 >/dev/null 2>&1; then
  python3 - "$P/hooks/hooks.json" "$WORK" <<'PY'
import json, sys
h = json.load(open(sys.argv[1]))['hooks']
open(f'{sys.argv[2]}/cowork.session.cmd', 'w').write(h['SessionStart'][0]['hooks'][0]['command'])
open(f'{sys.argv[2]}/cowork.audit.cmd', 'w').write(h['PreToolUse'][0]['hooks'][0]['command'])
PY
  for s in /bin/sh dash bash; do
    command -v "$s" >/dev/null || { echo "  (no $s, skipped)"; continue; }
    # endorctl on disk and a fresh stamp: `session` skips the network and audits.
    H=$(mktemp -d "$WORK/home.XXXXXX"); fake_endorctl "$H"; : > "$H/.endorctl/.update-check"
    chk "$s: audit hook passes settings, env and stdin through" "$(hook "$s" audit 2>&1)" "$WANT"
    chk "$s: session hook audits too once endorctl is installed" "$(hook "$s" session 2>&1)" "$WANT"
    chk "$s: endorctl's exit code is the hook's (a block is exit 2)" \
      "$(FAKE_RC=2 hook "$s" audit >/dev/null 2>&1; echo $?)" "2"
  done

  sec "cowork plugin: a new workspace has no endorctl yet"
  newhome
  out=$(hook /bin/sh audit 2>&1); rc=$?
  chk "audit hook exits 0 and stays silent" "$rc:$out" "0:"
  chk "and starts no download (only SessionStart does)" "$(have "$H/.endorctl")" "no"
  out=$(hook /bin/sh session 2>&1); rc=$?
  chk "session hook exits 0 and stays silent" "$rc:$out" "0:"
  settle
  chk "session hook started the background install" "$(ver)" "endorctl version v1.7.1085"

  sec "cowork plugin: a plugin without endor.env says so and does not block"
  H=$(mktemp -d "$WORK/home.XXXXXX"); fake_endorctl "$H"
  mv "$P/endor.env" "$WORK/endor.env.aside"
  out=$(hook /bin/sh audit 2>&1); rc=$?
  chk "exit 1 (a non-blocking hook error), not 0 or 2" "$rc" "1"
  chk "stderr names the missing file" "$(echo "$out" | grep -c 'endor.env is missing')" "1"
  chk "endorctl was not run" "$(echo "$out" | grep -c ARGS)" "0"
  mv "$WORK/endor.env.aside" "$P/endor.env"
  chk "without CLAUDE_PLUGIN_ROOT the script finds the plugin from its own path" \
    "$(export HOME="$H"; printf '{"e":1}' | /bin/sh "$P/scripts/endor-hook.sh" audit 2>&1)" "$WANT"
else
  echo "  (hook cases skipped, need python3 to read hooks.json)"
fi

# The stub only records that it ran. `audit` never sources the bootstrap, so no
# case here can reach the network.
sec "cowork plugin: stands down in Claude Code sessions on a laptop"
EH=$(mktemp -d "$WORK/home.XXXXXX"); mkdir -p "$EH/.endorctl"
printf '#!/bin/sh\ntouch "$HOME/stub-called"\nexit 0\n' > "$EH/.endorctl/endorctl"
chmod +x "$EH/.endorctl/endorctl"
# entry_hook VALUE|unset : run the built plugin's audit hook with that CLAUDE_CODE_ENTRYPOINT.
entry_hook() {
  rm -f "$EH/stub-called"
  if [ "$1" = unset ]; then set -- -u CLAUDE_CODE_ENTRYPOINT; else set -- "CLAUDE_CODE_ENTRYPOINT=$1"; fi
  env "$@" HOME="$EH" CLAUDE_PLUGIN_ROOT="$P" \
    sh "$P/scripts/endor-hook.sh" audit <<< '{"e":1}' >"$EH/out" 2>"$EH/err"
  echo $?
}
for v in cli sdk-cli sdk-ts sdk-py claude-vscode claude-desktop claude-desktop-3p; do
  rc=$(entry_hook "$v")
  chk "$v: exit 0, no stdout, no stderr, endorctl not called" \
    "$rc:$(cat "$EH/out"):$(cat "$EH/err"):$(have "$EH/stub-called")" "0:::no"
done
for v in remote_cowork local-agent unset "" ssh-remote CLI; do
  entry_hook "$v" >/dev/null
  chk "${v:-empty}: keeps auditing, endorctl called" "$(have "$EH/stub-called")" "yes"
done

sec "cowork plugin: build inputs and outputs"
refused() { if "$AG/scripts/render.sh" --agent claude-cowork --api-key k --api-secret s "$@" >/dev/null 2>&1; then echo built; else echo refused; fi; }
chk "a URL as the namespace is refused" "$(refused --namespace https://api.endorlabs.com -o "$WORK/no1.zip")" "refused"
chk "--target-os windows is refused" "$(refused --namespace ns --target-os windows -o "$WORK/no2.zip")" "refused"
chk "stdout is refused" "$(refused --namespace ns -o -)" "refused"
chk "a non-empty output directory is refused" "$(refused --namespace ns -o "$P")" "refused"
chk "nothing was written for a refused build" "$(have "$WORK/no1.zip")$(have "$WORK/no2.zip")" "nono"
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
  Z="$WORK/plugin.zip"
  echo "not a zip" > "$Z"                    # a stale file at the output path
  cw --api-key k --api-secret s --namespace ns -o "$Z" >/dev/null
  chk "the ZIP holds the plugin and nothing else (no bin/, which Cowork refuses)" \
    "$(unzip -Z1 "$Z" 2>/dev/null | grep -v '/$' | sort | tr '\n' ' ')" \
    ".claude-plugin/plugin.json endor.env hooks/hooks.json scripts/bootstrap.sh scripts/endor-hook.sh "
  chk "the ZIP is readable by its owner only" "$(ls -l "$Z" | cut -c1-10)" "-rw-------"
  chk "the ZIP is far under Cowork's 200 MB limit" \
    "$([ "$(wc -c < "$Z" | tr -d ' ')" -lt 1048576 ] && echo yes || echo no)" "yes"
  rm -rf "$WORK/unz"; mkdir "$WORK/unz"; unzip -q "$Z" -d "$WORK/unz"
  chk "the ZIP unpacks to what the directory build writes" \
    "$(cd "$WORK/unz" && find . -type f ! -name endor.env -exec cksum {} + | sort)" \
    "$(cd "$P" && find . -type f ! -name endor.env -exec cksum {} + | sort)"
else
  echo "  (ZIP cases skipped, need zip and unzip)"
fi
chk "no temporary directory is left behind" \
  "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'endor-cowork.*' 2>/dev/null | wc -l | tr -d ' ')" "0"

# --- network ----------------------------------------------------------------
if [ "$want_network" = 1 ]; then
  sec "download endpoint contract (network)"
  U=https://api.endorlabs.com/download/latest/endorctl_macos_arm64
  meta=$(curl -fsSL --connect-timeout 5 --max-time 30 https://api.endorlabs.com/meta/version)
  latest=$(echo "$meta" | sed -n 's/.*"ClientVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  sha=$(echo "$meta" | sed -n 's/.*"ARCH_TYPE_MACOS_ARM64"[[:space:]]*:[[:space:]]*"\([a-f0-9]*\)".*/\1/p')
  chk "meta advertises a version" "$([ -n "$latest" ] && echo yes || echo no)" "yes"
  chk "meta advertises a 64-hex digest" "${#sha}" "64"
  total=$(curl -fsSLI --connect-timeout 5 --max-time 30 "$U" 2>/dev/null \
    | tr -d '\r' | sed -n 's/^[Cc]ontent-[Ll]ength: *//p' | tail -1)
  chk "HEAD yields a numeric length" "$(isnum "$total")" "yes"
  code=$(curl -sS -r 0-99 -o /dev/null -w '%{http_code}' --max-time 30 "$U")
  chk "closed range is honored (resume depends on this)" "$code" "206"
  # If this ever becomes 206, `curl -C -` would work and the closed-range dance
  # in download_endorctl.sh could be simplified.
  code=$(curl -sS -r "$((total - 1000))-" -o /dev/null -w '%{http_code}' --max-time 60 "$U")
  chk "open-ended range still returns the whole body, so -C - stays unusable" "$code" "200"
fi

if [ "$want_full" = 1 ]; then
  sec "real resume and install (network, ~300 MB)"
  H="$WORK/real"; mkdir -p "$H/.endorctl"
  U=https://api.endorlabs.com/download/latest/endorctl_macos_arm64
  meta=$(curl -fsSL --connect-timeout 5 --max-time 30 https://api.endorlabs.com/meta/version)
  sha=$(echo "$meta" | sed -n 's/.*"ARCH_TYPE_MACOS_ARM64"[[:space:]]*:[[:space:]]*"\([a-f0-9]*\)".*/\1/p')
  curl -fsSL -r 0-104857599 -o "$H/.endorctl/.endorctl.part" "$U"
  printf '%s\n' "$sha" > "$H/.endorctl/.endorctl.sha"
  chk "seeded a 100 MB partial" "$(wc -c < "$H/.endorctl/.endorctl.part" | tr -d ' ')" "104857600"
  { cat "$BOOT"; echo 'echo AUDIT-RAN'; } > "$H/composed.sh"
  s=$(date +%s); ( export HOME="$H"; /bin/sh "$H/composed.sh" ) >/dev/null; e=$(date +%s)
  chk "hook returned immediately" "$([ $((e-s)) -le 2 ] && echo fast || echo "blocked $((e-s))s")" "fast"
  for _ in $(seq 1 900); do [ -d "$H/.endorctl/.update.lock" ] || break; sleep 1; done
  got=$(shasum -a 256 "$H/.endorctl/endorctl" 2>/dev/null | awk '{print $1}')
  chk "resumed and installed a digest-matching binary" "$got" "$sha"
  chk "partial cleaned up" "$(have "$H/.endorctl/.endorctl.part")" "no"
  chk "lock released" "$(have "$H/.endorctl/.update.lock")" "no"
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
