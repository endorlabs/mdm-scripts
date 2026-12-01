#!/bin/sh
# runner.sh - paste this into your MDM as the script body (Jamf script, Kandji
# Custom Script, JumpCloud Command) to keep an agent's hook config current on
# macOS/Linux. On each run it fetches this repo at a pinned revision, renders the
# config, and places it - atomically, and only when the result changed. Run it on
# a recurring schedule and repo, credential, and flag changes all take effect.
#
# The MDM must put credentials in the environment before this runs:
#   ENDOR_API_CREDENTIALS_KEY   ENDOR_API_CREDENTIALS_SECRET   ENDOR_NAMESPACE
#   Jamf:    prepend  export ENDOR_API_CREDENTIALS_KEY="$4" ENDOR_API_CREDENTIALS_SECRET="$5" ENDOR_NAMESPACE="$6"
#   Kandji / JumpCloud: prepend  export ENDOR_API_CREDENTIALS_KEY='...' ...  (single-quoted)
# Use an audit-only / least-privilege credential.
#
# Endpoint needs only curl + tar (both ship with macOS/Linux) - no git/Xcode CLT
# and no jq/Homebrew. Windows doesn't use this - pre-generate and push via Intune
# (see docs/deploy-windows-intune.md).
#
# AGENT=cortexcode is different: Cortex Code reads hooks only from a file in the
# user's home, so the runner hands the rendered file to install-cortexcode.sh,
# which finds the user(s), merges with their own hooks, and writes as the user
# (see docs/deploy-cortexcode-runner.md).
# AGENT=claude-cowork builds the Claude Cowork plugin ZIP instead of a config
# file (also needs zip). Scope that to the one machine of the Claude organization
# Owner who uploads the plugin, not the fleet. See docs/deploy-claude-cowork.md.
set -eu

# --- settings: edit these ---------------------------------------------------
AGENT=cursor                                       # cursor | claude | codex | copilot | cortexcode | claude-cowork
REF=main                                           # pin to a reviewed tag/commit, e.g. v1.0.0
EXTRA=                                              # extra render flags, e.g. --env ENDOR_AI_AUDIT_NO_BLOCKING=true
DEST=                                              # override install path; empty = OS default (cortexcode: may be '~/...', quoted)
TARGET_USER=                                       # cortexcode only: user(s) to install for; empty = console user (macOS), session users (Linux)
REPO_SLUG=endorlabs/mdm-scripts                    # owner/repo the tarball is fetched from
# -----------------------------------------------------------------------------

os=$(uname -s)
case "$os" in
  Darwin) REPO="/Library/Application Support/EndorAIGovernance/repo" ;;
  *)      REPO="/var/lib/endor-ai-governance/repo" ;;
esac

# Default install path per (agent, OS). macOS Claude is profile-delivered (see
# docs/deploy-claude-profile.md), so set DEST yourself if you really want a file.
if [ -z "$DEST" ]; then
  case "$AGENT:$os" in
    cursor:Darwin) DEST="/Library/Application Support/Cursor/hooks.json" ;;
    cursor:Linux)  DEST="/etc/cursor/hooks.json" ;;
    claude:Linux)  DEST="/etc/claude-code/managed-settings.json" ;;
    # Codex reads a managed requirements.toml at /etc/codex on both macOS and
    # Linux; hooks from this source are auto-trusted. On macOS the tamper-resistant
    # alternative is an MDM profile (see docs/deploy-codex-profile.md) - deliver
    # that through your MDM instead of running this on the endpoint.
    codex:Darwin|codex:Linux) DEST="/etc/codex/requirements.toml" ;;
    # Copilot's policy level is the same directory on macOS and Linux. Hooks here
    # outrank user and project config, cannot be turned off with disableAllHooks,
    # and run regardless of folder trust - so this file is the enforcement point.
    # It is read by the Copilot CLI only; VS Code agent mode has no managed hook
    # path (see docs/deploy-copilot-policy.md).
    copilot:Darwin|copilot:Linux) DEST="/etc/github-copilot/policy.d/endor.json" ;;
    # Per user: install-cortexcode.sh resolves ~/.snowflake/cortex/hooks.json.
    cortexcode:Darwin|cortexcode:Linux) ;;
    # The Cowork plugin is uploaded to Claude, not read from disk: keep the ZIP
    # beside the fetched repo.
    claude-cowork:Darwin|claude-cowork:Linux) DEST="$(dirname "$REPO")/endor-cowork-governance.zip" ;;
    *) echo "runner.sh: set DEST for agent '$AGENT' on $os" >&2; exit 2 ;;
  esac
fi

mkdir -p "$(dirname "$REPO")"
# Root never creates a directory in a user's home: install-cortexcode.sh does
# that as the user.
[ "$AGENT" = cortexcode ] || mkdir -p "$(dirname "$DEST")"

# Fetch this repo at the pinned ref as a tarball with curl - no git, so no Xcode
# Command Line Tools (macOS /usr/bin/git is a CLT stub that fails with no GUI
# session). codeload serves a branch, tag, or commit SHA at this path over TLS;
# pinning REF to a reviewed tag/commit means the device runs a known revision.
# Extract into a root-owned path (never /tmp), replacing any prior copy so a
# removed file can't linger. --strip-components=1 drops the "<repo>-<ref>/" top
# dir GitHub tarballs wrap everything in.
rm -rf "$REPO"
mkdir -p "$REPO"
curl -fsSL --retry 5 --retry-connrefused --retry-all-errors \
  "https://codeload.github.com/$REPO_SLUG/tar.gz/$REF" \
  | tar -xz -C "$REPO" --strip-components=1

if [ "$AGENT" = cortexcode ]; then
  work=$(mktemp -d "$(dirname "$REPO")/cortexcode.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  sh "$REPO/agent-governance/scripts/render.sh" --agent cortexcode $EXTRA -o "$work/hooks.json"
  sh "$REPO/agent-governance/scripts/install-cortexcode.sh" --users "$TARGET_USER" --dest "$DEST" "$work/hooks.json"
  exit 0
fi

# The Cowork plugin: a ZIP differs on every build (timestamps), so compare the
# plugin's files with the last build and replace the ZIP only when they changed.
# The output says whether it needs uploading again. Both hold the key: owner-only.
if [ "$AGENT" = claude-cowork ]; then
  case "$DEST" in *.zip) ;; *) echo "runner.sh: DEST must end in .zip for claude-cowork: $DEST" >&2; exit 2 ;; esac
  umask 077
  BUILT="$(dirname "$REPO")/cowork-plugin"
  rm -rf "$BUILT.new"
  sh "$REPO/agent-governance/scripts/render.sh" --agent "$AGENT" $EXTRA -o "$BUILT.new"
  if [ -f "$DEST" ] && [ -d "$BUILT" ] && diff -rq "$BUILT.new" "$BUILT" >/dev/null 2>&1; then
    rm -rf "$BUILT.new"
    echo "runner.sh: plugin unchanged, nothing to upload ($DEST)"
  else
    sh "$REPO/agent-governance/scripts/render.sh" --agent "$AGENT" $EXTRA -o "$DEST.new.zip"
    mv "$DEST.new.zip" "$DEST"
    rm -rf "$BUILT"
    mv "$BUILT.new" "$BUILT"
    echo "runner.sh: plugin changed - upload $DEST in Claude's Organization settings > Plugins & skills"
  fi
  exit 0
fi

# Render the config and swap it in only if it changed. Comparing the output (not
# the repo revision) means credential and flag changes take effect too.
sh "$REPO/agent-governance/scripts/render.sh" --agent "$AGENT" $EXTRA -o "$DEST.tmp"
if [ -f "$DEST" ] && cmp -s "$DEST.tmp" "$DEST"; then
  rm -f "$DEST.tmp"
else
  mv "$DEST.tmp" "$DEST"
fi
