#!/usr/bin/env bash
#
# jfrog-cache-policy-check.sh: checks the files that a JFrog Artifactory remote repository already holds in
# its cache against the Endor Labs Package Firewall policy.
#
# Why: Artifactory serves a cached file without asking its upstream. Files cached before the remote
# repository pointed at the Package Firewall were never checked. This script asks the Package
# Firewall about each cached file and reports the verdict, the package, the version and the reason.
#
# Supported repository package types: npm, pypi.
#
# ------------------------------------------------------------------------------------------------
# BEFORE YOU RUN
#
# 1. Tools on PATH: jf (JFrog CLI), jq, curl.
# 2. A JFrog CLI server configuration with read access to the repository (`jf config add`).
#    Delete mode also needs delete permission on the "<repo>-cache" repository.
# 3. An Endor Labs API key and secret with access to the Package Firewall namespace.
# 4. Set these environment variables:
#
#      export JF_SERVER=<JFrog CLI server id>          # see: jf config show
#      export REPO=<remote repository key>             # without "-cache", for example npm-remote
#      export ENDOR_API_KEY=<Endor Labs API key>
#      export ENDOR_API_SECRET=<Endor Labs API secret>
#
#    Optional:
#
#      export PFW_URL=<Package Firewall URL>           # default: the remote repository's URL
#      export PFW_UI_URL=https://<Endor Labs host>     # the Endor Labs page host for the link to
#                                                      # the firewall events at the end. Set it only
#                                                      # when the script cannot work it out from PFW_URL.
#
# 5. Run:
#
#      ./jfrog-cache-policy-check.sh [--out <report path>] [--delete [--yes]]
#
#      --out <path>  Report file. Default: ./jfrog-cache-policy-check-<repo>-<run ID>.tsv
#      --delete      After the check, show the files that violate the policy and ask whether to
#                    delete them from the cache. Without --delete the script only reports and
#                    changes nothing.
#      --yes         With --delete: delete without asking (for unattended runs).
#      -h, --help    Show this text.
#
# WHAT TO EXPECT
#
# - One Package Firewall request per cached file. The script does not download package content:
#   an allowed file gets a redirect, which the script does not follow.
# - Each blocked file writes one BLOCK event in the Endor Labs firewall logs, from the API key above.
#   Every event shows the user "jfrog-cache-policy-check:<repo>:<run ID>", so you can tell these
#   events apart from real installs and see which repository and which run they came from. The run
#   ID is "run-" and 8 random characters (run-jlr399qm), new for each run, and the script prints it
#   with a link to the firewall events of the run.
# - A file that the policy only warns about is reported as ALLOW, writes one WARN event, and is not
#   deleted by --delete. Only the policy checks set to BLOCK show in the report: see the WARN events
#   of the run in Endor Labs, with the link at the end.
# - A version that is younger than the policy minimum age is reported as BLOCK (MIN_AGE_NOT_MET),
#   also when the policy action for minimum age is "curated".
# - Report columns: verdict, package, version, reason_code, policy_violation_detail, cached_at,
#   cache_path.
#   verdict is ALLOW, BLOCK, BLOCK_DELETED, or NO_VERDICT (the Package Firewall gave no allow or
#   block answer, for example a timeout or an error: read policy_violation_detail).
#   cached_at is when Artifactory stored the file in its cache (UTC).
# - Every output line starts with the UTC time, for example [2026-12-02T04:21:50Z].
# - The screen shows only the files that violate the policy (and any without a verdict).
#   The report file lists every file, the allowed ones too.
# - Exit code: 0 when no blocked file is left in the cache (none found, or all deleted), 2 when
#   blocked files are still in the cache (report only, or the delete was not confirmed), 1 on an
#   error, a failed delete included.
# ------------------------------------------------------------------------------------------------

if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
case ":${SHELLOPTS:-}:" in *:posix:*) exec bash "$0" "$@" ;; esac
set -euo pipefail

PAGE_SIZE=500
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

# Delete mode and the report path come only from arguments, never from the environment, so a
# variable left over in the shell cannot turn on a delete.
delete_mode=0
assume_yes=0
out_file=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --delete)
      delete_mode=1
      ;;
    --yes)
      assume_yes=1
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
[ "$assume_yes" = "0" ] || [ "$delete_mode" = "1" ] || fail "--yes works only together with --delete." usage

# ---- Validation ---------------------------------------------------------------------------------

missing_tools=""
for tool in jf jq curl; do
  command -v "$tool" >/dev/null 2>&1 || missing_tools="$missing_tools $tool"
done
[ -z "$missing_tools" ] || fail "these tools are not on PATH:$missing_tools. Install them, then run again." usage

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
    REPO)
      case "$value" in *[!A-Za-z0-9._-]*) echo "not a repository key (use the key only, for example npm-remote)"; return ;; esac
      ;;
    JF_SERVER)
      jf config show "$value" >/dev/null 2>&1 || { echo "no JFrog CLI configuration with this id (list them with: jf config show)"; return; }
      ;;
    PFW_URL)
      case "$value" in https://*) ;; *) echo "must start with https://"; return ;; esac
      ;;
  esac
}

# Check every variable first and report all problems at once.
problems=0
report=""
for var in JF_SERVER REPO ENDOR_API_KEY ENDOR_API_SECRET PFW_URL; do
  value="${!var:-}"
  if [ "$var" = "PFW_URL" ] && [ -z "$value" ]; then
    report="$report$(printf '  %-17s: ok (optional, not set: taken from the repository)' "$var")"$'\n'
    continue
  fi
  problem=$(var_problem "$var" "$value")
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

REPO="${REPO%-cache}"
CACHE="${REPO}-cache"

say "Checking the JFrog server \"$JF_SERVER\"..."
jf rt ping --server-id "$JF_SERVER" >/dev/null 2>&1 ||
  fail "cannot reach JFrog with server id \"$JF_SERVER\". Check it with: jf config show $JF_SERVER; jf rt ping --server-id $JF_SERVER"

repo_json=$(jf rt curl -s -XGET "/api/repositories/$REPO" --server-id "$JF_SERVER" 2>/dev/null || true)
repo_class=$(jq -r '.rclass // empty' <<<"$repo_json" 2>/dev/null || true)
[ -n "$repo_class" ] || fail "repository \"$REPO\" not found, or this JFrog user cannot read its configuration."
[ "$repo_class" = "remote" ] || fail "repository \"$REPO\" is a $repo_class repository. Set REPO to a remote repository."

PKG_TYPE=$(jq -r '.packageType // empty' <<<"$repo_json" | tr '[:upper:]' '[:lower:]')
case "$PKG_TYPE" in
  npm | pypi) ;;
  *) fail "repository \"$REPO\" has package type \"$PKG_TYPE\". This script supports npm and pypi." ;;
esac

if [ -z "${PFW_URL:-}" ]; then
  PFW_URL=$(jq -r '.url // empty' <<<"$repo_json")
  [ "$PKG_TYPE" = "pypi" ] && PFW_URL=$(jq -r '.pyPIRegistryUrl // .url // empty' <<<"$repo_json")
fi
PFW_URL="${PFW_URL%/}"
case "$PFW_URL" in
  https://*/v1/namespaces/?*/firewall/"$PKG_TYPE") ;;
  https://*/firewall/*)
    fail "Package Firewall URL \"$PFW_URL\" is not for $PKG_TYPE. Repository \"$REPO\" is $PKG_TYPE, so the URL must end with /firewall/$PKG_TYPE." usage ;;
  *) fail "Package Firewall URL \"$PFW_URL\" does not look like a Package Firewall URL (https://<host>/v1/namespaces/<namespace>/firewall/$PKG_TYPE). Point the remote repository at the Package Firewall, or set PFW_URL." usage ;;
esac

case "${PFW_UI_URL:-}" in
  "" | https://?*) ;;
  *) fail "PFW_UI_URL must look like https://<Endor Labs host>, or not be set." usage ;;
esac

b64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

# Every request carries the user attribution "jfrog-cache-policy-check:<repo>:<run ID>", so its
# events in the firewall logs show that they come from this check, for which repository and which
# run. The Package Firewall reads it from the username:
# base64(base64("userattr:<attribution>") + ":" + API key).
# The run ID is "run-" and 8 random letters or digits, for example run-jlr399qm.
RUN_ID="run-$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' | cut -c1-8)"
[ "${#RUN_ID}" -eq 12 ] || fail "could not make a run ID from /dev/urandom."
ATTRIBUTION="jfrog-cache-policy-check:${REPO}:${RUN_ID}"
PFW_USER=$(b64 "$(b64 "userattr:$ATTRIBUTION"):$ENDOR_API_KEY")

# The user name and the API secret go to curl on stdin, so they do not show in the process list.
pfw_curl() {
  printf 'user = "%s:%s"\n' "$PFW_USER" "$ENDOR_API_SECRET" |
    curl -K - -s --max-time "$CURL_MAX_TIME" "$@"
}

say "Checking the Endor Labs API key against $PFW_URL..."
case "$PKG_TYPE" in
  npm) probe="$PFW_URL/is-number" ;;
  pypi) probe="$PFW_URL/simple/pip/" ;;
esac
probe_body=$(mktemp)
probe_code=$(pfw_curl -o "$probe_body" -w '%{http_code}' "$probe") || true
probe_message=$(tr '\t\r\n' '   ' <"$probe_body" | cut -c1-300 | sed 's/ *$//')
rm -f "$probe_body"
case "$probe_code" in
  2??) ;;
  401 | 403)
    # The Package Firewall answers 403 both for a wrong key or secret and for a key without
    # access to the namespace. Only its message tells them apart, so show it.
    fail "the Package Firewall refused the API key ($probe_code): \"$probe_message\". Check that ENDOR_API_KEY and ENDOR_API_SECRET are the key and secret of one API key, and that the key has access to the namespace in $PFW_URL." ;;
  000) fail "no answer from $PFW_URL within ${CURL_MAX_TIME}s. Check the URL and the network." ;;
  *) fail "the Package Firewall answered $probe_code for a test request ($probe): \"$probe_message\"." ;;
esac

[ -n "$out_file" ] || out_file="./jfrog-cache-policy-check-${REPO}-${RUN_ID}.tsv"
: >"$out_file" 2>/dev/null || fail "cannot write the report file \"$out_file\"."
out_file="$(cd "$(dirname "$out_file")" && pwd)/$(basename "$out_file")"

echo
say "  JFrog server       : $JF_SERVER"
say "  Repository         : $REPO ($PKG_TYPE), cache: $CACHE"
say "  Package Firewall   : $PFW_URL"
say "  Run ID             : $RUN_ID"
say "  User attribution   : $ATTRIBUTION"
say "  Report             : $out_file"
if [ "$delete_mode" = "1" ] && [ "$assume_yes" = "1" ]; then
  say "  Mode               : DELETE without asking (--yes): blocked files are deleted from $CACHE"
elif [ "$delete_mode" = "1" ]; then
  say "  Mode               : DELETE: asks before deleting the blocked files from $CACHE"
else
  say "  Mode               : report only (nothing is deleted)"
fi
echo
say "Only the policy checks set to BLOCK show in this report and can be deleted. A check set to WARN,"
say "and a package in the policy exceptions, are reported as ALLOW."
echo

# ---- Helpers ------------------------------------------------------------------------------------

# aql_filter prints the AQL criteria for the package files in the cache. Paths that start with "."
# hold Artifactory's own index files and are left out.
aql_filter() {
  local names
  case "$PKG_TYPE" in
    npm) names='{"name":{"$match":"*.tgz"}}' ;;
    pypi) names='{"name":{"$match":"*.whl"}},{"name":{"$match":"*.tar.gz"}},{"name":{"$match":"*.zip"}},{"name":{"$match":"*.egg"}}' ;;
  esac
  printf '{"repo":"%s","type":"file","path":{"$nmatch":".*"},"$or":[%s]}' "$CACHE" "$names"
}

# cache_count prints how many package files the cache holds now.
cache_count() {
  jf rt curl -s -XPOST /api/search/aql -H "Content-Type: text/plain" \
    -d "items.find($(aql_filter)).include(\"name\")" --server-id "$JF_SERVER" |
    jq -r 'if .results then .results | length else "unknown" end'
}

# aql_page prints "<path>/<name><TAB><created>" for one page of cached package files.
aql_page() {
  local offset=$1 aql
  aql="items.find($(aql_filter)).include(\"path\",\"name\",\"created\").sort({\"\$asc\":[\"path\",\"name\"]}).offset(${offset}).limit(${PAGE_SIZE})"
  jf rt curl -s -XPOST /api/search/aql -H "Content-Type: text/plain" -d "$aql" --server-id "$JF_SERVER" |
    jq -r 'if .results then .results[] | [(if .path == "." then .name else "\(.path)/\(.name)" end), ((.created // "") | sub("\\.[0-9]+"; ""))] | @tsv else error("AQL failed: \(.)") end'
}

# parse_coordinate sets PKG_NAME and PKG_VERSION from a cache path.
parse_coordinate() {
  local path=$1 file base short
  file="${path##*/}"
  PKG_NAME=""
  PKG_VERSION=""
  case "$PKG_TYPE" in
    npm)
      # <name>/-/<short name>-<version>.tgz, where <name> can be @scope/name.
      case "$path" in */-/*) PKG_NAME="${path%%/-/*}" ;; esac
      short="${PKG_NAME##*/}"
      base="${file%.tgz}"
      [ -n "$short" ] && PKG_VERSION="${base#"$short"-}"
      ;;
    pypi)
      case "$file" in
        *.whl)
          # <name>-<version>-<tags>.whl
          PKG_NAME="${file%%-*}"
          base="${file#*-}"
          PKG_VERSION="${base%%-*}"
          ;;
        *)
          # <name>-<version>.tar.gz, .zip or .egg
          base="${file%.tar.gz}"
          base="${base%.zip}"
          base="${base%.egg}"
          PKG_NAME="${base%-*}"
          PKG_VERSION="${base##*-}"
          ;;
      esac
      ;;
  esac
}

# pfw_file_url prints the Package Firewall URL for a cache path.
pfw_file_url() {
  case "$PKG_TYPE" in
    npm) printf '%s/%s' "$PFW_URL" "$1" ;;
    pypi) printf '%s/packages/%s' "$PFW_URL" "$1" ;;
  esac
}

one_line() {
  tr '\t\r\n' '   ' | cut -c1-400 | sed 's/ *$//'
}

# short_detail drops the documentation link that ends the Package Firewall message.
short_detail() {
  one_line | sed 's/; see https\{0,1\}:\/\/[^ ]*$//'
}

# ---- Check each cached file --------------------------------------------------------------------

printf 'verdict\tpackage\tversion\treason_code\tpolicy_violation_detail\tcached_at\tcache_path\n' >>"$out_file"

total=0
allowed=0
blocked=0
deleted=0
other=0
declined=0
body_file=$(mktemp)
deleted_list=$(mktemp)
failed_list=$(mktemp)
trap 'rm -f "$body_file" "$deleted_list" "$failed_list"' EXIT

offset=0
while :; do
  page=$(aql_page "$offset") || fail "cannot list the files in $CACHE (AQL search). The JFrog user needs read access to it."
  [ -n "$page" ] || break

  while IFS=$'\t' read -r path cached_at; do
    [ -n "$path" ] || continue
    total=$((total + 1))
    parse_coordinate "$path"

    : >"$body_file"
    code=$(pfw_curl -o "$body_file" -w '%{http_code}' "$(pfw_file_url "$path")") || true
    reason_code=""
    detail=""
    case "$code" in
      301 | 302 | 307 | 308)
        verdict="ALLOW"
        allowed=$((allowed + 1))
        ;;
      403)
        verdict="BLOCK"
        blocked=$((blocked + 1))
        reason_code=$(jq -r '.code // empty' "$body_file" 2>/dev/null || true)
        detail=$(jq -r '.detail // .error // .reason // empty' "$body_file" 2>/dev/null || true)
        [ -n "$detail" ] || detail=$(one_line <"$body_file")
        ;;
      000)
        verdict="NO_VERDICT"
        other=$((other + 1))
        detail="no answer within ${CURL_MAX_TIME}s"
        ;;
      *)
        verdict="NO_VERDICT"
        other=$((other + 1))
        detail=$(jq -r '.detail // .error // .reason // empty' "$body_file" 2>/dev/null || true)
        [ -n "$detail" ] || detail=$(one_line <"$body_file")
        detail="HTTP $code: $detail"
        ;;
    esac

    detail=$(printf '%s' "$detail" | short_detail)
    # "-" keeps the columns of an allowed row aligned in tools that merge empty fields.
    if [ "$verdict" = "ALLOW" ]; then
      reason_code="-"
      detail="-"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$verdict" "$PKG_NAME" "$PKG_VERSION" "$reason_code" "$detail" "$cached_at" "$path" >>"$out_file"
    # Progress only. The verdicts are in the report file.
    if [ -t 2 ]; then
      printf '\r[%s]   Checked %d files: %d ALLOW, %d BLOCK, %d NO_VERDICT' "$(now)" "$total" "$allowed" "$blocked" "$other" >&2
    fi
  done <<<"$page"

  offset=$((offset + PAGE_SIZE))
done

# ---- Summary ------------------------------------------------------------------------------------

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

if [ -t 2 ]; then printf '\n' >&2; fi

# print_rows prints the report header and the rows whose verdict matches the regular expression $1,
# without the verdict column, aligned when `column` is available. The report file keeps every row.
print_rows() {
  if command -v column >/dev/null 2>&1; then
    awk -F'\t' -v re="$1" 'NR == 1 || $1 ~ re { sub(/^[^\t]*\t/, ""); print }' "$out_file" | column -t -s "$(printf '\t')" | stamp
  else
    awk -F'\t' -v re="$1" 'NR == 1 || $1 ~ re { sub(/^[^\t]*\t/, ""); print }' "$out_file" | stamp
  fi
}

if [ "$blocked" -gt 0 ]; then
  echo
  say "Packages violating policy:"
  print_rows '^BLOCK'
fi
if [ "$other" -gt 0 ]; then
  echo
  say "Packages without a verdict (check them again later):"
  print_rows '^NO_VERDICT$'
fi

# ---- Delete -------------------------------------------------------------------------------------

# The delete runs only after the check, so the user sees what will be deleted before answering.
if [ "$delete_mode" = "1" ] && [ "$blocked" -gt 0 ]; then
  answer=""
  if [ "$assume_yes" = "1" ]; then
    answer=$REPO
  else
    echo
    printf '[%s] Delete these %d files from %s? Type the repository name "%s" to confirm: ' "$(now)" "$blocked" "$CACHE" "$REPO"
    read -r answer || true
    echo
  fi

  if [ "$answer" = "$REPO" ]; then
    awk -F'\t' 'NR > 1 && $1 == "BLOCK" { print $7 }' "$out_file" | while IFS= read -r path; do
      if jf rt delete "$CACHE/$path" --quiet --server-id "$JF_SERVER" </dev/null >/dev/null 2>&1; then
        printf '%s\n' "$path" >>"$deleted_list"
      else
        printf '%s\n' "$path" >>"$failed_list"
      fi
    done
    deleted=$(wc -l <"$deleted_list" | tr -d ' ')
    # Mark the result of each delete in the report.
    awk -F'\t' -v OFS='\t' -v dl="$deleted_list" -v fl="$failed_list" '
      BEGIN { while ((getline p < dl) > 0) d[p] = 1; while ((getline p < fl) > 0) f[p] = 1 }
      NR > 1 && ($7 in d) { $1 = "BLOCK_DELETED" }
      NR > 1 && ($7 in f) { $5 = $5 " (delete failed)" }
      { print }' "$out_file" >"$out_file.tmp" && mv "$out_file.tmp" "$out_file"

    if [ "$deleted" -gt 0 ]; then
      echo
      say "Deleted from $CACHE:"
      print_rows '^BLOCK_DELETED$'
    fi
    if [ "$deleted" -lt "$blocked" ]; then
      echo
      say "NOT deleted (delete failed):"
      awk -F'\t' 'NR == 1 || $1 == "BLOCK" { sub(/^[^\t]*\t/, ""); print }' "$out_file" |
        if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')"; else cat; fi | stamp
    fi
  else
    declined=1
    say "Not confirmed. Nothing was deleted."
  fi
fi

echo
say "Files checked: $total"
say "  ALLOW      : $allowed"
say "  BLOCK      : $blocked"
if [ "$delete_mode" = "1" ] && [ "$declined" = "0" ] && [ "$blocked" -gt 0 ]; then
  say "  deleted    : $deleted of $blocked blocked files, from $CACHE"
  failed=$((blocked - deleted))
  [ "$failed" -eq 0 ] || say "  NOT deleted: $failed (delete failed; see policy_violation_detail in the report)"
fi
say "  NO_VERDICT : $other (no allow or block answer, for example a timeout; see policy_violation_detail)"
if [ "$deleted" -gt 0 ]; then
  echo
  say "Package files in $CACHE: $total before, $(cache_count) now (counted in Artifactory after the delete)"
  echo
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
if [ "$blocked" -gt 0 ] && { [ "$delete_mode" != "1" ] || [ "$declined" = "1" ]; }; then
  echo
  say "Artifactory keeps serving the blocked files from its cache until they are deleted."
  say "To delete them, run again with --delete."
fi
# Exit 1 when a delete failed, 2 when blocked files are still in the cache, else 0.
if [ "$delete_mode" = "1" ] && [ "$declined" = "0" ] && [ "$deleted" -lt "$blocked" ]; then
  exit 1
fi
if [ "$blocked" -gt 0 ] && { [ "$delete_mode" != "1" ] || [ "$declined" = "1" ]; }; then
  exit 2
fi
exit 0
