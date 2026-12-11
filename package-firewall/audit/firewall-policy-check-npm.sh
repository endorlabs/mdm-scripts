#!/usr/bin/env bash
#
# firewall-policy-check-npm.sh: checks the packages in a JavaScript lockfile (npm, pnpm, Yarn or Bun)
# against the Endor Labs Package Firewall policy.
#
# Why: a project can hold packages in its lockfile that the firewall policy blocks today, for example
# because they were installed before the firewall was in place. This script asks the Package Firewall
# about each package and version in the lockfile and reports the verdict and the reason. It does not
# install anything and does not change the project.
#
# Supported lockfiles: package-lock.json and npm-shrinkwrap.json (lockfileVersion 1, 2 and 3), and
# pnpm-lock.yaml (lockfileVersion 5.x, 6.x and 9.x), yarn.lock (Yarn 1 and Yarn 2 or later), and
# bun.lock (lockfileVersion 0, 1 and 2). The binary bun.lockb is not supported: run
# "bun install --save-text-lockfile --lockfile-only" (Bun 1.2 or later) to write a bun.lock.
#
# ------------------------------------------------------------------------------------------------
# BEFORE YOU RUN
#
# 1. Tools on PATH: jq, curl.
# 2. An Endor Labs API key and secret with access to the Package Firewall namespace.
# 3. Set these environment variables:
#
#      export PFW_URL=<Package Firewall npm URL>       # https://<host>/v1/namespaces/<namespace>/firewall/npm
#      export ENDOR_API_KEY=<Endor Labs API key>
#      export ENDOR_API_SECRET=<Endor Labs API secret>
#
#    Optional: PFW_UI_URL=https://<Endor Labs host>, the Endor Labs page host for the link to the
#    firewall events at the end. Set it only when the script cannot work it out from PFW_URL.
#
# 4. Run it in the project directory (the one with the lockfile), or name the lockfile:
#
#      ./firewall-policy-check-npm.sh [--lockfile <path>] [--out <report path>] [--parallel <n>] [--list]
#
#      --lockfile <path>  The lockfile to check. Default: npm-shrinkwrap.json, else
#                         package-lock.json, else pnpm-lock.yaml, else yarn.lock, else
#                         bun.lock, in the current directory.
#      --out <path>  Report file. Default: ./firewall-policy-check-npm-<run ID>.tsv
#      --parallel <n>  How many packages to check at the same time, 1 to 20. Default: 5.
#      --list        Only print the packages that would be checked, then stop. Needs no
#                    PFW_URL, API key or network.
#      -h, --help    Show this text.
#
# POLICY SETTINGS FOR A USEFUL REPORT
#
# The Package Firewall answers each package with allow or block only, and the script reports that
# answer. Set the policy of the namespace in PFW_URL before you run:
#
# - Set the action of every check you want in the report to BLOCK: malware, minimum age,
#   restricted licenses and CVSS severity. A check set to WARN gives the same answer as a clean
#   package, so the report shows that package as ALLOW.
# - A check that is not turned on is not applied and never shows in the report.
# - A package in the policy exceptions skips every check and is reported as ALLOW.
# - BLOCK also stops real installs through this namespace. If that is not acceptable, run the
#   script against a namespace that only the script uses, with the checks set to BLOCK.
# - The Package Firewall reads a policy change within 1 minute. Wait 1 minute after a change.
#
# WHAT TO EXPECT
#
# - One Package Firewall request per unique package and version, up to --parallel at the same
#   time. The report lists the packages in lockfile order. The script does not download
#   package content: an allowed package gets a redirect to the registry. The script sends only a
#   HEAD request (no credentials) to that address, to confirm that the registry has the file.
#   A package the firewall allows but the registry does not have (for example a private package)
#   is reported as NO_VERDICT, not ALLOW.
# - Each blocked package writes one BLOCK event in the Endor Labs firewall logs, from the API key above.
#   Every event shows the user "firewall-policy-check:<project name>:<run ID>", so you can tell
#   these events apart from real installs and see which project and which run they came from. The
#   project name is the "name" in the lockfile (for pnpm-lock.yaml, yarn.lock and bun.lock, in the
#   package.json next to it),
#   else the name of the folder that holds the lockfile.
#   The run ID is "run-" and 8 random characters (run-jlr399qm), new for each run, and the
#   script prints it. Search the firewall logs for the run ID to see the events of one run.
# - A package that the policy only warns about is reported as ALLOW, and writes one WARN event.
# - The policy is applied as of now. A version that is younger than the policy minimum age is
#   reported as BLOCK (MIN_AGE_NOT_MET), and can be ALLOW on a later run.
# - Packages that do not come from a registry (local folders, links, git) and packages bundled
#   inside another package are not checked. They are reported as SKIPPED. pnpm-lock.yaml, yarn.lock
#   and bun.lock do not list bundled packages, and pnpm-lock.yaml and a Yarn 1 yarn.lock do not list
#   workspace packages or link: dependencies, so they are not in the report.
# - A yarn.lock (Yarn 2 or later) package with a Yarn patch is checked as the registry package
#   that the patch applies to.
# - Report columns: verdict, package, version, reason_code, policy_violation_detail, resolved.
#   verdict is ALLOW, BLOCK, NO_VERDICT (the Package Firewall gave no allow or block answer, for
#   example a private package it does not know, a timeout or an error: read
#   policy_violation_detail) or SKIPPED.
# - Every output line starts with the UTC time, for example [2026-12-07T04:21:50Z].
# - The screen shows only the packages that violate the policy (and any without a verdict).
#   The report file lists every package.
# - Exit code: 0 when nothing is blocked, 2 when at least one package is blocked, 1 on an error.
# ------------------------------------------------------------------------------------------------

if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
case ":${SHELLOPTS:-}:" in *:posix:*) exec bash "$0" "$@" ;; esac
set -euo pipefail

CURL_MAX_TIME=60

usage() {
  sed -n '2,/^set -euo pipefail/p' "$0" | grep '^#' | grep -v '^# ----' | sed 's/^# \{0,1\}//'
}

# now prints the current UTC time.
now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# say prints one message line with a UTC timestamp. With no argument it prints an empty line.
say() {
  if [ -n "${1:-}" ]; then printf '[%s] %s\n' "$(now)" "$1"; else echo; fi
}

# stamp puts a UTC timestamp in front of each non-empty line it reads.
stamp() {
  local line
  while IFS= read -r line; do
    if [ -n "$line" ]; then printf '[%s] %s\n' "$(now)" "$line"; else echo; fi
  done
}

fail() {
  printf '[%s] ERROR: %s\n' "$(now)" "$1" >&2
  [ "${2:-}" = "usage" ] && printf '\nRun "%s --help" for the setup steps.\n' "$0" >&2
  exit 1
}

lockfile=""
out_file=""
PARALLEL=5
list_only=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --list)
      list_only=1
      ;;
    --lockfile)
      [ $# -ge 2 ] && [ -n "$2" ] || fail "--lockfile needs a file path." usage
      lockfile=$2
      shift
      ;;
    --lockfile=*)
      lockfile=${1#--lockfile=}
      [ -n "$lockfile" ] || fail "--lockfile needs a file path." usage
      ;;
    --parallel)
      [ $# -ge 2 ] && [ -n "$2" ] || fail "--parallel needs a number." usage
      PARALLEL=$2
      shift
      ;;
    --parallel=*)
      PARALLEL=${1#--parallel=}
      ;;
    --out)
      [ $# -ge 2 ] && [ -n "$2" ] || fail "--out needs a file path." usage
      out_file=$2
      shift
      ;;
    --out=*)
      out_file=${1#--out=}
      [ -n "$out_file" ] || fail "--out needs a file path." usage
      ;;
    *)
      fail "unknown argument \"$1\"." usage
      ;;
  esac
  shift
done
case "$PARALLEL" in
  "" | *[!0-9]*) fail "--parallel needs a whole number from 1 to 20." usage ;;
esac
[ "$PARALLEL" -ge 1 ] && [ "$PARALLEL" -le 20 ] || fail "--parallel needs a whole number from 1 to 20." usage

# ---- Validation ---------------------------------------------------------------------------------

missing_tools=""
for tool in jq curl; do
  command -v "$tool" >/dev/null 2>&1 || missing_tools="$missing_tools $tool"
done
[ -z "$missing_tools" ] || fail "these tools are not on PATH:$missing_tools. Install them, then run again." usage

# bun_to_json prints a bun.lock as JSON: bun.lock is JSON with a comma allowed before "]" and "}".
bun_to_json() {
  awk '{ text = text $0 "\n" } END { gsub(/,[ \t\r\n]*\]/, "]", text); gsub(/,[ \t\r\n]*}/, "}", text); printf "%s", text }' "$lockfile"
}

also_found=""
if [ -n "$lockfile" ]; then
  [ -f "$lockfile" ] || fail "lockfile \"$lockfile\" does not exist or is not a file." usage
  case "${lockfile##*/}" in
    bun.lockb) fail "\"$lockfile\": The binary bun.lockb is not supported: run \"bun install --save-text-lockfile --lockfile-only\" (Bun 1.2 or later) to write a bun.lock, then run this script again." ;;
  esac
else
  # npm uses npm-shrinkwrap.json instead of package-lock.json when both exist.
  for name in npm-shrinkwrap.json package-lock.json pnpm-lock.yaml yarn.lock bun.lock; do
    if [ -f "$name" ]; then
      lockfile=$name
      break
    fi
  done
  others=""
  for name in package-lock.json pnpm-lock.yaml yarn.lock bun.lock; do
    [ -f "$name" ] && [ "$name" != "$lockfile" ] && others="$others $name"
  done
  if [ -z "$lockfile" ]; then
    [ ! -f bun.lockb ] || fail "only bun.lockb in $(pwd). The binary bun.lockb is not supported: run \"bun install --save-text-lockfile --lockfile-only\" (Bun 1.2 or later) to write a bun.lock, then run this script again."
    fail "no package-lock.json, npm-shrinkwrap.json, pnpm-lock.yaml, yarn.lock or bun.lock in $(pwd). Run the script in the project directory, or use --lockfile." usage
  fi
  # npm-shrinkwrap.json replaces package-lock.json, so that pair is not reported.
  [ "$lockfile" = "npm-shrinkwrap.json" ] && others=${others# package-lock.json}
  also_found=$others
fi
lockfile="$(cd "$(dirname "$lockfile")" && pwd)/$(basename "$lockfile")"

# A pnpm lockfile is YAML and starts with "lockfileVersion:", after an optional "---" line.
lock_type=npm
if sed -n '1,3p' "$lockfile" | grep -q '^lockfileVersion:'; then
  lock_type=pnpm
  lock_version=$(sed -n 's/^lockfileVersion: *//p' "$lockfile" | tail -n 1 | tr -d "'\"\r ")
  case "$lock_version" in
    5.* | 6.* | 9.*) ;;
    *) fail "$lockfile has pnpm lockfileVersion $lock_version. This script supports pnpm lockfileVersion 5.x, 6.x and 9.x." ;;
  esac
  lock_desc="pnpm lockfileVersion $lock_version"
elif bun_json=$(bun_to_json) && printf '%s' "$bun_json" | jq -e '(.workspaces | type) == "object" and (.packages // {} | type) == "object"' >/dev/null 2>&1; then
  lock_type=bun
  lock_version=$(printf '%s' "$bun_json" | jq -r '.lockfileVersion // empty')
  case "$lock_version" in
    0 | 1 | 2) ;;
    *) fail "$lockfile has bun lockfileVersion ${lock_version:-none}. This script supports bun lockfileVersion 0, 1 and 2." ;;
  esac
  lock_desc="bun lockfileVersion $lock_version"
elif grep -q '^__metadata:' "$lockfile"; then
  lock_type=yarn-berry
  lock_version=$(awk '/^__metadata:/ { m = 1; next } m && /^[^ ]/ { m = 0 } m && /^  version:/ { print $2; exit }' "$lockfile" | tr -d "'\"\r")
  lock_desc="Yarn 2 or later lockfile, __metadata version ${lock_version:-unknown}"
elif sed -n '1,5p' "$lockfile" | grep -q '^# yarn lockfile v1'; then
  lock_type=yarn-v1
  lock_version=1
  lock_desc="Yarn 1 lockfile"
else
  jq -e 'type == "object"' "$lockfile" >/dev/null 2>&1 || fail "$lockfile is not valid JSON, and is not a pnpm-lock.yaml, yarn.lock or bun.lock."
  # Every package-lock.json and npm-shrinkwrap.json has lockfileVersion. package.json does not.
  lock_version=$(jq -r '.lockfileVersion // empty' "$lockfile")
  [ -n "$lock_version" ] || fail "$lockfile has no lockfileVersion, so it is not an npm lockfile (package-lock.json or npm-shrinkwrap.json)."
  case "$lock_version" in
    1 | 2 | 3) ;;
    *) fail "$lockfile has lockfileVersion $lock_version. This script supports versions 1, 2 and 3." ;;
  esac
  lock_desc="lockfileVersion $lock_version"
fi

# ---- Read the lockfile --------------------------------------------------------------------------

# The lists below separate their fields with the ASCII unit separator, not a tab: `read` merges
# adjacent tabs, so an empty field (for example no version) would shift the fields after it.
SEP=$'\x1f'

# packages_list prints "<name>SEP<version>SEP<resolved>SEP<skip reason>" for each package entry in
# the lockfile. Versions 2 and 3 have a flat "packages" map. Version 1 has only a nested
# "dependencies" tree. The skip reason is empty for a package to check.
packages_list() {
  case "$lock_type" in
    pnpm) pnpm_packages_list; return ;;
    yarn-v1 | yarn-berry) yarn_packages_list; return ;;
    bun) bun_packages_list; return ;;
  esac
  jq -r '
    def row(name; v):
      [ name,
        (v.version // ""),
        (v.resolved // ""),
        (if (v.inBundle // false) or (v.bundled // false) then "bundled inside another package"
         elif (v.link // false) then "link to a local folder"
         else "" end) ] | map(gsub("[\u001f\t\r\n]"; " ")) | join("\u001f");
    def v1deps:
      (.dependencies // {}) | to_entries[] | (row(.key; .value)), (.value | v1deps);
    if .packages then
      .packages | to_entries[]
      # Keys without "node_modules/" are the project itself ("") and its workspace folders.
      | select(.key | contains("node_modules/"))
      | row(.value.name // (.key | sub(".*node_modules/"; "")); .value)
    else
      v1deps
    end
  ' "$lockfile"
}

# pnpm_packages_list prints the same fields for each entry of the "packages" section of a
# pnpm-lock.yaml. The entry key holds the name and version:
#   5.x: /name/1.0.0 or /@scope/name/1.0.0, peers after "_"
#   6.x: /name@1.0.0 or /@scope/name@1.0.0, peers in "(...)"
#   9.x: name@1.0.0 or @scope/name@1.0.0, peers in "(...)" (only in "snapshots", not read here)
# A 9.x key from git, a URL or a folder has that source as the version (name@file:dir,
# name@https://...), which classify skips. A 5.x or 6.x key without the leading "/" (file:dir,
# github.com/o/r/sha, a URL) gives the name and version in "name:" and "version:" lines.
# A file can hold an extra YAML document before the lockfile, so only the last document is read.
pnpm_packages_list() {
  awk -v major="${lock_version%%.*}" -v SEP="$SEP" '
    function clean(x) { gsub(/[\t\r\n\037]/, " ", x); return x }
    function field(line, k,   v) {
      if (match(line, k ": [^,}]+")) { v = substr(line, RSTART + length(k) + 2, RLENGTH - length(k) - 2); return v }
      return ""
    }
    function flush(   name, ver, skip, at, i) {
      if (key == "") return
      name = ""; ver = ""; skip = ""
      if (major == 9 || substr(key, 1, 1) == "/") {
        k = key; sub(/^\//, "", k)
        if (major == 5) {
          i = match(k, /\/[^\/]*$/)
          name = substr(k, 1, i - 1); ver = substr(k, i + 1); sub(/_.*/, "", ver)
        } else {
          at = index(substr(k, 2), "@") + 1
          if (at > 1) { name = substr(k, 1, at - 1); ver = substr(k, at + 1) } else { name = k }
          if (ver !~ /^(file|link|git|github|https?):/) sub(/\(.*/, "", ver)
        }
      } else {
        name = ename; ver = ever
        if (key ~ /^(file|link):/) skip = "local folder or file"
        else skip = "not from a registry (" key ")"
      }
      if (name == "") { name = key; skip = "no package name in the lockfile" }
      out[++n] = clean(name) SEP clean(ver) SEP clean(res) SEP skip
      key = ""
    }
    /^---[ \t\r]*$/ { flush(); n = 0; insec = 0; next }
    /^[^ \t#]/ { flush(); insec = ($0 ~ /^packages:[ \t\r]*$/); next }
    !insec { next }
    /^  [^ \t#]/ {
      flush()
      key = $0; sub(/^  /, "", key); sub(/[ \t\r]+$/, "", key); sub(/:( \{\})?$/, "", key)
      gsub(/^[\047"]|[\047"]$/, "", key)
      ename = ""; ever = ""; res = ""
      next
    }
    /^    name: / { ename = $0; sub(/^    name: */, "", ename); gsub(/[\047"\r]/, "", ename); next }
    /^    version: / { ever = $0; sub(/^    version: */, "", ever); gsub(/[\047"\r]/, "", ever); next }
    /^    resolution: / {
      res = field($0, "tarball"); if (res == "") res = field($0, "repo"); if (res == "") res = field($0, "directory")
      next
    }
    END { flush(); for (i = 1; i <= n; i++) print out[i] }
  ' "$lockfile"
}

# yarn_packages_list prints the same fields for each entry of a yarn.lock. An entry starts with a
# line at column 0 that lists the requests it answers ("name@range", ...).
#   Yarn 1: "version" and "resolved" lines. The first request gives the name, and the source when
#   it is not a registry range (file:, link:, git, a URL, user/repo). npm:real@1.0.0 is an alias.
#   Yarn 2 or later: a "resolution" line, "name@protocol:reference". npm: is a registry package.
#   patch: is checked as the npm: package inside it. workspace: is the project or one of its
#   folders: the project root is left out. Every other protocol is not from a registry.
yarn_packages_list() {
  awk -v berry="$([ "$lock_type" = "yarn-berry" ] && echo 1 || echo 0)" -v SEP="$SEP" '
    function clean(x) { gsub(/[\t\r\n\037]/, " ", x); return x }
    function unq(x) { gsub(/^[ \t]*"|"[ \t\r]*$/, "", x); return x }
    # splitat sets NAME and REST from "name@rest", where a leading "@" belongs to the scope.
    function splitat(x,   at) {
      at = index(substr(x, 2), "@") + 1
      if (at > 1) { NAME = substr(x, 1, at - 1); REST = substr(x, at + 1) } else { NAME = x; REST = "" }
    }
    function flush(   name, ver, skip, inner) {
      if (key == "") return
      name = ""; ver = ""; skip = ""
      if (berry) {
        if (res == "") { key = ""; return }
        splitat(res); name = NAME
        if (REST ~ /^patch:/) {
          inner = substr(REST, 7); sub(/#.*/, "", inner); gsub(/%3A/, ":", inner); gsub(/%40/, "@", inner)
          splitat(inner); name = NAME; REST = REST
        }
        if (REST ~ /^npm:/) { ver = substr(REST, 5); sub(/::.*/, "", ver) }
        else if (REST ~ /^workspace:/) {
          if (REST == "workspace:.") { key = ""; return }
          ver = yver; skip = "workspace package (" substr(REST, 11) ")"
        }
        else if (REST ~ /^(file|link|portal):/) { ver = REST; sub(/::.*/, "", ver); sub(/#.*/, "", ver); skip = "local folder or file" }
        else { ver = REST; sub(/::.*/, "", ver); skip = "not from a registry" }
      } else {
        first = key; sub(/:[ \t\r]*$/, "", first); sub(/, .*/, "", first); first = unq(first)
        splitat(first); name = NAME; range = REST; ver = yver
        if (range ~ /^npm:/) {
          range = substr(range, 5)
          if (index(substr(range, 2), "@") > 0) { splitat(range); name = NAME; range = REST }
        }
        # A skipped package gets its source as the version, so it never hides a registry package
        # with the same name and version.
        if (range ~ /^(file|link|portal):/) { skip = "local folder or file"; ver = range }
        else if (range ~ /^(git|github:|gitlab:|bitbucket:|https?:)/ || range ~ /^[^@:\/]+\/[^\/]+/) { skip = "not from a registry"; ver = range }
        else if (yres ~ /^(git|https?:\/\/codeload\.)/) { skip = "not from a registry"; ver = yres }
      }
      if (name == "") { name = key; skip = "no package name in the lockfile" }
      out[++n] = clean(name) SEP clean(ver) SEP clean(berry ? res : yres) SEP skip
      key = ""
    }
    /^[ \t]*#/ || /^[ \t\r]*$/ { next }
    /^__metadata:/ { flush(); key = ""; meta = 1; next }
    /^[^ ]/ { flush(); meta = 0; key = $0; yver = ""; yres = ""; res = ""; next }
    meta { next }
    berry && /^  version: / { yver = $0; sub(/^  version: */, "", yver); yver = unq(yver); next }
    berry && /^  resolution: / { res = $0; sub(/^  resolution: */, "", res); res = unq(res); next }
    !berry && /^  version / { yver = $0; sub(/^  version */, "", yver); yver = unq(yver); next }
    !berry && /^  resolved / { yres = $0; sub(/^  resolved */, "", yres); yres = unq(yres); next }
    END { flush(); for (i = 1; i <= n; i++) print out[i] }
  ' "$lockfile"
}

# bun_packages_list prints the same fields for each entry of the "packages" map of a bun.lock. The
# first item of an entry is "name@version" for a registry package, else "name@<source>":
# workspace:, file:, link:, git, github: or a URL. The second item of a registry package is its
# registry URL, empty for the default registry.
bun_packages_list() {
  printf '%s' "$bun_json" | jq -r '
    .packages | to_entries[] | (.value[0] // "") as $id
    | ($id[1:] | index("@")) as $at
    | (if $at == null then [$id, ""] else [$id[0:$at + 1], $id[$at + 2:]] end) as [$name, $src]
    | ($src | sub("^npm:"; "")) as $src
    | (if ($src | test("^[0-9]+\\.[0-9]+\\.[0-9]+")) then [$src, ((.value[1] // "") | if type == "string" then . else "" end), ""]
       elif ($src | startswith("workspace:")) then ["", "", "workspace package (" + $src[10:] + ")"]
       elif ($src | test("^(file|link):")) then [$src, "", "local folder or file"]
       elif $src == "" then ["", "", "no version in the lockfile"]
       else [$src, "", "not from a registry"] end) as [$ver, $res, $skip]
    | [$name, $ver, $res, $skip] | map(gsub("[\u001f\t\r\n]"; " ")) | join("\u001f")
  '
}

# classify reads packages_list output and prints the same fields, with the real name and version
# for an alias, and a skip reason for a package that does not come from a registry.
classify() {
  local name version resolved skip rest
  while IFS=$SEP read -r name version resolved skip; do
    # Version 1 writes an alias ("x": "npm:real@1.0.0") as the version.
    case "$version" in
      npm:*)
        rest=${version#npm:}
        name=${rest%@*}
        version=${rest##*@}
        ;;
    esac
    if [ -z "$skip" ]; then
      case "$version" in
        "") skip="no version in the lockfile" ;;
        file:* | link:*) skip="local folder or file" ;;
        git* | github:* | http:* | https:*) skip="not from a registry ($version)" ;;
      esac
    fi
    if [ -z "$skip" ]; then
      case "$resolved" in
        file:* | link:*) skip="local folder or file" ;;
        git* | github:*) skip="not from a registry (git)" ;;
      esac
    fi
    printf '%s\n' "$name$SEP$version$SEP$resolved$SEP$skip"
  done
}

entries_file=$(mktemp)
body_file=$(mktemp)
trap 'rm -f "$entries_file" "$body_file"' EXIT

# One row per package and version: a lockfile lists the same version once for each place it is installed.
packages_list | classify | LC_ALL=C sort -t "$SEP" -k1,1 -k2,2 -u >"$entries_file"
entry_count=$(wc -l <"$entries_file" | tr -d ' ')
check_count=$(awk -F"$SEP" '$4 == ""' "$entries_file" | wc -l | tr -d ' ')

# align prints tab-separated lines as aligned columns, when `column` is available.
align() {
  if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')"; else cat; fi
}

if [ "$list_only" = "1" ]; then
  say "Lockfile: $lockfile ($lock_desc)"
  [ -z "$also_found" ] || say "Also found:$also_found (not checked; use --lockfile to check one)"
  say "Unique packages: $entry_count, to check: $check_count, to skip: $((entry_count - check_count))"
  echo
  say "Packages that will be checked ($check_count):"
  { printf 'package\tversion\n'; awk -F"$SEP" -v OFS='\t' '$4 == "" { print $1, $2 }' "$entries_file"; } | align
  if [ "$check_count" -lt "$entry_count" ]; then
    echo
    say "Packages that will be skipped ($((entry_count - check_count))):"
    { printf 'package\tversion\tskip_reason\n'; awk -F"$SEP" -v OFS='\t' '$4 != "" { print $1, ($2 == "" ? "-" : $2), $4 }' "$entries_file"; } | align
  fi
  exit 0
fi

# var_problem prints what is wrong with the value of one variable, or nothing when it looks right.
var_problem() {
  local name=$1 value=$2
  case "$value" in
    "") echo "not set"; return ;;
    *[[:space:]]*) echo "contains a space or a line break"; return ;;
    *\"* | *\'* | *\\*) echo "contains a quote or a backslash"; return ;;
    *\<* | *\>*) echo "still holds a placeholder (<...>)"; return ;;
  esac
  case "$name" in
    ENDOR_API_KEY | ENDOR_API_SECRET)
      case "$value" in endr+?*) ;; *) echo "does not start with \"endr+\" (copy it again from the API key)"; return ;; esac
      if [ "$name" = "ENDOR_API_SECRET" ] && [ "$value" = "${ENDOR_API_KEY:-}" ]; then
        echo "same value as ENDOR_API_KEY (set the secret, not the key)"
        return
      fi
      ;;
    PFW_URL)
      case "${value%/}" in
        https://*/v1/namespaces/?*/firewall/npm) ;;
        https://*/firewall/*) echo "is not an npm firewall URL (it must end with /firewall/npm)"; return ;;
        *) echo "must look like https://<host>/v1/namespaces/<namespace>/firewall/npm"; return ;;
      esac
      ;;
  esac
}

# Check every variable first and report all problems at once.
problems=0
report=""
for var in PFW_URL ENDOR_API_KEY ENDOR_API_SECRET; do
  problem=$(var_problem "$var" "${!var:-}")
  if [ -n "$problem" ]; then
    problems=$((problems + 1))
    report="$report$(printf '  %-17s: %s' "$var" "$problem")"$'\n'
  else
    report="$report$(printf '  %-17s: ok' "$var")"$'\n'
  fi
done
if [ "$problems" -gt 0 ]; then
  printf '[%s] ERROR: %d environment variable(s) need to be fixed:\n%s' "$(now)" "$problems" "$report" >&2
  printf '\nRun "%s --help" for the setup steps.\n' "$0" >&2
  exit 1
fi
PFW_URL="${PFW_URL%/}"
case "${PFW_UI_URL:-}" in
  "" | https://?*) ;;
  *) fail "PFW_UI_URL must look like https://<Endor Labs host>, or not be set." usage ;;
esac

b64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

# Every request carries the user attribution "firewall-policy-check:<project name>:<run ID>", so its
# events in the firewall logs show that they come from this check, for which project and which run. The project name
# is the lockfile "name", else the name of the lockfile folder. The Package Firewall reads it from
# the username: base64(base64("userattr:<attribution>") + ":" + API key).
if [ "$lock_type" != "npm" ]; then
  project_name=""
  pkg_json="$(dirname "$lockfile")/package.json"
  [ -f "$pkg_json" ] && project_name=$(jq -r '.name // empty' "$pkg_json" 2>/dev/null | tr -d '[:cntrl:]') || true
else
  project_name=$(jq -r '.name // .packages[""].name // empty' "$lockfile" | tr -d '[:cntrl:]')
fi
[ -n "$project_name" ] || project_name=$(basename "$(dirname "$lockfile")")
# The run ID is "run-" and 8 random letters or digits, for example run-jlr399qm.
RUN_ID="run-$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' | cut -c1-8)"
[ "${#RUN_ID}" -eq 12 ] || fail "could not make a run ID from /dev/urandom."
ATTRIBUTION="firewall-policy-check:${project_name}:${RUN_ID}"
PFW_USER=$(b64 "$(b64 "userattr:$ATTRIBUTION"):$ENDOR_API_KEY")

# The API key and secret go to curl on stdin, so they do not show in the process list.
pfw_curl() {
  printf 'user = "%s:%s"\n' "$PFW_USER" "$ENDOR_API_SECRET" |
    curl -K - -s --max-time "$CURL_MAX_TIME" "$@"
}

one_line() {
  tr '\t\r\n' '   ' | cut -c1-400 | sed 's/ *$//'
}

# short_detail drops the documentation link that ends the Package Firewall message.
short_detail() {
  one_line | sed 's/; see https\{0,1\}:\/\/[^ ]*$//'
}

say "Checking the Endor Labs API key against $PFW_URL..."
probe="$PFW_URL/is-number"
probe_code=$(pfw_curl -o "$body_file" -w '%{http_code}' "$probe") || true
probe_message=$(one_line <"$body_file")
case "$probe_code" in
  2??) ;;
  401 | 403)
    # The Package Firewall answers 403 both for a wrong key or secret and for a key without
    # access to the namespace. Only its message tells them apart, so show it.
    fail "the Package Firewall refused the API key ($probe_code): \"$probe_message\". Check that ENDOR_API_KEY and ENDOR_API_SECRET are the key and secret of one API key, and that the key has access to the namespace in $PFW_URL." ;;
  000) fail "no answer from $PFW_URL within ${CURL_MAX_TIME}s. Check the URL and the network." ;;
  *) fail "the Package Firewall answered $probe_code for a test request ($probe): \"$probe_message\"." ;;
esac

[ -n "$out_file" ] || out_file="./firewall-policy-check-npm-$RUN_ID.tsv"
: >"$out_file" 2>/dev/null || fail "cannot write the report file \"$out_file\"."
out_file="$(cd "$(dirname "$out_file")" && pwd)/$(basename "$out_file")"

echo
say "  Lockfile           : $lockfile ($lock_desc)"
[ -z "$also_found" ] || say "  Also found         :$also_found (not checked; use --lockfile to check one)"
say "  Packages           : $entry_count unique, $check_count to check, $((entry_count - check_count)) skipped"
say "  Package Firewall   : $PFW_URL"
say "  Run ID             : $RUN_ID"
say "  User attribution   : $ATTRIBUTION"
say "  Parallel checks    : $PARALLEL"
say "  Report             : $out_file"
echo
say "Only the policy checks set to BLOCK show in this report. A check set to WARN, and a package in"
say "the policy exceptions, are reported as ALLOW. See \"POLICY SETTINGS\" in --help."
echo

# ---- Check each package -------------------------------------------------------------------------

# check_one checks one package and writes its report row to "$RESULT_DIR/<index>.row". Up to
# PARALLEL copies run at the same time (xargs -P), so it writes only its own files and reads only
# the exported variables. Its argument is "<index>SEP<name>SEP<version>SEP<resolved>".
check_one() {
  local index name version resolved body answer code location registry_host exists
  local verdict="NO_VERDICT" reason_code="-" detail="-"
  IFS=$SEP read -r index name version resolved <<<"$1"
  body="$RESULT_DIR/$index.body"
  : >"$body"
  # <name>/-/<name without scope>-<version>.tgz, the npm registry path of the package file.
  answer=$(pfw_curl -o "$body" -w '%{http_code} %{redirect_url}' "$PFW_URL/$name/-/${name##*/}-$version.tgz") || true
  code=${answer%% *}
  location=${answer#* }
  case "$code" in
    301 | 302 | 307 | 308)
      # The firewall redirects an allowed package to the registry without checking that the file
      # exists there. A HEAD request to the redirect target (no credentials, no download) tells
      # an allowed package apart from one the registry does not have.
      registry_host=${location#*://}
      registry_host=${registry_host%%/*}
      exists=""
      if [ -n "$location" ]; then
        exists=$(curl -s -o /dev/null -I --max-time "$CURL_MAX_TIME" -w '%{http_code}' "$location") || true
      fi
      case "$exists" in
        200)
          verdict="ALLOW"
          ;;
        404 | 410)
          detail="allowed by the firewall, but not found at ${registry_host} (a private package, or a version that does not exist)"
          ;;
        *)
          verdict="ALLOW"
          detail="allowed by the firewall; could not confirm that ${registry_host:-the registry} has the file (HTTP ${exists:-none})"
          ;;
      esac
      ;;
    403)
      verdict="BLOCK"
      reason_code=$(jq -r '.code // empty' "$body" 2>/dev/null || true)
      detail=$(jq -r '.detail // .error // .reason // empty' "$body" 2>/dev/null || true)
      [ -n "$detail" ] || detail=$(one_line <"$body")
      detail=$(printf '%s' "$detail" | short_detail)
      [ -n "$reason_code" ] || reason_code="-"
      ;;
    000)
      detail="no answer within ${CURL_MAX_TIME}s"
      ;;
    404)
      detail="HTTP 404: not found on the public registry (a private package?)"
      ;;
    *)
      detail=$(jq -r '.detail // .error // .reason // empty' "$body" 2>/dev/null || true)
      [ -n "$detail" ] || detail=$(one_line <"$body")
      detail=$(printf 'HTTP %s: %s' "$code" "$detail" | short_detail)
      ;;
  esac
  # Write the row to a temporary name first, so a counted .row file is always complete.
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$verdict" "$name" "$version" "$reason_code" "$detail" "${resolved:--}" \
    >"$RESULT_DIR/$index.tmp"
  mv "$RESULT_DIR/$index.tmp" "$RESULT_DIR/$index.row"
  rm -f "$body"
}

# progress prints one line that updates in place, from the rows written so far.
progress() {
  [ -t 2 ] || return 0
  local counts done_count allow_count block_count other_count
  counts=$(find "$RESULT_DIR" -name '*.row' -exec cat {} + 2>/dev/null |
    awk -F'\t' '{ c[$1]++ } END { printf "%d %d %d %d", NR, c["ALLOW"], c["BLOCK"], c["NO_VERDICT"] }')
  read -r done_count allow_count block_count other_count <<<"$counts"
  printf '\r[%s]   Checked %d of %d packages: %d ALLOW, %d BLOCK, %d NO_VERDICT' \
    "$(now)" "$done_count" "$check_count" "$allow_count" "$block_count" "$other_count" >&2
}

RESULT_DIR=$(mktemp -d)
xargs_pid=""
trap 'rm -f "$entries_file" "$body_file"; rm -rf "$RESULT_DIR"; [ -z "$xargs_pid" ] || kill "$xargs_pid" 2>/dev/null || true' EXIT
export -f check_one pfw_curl one_line short_detail
export PFW_URL PFW_USER ENDOR_API_SECRET CURL_MAX_TIME SEP RESULT_DIR

if [ "$check_count" -gt 0 ]; then
  # One NUL-terminated record per package to check, numbered by its line in the entries file.
  # tr makes the NUL separators: the macOS awk cannot print a NUL byte.
  awk -F"$SEP" -v OFS="$SEP" '$4 == "" { print NR, $1, $2, $3 }' "$entries_file" | tr '\n' '\0' |
    xargs -0 -n 1 -P "$PARALLEL" "$BASH" -c 'check_one "$1"' check_one &
  xargs_pid=$!
  while kill -0 "$xargs_pid" 2>/dev/null; do
    progress
    sleep 1
  done
  wait "$xargs_pid" || true
  xargs_pid=""
  progress
fi
if [ -t 2 ]; then printf '\n' >&2; fi

# Build the report in lockfile order: skipped rows, and the rows the workers wrote.
printf 'verdict\tpackage\tversion\treason_code\tpolicy_violation_detail\tresolved\n' >>"$out_file"
line=0
while IFS=$SEP read -r name version resolved skip; do
  line=$((line + 1))
  [ -n "$name" ] || continue
  if [ -n "$skip" ]; then
    printf 'SKIPPED\t%s\t%s\t-\t%s\t%s\n' "$name" "${version:--}" "$skip" "${resolved:--}" >>"$out_file"
  elif [ -f "$RESULT_DIR/$line.row" ]; then
    cat "$RESULT_DIR/$line.row" >>"$out_file"
  else
    printf 'NO_VERDICT\t%s\t%s\t-\tno result (the check of this package did not finish)\t%s\n' \
      "$name" "${version:--}" "${resolved:--}" >>"$out_file"
  fi
done <"$entries_file"

counts=$(awk -F'\t' 'NR > 1 { c[$1]++ } END { printf "%d %d %d %d", c["ALLOW"], c["BLOCK"], c["NO_VERDICT"], c["SKIPPED"] }' "$out_file")
read -r allowed blocked other skipped <<<"$counts"
checked=$((allowed + blocked + other))

# firewall_logs_url prints the Endor Labs page with the Package Firewall events of this run, or
# nothing when the script cannot tell the Endor Labs host from PFW_URL. PFW_UI_URL, when set, is
# the Endor Labs host to use. Otherwise the host comes from the Package Firewall host:
#   factory.<domain>                                 -> app.<domain>
#   factory.<control plane>.<domain>                 -> app.<control plane>.<domain>
#   factory.<data plane>-us.<domain> (regional, US)  -> app.<domain>
firewall_logs_url() {
  local host rest label domain namespace ui
  if [ -n "${PFW_UI_URL:-}" ]; then
    ui=${PFW_UI_URL%/}
  else
    host=${PFW_URL#*://}
    host=${host%%/*}
    host=$(printf '%s' "${host%%:*}" | tr '[:upper:]' '[:lower:]')
    case "$host" in factory.?*.?*) ;; *) return 0 ;; esac
    rest=${host#factory.}
    case "$rest" in
      *.*.*.*) return 0 ;;
      *.*.*)
        label=${rest%%.*}
        domain=${rest#*.}
        case "$label" in
          ?*-us) ui="https://app.$domain" ;;
          *-*) return 0 ;;
          *) ui="https://app.$label.$domain" ;;
        esac
        ;;
      *) ui="https://app.$rest" ;;
    esac
  fi
  namespace=${PFW_URL#*/v1/namespaces/}
  namespace=${namespace%%/*}
  printf '%s/t/%s/package-firewall?filter.search=%s\n' "$ui" "$namespace" "$RUN_ID"
}

# ---- Summary ------------------------------------------------------------------------------------

# print_rows prints the report header and the rows whose verdict matches the regular expression $1,
# without the verdict and resolved columns, aligned when `column` is available.
print_rows() {
  awk -F'\t' -v OFS='\t' -v re="$1" 'NR == 1 || $1 ~ re { print $2, $3, $4, $5 }' "$out_file" |
    if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')"; else cat; fi | stamp
}

if [ "$blocked" -gt 0 ]; then
  echo
  say "Packages violating policy:"
  print_rows '^BLOCK$'
fi
if [ "$other" -gt 0 ]; then
  echo
  say "Packages without a verdict (check them again later):"
  print_rows '^NO_VERDICT$'
fi

echo
say "Packages checked: $checked"
say "  ALLOW      : $allowed"
say "  BLOCK      : $blocked"
say "  NO_VERDICT : $other (no allow or block answer, for example a private package or a timeout; see policy_violation_detail)"
if [ "$skipped" -gt 0 ]; then
  # The kinds of skip reason in this run, without the details in brackets.
  skip_kinds=$(awk -F"$SEP" '$4 != "" { r = $4; sub(/ \(.*/, "", r); if (!(r in seen)) { seen[r] = 1; out = out (out == "" ? "" : ", ") r } } END { print out }' "$entries_file")
  say "Packages skipped: $skipped ($skip_kinds; see the report)"
else
  say "Packages skipped: 0"
fi
say "Report: $out_file"
echo
say "Run ID: $RUN_ID"
say "Checks set to WARN do not show in this report. The firewall events of this run, BLOCK and WARN,"
logs_url=$(firewall_logs_url)
if [ -n "$logs_url" ]; then
  say "are in Endor Labs (they can take a few seconds to show):"
  say "  $logs_url"
else
  say "are in Endor Labs: open the Package Firewall page and search for $RUN_ID."
fi

[ "$blocked" -eq 0 ] || exit 2
