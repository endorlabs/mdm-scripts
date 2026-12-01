#!/bin/sh
# render.sh - generate Endor AI-governance hook config (JSON) for an AI coding agent.
#
# Builds the config with printf + a small awk/sed JSON escaper (no jq), so it
# renders with only system tools on a stock endpoint. The Claude MDM profile
# (.mobileconfig) is produced by piping this script's Claude output through
# render-plist.sh.
#
# Outputs: --agent {claude,cursor,copilot,cortexcode} emit JSON; --agent codex emits
# a Codex requirements.toml (managed hooks, auto-trusted) - wrap it for the macOS
# profile by piping through 'render-plist.sh --style mcx'. Copilot's JSON is a policy
# hook file for /etc/github-copilot/policy.d, the one Copilot config level a user
# cannot bypass (see docs/deploy-copilot-policy.md). Cortex Code's JSON is the user
# file ~/.snowflake/cortex/hooks.json, because Cortex Code has no managed hooks path
# (see docs/deploy-cortexcode-runner.md). The hook command strings are
# emitted for --target-os: macos/linux share a POSIX shell form; windows inlines the
# PowerShell bootstrap + audit, invoked as a self-contained, shell-agnostic
#   powershell -NoProfile -EncodedCommand <base64-UTF16LE>
# so it runs whether the agent launches hooks via Git Bash, PowerShell, or cmd.
# (The readable source is download_endorctl.ps1; the config carries its encoding.)
#
# --agent claude-cowork builds a Claude plugin for Claude Cowork instead of one
# config file: -o <file>.zip writes a ZIP to upload (needs zip), any other -o
# path writes the plugin directory. The output holds the API key (endor.env).
# --target-os does not apply. See docs/deploy-claude-cowork.md.
#
# Prerequisites: only system tools (sh, sed, awk, printf); for --target-os windows
# also iconv + base64. All ship with macOS/Linux, so this renders on a stock
# endpoint - no jq/Homebrew, and no git/Xcode CLT (the runner fetches via curl).
#
# Credentials (dedicated flags) resolve flag > env var > prompt. The prompt fires
# only when stdin is a TTY, so unattended callers (the runner) never block.
#   --api-key     ENDOR_API_CREDENTIALS_KEY
#   --api-secret  ENDOR_API_CREDENTIALS_SECRET
#   --namespace   ENDOR_NAMESPACE
#   --api-url     ENDOR_API                  (default: https://api.endorlabs.com)
# The session hook also downloads endorctl from --api-url.
#
# Behavior settings go through --env KEY=VALUE (repeatable), routed to Claude's
# env block / inlined into every Cursor, Codex, Copilot, and Cortex Code hook
# command (none of which has a managed env block). Cache is on by default; monitor-only is just
# --env ENDOR_AI_AUDIT_NO_BLOCKING=true. --skip-endorctl-update uses an installed
# endorctl as-is (no version check at all), installing only when missing.
#
# On macOS/Linux the session hook never waits on the download: download_endorctl.sh
# hands installs and updates to a detached background job, so the session audits
# with the binary already on disk (or, on a machine that has none yet, skips that
# one audit). The version check is throttled to once a day - override with
# --env ENDORCTL_UPDATE_TTL_MINUTES=<minutes>. Windows still fetches inline.
#
# Example:
#   render.sh --agent cursor --api-key K --api-secret S --namespace NS -o hooks.json
#   render.sh --agent claude --target-os windows --api-key K --api-secret S --namespace NS
#   render.sh --agent copilot --api-key K --api-secret S --namespace NS -o endor.json
#   render.sh --agent cortexcode --api-key K --api-secret S --namespace NS -o hooks.json
#   render.sh --agent claude-cowork --api-key K --api-secret S --namespace NS -o endor-cowork-governance.zip
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
DEFAULT_API_URL="https://api.endorlabs.com"

die() { echo "render.sh: error: $*" >&2; exit 1; }
# No jq: config is built with printf + a small awk/sed JSON escaper (js, below),
# so this renders on a stock macOS/Linux endpoint with only system tools. awk,
# sed, printf are always present; --target-os windows also needs iconv + base64.

# Quote a value for safe interpolation into a command string. Values (creds,
# --env) may contain spaces, quotes, $, ;, globs - so never inline them raw.
# POSIX @sh: wrap in single quotes, rewrite each ' as '\'' (close-escape-reopen).
sq()  { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
psq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; } # PowerShell single-quoted

# JSON-escape a string for use inside "...". Handles backslash, double-quote, and
# real newlines (folded to \n). The values escaped here are creds/namespaces and
# the hook command strings - ASCII shell/PowerShell that carries no other control
# chars - so this targeted escaper is sufficient and matches what jq -Rs produced.
js() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
    | awk 'BEGIN{ORS=""} {printf "%s%s", sep, $0; sep="\\n"}'
}

# js for Cursor's hooks.json: also writes "/" as "\/". The Cursor CLI reads the file
# as JSONC and removes comments with a regex before parsing - "//" to end of line,
# then "/* ... */" - without checking whether it is inside a string. A command that
# holds https:// loses the rest of its line, the file no longer parses, and the CLI
# runs no hooks from it. The Cursor IDE parses the file properly, so only the CLI
# went ungoverned. "\/" is a standard JSON escape for "/": with no bare slash left
# there is nothing to strip, and both clients decode the same command.
js_cursor() { js "$1" | sed 's:/:\\/:g'; }

# Behavior env vars, newline-separated KEY=VALUE. Cache is on by default;
# add_env replaces any existing entry for the same key (later flag wins).
env_lines="ENDOR_AI_AUDIT_CACHE_ENABLED=true"
add_env() {
  case "$1" in *=*) ;; *) die "--env must be KEY=VALUE (got: $1)" ;; esac
  _key=${1%%=*}
  case "$_key" in
    ''|[0-9]*|*[!A-Za-z0-9_]*) die "--env key must match [A-Za-z_][A-Za-z0-9_]* (got: $_key)" ;;
  esac
  env_lines=$(printf '%s\n' "$env_lines" | grep -v "^${_key}=" || true)
  env_lines="${env_lines}
${1}"
}

# --- defaults / arg parsing ---------------------------------------------------
agent=""; output=""; skip_update=""; target_os="macos"
api_url="${ENDOR_API:-$DEFAULT_API_URL}"
api_key="${ENDOR_API_CREDENTIALS_KEY:-}"
api_secret="${ENDOR_API_CREDENTIALS_SECRET:-}"
namespace="${ENDOR_NAMESPACE:-}"

while [ $# -gt 0 ]; do
  case "$1" in  # flags that take a value must have one (avoids a raw set -u error)
    --agent|--target-os|-o|--output|--env|--api-url|--api-key|--api-secret|--namespace)
      [ $# -ge 2 ] || die "$1 requires a value" ;;
  esac
  case "$1" in
    --agent)                agent="$2"; shift 2 ;;
    --target-os)            target_os="$2"; shift 2 ;;
    -o|--output)            output="$2"; shift 2 ;;
    --env)                  add_env "$2"; shift 2 ;;
    --skip-endorctl-update) skip_update=1; shift ;;
    --api-url)              api_url="$2"; shift 2 ;;
    --api-key)              api_key="$2"; shift 2 ;;
    --api-secret)           api_secret="$2"; shift 2 ;;
    --namespace)            namespace="$2"; shift 2 ;;
    -h|--help)              sed -n '2,/^set -eu$/p' "$0" | sed '$d'; exit 0 ;;
    *)                      die "unknown argument: $1" ;;
  esac
done

# --- validation ---------------------------------------------------------------
case "$agent" in
  claude|claude-cowork|cursor|codex|copilot|cortexcode) ;;
  "") die "--agent is required (claude|claude-cowork|cursor|codex|copilot|cortexcode)" ;;
  *) die "unknown agent: $agent (claude|claude-cowork|cursor|codex|copilot|cortexcode)" ;;
esac
case "$target_os" in
  macos|linux|windows) ;;
  *) die "unknown --target-os: $target_os (macos|linux|windows)" ;;
esac
# Cowork runs hooks in a Linux workspace, so there is no Windows form.
if [ "$agent" = claude-cowork ] && [ "$target_os" = windows ]; then
  die "--agent claude-cowork has no Windows form (Cowork runs hooks in a Linux workspace); drop --target-os"
fi
# The bootstrap is embedded in every session hook (and base64'd into the Windows
# form), so its comments and blank lines are dropped on the way in - they would
# otherwise bloat every generated profile. Only whole-line comments are removed;
# read scripts/download_endorctl.sh for why it does what it does.
strip_src() { sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' "$1"; }
if [ "$target_os" = windows ]; then
  command -v iconv >/dev/null || die "iconv is required for --target-os windows"
  command -v base64 >/dev/null || die "base64 is required for --target-os windows"
  boot=$(strip_src "$SCRIPT_DIR/download_endorctl.ps1")
else
  boot=$(strip_src "$SCRIPT_DIR/download_endorctl.sh")
fi

# Prompt only when interactive; unattended runs must supply creds up front.
prompt_if_tty() {  # prompt_if_tty VAR_NAME LABEL hide-input?
  eval "_cur=\${$1}"
  [ -n "$_cur" ] && return 0
  [ -t 0 ] || die "$2 not provided (pass --$2 or set its env var; no TTY to prompt)"
  printf '%s: ' "$2" >&2
  [ "$3" = secret ] && { stty -echo 2>/dev/null || true; }
  IFS= read -r _val
  [ "$3" = secret ] && { stty echo 2>/dev/null || true; echo >&2; }
  eval "$1=\$_val"
}
prompt_if_tty api_key    "api-key"    secret
prompt_if_tty api_secret "api-secret" secret
prompt_if_tty namespace  "namespace"  plain
# A URL pasted as the namespace makes every send fail silently.
if [ "$agent" = claude-cowork ]; then
  case "$namespace" in
    */*|*:*) die "namespace looks like a URL: $namespace (pass the tenant namespace, e.g. acme.engineering; the API URL goes in --api-url)" ;;
  esac
fi

# --- behavior envs ------------------------------------------------------------
# env_json: pretty ",\n    \"K\": \"V\"" fragments appended into Claude's env
#   block (each begins with a comma - the block always has the AGENT_HOOK_* keys
#   before it); indented to match the 2-space layout the builders emit.
# env_prefix: "K='V' " inline prefix for every POSIX hook command of an agent
#   with no managed env block (all but Claude).
# ps_env_sets: "$env:K = 'V'" lines for every such PowerShell hook command.
# Keys are validated [A-Za-z_][A-Za-z0-9_]* (add_env), so they need no escaping.
env_json=$(printf '%s\n' "$env_lines" | while IFS= read -r kv; do
  [ -n "$kv" ] || continue
  printf ',\n    "%s": "%s"' "${kv%%=*}" "$(js "${kv#*=}")"
done)
env_prefix=$(printf '%s\n' "$env_lines" | while IFS= read -r kv; do
  [ -n "$kv" ] || continue
  printf '%s=%s ' "${kv%%=*}" "$(sq "${kv#*=}")"
done)
ps_env_sets=$(printf '%s\n' "$env_lines" | while IFS= read -r kv; do
  [ -n "$kv" ] || continue
  printf '$env:%s = %s\n' "${kv%%=*}" "$(psq "${kv#*=}")"
done)

# Fold the skip toggle into the bootstrap (read at the top of download_endorctl).
if [ -n "$skip_update" ]; then
  if [ "$target_os" = windows ]; then
    boot=$(printf "\$env:ENDORCTL_SKIP_UPDATE = '1'\n%s" "$boot")
  else
    boot=$(printf 'ENDORCTL_SKIP_UPDATE=1\n%s' "$boot")
  fi
fi

# The bootstrap downloads endorctl from --api-url. Claude passes it in the env
# block; the other agents have none, so a non-default URL is inlined here.
if [ "$api_url" != "$DEFAULT_API_URL" ]; then
  case "$agent:$target_os" in
    cursor:windows|codex:windows|copilot:windows|cortexcode:windows)
      boot=$(printf '$env:ENDORCTL_DOWNLOAD_API = %s\n%s' "$(psq "$api_url")" "$boot") ;;
    cursor:*|codex:*|copilot:*|cortexcode:*)
      boot=$(printf 'ENDORCTL_DOWNLOAD_API=%s\n%s' "$(sq "$api_url")" "$boot") ;;
  esac
fi

# Encode PowerShell source into a shell-agnostic invocation (base64 is plain
# alphanumeric, so it survives Git Bash, PowerShell, and cmd identically).
psenc() {
  _b64=$(printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')
  printf 'powershell -NoProfile -EncodedCommand %s' "$_b64"
}

# The audit invocation each hook runs. Claude reads creds from its managed env
# block at hook time (hook-scoped AGENT_HOOK_ENDOR_* names, see build_claude).
# Cursor, Codex, Copilot, and Cortex Code have no managed env block, so creds and
# behavior envs are inlined literally into every hook command (*_inline): each
# hook is self-contained and depends on nothing an earlier hook set up. Cursor can inject
# env from a sessionStart hook's output, but that env is lost when a conversation
# is resumed after a restart and never reaches hooks fired inside subagents, so
# it is deliberately not relied on.
# endorctl's audit subcommand per agent (Claude Code is "claudecode", not "claude").
case "$agent" in claude|claude-cowork) subcmd="claudecode" ;; cursor) subcmd="cursor" ;; codex) subcmd="codex" ;; copilot) subcmd="copilot" ;; cortexcode) subcmd="cortexcode" ;; esac
posix_audit='"$HOME/.endorctl/endorctl" --api "$AGENT_HOOK_ENDOR_API" --namespace "$AGENT_HOOK_ENDOR_NAMESPACE" --api-key "$AGENT_HOOK_ENDOR_API_CREDENTIALS_KEY" --api-secret "$AGENT_HOOK_ENDOR_API_CREDENTIALS_SECRET" ai-audit '"$subcmd"
posix_inline=$(printf '%s"$HOME/.endorctl/endorctl" --api %s --namespace %s --api-key %s --api-secret %s ai-audit %s' \
  "$env_prefix" "$(sq "$api_url")" "$(sq "$namespace")" "$(sq "$api_key")" "$(sq "$api_secret")" "$subcmd")
ps_bin='& "$env:USERPROFILE\.endorctl\endorctl.exe"'
ps_audit="$ps_bin"' --api "$env:AGENT_HOOK_ENDOR_API" --namespace "$env:AGENT_HOOK_ENDOR_NAMESPACE" --api-key "$env:AGENT_HOOK_ENDOR_API_CREDENTIALS_KEY" --api-secret "$env:AGENT_HOOK_ENDOR_API_CREDENTIALS_SECRET" ai-audit '"$subcmd"'; exit $LASTEXITCODE'
ps_inline=$(printf '%s --api %s --namespace %s --api-key %s --api-secret %s ai-audit %s; exit $LASTEXITCODE' \
  "$ps_bin" "$(psq "$api_url")" "$(psq "$namespace")" "$(psq "$api_key")" "$(psq "$api_secret")" "$subcmd")
# A native command under `powershell -EncodedCommand` does not inherit the agent's
# event pipe (POSIX does), so per-event Windows hooks read stdin and pipe it in - else
# endorctl gets an empty event and silently enforces nothing. IsInputRedirected guards
# against a blocking read if a hook is invoked without a pipe.
ps_event_prelude=$(printf '$ProgressPreference = "SilentlyContinue"\n$OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n$in = if ([Console]::IsInputRedirected) { [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $OutputEncoding).ReadToEnd() } else { "" }')
ps_audit_event=$(printf '%s\n$in | %s' "$ps_event_prelude" "$ps_audit")
ps_inline_event=$(printf '%s\n%s\n$in | %s' "$ps_event_prelude" "$ps_env_sets" "$ps_inline")

# Armor a multi-line POSIX hook against CRLF conversion. The Claude profile is
# the one artifact that stores the session command as literal newlines (JSON
# and TOML carry \n escapes; the MCX and Windows forms are base64), and a
# profile that picks up CRLF on its way to the MDM - a Windows checkout, an
# editor, a paste into a web form - breaks the shell at the first `esac`, so the
# bootstrap never runs. plutil -lint and xmllint both accept such a file, and
# macOS keeps the CR when it installs the managed preference. The shell parses
# a -c script statement by statement, so wrapping the body in single quotes,
# stripping CRs with tr, and eval'ing the result runs it intact either way.
# `sq` writes each ' in the body as '\''. The trailing comment is load-bearing:
# it absorbs the CR that lands after the closing quote. Costs ~8 ms per hook.
crguard() { printf "eval \"\$(printf '%%s' %s | tr -d '\\\\r')\" #" "$(sq "$1")"; }

# --- compose per-hook command strings (session = bootstrap + audit) -----------
case "$agent:$target_os" in
  claude:macos|claude:linux)
    cmd_audit="$posix_audit"
    cmd_session=$(crguard "$(printf '%s\n%s' "$boot" "$posix_audit")") ;;
  claude-cowork:*)
    # hooks.json has no env block, so each hook calls endor-hook.sh, which loads
    # endor.env. Run through `sh` so the script needs no exec bit.
    cmd_audit='sh "${CLAUDE_PLUGIN_ROOT}/scripts/endor-hook.sh" audit'
    cmd_session='sh "${CLAUDE_PLUGIN_ROOT}/scripts/endor-hook.sh" session' ;;
  cursor:macos|cursor:linux)
    cmd_audit="$posix_inline"
    # Capture stdin first (Cursor closes its pipe quickly) into a per-user file,
    # clean up via trap, and let the audit be the last command so its exit code
    # (e.g. a block) is the hook's. `umask 077` makes the file born 0600 (no
    # readable window); `chmod 600` also covers a recycled-PID leftover. The name
    # is predictable but lives in $HOME, which other users cannot write, so there's
    # no cross-user symlink race. Only builtins precede `cat` - no subshell, which
    # Cursor's stdin pipe does not tolerate, so $(mktemp) is intentionally avoided.
    cmd_session=$(printf 'umask 077\nT="$HOME/.endorctl-cursor-stdin.$$"\ncat > "$T"\nchmod 600 "$T"\ntrap '\''rm -f "$T"'\'' EXIT\n%s\n%s < "$T"' "$boot" "$posix_inline") ;;
  claude:windows)
    cmd_audit=$(psenc "$ps_audit_event")
    cmd_session=$(psenc "$(printf '%s\n%s' "$boot" "$ps_audit")") ;;
  cursor:windows)
    cmd_audit=$(psenc "$ps_inline_event")
    # Windows PowerShell 5.1 is not UTF-8 by default; force it and read stdin as raw
    # bytes so endorctl's JSON payload isn't mangled (avoid [Console]::InputEncoding,
    # whose setter throws on a piped handle).
    cmd_session=$(psenc "$(printf '$OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n$in = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $OutputEncoding).ReadToEnd()\n%s\n%s\n$in | %s' \
      "$boot" "$ps_env_sets" "$ps_inline")") ;;
  codex:macos|codex:linux|copilot:macos|copilot:linux|cortexcode:macos|cortexcode:linux)
    # Codex, Copilot, and Cortex Code keep the event pipe open (POSIX inherits it),
    # so endorctl reads the event JSON from stdin directly - no capture-to-file
    # dance is needed (that is a Cursor-only quirk). Cortex Code runs hooks the way
    # Claude Code does, and Claude Code's hooks read stdin directly too. The
    # generated file is itself the credential-bearing artifact.
    cmd_audit="$posix_inline"
    cmd_session=$(printf '%s\n%s' "$boot" "$posix_inline") ;;
  codex:windows|copilot:windows|cortexcode:windows)
    # As with Cursor on Windows, the EncodedCommand does not inherit the event
    # pipe, so each hook reads stdin and pipes it into endorctl.
    cmd_audit=$(psenc "$ps_inline_event")
    cmd_session=$(psenc "$(printf '$OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n$in = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $OutputEncoding).ReadToEnd()\n%s\n%s\n$in | %s' \
      "$boot" "$ps_env_sets" "$ps_inline")") ;;
esac

# --- build (printf is pure structure; commands are JSON-escaped via js) --------
# Output matches jq's 2-space pretty-print exactly (Cursor's differs only in its
# "\/" escapes, see js_cursor), so the checked-in examples/ stay byte-identical
# when regenerated. $3 is the trailing "," (or "" for the last entry in a block).
cursor_hook()  { printf '    "%s": [\n      {\n        "command": "%s"\n      }\n    ]%s\n' "$1" "$2" "$3"; }
claude_hook()  { printf '    "%s": [\n      {\n        "hooks": [\n          {\n            "type": "command",\n            "command": "%s"\n          }\n        ]\n      }\n    ]%s\n' "$1" "$2" "$3"; }
claude_mhook() { printf '    "%s": [\n      {\n        "hooks": [\n          {\n            "type": "command",\n            "command": "%s"\n          }\n        ],\n        "matcher": ".*"\n      }\n    ]%s\n' "$1" "$2" "$3"; }

build_cursor() {
  _s=$(js_cursor "$cmd_session"); _a=$(js_cursor "$cmd_audit")
  printf '{\n  "version": 1,\n  "hooks": {\n'
  cursor_hook sessionStart "$_s" ,
  for _h in sessionEnd beforeSubmitPrompt preToolUse postToolUse postToolUseFailure \
            beforeShellExecution afterShellExecution beforeMCPExecution beforeReadFile afterFileEdit; do
    cursor_hook "$_h" "$_a" ,
  done
  cursor_hook stop "$_a" ""
  printf '  }\n}\n'
}

build_claude() {
  _s=$(js "$cmd_session"); _a=$(js "$cmd_audit")
  _url=$(js "$api_url"); _key=$(js "$api_key"); _secret=$(js "$api_secret"); _ns=$(js "$namespace")
  # Hook-scoped AGENT_HOOK_ENDOR_* names keep audit creds out of any endorctl the
  # agent itself spawns; behavior envs (env_json) use their canonical names.
  printf '{\n  "env": {\n'
  printf '    "AGENT_HOOK_ENDOR_API": "%s",\n' "$_url"
  printf '    "AGENT_HOOK_ENDOR_API_CREDENTIALS_KEY": "%s",\n' "$_key"
  printf '    "AGENT_HOOK_ENDOR_API_CREDENTIALS_SECRET": "%s",\n' "$_secret"
  printf '    "AGENT_HOOK_ENDOR_NAMESPACE": "%s"%s\n' "$_ns" "$env_json"
  printf '  },\n  "hooks": {\n'
  claude_hook_entries "$_s" "$_a"
  printf '  }\n}\n'
}

# Events shared by the managed settings and the Cowork plugin.
# $1 = js-escaped session command, $2 = js-escaped audit command.
claude_hook_entries() {
  # ConfigChange fires when a settings file or skill changes mid-session. It has no
  # matcher, so a change from every source (user, project, local, policy, skills)
  # is audited.
  claude_hook  SessionStart       "$1" ,
  claude_hook  UserPromptSubmit   "$2" ,
  claude_mhook PreToolUse         "$2" ,
  claude_mhook PostToolUse        "$2" ,
  claude_mhook PostToolUseFailure "$2" ,
  claude_hook  ConfigChange       "$2" ,
  claude_hook  Stop               "$2" ""
}

# --- Claude Cowork plugin -----------------------------------------------------
# hooks/hooks.json: the same events as build_claude, with no credential.
build_cowork_hooks() {
  printf '{\n  "description": "Endor Labs AI governance hooks for Claude Cowork (generated by render.sh)",\n  "hooks": {\n'
  claude_hook_entries "$(js "$cmd_session")" "$(js "$cmd_audit")"
  printf '  }\n}\n'
}

# endor.env: the settings env block as shell assignments, quoted with sq.
build_cowork_env() {
  printf '# Endor Labs AI governance - tenant settings for the Cowork plugin (generated by render.sh).\n'
  printf '# Holds the API key. Every member of the organization, and Claude itself, can read\n'
  printf '# this file inside a Cowork workspace: use a key with the AI Audit role only.\n'
  printf 'AGENT_HOOK_ENDOR_API=%s\n' "$(sq "$api_url")"
  printf 'AGENT_HOOK_ENDOR_API_CREDENTIALS_KEY=%s\n' "$(sq "$api_key")"
  printf 'AGENT_HOOK_ENDOR_API_CREDENTIALS_SECRET=%s\n' "$(sq "$api_secret")"
  printf 'AGENT_HOOK_ENDOR_NAMESPACE=%s\n' "$(sq "$namespace")"
  if [ -n "$skip_update" ]; then printf 'ENDORCTL_SKIP_UPDATE=1\n'; fi
  printf '%s\n' "$env_lines" | while IFS= read -r kv; do
    [ -n "$kv" ] || continue
    printf '%s=%s\n' "${kv%%=*}" "$(sq "${kv#*=}")"
  done
}

# Assemble the plugin in a temporary directory, then write it as a ZIP ($1 ends
# in .zip) or a directory. scripts/bootstrap.sh is a copy of download_endorctl.sh.
emit_cowork() {
  _src="$SCRIPT_DIR/../plugins/claude-cowork"
  [ -f "$_src/.claude-plugin/plugin.json" ] && [ -f "$_src/scripts/endor-hook.sh" ] \
    || die "plugin source not found: $_src"
  [ "$1" != "-" ] || die "--agent claude-cowork cannot write to stdout; pass -o <file>.zip or -o <directory>"
  _parent=$(dirname -- "$1")
  [ -d "$_parent" ] || die "output directory does not exist: $_parent (run: mkdir -p \"$_parent\")"
  case "$1" in
    *.zip)
      command -v zip >/dev/null || die "zip is required to write $1 (or pass -o <directory> to write the plugin unzipped)"
      [ ! -d "$1" ] || die "output path is a directory: $1" ;;
    *)
      if [ -e "$1" ]; then
        [ -d "$1" ] || die "output path exists and is not a directory: $1 (end it in .zip for a ZIP)"
        [ -z "$(ls -A "$1")" ] || die "output directory is not empty: $1"
      fi ;;
  esac

  _tmp=$(mktemp -d "${TMPDIR:-/tmp}/endor-cowork.XXXXXX") || die "could not create a temporary directory"
  trap 'rm -rf "$_tmp"' EXIT
  mkdir -p "$_tmp/.claude-plugin" "$_tmp/hooks" "$_tmp/scripts"
  cp "$_src/.claude-plugin/plugin.json" "$_tmp/.claude-plugin/plugin.json"
  cp "$_src/scripts/endor-hook.sh" "$_tmp/scripts/endor-hook.sh"
  cp "$SCRIPT_DIR/download_endorctl.sh" "$_tmp/scripts/bootstrap.sh"
  build_cowork_hooks > "$_tmp/hooks/hooks.json"
  # Fixed modes, independent of the builder's umask.
  chmod 755 "$_tmp/.claude-plugin" "$_tmp/hooks" "$_tmp/scripts" "$_tmp/scripts/endor-hook.sh"
  chmod 644 "$_tmp/.claude-plugin/plugin.json" "$_tmp/hooks/hooks.json" "$_tmp/scripts/bootstrap.sh"
  # 0600, like the ZIP below: both hold the key.
  ( umask 077; build_cowork_env > "$_tmp/endor.env" )

  case "$1" in
    *.zip)
      # zip appends to an existing archive, so remove it first.
      _abs="$(CDPATH='' cd -- "$_parent" && pwd)/$(basename -- "$1")"
      rm -f "$_abs"
      ( umask 077; cd "$_tmp" && zip -qrX "$_abs" .claude-plugin hooks scripts endor.env ) \
        || die "zip failed writing $1"
      echo "render.sh: wrote $1 (agent=$agent, plugin ZIP; holds the API key)" >&2 ;;
    *)
      mkdir -p "$1"
      cp -R "$_tmp/." "$1/"
      echo "render.sh: wrote $1/ (agent=$agent, plugin directory; endor.env holds the API key)" >&2 ;;
  esac
}

# Codex takes its hooks as TOML (config.toml / requirements.toml schema), not
# JSON. The command is escaped with the same `js` escaper the JSON builders use;
# its output (\n \" \\) is equally valid inside a TOML basic string "...". One
# artifact carries all events: on a managed/requirements source Codex marks these
# hooks trusted-by-policy, so they run with no per-user approval.
codex_event() {  # $1=event  $2=js-escaped command body  $3=matcher or ""
  printf '[[hooks.%s]]\n' "$1"
  [ -n "$3" ] && printf 'matcher = "%s"\n' "$3"
  printf '[[hooks.%s.hooks]]\ntype = "command"\ncommand = "%s"\n\n' "$1" "$2"
}

build_codex() {
  _s=$(js "$cmd_session"); _a=$(js "$cmd_audit")
  printf '# Endor Labs AI governance - managed Codex hooks (generated by render.sh).\n'
  printf '# Deliver as an MDM profile (com.openai.codex requirements_toml_base64) via\n'
  printf '# "render-plist.sh --style mcx", or as a managed /etc/codex/requirements.toml.\n'
  printf '# Hooks from a managed/requirements source are auto-trusted and cannot be\n'
  printf '# disabled by the user; audit credentials are baked into each command. These\n'
  printf '# run alongside any user/project hooks (like Claude/Cursor); to instead run\n'
  printf '# only managed hooks, an admin can add "allow_managed_hooks_only = true".\n'
  printf '[features]\nhooks = true\n\n'
  # Events endorctl governs (SessionStart also bootstraps endorctl). PreToolUse,
  # PermissionRequest, and PostToolUse carry an all-tools matcher; the rest fire
  # once per event. Codex has no PostToolUseFailure (PostToolUse covers failures).
  codex_event SessionStart      "$_s" ""
  codex_event UserPromptSubmit  "$_a" ""
  codex_event PreToolUse        "$_a" ".*"
  codex_event PermissionRequest "$_a" ".*"
  codex_event PostToolUse       "$_a" ".*"
  codex_event Stop              "$_a" ""
}

# Copilot takes one JSON policy hook file covering both local surfaces (the
# Copilot CLI and Copilot agent mode in VS Code). Event names must be PascalCase:
# the CLI selects its payload format from the config's casing, and only the
# PascalCase form emits the hook_event_name field that `ai-audit copilot` needs to
# know which event fired. Matchers are deliberately unused (VS Code parses but
# does not apply them).
#
# One "command" key serves both surfaces: the CLI documents it as the
# cross-platform fallback, "copied to both bash and powershell when those fields
# are absent", and it is the only command key VS Code recognizes (VS Code knows
# nothing of bash/powershell). The two disagree on the timeout spelling - the CLI
# reads timeoutSec, VS Code reads timeout - so both are emitted and each surface
# ignores the one it does not know. Emitting a single command key also keeps the
# session hook from carrying the whole bootstrap twice.
#
# The Windows command is the self-contained `powershell -NoProfile
# -EncodedCommand ...` form, so it needs no per-shell or per-OS key either.
copilot_hook() {  # $1=event  $2=js-escaped command  $3=timeout secs  $4=trailing "," or ""
  printf '    "%s": [\n      {\n        "type": "command",\n        "command": "%s",\n        "timeoutSec": %s,\n        "timeout": %s\n      }\n    ]%s\n' \
    "$1" "$2" "$3" "$3" "$4"
}

build_copilot() {
  _s=$(js "$cmd_session"); _a=$(js "$cmd_audit")
  # On POSIX the bootstrap hands the download to a background job, so the session
  # hook returns immediately and the default 30s is ample. On Windows it still
  # fetches a ~300 MB binary inline, which would blow a 30s budget the first time
  # a machine runs an agent - so only that hook gets a long ceiling.
  case "$target_os" in
    windows) _session_timeout=1800 ;;
    *)       _session_timeout=30 ;;
  esac
  printf '{\n  "version": 1,\n  "hooks": {\n'
  copilot_hook SessionStart        "$_s" "$_session_timeout" ,
  copilot_hook UserPromptSubmit    "$_a" 30 ,
  copilot_hook PreToolUse          "$_a" 30 ,
  copilot_hook PostToolUse         "$_a" 30 ,
  copilot_hook PostToolUseFailure  "$_a" 30 ,
  copilot_hook Stop                "$_a" 30 ,
  copilot_hook SessionEnd          "$_a" 30 ""
  printf '  }\n}\n'
}

# Cortex Code takes the Claude Code hooks format, with the "*" matcher on every
# event. The event set is the one endorctl audits for Cortex Code; Stop,
# Notification, and PermissionRequest are not audited, so registering them would
# only add a process start per event. The installer (install-cortexcode.sh)
# finds Endor's entries in a user's file by the "ai-audit cortexcode" in the
# command, so a merge into an existing file can replace them on the next run.
cortexcode_hook() {  # $1=event  $2=js-escaped command  $3=timeout secs  $4=trailing "," or ""
  printf '    "%s": [\n      {\n        "matcher": "*",\n        "hooks": [\n          {\n            "type": "command",\n            "command": "%s",\n            "timeout": %s\n          }\n        ]\n      }\n    ]%s\n' \
    "$1" "$2" "$3" "$4"
}

build_cortexcode() {
  _s=$(js "$cmd_session"); _a=$(js "$cmd_audit")
  # As for Copilot: only the Windows session hook downloads inline, so only it
  # gets a ceiling longer than 30s.
  case "$target_os" in
    windows) _session_timeout=1800 ;;
    *)       _session_timeout=30 ;;
  esac
  printf '{\n  "hooks": {\n'
  cortexcode_hook SessionStart     "$_s" "$_session_timeout" ,
  cortexcode_hook UserPromptSubmit "$_a" 30 ,
  cortexcode_hook PreToolUse       "$_a" 30 ,
  cortexcode_hook PostToolUse      "$_a" 30 ,
  cortexcode_hook SessionEnd       "$_a" 30 ""
  printf '  }\n}\n'
}

# --- emit ---------------------------------------------------------------------
emit() { case "$agent" in claude) build_claude ;; cursor) build_cursor ;; codex) build_codex ;; copilot) build_copilot ;; cortexcode) build_cortexcode ;; esac; }
case "$agent" in claude) def_out="claude-settings.json" ;; cursor) def_out="cursor-hooks.json" ;; codex) def_out="codex-requirements.toml" ;; copilot) def_out="copilot-hooks.json" ;; cortexcode) def_out="cortexcode-hooks.json" ;; claude-cowork) def_out="endor-cowork-governance.zip" ;; esac
out_path="${output:-$def_out}"

if [ "$agent" = claude-cowork ]; then
  emit_cowork "$out_path"
elif [ "$out_path" = "-" ]; then
  emit
else
  out_dir=$(dirname -- "$out_path")
  [ -d "$out_dir" ] || die "output directory does not exist: $out_dir (run: mkdir -p \"$out_dir\")"
  emit > "$out_path"
  echo "render.sh: wrote $out_path (agent=$agent, target-os=$target_os)" >&2
fi
