#!/usr/bin/env bash
#
# firewall-policy-check-pypi.sh: checks the packages in a Python lockfile against the Endor Labs
# Package Firewall policy.
#
# Why: a project can pin packages that the firewall policy blocks today, for example because they
# were installed before the firewall was in place. This script asks the Package Firewall about each
# package and version in the lockfile and reports the verdict and the reason. It does not install
# anything and does not change the project.
#
# Supported files:
#   requirements.txt  pip. The script resolves the full dependency tree with a pip dry run
#                     (see DEPENDENCIES OF A REQUIREMENTS FILE), because a hand-written file
#                     often lists only the top-level packages.
#   uv.lock           uv
#   poetry.lock       Poetry
#
# ------------------------------------------------------------------------------------------------
# BEFORE YOU RUN
#
# 1. Tools on PATH: jq, curl. For a requirements file also Python 3 with pip 22.2 or newer.
# 2. An Endor Labs API key and secret with access to the Package Firewall namespace.
# 3. Set these environment variables:
#
#      export PFW_URL=<Package Firewall PyPI URL>      # https://<host>/v1/namespaces/<namespace>/firewall/pypi
#      export ENDOR_API_KEY=<Endor Labs API key>
#      export ENDOR_API_SECRET=<Endor Labs API secret>
#
#    Optional: PFW_UI_URL=https://<Endor Labs host>, the Endor Labs page host for the link to the
#    firewall events at the end. Set it only when the script cannot work it out from PFW_URL.
#
# 4. Run it in the project directory, or name the file:
#
#      ./firewall-policy-check-pypi.sh [--lockfile <path>] [--out <report path>] [--parallel <n>]
#                                      [--list] [--no-resolve] [--private-index <URL>]
#
#      --lockfile <path>  The file to check. A file named uv.lock or poetry.lock is read as that
#                         lockfile. Any other name (requirements-dev.txt, constraints.txt) is
#                         read as a pip requirements file. Default: the first of requirements.txt,
#                         uv.lock and poetry.lock in the current directory.
#      --out <path>  Report file. Default: ./firewall-policy-check-pypi-<run ID>.tsv
#      --parallel <n>  How many packages to check at the same time, 1 to 20. Default: 5.
#      --list        Only print the packages that would be checked, then stop. Needs no
#                    PFW_URL or API key. For a requirements file it still runs the pip resolve.
#      --no-resolve  For a requirements file: check only the listed lines, without the pip
#                    resolve. Their dependencies are then not checked.
#      --private-index <URL>  An extra index for the pip resolve that holds your private
#                    packages, for example an Artifactory local repository. Do not use an index
#                    that goes through the Package Firewall: pip stops at the first blocked
#                    package there. Put credentials in the URL only if needed.
#      -h, --help    Show this text.
#
#      Environment: PYTHON  The Python that runs the pip resolve. Default: python3. Set it to
#                    the project's Python (for example .venv/bin/python): pip resolves for the
#                    Python version and operating system it runs on.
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
# DEPENDENCIES OF A REQUIREMENTS FILE
#
# uv.lock and poetry.lock hold every package of the project, with its exact version. A
# requirements file holds only the lines someone wrote, often just the top-level packages and
# version ranges. So for a requirements file the script first runs
#
#      pip install --dry-run --ignore-installed --no-cache-dir --report <file>
#
# against https://pypi.org/simple (plus --private-index), with your pip settings ignored. pip
# picks the same versions a real install picks, and the script checks every one of them.
# - pip installs nothing. It downloads the chosen package files to a temporary folder, deletes
#   them, and for a package without a wheel runs its build step to read the dependencies.
# - The resolve does not go through the Package Firewall: there pip stops at the first blocked
#   package and reports nothing else.
# - The tree is for the Python version and operating system of this machine (see PYTHON).
# - If the resolve fails (for example a private package and no --private-index), the script
#   shows pip's error and checks the listed lines only.
# - In the report, source is "listed" for a package in the file and "dependency (pip resolve)"
#   for a package pip added.
#
# WHAT TO EXPECT
#
# - One Package Firewall request per unique package and version, up to --parallel at the same
#   time. The script does not download package content: an allowed package gets a redirect. For
#   an allowed package the script asks pypi.org (no credentials) whether the version exists.
#   A package the firewall allows but pypi.org does not have (for example a private package) is
#   reported as NO_VERDICT, not ALLOW.
# - Each blocked package writes one BLOCK event in the Endor Labs firewall logs, from the API key above.
#   Every event shows the user "firewall-policy-check:<project name>:<run ID>", so you can tell
#   these events apart from real installs and see which project and which run they came from. The
#   project name is the "name" in pyproject.toml next to the lockfile, else the name of the folder that holds it.
#   The run ID is "run-" and 8 random characters (run-jlr399qm), new for each run, and the
#   script prints it. Search the firewall logs for the run ID to see the events of one run.
# - A package that the policy only warns about is reported as ALLOW, and writes one WARN event.
# - The policy is applied as of now. A version that is younger than the policy minimum age is
#   reported as BLOCK (MIN_AGE_NOT_MET), and can be ALLOW on a later run.
# - Not checked, reported as SKIPPED with the reason: editable installs (-e), git, URL and local
#   path entries, and local versions such as 2.1.0+cu118 (the pip resolve leaves these out too),
#   and requirements lines without one exact version (">=", "~=", "==1.*" or no version) when
#   there is no resolve. A "-r other.txt" line is not followed: check that file with --lockfile.
# - Package names are shown normalized (lower case, "-" for "_" and "."), the same as in the
#   firewall logs.
# - Report columns: verdict, package, version, reason_code, policy_violation_detail, source.
#   verdict is ALLOW, BLOCK, NO_VERDICT (the Package Firewall gave no allow or block answer, for
#   example a private package it does not know, a timeout or an error: read
#   policy_violation_detail) or SKIPPED.
# - Every output line starts with the UTC time, for example [2026-12-09T04:21:50Z].
# - The screen shows only the packages that violate the policy (and any without a verdict).
#   The report file lists every package.
# - Exit code: 0 when nothing is blocked, 2 when at least one package is blocked, 1 on an error.
# ------------------------------------------------------------------------------------------------

if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
case ":${SHELLOPTS:-}:" in *:posix:*) exec bash "$0" "$@" ;; esac
set -euo pipefail

CURL_MAX_TIME=60
PYPI_JSON_URL=https://pypi.org/pypi
PYPI_SIMPLE_URL=https://pypi.org/simple
PYTHON=${PYTHON:-python3}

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
resolve=1
private_index=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --list)
      list_only=1
      ;;
    --no-resolve)
      resolve=0
      ;;
    --private-index)
      [ $# -ge 2 ] && [ -n "$2" ] || fail "--private-index needs a URL." usage
      private_index=$2
      shift
      ;;
    --private-index=*)
      private_index=${1#--private-index=}
      [ -n "$private_index" ] || fail "--private-index needs a URL." usage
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

SUPPORTED="requirements.txt, uv.lock and poetry.lock"
also_found=""
if [ -n "$lockfile" ]; then
  [ -f "$lockfile" ] || fail "lockfile \"$lockfile\" does not exist or is not a file." usage
else
  for name in requirements.txt uv.lock poetry.lock; do
    [ -f "$name" ] || continue
    if [ -z "$lockfile" ]; then lockfile=$name; else also_found="$also_found $name"; fi
  done
  if [ -z "$lockfile" ]; then
    others=""
    for name in pyproject.toml Pipfile Pipfile.lock pdm.lock pylock.toml setup.py requirements*.txt; do
      [ -f "$name" ] && others="$others $name"
    done
    [ -z "$others" ] || fail "no requirements.txt, uv.lock or poetry.lock in $(pwd). Found:$others. Create a lockfile first (uv lock, poetry lock, or pip freeze > requirements.txt), or name a requirements file with --lockfile."
    fail "no requirements.txt, uv.lock or poetry.lock in $(pwd). Run the script in the project directory, or use --lockfile." usage
  fi
fi
lockfile="$(cd "$(dirname "$lockfile")" && pwd)/$(basename "$lockfile")"

case "${lockfile##*/}" in
  uv.lock) format=uv ;;
  poetry.lock) format=poetry ;;
  Pipfile.lock | pdm.lock | pylock.toml | pylock.*.toml)
    fail "\"$lockfile\" is not supported. This script supports $SUPPORTED." ;;
  package-lock.json | npm-shrinkwrap.json | yarn.lock | pnpm-lock.yaml)
    fail "\"$lockfile\" is an npm lockfile. Use firewall-policy-check-npm.sh for it." ;;
  *) format=requirements ;;
esac

case "$format" in
  uv | poetry)
    grep -q '^\[\[package\]\]' "$lockfile" || fail "$lockfile has no [[package]] entries, so it is not a $format lockfile."
    ;;
  requirements)
    first=$(grep -v '^[[:space:]]*\(#.*\)\{0,1\}$' "$lockfile" | head -1 || true)
    case "$first" in
      "["* | "{"*) fail "$lockfile looks like TOML or JSON, not a pip requirements file. This script supports $SUPPORTED." ;;
    esac
    ;;
esac

# ---- Read the lockfile --------------------------------------------------------------------------

# The lists below separate their fields with the ASCII unit separator, not a tab: `read` merges
# adjacent tabs, so an empty field (for example no version) would shift the fields after it.
SEP=$'\x1f'

# Each *_list function prints "<name>SEP<version>SEP<source>SEP<skip reason>" for each package in
# the lockfile. The skip reason is empty for a package to check.

# requirement_row prints the row for one logical line of a requirements file.
requirement_row() {
  local line=$1 name rest target requirement
  local re_name='^([A-Za-z0-9][A-Za-z0-9._-]*)[[:space:]]*(\[[^]]*\])?[[:space:]]*(.*)$'
  local re_direct='^([A-Za-z0-9][A-Za-z0-9._-]*)[[:space:]]*(\[[^]]*\])?[[:space:]]*@[[:space:]]*(.+)$'
  local re_pin='^===?([^,=<>!~*]+)$'
  line="${line#"${line%%[![:space:]]*}"}"
  # A comment starts with "#" at the start of the line or after a space. A "#" inside a URL
  # (#egg=name) is not a comment.
  case "$line" in \#*) return 0 ;; esac
  line=${line%%[[:space:]]#*}
  line="${line%"${line##*[![:space:]]}"}"
  [ -n "$line" ] || return 0
  case "$line" in
    --editable* | -e*)
      target=${line#--editable}
      target=${target#-e}
      target=${target#=}
      target="${target#"${target%%[![:space:]]*}"}"
      printf '%s\n' "$target$SEP$SEP$target${SEP}editable install (-e)"
      return 0
      ;;
    -r* | --requirement*)
      printf '%s\n' "$line$SEP$SEP${SEP}other requirements file, not followed: check it with --lockfile"
      return 0
      ;;
    -*)
      # Other pip options: -i, --index-url, --extra-index-url, -c, -f, --hash, --pre, ...
      return 0
      ;;
  esac
  # Per-requirement options (--hash=...) and environment markers do not change the version. The
  # requirement with its marker is kept for the pip resolve.
  line=${line%%[[:space:]]--*}
  line="${line%"${line##*[![:space:]]}"}"
  requirement=$line
  line=${line%%;*}
  line="${line%"${line##*[![:space:]]}"}"
  if [[ $line =~ $re_direct ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}$SEP$SEP${BASH_REMATCH[3]}${SEP}direct URL reference (name @ URL)"
    return 0
  fi
  case "$line" in
    git+* | hg+* | svn+* | bzr+* | http://* | https://* | file:* | ./* | ../* | /* | *.whl | *.tar.gz | *.zip)
      name=$line
      case "$line" in *"#egg="*) name=${line##*#egg=}; name=${name%%&*} ;; esac
      printf '%s\n' "$name$SEP$SEP$line${SEP}not from a package index (URL, VCS or local path)"
      return 0
      ;;
  esac
  if [[ $line =~ $re_name ]]; then
    name=${BASH_REMATCH[1]}
    rest=${BASH_REMATCH[3]}
    rest=${rest//[[:space:]]/}
    # A local version (+cu118) is not on PyPI, so the pip resolve leaves it out.
    case "$rest" in *+*) ;; *) [ -z "${RESOLVE_IN:-}" ] || printf '%s\n' "$requirement" >>"$RESOLVE_IN" ;; esac
    if [[ $rest =~ $re_pin ]]; then
      printf '%s\n' "$name$SEP${BASH_REMATCH[1]}$SEP$SEP"
    elif [ -z "$rest" ]; then
      printf '%s\n' "$name$SEP$SEP${SEP}not pinned (no version): use pip freeze or pip-compile"
    else
      printf '%s\n' "$name$SEP$SEP${SEP}not pinned ($rest): use pip freeze or pip-compile"
    fi
    return 0
  fi
  printf '%s\n' "$line$SEP$SEP${SEP}line not understood"
}

# requirements_list reads a pip requirements file. A line that ends with "\" goes on.
requirements_list() {
  local raw line=""
  while IFS= read -r raw || [ -n "$raw" ]; do
    raw=${raw%$'\r'}
    case "$raw" in
      *\\)
        line="$line${raw%\\} "
        continue
        ;;
    esac
    requirement_row "$line$raw"
    line=""
  done <"$lockfile"
  [ -z "$line" ] || requirement_row "$line"
}

# uv_list reads uv.lock: one [[package]] table per package, with name, version and source keys.
# The project itself (an editable or virtual source ".") is left out.
uv_list() {
  awk -v SEP="$SEP" '
    function q(s) { sub(/^[^"]*"/, "", s); sub(/".*$/, "", s); return s }
    function val(s, key) { if (index(s, key " = \"") == 0) return ""; sub(".*" key " = \"", "", s); sub(/".*$/, "", s); return s }
    function flush() {
      if (inpkg && name != "" && !self) print name SEP version SEP src SEP skip
      inpkg = 0; top = 0; self = 0; name = ""; version = ""; src = ""; skip = ""
    }
    /^\[\[package\]\]/ { flush(); inpkg = 1; top = 1; next }
    /^\[/ { top = 0; if ($0 !~ /^\[\[?package[.\]]/) flush(); next }
    top && /^name = "/ { name = q($0) }
    top && /^version = "/ { version = q($0) }
    top && /^source = \{/ {
      if ((v = val($0, "registry")) != "") { src = v }
      else if ((v = val($0, "git")) != "") { src = v; skip = "not from a package index (git)" }
      else if ((v = val($0, "editable")) != "") { src = v; skip = "editable local folder"; if (v == ".") self = 1 }
      else if ((v = val($0, "virtual")) != "") { src = v; skip = "local workspace member"; if (v == ".") self = 1 }
      else if ((v = val($0, "directory")) != "") { src = v; skip = "local folder" }
      else if ((v = val($0, "path")) != "") { src = v; skip = "local file" }
      else if ((v = val($0, "url")) != "") { src = v; skip = "direct URL" }
      else { src = $0; skip = "source not understood" }
    }
    END { flush() }
  ' "$lockfile"
}

# poetry_list reads poetry.lock: one [[package]] table per package, and a [package.source] table
# for a package that does not come from PyPI.
poetry_list() {
  awk -v SEP="$SEP" '
    function q(s) { sub(/^[^"]*"/, "", s); sub(/".*$/, "", s); return s }
    function flush() {
      if (inpkg && name != "") {
        src = surl; skip = ""
        if (stype == "git") skip = "not from a package index (git)"
        else if (stype == "directory") skip = "local folder"
        else if (stype == "file") skip = "local file"
        else if (stype == "url") skip = "direct URL"
        else if (stype != "" && stype != "legacy") skip = "source type " stype
        print name SEP version SEP src SEP skip
      }
      inpkg = 0; sec = ""; name = ""; version = ""; stype = ""; surl = ""
    }
    /^\[\[package\]\]/ { flush(); inpkg = 1; sec = "top"; next }
    /^\[package\.source\]/ { sec = "source"; next }
    /^\[/ { sec = "other"; if ($0 !~ /^\[\[?package[.\]]/) flush(); next }
    sec == "top" && /^name = "/ { name = q($0) }
    sec == "top" && /^version = "/ { version = q($0) }
    sec == "source" && /^type = "/ { stype = q($0) }
    sec == "source" && /^url = "/ { surl = q($0) }
    END { flush() }
  ' "$lockfile"
}

# classify normalizes a package name the way PyPI does (lower case, runs of "-", "_" and "." become
# "-") and skips a version that the check cannot send.
classify() {
  awk -F"$SEP" -v OFS="$SEP" '
    {
      if ($1 ~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) { $1 = tolower($1); gsub(/[-_.]+/, "-", $1) }
      if ($4 == "") {
        if ($2 == "") $4 = "no version in the lockfile"
        else if (index($2, "+") > 0) $4 = "local version (" $2 "), not on PyPI"
        else if (index($2, "!") > 0) $4 = "version with an epoch (" $2 "), which the check cannot send"
      }
      gsub(/[\t\r\n]/, " ")
      print
    }
  '
}

packages_list() {
  case "$format" in
    requirements) requirements_list ;;
    uv) uv_list ;;
    poetry) poetry_list ;;
  esac
}

# The variables are checked before the pip resolve, which can take a while. --list needs none.
if [ "$list_only" != "1" ]; then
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
        https://*/v1/namespaces/?*/firewall/pypi) ;;
        https://*/firewall/*) echo "is not a PyPI firewall URL (it must end with /firewall/pypi)"; return ;;
        *) echo "must look like https://<host>/v1/namespaces/<namespace>/firewall/pypi"; return ;;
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
fi

entries_file=$(mktemp)
body_file=$(mktemp)
listed_file=$(mktemp)
resolved_file=$(mktemp)
RESOLVE_IN=""
[ "$format" != "requirements" ] || [ "$resolve" != "1" ] || RESOLVE_IN=$(mktemp)
trap 'rm -f "$entries_file" "$body_file" "$listed_file" "$resolved_file" ${RESOLVE_IN:+"$RESOLVE_IN"}' EXIT

# The packages the file lists. For a requirements file, requirement_row also writes each
# requirement that pip can resolve to $RESOLVE_IN.
packages_list | classify >"$listed_file"

# resolve_tree resolves the requirements in $RESOLVE_IN with a pip dry run against public PyPI
# (and the --private-index, if given) and writes one row per package of the full tree to
# $resolved_file. pip installs nothing, but downloads the chosen package files to a temporary
# folder and runs the build step of a package that has no wheel. It sets resolve_status and
# returns 1 when there is no tree to use.
resolve_tree() {
  local pip_version major minor report log
  command -v "$PYTHON" >/dev/null 2>&1 || fail "\"$PYTHON\" is not on PATH. The script resolves the dependencies of a requirements file with pip. Install Python 3, set PYTHON to the project's Python, or run with --no-resolve to check only the listed lines."
  pip_version=$("$PYTHON" -m pip --version 2>/dev/null | awk '{ print $2 }') || true
  [ -n "$pip_version" ] || fail "pip is not available for \"$PYTHON\". Install pip, set PYTHON to the project's Python, or run with --no-resolve to check only the listed lines."
  major=${pip_version%%.*}
  minor=${pip_version#*.}
  minor=${minor%%.*}
  case "$major$minor" in
    *[!0-9]*) ;;
    *)
      if [ "$major" -lt 22 ] || { [ "$major" -eq 22 ] && [ "$minor" -lt 2 ]; }; then
        fail "pip $pip_version is too old: the dependency resolve needs pip 22.2 or newer. Upgrade pip, or run with --no-resolve to check only the listed lines."
      fi
      ;;
  esac
  if [ ! -s "$RESOLVE_IN" ]; then
    resolve_status="nothing to resolve (no requirement from a package index)"
    return 1
  fi
  report=$(mktemp)
  log=$(mktemp)
  say "Resolving the dependencies with pip $pip_version ($PYTHON) against $PYPI_SIMPLE_URL${private_index:+ and the private index}. pip installs nothing."
  # Only the indexes below: pip settings from the environment and pip.conf are ignored.
  if (
    for var in $(env | sed -n 's/^\(PIP_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$var"; done
    export PIP_CONFIG_FILE=/dev/null PIP_INDEX_URL="$PYPI_SIMPLE_URL" PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_INPUT=1
    [ -z "$private_index" ] || export PIP_EXTRA_INDEX_URL="$private_index"
    "$PYTHON" -m pip install --dry-run --ignore-installed --no-cache-dir --quiet --report "$report" -r "$RESOLVE_IN"
  ) >"$log" 2>&1 && [ -s "$report" ]; then
    jq -r --arg sep "$SEP" '.install[]
      | [.metadata.name, .metadata.version,
         (if .requested then "listed" else "dependency (pip resolve)" end), ""] | join($sep)' "$report" |
      classify >"$resolved_file"
    resolve_status="$(wc -l <"$resolved_file" | tr -d ' ') packages, $(grep -c 'dependency (pip resolve)' "$resolved_file" || true) of them dependencies that the file does not list"
    rm -f "$report" "$log"
    return 0
  fi
  resolve_status="failed, so only the listed lines are checked, not their dependencies"
  say "WARNING: the pip resolve failed. Only the listed lines are checked, not their dependencies. pip said:"
  grep -i 'error' "$log" | sed -e 's#//[^@/]*@#//***@#g' -e 's/ (from versions: [^)]*)//' | cut -c1-300 | tail -5 | stamp
  say "Common causes: a private package (add its index with --private-index <URL>), or a version that needs a different Python than $PYTHON (set PYTHON to the project's Python). Or run with --no-resolve."
  rm -f "$report" "$log"
  return 1
}

resolve_status=""
if [ -n "$RESOLVE_IN" ] && resolve_tree; then
  # The resolved tree replaces the unpinned lines. The listed pins stay, so a pin that pip left
  # out (an environment marker that is false on this machine) is still checked.
  { cat "$resolved_file"; awk -F"$SEP" '$4 !~ /^not pinned/' "$listed_file"; } |
    LC_ALL=C sort -s -t "$SEP" -k1,1 -k2,2 -u >"$entries_file"
else
  LC_ALL=C sort -t "$SEP" -k1,1 -k2,2 -u "$listed_file" >"$entries_file"
fi
entry_count=$(wc -l <"$entries_file" | tr -d ' ')
check_count=$(awk -F"$SEP" '$4 == ""' "$entries_file" | wc -l | tr -d ' ')

case "$format" in
  requirements) format_label="pip requirements file" ;;
  uv) format_label="uv lockfile" ;;
  poetry) format_label="Poetry lockfile" ;;
esac

# align prints tab-separated lines as aligned columns, when `column` is available.
align() {
  if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')"; else cat; fi
}

if [ "$list_only" = "1" ]; then
  say "Lockfile: $lockfile ($format_label)"
  [ -z "$also_found" ] || say "Also found:$also_found (not checked; use --lockfile to check one)"
  [ -z "$resolve_status" ] || say "Dependencies: $resolve_status"
  say "Unique packages: $entry_count, to check: $check_count, to skip: $((entry_count - check_count))"
  echo
  say "Packages that will be checked ($check_count):"
  if [ -n "$resolve_status" ]; then
    { printf 'package\tversion\tsource\n'; awk -F"$SEP" -v OFS='\t' '$4 == "" { print $1, $2, ($3 == "" ? "-" : $3) }' "$entries_file"; } | align
  else
    { printf 'package\tversion\n'; awk -F"$SEP" -v OFS='\t' '$4 == "" { print $1, $2 }' "$entries_file"; } | align
  fi
  if [ "$check_count" -lt "$entry_count" ]; then
    echo
    say "Packages that will be skipped ($((entry_count - check_count))):"
    { printf 'package\tversion\tskip_reason\n'; awk -F"$SEP" -v OFS='\t' '$4 != "" { print $1, ($2 == "" ? "-" : $2), $4 }' "$entries_file"; } | align
  fi
  exit 0
fi


b64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

# Every request carries the user attribution "firewall-policy-check:<project name>:<run ID>", so its
# events in the firewall logs show that they come from this check, for which project and which run. The project name
# is the [project] or [tool.poetry] name in pyproject.toml next to the lockfile, else the name of
# the lockfile folder. The Package Firewall reads it from the username:
# base64(base64("userattr:<attribution>") + ":" + API key).
project_name=""
pyproject="$(dirname "$lockfile")/pyproject.toml"
if [ -f "$pyproject" ]; then
  project_name=$(awk '
    /^\[/ { sec = $0; next }
    (sec == "[project]" || sec == "[tool.poetry]") && /^name[[:space:]]*=[[:space:]]*"/ {
      s = $0; sub(/^[^"]*"/, "", s); sub(/".*$/, "", s); print s; exit
    }
  ' "$pyproject" | tr -d '[:cntrl:]')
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
probe="$PFW_URL/simple/pip/"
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

[ -n "$out_file" ] || out_file="./firewall-policy-check-pypi-$RUN_ID.tsv"
: >"$out_file" 2>/dev/null || fail "cannot write the report file \"$out_file\"."
out_file="$(cd "$(dirname "$out_file")" && pwd)/$(basename "$out_file")"

echo
say "  Lockfile           : $lockfile ($format_label)"
[ -z "$also_found" ] || say "  Also found         :$also_found (not checked; use --lockfile to check one)"
[ -z "$resolve_status" ] || say "  Dependencies       : $resolve_status"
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
# the exported variables. Its argument is "<index>SEP<name>SEP<version>SEP<source>".
check_one() {
  local index name version source body answer code exists
  local verdict="NO_VERDICT" reason_code="-" detail="-"
  IFS=$SEP read -r index name version source <<<"$1"
  body="$RESULT_DIR/$index.body"
  : >"$body"
  # The firewall reads the package name and version from the file name after /packages/. The
  # folder part of the path does not change the verdict, so the script sends a source
  # distribution name: <name with "_">-<version>.tar.gz.
  answer=$(pfw_curl -o "$body" -w '%{http_code}' "$PFW_URL/packages/x/${name//-/_}-$version.tar.gz") || true
  code=${answer%% *}
  case "$code" in
    301 | 302 | 307 | 308)
      # The firewall allows a version it cannot find upstream. pypi.org tells an allowed
      # package apart from one that PyPI does not have.
      exists=$(curl -s -o /dev/null --max-time "$CURL_MAX_TIME" -w '%{http_code}' "$PYPI_JSON_URL/$name/$version/json") || true
      case "$exists" in
        200)
          verdict="ALLOW"
          ;;
        404)
          detail="allowed by the firewall, but not found on pypi.org (a private package, or a version that does not exist)"
          ;;
        *)
          verdict="ALLOW"
          detail="allowed by the firewall; could not confirm that pypi.org has this version (HTTP ${exists:-none})"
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
    *)
      detail=$(jq -r '.detail // .error // .reason // empty' "$body" 2>/dev/null || true)
      [ -n "$detail" ] || detail=$(one_line <"$body")
      detail=$(printf 'HTTP %s: %s' "$code" "$detail" | short_detail)
      ;;
  esac
  # Write the row to a temporary name first, so a counted .row file is always complete.
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$verdict" "$name" "$version" "$reason_code" "$detail" "${source:--}" \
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
trap 'rm -f "$entries_file" "$body_file" "$listed_file" "$resolved_file" ${RESOLVE_IN:+"$RESOLVE_IN"}; rm -rf "$RESULT_DIR"; [ -z "$xargs_pid" ] || kill "$xargs_pid" 2>/dev/null || true' EXIT
export -f check_one pfw_curl one_line short_detail
export PFW_URL PFW_USER ENDOR_API_SECRET CURL_MAX_TIME PYPI_JSON_URL SEP RESULT_DIR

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

# Build the report in the order of the entries file: skipped rows, and the rows the workers wrote.
printf 'verdict\tpackage\tversion\treason_code\tpolicy_violation_detail\tsource\n' >>"$out_file"
line=0
while IFS=$SEP read -r name version source skip; do
  line=$((line + 1))
  [ -n "$name" ] || continue
  if [ -n "$skip" ]; then
    printf 'SKIPPED\t%s\t%s\t-\t%s\t%s\n' "$name" "${version:--}" "$skip" "${source:--}" >>"$out_file"
  elif [ -f "$RESULT_DIR/$line.row" ]; then
    cat "$RESULT_DIR/$line.row" >>"$out_file"
  else
    printf 'NO_VERDICT\t%s\t%s\t-\tno result (the check of this package did not finish)\t%s\n' \
      "$name" "${version:--}" "${source:--}" >>"$out_file"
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
# without the verdict and source columns, aligned when `column` is available.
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
say "Packages skipped: $skipped (not pinned, not from a package index, or a local version; see the report)"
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
