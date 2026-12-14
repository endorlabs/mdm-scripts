# lib/common.sh
# Shared runtime functions inlined into every generated MDM script by generate.sh.
# Do NOT source this file directly — it is embedded at generation time.
#
# lib/attribution.sh, which generate.sh inlines before this file, has find_console_user and the
# user attribution functions.
#
# Functions:
#   detect_console_user                        — find_console_user, but exits when no one is logged in
#   resolve_user_home       <user>             — resolves home via dscl / getent / POSIX
#   upsert_block            <file> <content> <owner> <group>
#                                              — non-destructive, idempotent sentinel-block writer
#                                                delegates to upsert_block_pip when <content> has
#                                                [global]; honours DRY_RUN=1 (prints intent, no writes)
#   upsert_block_pip        <file> <content> <owner> <group>
#                                              — pip.conf writer; merges into an existing [global]
#                                                (conflicting keys disabled with '#endor-bak#')
#                                                when both <content> and the file declare [global]
#   remove_block            <file> <owner> <group>
#                                              — strips Endor sentinel block from a file,
#                                                restores keys disabled with '#endor-bak#'
#                                                honours DRY_RUN=1 (prints intent, no writes)
#   warn_if_key_conflict    <file> <pattern> <label>
#                                              — warns when a key exists outside an Endor block
#   upsert_maven_settings   <file> <server> <mirror> <owner> <group>
#                                              — settings.xml writer; merges entries INTO the
#                                                existing <servers>/<mirrors> sections
#   remove_xml_block        <file> <owner> <group> — strips Endor blocks from settings.xml
#   warn_if_xml_key_conflict <file> <pattern> <label>
#                                              — same, but for XML-comment-delimited blocks
#                                                (e.g. Maven settings.xml)
#   upsert_nuget_block      <file> <section> <fragment> <owner> <group>
#                                              — NuGet.Config writer; merges a block INTO a section
#   remove_nuget_blocks     <file> <owner> <group> — strips NuGet.Config blocks, restores defaults
#   warn_if_nuget_source_conflict <file>       — warns on non-nuget.org sources outside the block
#   upsert_bundle_config    <file> <content> <owner> <group>
#                                              — ~/.bundle/config writer; also replaces stale Endor
#                                                lines left by a `bundle config` rewrite, pins a user
#                                                rubygems.org fallback_timeout to 0
#   remove_bundle_config    <file> <mirror_url> <owner> <group>
#                                              — strips the block and stale Endor lines; user keys kept
#   warn_if_bundle_mirror_conflict <file> <mirror_url>
#                                              — warns on a pre-existing rubygems.org mirror / mirror.all
#   upsert_gemrc            <file> <xdg_file> <content> <mirror_url> <owner> <group>
#                                              — ~/.gemrc writer; backs the original up to <file>.endor-bak,
#                                                replaces the user's :sources: with the Endor block, builds
#                                                <file> from <xdg_file> when only that exists
#   remove_gemrc            <file> <mirror_url> <owner> <group>
#                                              — restores <file>.endor-bak, or deletes a file Endor created
#   warn_if_gemrc_source_override <file>...   — warns on gem:/install: defaults carrying --source/-s/--clear-sources
#   cargo_config_path      <cargo_home>       - the user config file Cargo reads: legacy config when present, else config.toml
#   upsert_cargo_config     <file> <content> <registry_content> <owner> <group>
#                                              - ~/.cargo/config.toml writer. Disables a user table the block
#                                                redefines with '#endor-bak#' and merges <registry_content>
#                                                into an existing [registry] table. remove_block undoes it.

# Sentinel markers — identical across all config files so re-runs and remove work reliably
ENDOR_BLOCK_START="# ===== BEGIN ENDOR PACKAGE FIREWALL (managed — do not edit) ====="
ENDOR_BLOCK_END="# ===== END ENDOR PACKAGE FIREWALL ====="

# XML sentinel markers — used for settings.xml (Maven) and NuGet.Config, which cannot use '#' comments.
# These MUST match the BEGIN/END lines in shared/blocks/nugetconfig_*.txt exactly (Maven entries
# are wrapped by upsert_maven_settings), or re-runs and removal cannot find the managed block.
ENDOR_XML_BLOCK_START="<!-- ===== BEGIN ENDOR PACKAGE FIREWALL (managed — do not edit) ===== -->"
ENDOR_XML_BLOCK_END="<!-- ===== END ENDOR PACKAGE FIREWALL ===== -->"

# ── Credentials ───────────────────────────────────────────────────────────────

# endor_urlenc_b64 <b64> — percent-encode base64 chars (+ / =) for URL userinfo.
endor_urlenc_b64() {
  printf '%s' "$1" | sed -e 's/+/%2B/g' -e 's#/#%2F#g' -e 's/=/%3D/g'
}

# detect_console_user
# find_console_user, for scripts that write to the user's home: exits when no one is logged in.
detect_console_user() {
  local user
  user=$(find_console_user)

  if [[ -z "$user" ]]; then
    echo "[endor] ERROR: could not detect console user. Ensure a user is logged in." >&2
    exit 1
  fi

  echo "$user"
}

# resolve_user_home <username>
# Resolution order: dscl (macOS) → getent (Linux) → POSIX tilde expansion.
resolve_user_home() {
  local user="$1"
  local home=""

  if [[ -x /usr/bin/dscl ]]; then
    home=$(dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null \
           | awk '{print $2}' || true)
  fi

  if [[ -z "$home" ]] && command -v getent &>/dev/null; then
    home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)
  fi

  if [[ -z "$home" ]]; then
    home=$(eval echo "~$user")
  fi

  echo "$home"
}

# upsert_block <file> <content> <owner> <group>
#
# Non-destructive, idempotent config writer using sentinel blocks.
#   - File absent          → creates it with the Endor block
#   - File present, no block → appends the block; existing content untouched
#   - File present, block found → replaces only the block; rest untouched
#   - DRY_RUN=1            → prints what would happen, writes nothing
#
# Delegates to upsert_block_pip when <content> carries a [global] header (pip.conf).
upsert_block() {
  local file="$1"
  local content="$2"
  local owner="$3"
  local group="$4"

  if printf '%s\n' "$content" | grep -qxF '[global]'; then
    upsert_block_pip "$file" "$content" "$owner" "$group"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    if [[ -f "$file" ]] && grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then
      echo "[dry-run]   action : REPLACE existing Endor block"
    elif [[ -f "$file" ]]; then
      echo "[dry-run]   action : APPEND Endor block to existing file"
    else
      echo "[dry-run]   action : CREATE file with Endor block"
    fi
    echo "[dry-run]   file   : $file"
    echo "[dry-run]   content:"
    echo "$content" | sed 's/^/[dry-run]     /'
    echo ""
    return 0
  fi

  mkdir -p "$(dirname "$file")"

  # Strip any existing Endor block, preserving everything else
  if [[ -f "$file" ]] && grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then
    local tmp
    tmp=$(mktemp)
    awk -v start="$ENDOR_BLOCK_START" -v end="$ENDOR_BLOCK_END" '
      index($0, start) { skip=1; next }
      index($0, end)   { skip=0; next }
      !skip             { print }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
  fi

  printf '%s\n%s\n%s\n' \
    "$ENDOR_BLOCK_START" \
    "$content" \
    "$ENDOR_BLOCK_END" >> "$file"

  chown "$owner:$group" "$file"
  chmod 600 "$file"
}

# upsert_block_pip <file> <content> <owner> <group>
#
# pip.conf-aware sentinel-block writer. Identical to upsert_block except when both
# <content> and the pre-existing file (outside any Endor block) declare [global]:
# pip rejects duplicate [global] sections, so the Endor keys are inserted inside the
# existing section and conflicting keys are disabled reversibly with '#endor-bak#'.
upsert_block_pip() {
  local file="$1"
  local content="$2"
  local owner="$3"
  local group="$4"
  local outside merge=0 has_block=0 tmp key_pattern

  if [[ -f "$file" ]] && grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then
    has_block=1
  fi

  if [[ -f "$file" ]]; then
    outside=$(awk -v start="$ENDOR_BLOCK_START" -v end="$ENDOR_BLOCK_END" '
      index($0, start) { skip=1; next }
      index($0, end)   { skip=0; next }
      !skip             { print }
    ' "$file")
    if printf '%s\n' "$content" | grep -qxF '[global]' \
        && printf '%s\n' "$outside" | grep -qxF '[global]'; then
      merge=1
    fi
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    if [[ "$has_block" == "1" ]]; then
      echo "[dry-run]   action : REPLACE existing Endor block"
    elif [[ "$merge" == "1" ]]; then
      echo "[dry-run]   action : MERGE into existing [global] (conflicting keys disabled via #endor-bak#)"
      echo "[dry-run]   note   : pre-existing index keys will be disabled via '#endor-bak#'"
      echo "[dry-run]            and the Endor keys merged into the existing [global]"
    elif [[ -f "$file" ]]; then
      echo "[dry-run]   action : APPEND Endor block to existing file"
    else
      echo "[dry-run]   action : CREATE file with Endor block"
    fi
    echo "[dry-run]   file   : $file"
    echo "[dry-run]   content:"
    echo "$content" | sed 's/^/[dry-run]     /'
    echo ""
    return 0
  fi

  mkdir -p "$(dirname "$file")"

  if [[ "$merge" == "1" ]]; then
    key_pattern=$(printf '%s\n' "$content" | awk '
      match($0, /^[A-Za-z0-9_-]+[[:space:]]*[=:]/) {
        key = substr($0, RSTART, RLENGTH)
        sub(/[[:space:]]*[=:].*/, "", key)
        gsub(/[-_]/, "[-_]", key)
        if (pattern != "") pattern = pattern "|"
        pattern = pattern key
      }
      END { print pattern }
    ')

    local bodyfile keysfile outfile
    bodyfile=$(mktemp)
    keysfile=$(mktemp)
    outfile=$(mktemp)

    awk -v key_pattern="$key_pattern" '
      BEGIN { cont = 0 }
      {
        if (key_pattern != "" && $0 ~ ("^[[:space:]]*(" key_pattern ")[[:space:]]*[=:]")) {
          print "#endor-bak#" $0
          cont = 1
          next
        }
        if (cont && $0 ~ /^[[:space:]]+\S/) {
          print "#endor-bak#" $0
          next
        }
        cont = 0
        print
      }
    ' <<< "$outside" > "$bodyfile"

    if grep -qF '#endor-bak#' "$bodyfile" 2>/dev/null; then
      echo "[endor] NOTE: existing pip index keys in $file disabled with '#endor-bak#' (restored on removal)"
    fi

    {
      echo "$ENDOR_BLOCK_START"
      printf '%s\n' "$content" | grep -vxF '[global]'
      echo "$ENDOR_BLOCK_END"
    } > "$keysfile"

    awk -v keysfile="$keysfile" '
      BEGIN { done = 0 }
      {
        print
        if (!done && $0 == "[global]") {
          while ((getline line < keysfile) > 0) print line
          close(keysfile)
          done = 1
        }
      }
    ' "$bodyfile" > "$outfile"

    mv "$outfile" "$file"
    rm -f "$bodyfile" "$keysfile"
    chown "$owner:$group" "$file"
    chmod 600 "$file"
    return 0
  fi

  # Non-merge path: identical to upsert_block
  if [[ -f "$file" ]] && grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then
    tmp=$(mktemp)
    awk -v start="$ENDOR_BLOCK_START" -v end="$ENDOR_BLOCK_END" '
      index($0, start) { skip=1; next }
      index($0, end)   { skip=0; next }
      !skip             { print }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
  fi

  printf '\n%s\n%s\n%s\n' \
    "$ENDOR_BLOCK_START" \
    "$content" \
    "$ENDOR_BLOCK_END" >> "$file"

  chown "$owner:$group" "$file"
  chmod 600 "$file"
}

# upsert_maven_settings <file> <server-entry> <mirror-entry> <owner> <group>
#
# Idempotent writer for Maven ~/.m2/settings.xml. Maven rejects a settings.xml
# that repeats a section ("Duplicated tag: 'servers'"), so the Endor <server>
# and <mirror> entries are merged INTO the user's existing <servers>/<mirrors>
# sections, each wrapped in the ENDOR_XML_BLOCK markers:
#   - Section present           → entry inserted as its FIRST child (Maven picks
#                                 the first matching mirror, so ours wins for *)
#   - Section self-closing      → expanded, then the entry inserted
#   - Section absent            → whole section created before </settings>,
#                                 markers around it so removal restores the file
#   - Commented-out sections    → ignored (Maven's stock settings.xml has them)
#   - File absent / blank       → minimal settings.xml scaffold created first
#   - Existing Endor blocks     → all stripped first, including the pre-merge
#                                 layout that added a second <servers>/<mirrors>
#   - Malformed (no </settings>) or a section tag sharing its line with
#     other markup (e.g. a one-line file) → warn and leave untouched
#   - DRY_RUN=1                 → print intent, write nothing
upsert_maven_settings() {
  local file="$1" server="$2" mirror="$3" owner="$4" group="$5"
  local src out srvfile mirfile actfile legacy=0 created_dir=0 dir rc=0

  dir=$(dirname "$file")
  src=$(mktemp); out=$(mktemp); srvfile=$(mktemp); mirfile=$(mktemp); actfile=$(mktemp)
  printf '%s\n' "$server" > "$srvfile"
  printf '%s\n' "$mirror" > "$mirfile"

  if [[ -f "$file" ]] && grep -q '[^[:space:]]' "$file" 2>/dev/null; then
    cp "$file" "$src"
    # Pre-merge layout: one Endor block carrying its own <servers>/<mirrors>.
    if awk -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" '
        index($0, s) { inb = 1; next }
        index($0, e) { inb = 0; next }
        inb && /<(servers|mirrors)[[:space:]]*>/ { found = 1 }
        END { exit(found ? 0 : 1) }' "$src"; then
      legacy=1
    fi
  else
    printf '%s\n' \
      '<?xml version="1.0" encoding="UTF-8"?>' \
      '<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"' \
      '          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"' \
      '          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0 http://maven.apache.org/xsd/settings-1.2.0.xsd">' \
      '</settings>' > "$src"
  fi

  # Line-based like upsert_nuget_block: <servers>, <mirrors> and </settings>
  # must each sit on their own line. Comments are tracked across lines because
  # Maven's stock settings.xml keeps commented-out sections. Fragments are read
  # from temp files with getline: BSD/macOS awk rejects a multi-line -v value.
  # Exit 1 = no </settings>, 2 = a tag shares its line (unsupported layout).
  awk -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" \
      -v srvfile="$srvfile" -v mirfile="$mirfile" -v actfile="$actfile" '
    function indent_of(str) { match(str, /^[[:space:]]*/); return substr(str, 1, RLENGTH) }
    function entries(sec, ind,   f, l) {
      f = (sec == "servers") ? srvfile : mirfile
      while ((getline l < f) > 0) print ind l
      close(f)
    }
    function merged(sec, ind) { print ind s; entries(sec, ind); print ind e }
    function created(sec) {
      print "  " s; print "  <" sec ">"; entries(sec, "    "); print "  </" sec ">"; print "  " e
      act[sec] = "create"
    }
    # The line with <!-- --> comments blanked out; incom carries across lines.
    function active(str,   out, o) {
      out = ""
      while (str != "") {
        if (incom) { o = index(str, "-->"); if (!o) return out; str = substr(str, o + 3); incom = 0 }
        else       { o = index(str, "<!--"); if (!o) return out str; out = out substr(str, 1, o - 1) " "; str = substr(str, o + 4); incom = 1 }
      }
      return out
    }
    skip         { if (index($0, e)) skip = 0; next }
    index($0, s) { if (!index($0, e)) skip = 1; next }
    {
      a = active($0)
      if (a ~ /<\/settings[[:space:]]*>/) {
        if (a !~ /^[[:space:]]*<\/settings[[:space:]]*>[[:space:]]*$/) bad = 1
        else if (!closed) {
          if (!("servers" in act)) created("servers")
          if (!("mirrors" in act)) created("mirrors")
          closed = 1
        }
        print; next
      }
      sec = ""
      if (a ~ /<servers[[:space:]]*\/?>/) sec = "servers"
      if (a ~ /<mirrors[[:space:]]*\/?>/) sec = (sec == "") ? "mirrors" : "both"
      if (sec == "") { print; next }
      if (sec == "both" || (sec in act) || a !~ ("^[[:space:]]*<" sec "[[:space:]]*/?>[[:space:]]*$")) { bad = 1; print; next }
      ind = indent_of($0)
      if (a ~ /\/>/) { print ind "<" sec ">"; merged(sec, ind "  "); print ind "</" sec ">"; act[sec] = "expand" }
      else           { print;                 merged(sec, ind "  ");                         act[sec] = "merge" }
    }
    END {
      for (sec in act) print sec, act[sec] > actfile
      exit(bad ? 2 : closed ? 0 : 1)
    }
  ' "$src" > "$out" || rc=$?

  if [[ "$rc" != "0" ]]; then
    rm -f "$src" "$out" "$srvfile" "$mirfile" "$actfile"
    if [[ "$rc" == "2" ]]; then
      echo "[endor] WARNING: ${file}: <servers>, <mirrors> and </settings> must each be on their own line — left untouched." >&2
    else
      echo "[endor] WARNING: could not place Endor entries in ${file} (no </settings>?) — left untouched." >&2
    fi
    _ENDOR_WARNED=1
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    [[ -f "$file" ]] || echo "[dry-run]   action : CREATE settings.xml"
    [[ "$legacy" == "1" ]] && echo "[dry-run]   action : REPLACE old Endor block (separate <servers>/<mirrors>) with merged entries"
    while read -r sec how; do
      case "$how" in
        merge)  echo "[dry-run]   action : INSERT Endor entry at top of existing <${sec}>" ;;
        expand) echo "[dry-run]   action : EXPAND <${sec}/> and insert Endor entry" ;;
        create) echo "[dry-run]   action : CREATE <${sec}> with Endor entry before </settings>" ;;
      esac
    done < "$actfile"
    echo "[dry-run]   file   : $file"
    printf '%s\n%s\n' "$server" "$mirror" | sed 's/^/[dry-run]     /'
    echo ""
    rm -f "$src" "$out" "$srvfile" "$mirfile" "$actfile"
    return 0
  fi

  # A root-created ~/.m2 would break the user's local repository.
  if [[ ! -d "$dir" ]]; then mkdir -p "$dir"; created_dir=1; fi
  [[ "$created_dir" == "1" ]] && chown "$owner:$group" "$dir"
  mv "$out" "$file"
  rm -f "$src" "$srvfile" "$mirfile" "$actfile"
  [[ "$legacy" == "1" ]] && echo "[endor] NOTE: replaced old Endor block in ${file} (duplicate <servers>/<mirrors>) with merged entries"
  chown "$owner:$group" "$file"; chmod 600 "$file"
}


# remove_block <file> <owner> <group>
#
# Strips the Endor sentinel block and restores '#endor-bak#'-disabled keys.
#   - File absent           → skips silently
#   - No Endor block found  → skips with a notice
#   - Block found           → removes block; preserves everything else
#   - File empty after removal → deletes it (a bare [global] counts as empty)
#   - DRY_RUN=1             → prints what would happen, writes nothing
remove_block() {
  local file="$1"
  local owner="$2"
  local group="$3"

  if [[ ! -f "$file" ]]; then
    echo "[endor-remove] skip (not found)    : $file"
    return 0
  fi

  if ! grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then
    echo "[endor-remove] skip (no Endor block): $file"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    # Check whether removal would leave the file empty
    local remaining
    remaining=$(awk -v start="$ENDOR_BLOCK_START" -v end="$ENDOR_BLOCK_END" '
      index($0, start) { skip=1; next }
      index($0, end)   { skip=0; next }
      !skip             { print }
    ' "$file" | tr -d '[:space:]')

    if [[ -z "$remaining" || "$remaining" == "[global]" ]]; then
      echo "[dry-run]   action : REMOVE block → file would be empty → DELETE file"
    else
      echo "[dry-run]   action : REMOVE block, preserve remaining content"
    fi
    if grep -qF '#endor-bak#' "$file" 2>/dev/null; then
      echo "[dry-run]   restore: keys disabled with '#endor-bak#'"
    fi
    echo "[dry-run]   file   : $file"
    echo ""
    return 0
  fi

  local tmp
  tmp=$(mktemp)
  awk -v start="$ENDOR_BLOCK_START" -v end="$ENDOR_BLOCK_END" '
    index($0, start) { skip=1; next }
    index($0, end)   { skip=0; next }
    !skip             { print }
  ' "$file" | sed -E 's/^([[:space:]]*)#endor-bak#/\1/' > "$tmp"

  # Delete if effectively empty (whitespace only, or a bare [global])
  local remaining
  remaining=$(tr -d '[:space:]' < "$tmp")
  if [[ -z "$remaining" || "$remaining" == "[global]" ]]; then
    rm -f "$file" "$tmp"
    echo "[endor-remove] deleted (was empty) : $file"
  else
    mv "$tmp" "$file"
    chown "$owner:$group" "$file"
    chmod 600 "$file"
    echo "[endor-remove] block removed       : $file"
  fi
}

# remove_xml_block <file> <owner> <group>
# Strips every Endor XML block from settings.xml. If the file is left with an
# empty <settings> element (i.e. it was Endor-only), the whole file is deleted.
remove_xml_block() {
  local file="$1" owner="$2" group="$3" tmp

  [[ -f "$file" ]] || { echo "[endor-remove] skip (not found)    : $file"; return 0; }
  if ! grep -qF "$ENDOR_XML_BLOCK_START" "$file" 2>/dev/null; then
    echo "[endor-remove] skip (no Endor block): $file"; return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "[dry-run]   action : REMOVE Endor block from settings.xml"
    echo "[dry-run]   file   : $file"
    return 0
  fi

  tmp=$(mktemp)
  awk -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" '
    index($0, s) { skip=1; next }
    index($0, e) { skip=0; next }
    !skip        { print }
  ' "$file" > "$tmp"

  # Only the empty scaffold left (XML declaration + bare <settings>, no other
  # content or comments) -> the file was Endor-only -> delete it.
  if [[ -z "$(tr '\r\n' '  ' < "$tmp" | sed -e 's/<?xml[^>]*?>//' -e 's/<settings[^>]*>//' -e 's#</settings[[:space:]]*>##' -e 's/[[:space:]]//g')" ]]; then
    rm -f "$file" "$tmp"
    echo "[endor-remove] deleted (was empty) : $file"
  else
    mv "$tmp" "$file"; chown "$owner:$group" "$file"; chmod 600 "$file"
    echo "[endor-remove] block removed       : $file"
  fi
}

# warn_if_key_conflict <file> <awk-pattern> <label>
# Warns when <pattern> exists in <file> outside an Endor-managed block.
# Helps IT admins catch precedence conflicts before they cause a broken environment.
warn_if_key_conflict() {
  local file="$1"
  local pattern="$2"
  local label="$3"

  [[ -f "$file" ]] || return 0
  grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null && return 0  # already managed

  if awk "/$pattern/" "$file" 2>/dev/null | grep -q .; then
    echo "[endor] WARNING: existing '${label}' found in ${file}." >&2
    echo "[endor]          Endor block will be appended — verify key precedence with your tool." >&2
    _ENDOR_WARNED=1
  fi
}

# warn_if_xml_key_conflict <file> <awk-pattern> <label>
# Warns when <pattern> exists in <file> outside an Endor-managed XML block.
# Unlike warn_if_key_conflict, scans only lines outside ENDOR_XML_BLOCK_START/END
# so re-runs on an already-managed settings.xml do not false-positive.
warn_if_xml_key_conflict() {
  local file="$1"
  local pattern="$2"
  local label="$3"

  [[ -f "$file" ]] || return 0

  if awk -v start="$ENDOR_XML_BLOCK_START" -v end="$ENDOR_XML_BLOCK_END" -v pat="$pattern" '
    index($0, start) { skip=1; next }
    index($0, end)   { skip=0; next }
    !skip && $0 ~ pat { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$file" 2>/dev/null; then
    echo "[endor] WARNING: existing '${label}' found in ${file}." >&2
    echo "[endor]          Endor block will be inserted — verify key precedence with your tool." >&2
    _ENDOR_WARNED=1
  fi
}

# ── NuGet.Config helpers ──────────────────────────────────────────────────────
# NuGet reads only the FIRST occurrence of a section (a second <packageSources>
# is silently ignored) and honours only the FIRST <clear /> inside it. The Endor
# block is therefore merged INTO the existing section as its last items, and a
# user <clear /> above it is disabled reversibly so ours takes effect.

# upsert_nuget_block <file> <section> <fragment> <owner> <group>
#   - File absent / blank       → create a <configuration> scaffold, then insert
#   - Section absent            → create it before </configuration>
#   - Section self-closing      → expand it, then insert
#   - Block already present     → replace only that block
#   - User <clear /> in section → rewritten as <!-- endor-bak <clear /> --> (restored on removal)
#   - Malformed (no </configuration>) → warn and leave untouched
#   - DRY_RUN=1                 → print intent, write nothing
upsert_nuget_block() {
  local file="$1" section="$2" fragment="$3" owner="$4" group="$5"
  local tmp fragfile has_section=0 has_block=0 user_clear=0 is_blank=1 state

  if [[ -f "$file" ]] && grep -q '[^[:space:]]' "$file" 2>/dev/null; then
    is_blank=0
    state=$(awk -v sec="$section" -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" '
      index($0, "<" sec ">") || $0 ~ ("<" sec "[[:space:]]*/>")  { insec = 1; hs = 1 }
      insec && index($0, s)                                      { hb = 1; inb = 1 }
      insec && !inb && $0 ~ /^[[:space:]]*<clear[[:space:]]*\/>[[:space:]]*$/ { uc = 1 }
      insec && index($0, e)                                      { inb = 0 }
      index($0, "</" sec ">") || $0 ~ ("<" sec "[[:space:]]*/>") { insec = 0 }
      END { printf "%d %d %d", hs, hb, uc }' "$file")
    read -r has_section has_block user_clear <<< "$state"
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    if   [[ "$is_blank" == "1" ]];    then echo "[dry-run]   action : CREATE NuGet.Config with <${section}> Endor block"
    elif [[ "$has_block" == "1" ]];   then echo "[dry-run]   action : REPLACE Endor block in <${section}>"
    elif [[ "$has_section" == "1" ]]; then echo "[dry-run]   action : INSERT Endor block at end of existing <${section}>"
    else                                   echo "[dry-run]   action : CREATE <${section}> with Endor block before </configuration>"
    fi
    if [[ "$user_clear" == "1" ]]; then
      echo "[dry-run]   note   : existing <clear /> in <${section}> disabled as <!-- endor-bak <clear /> --> (restored on removal)"
    fi
    echo "[dry-run]   file   : $file"
    echo "$fragment" | sed 's/^/[dry-run]     /'
    echo ""
    return 0
  fi

  # Own both ~/.nuget and ~/.nuget/NuGet: a root-owned ~/.nuget would break the
  # user's package cache. chown of a dir the user already owns is a no-op.
  mkdir -p "$(dirname "$file")"
  chown "$owner:$group" "$(dirname "$(dirname "$file")")" "$(dirname "$file")"
  if [[ "$is_blank" == "1" ]]; then
    printf '%s\n' '<?xml version="1.0" encoding="utf-8"?>' '<configuration>' '</configuration>' > "$file"
  fi

  # Fragment via temp file + getline: BSD awk rejects multi-line -v values.
  fragfile=$(mktemp); printf '%s\n' "$fragment" > "$fragfile"
  tmp=$(mktemp)
  if ! awk -v sec="$section" -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" -v fragfile="$fragfile" '
    function emit_frag() { while ((getline l < fragfile) > 0) print l; close(fragfile) }
    function indent_of(str) { match(str, /^[[:space:]]*/); return substr(str, 1, RLENGTH) }
    {
      line = $0
      if (!done && line ~ ("^[[:space:]]*<" sec "[[:space:]]*/>[[:space:]]*$")) {   # <section /> → expand
        ind = indent_of(line); print ind "<" sec ">"; emit_frag(); print ind "</" sec ">"; done = 1; next
      }
      if (!done && !insec && index(line, "<" sec ">")) { insec = 1; print; next }
      if (insec) {
        if (skip)           { if (index(line, e)) skip = 0; next }
        if (index(line, s)) { skip = 1; next }
        if (index(line, "</" sec ">")) { emit_frag(); print; insec = 0; done = 1; next }
        if (line ~ /^[[:space:]]*<clear[[:space:]]*\/>[[:space:]]*$/) { print indent_of(line) "<!-- endor-bak <clear /> -->"; next }
        print; next
      }
      if (!done && index(line, "</configuration>")) { print "  <" sec ">"; emit_frag(); print "  </" sec ">"; done = 1 }
      print
    }
    END { exit(done ? 0 : 1) }
  ' "$file" > "$tmp"; then
    rm -f "$tmp" "$fragfile"
    echo "[endor] WARNING: could not place <${section}> block in ${file} (no </configuration>?) — left untouched." >&2
    _ENDOR_WARNED=1
    return 0
  fi
  if [[ "$user_clear" == "1" ]]; then
    echo "[endor] NOTE: existing <clear /> in <${section}> of ${file} disabled as <!-- endor-bak <clear /> --> (restored on removal)"
  fi
  mv "$tmp" "$file"; rm -f "$fragfile"
  chown "$owner:$group" "$file"; chmod 600 "$file"
}

# remove_nuget_blocks <file> <owner> <group>
# Strips the Endor blocks only: sections stay, the file is never deleted, and a
# disabled user <clear /> is restored. If <packageSources> is left with no item
# the dotnet default nuget.org is put back (an empty section means "No sources
# found"); the user's own sources are never touched and nuget.org is not added
# next to them.
remove_nuget_blocks() {
  local file="$1" owner="$2" group="$3" tmp restored=0

  [[ -f "$file" ]] || { echo "[endor-remove] skip (not found)    : $file"; return 0; }
  if ! grep -qF "$ENDOR_XML_BLOCK_START" "$file" 2>/dev/null; then
    echo "[endor-remove] skip (no Endor block): $file"; return 0
  fi

  tmp=$(mktemp)
  awk -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" '
    index($0, s) { skip = 1; next }
    index($0, e) { skip = 0; next }
    !skip {
      if ($0 ~ /^[[:space:]]*<!-- endor-bak <clear \/> -->[[:space:]]*$/) {
        match($0, /^[[:space:]]*/); $0 = substr($0, 1, RLENGTH) "<clear />"
      }
      lines[++n] = $0
    }
    END {
      for (i = 1; i <= n; i++) {
        if (!start && lines[i] ~ /^[[:space:]]*<packageSources>[[:space:]]*$/)            { start = i }
        else if (start && !end && lines[i] ~ /^[[:space:]]*<\/packageSources>[[:space:]]*$/) { end = i }
        else if (start && !end && lines[i] ~ /<add[[:space:]]/)                            { adds++ }
      }
      for (i = 1; i <= n; i++) {
        if (end && i == end && adds == 0) {
          match(lines[start], /^[[:space:]]*/); ind = substr(lines[start], 1, RLENGTH)
          print ind "  <add key=\"nuget.org\" value=\"https://api.nuget.org/v3/index.json\" protocolVersion=\"3\" />"
        }
        print lines[i]
      }
    }
  ' "$file" > "$tmp"
  if ! grep -q 'api\.nuget\.org' "$file" && grep -q 'api\.nuget\.org' "$tmp"; then restored=1; fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    if [[ "$restored" == "1" ]]; then echo "[dry-run]   action : REMOVE Endor blocks → <packageSources> would be empty → RESTORE nuget.org default"
    else                              echo "[dry-run]   action : REMOVE Endor blocks from NuGet.Config, preserve remaining content"
    fi
    echo "[dry-run]   file   : $file"; echo ""
    rm -f "$tmp"; return 0
  fi

  mv "$tmp" "$file"; chown "$owner:$group" "$file"; chmod 600 "$file"
  if [[ "$restored" == "1" ]]; then echo "[endor-remove] block removed       : $file (nuget.org default restored)"
  else                              echo "[endor-remove] block removed       : $file"
  fi
}

# warn_if_nuget_source_conflict <file>
# Warns when <packageSources> holds a source other than nuget.org outside the
# Endor block — the block's <clear /> supersedes it, so an admin must decide.
warn_if_nuget_source_conflict() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  if awk -v s="$ENDOR_XML_BLOCK_START" -v e="$ENDOR_XML_BLOCK_END" '
      index($0, s) { skip = 1; next }
      index($0, e) { skip = 0; next }
      skip         { next }
      index($0, "<packageSources>")  { insec = 1 }
      index($0, "</packageSources>") { insec = 0 }
      insec && /<add[[:space:]]/ && !/api\.nuget\.org/ { found = 1 }
      END { exit(found ? 0 : 1) }
    ' "$file" 2>/dev/null; then
    echo "[endor] WARNING: non-nuget.org package source(s) in ${file} outside the Endor block — the block's" >&2
    echo "[endor]          <clear /> supersedes them; re-add needed private feeds in a repo-level nuget.config." >&2
    _ENDOR_WARNED=1
  fi
}

# ── Bundler (~/.bundle/config) helpers ────────────────────────────────────────
# Bundler's global config is a flat YAML hash — one `BUNDLE_KEY: "value"` line
# per setting — read by every Ruby on the machine. A successful `bundle config
# set --global` rewrites the whole file: comments (our sentinels) are dropped,
# keys are kept. So besides the sentinel block, Endor lines are recognised by
# key + value, and re-runs replace stale copies instead of duplicating them.
# A key may contain ':' and '/' (BUNDLE_MIRROR__HTTPS://RUBYGEMS__ORG/); as in
# Bundler, it ends at the first ':' followed by whitespace or end of line.

_BUNDLE_MIRROR_KEY_RE='^BUNDLE_MIRROR__(HTTPS?://)?RUBYGEMS__ORG/?$'
_BUNDLE_FALLBACK_KEY_RE='^BUNDLE_MIRROR__(HTTPS?://)?RUBYGEMS__ORG/?__FALLBACK_TIMEOUT$'

# awk prelude shared by the helpers: keyof(line) → key or "", valof(line) → value without quotes.
_BUNDLE_AWK='
function keyof(line,   i, n) {
  if (line ~ /^[[:space:]]*(#|---)/ || line ~ /^[[:space:]]*$/) return ""
  n = length(line)
  for (i = 1; i <= n; i++)
    if (substr(line, i, 1) == ":" && (i == n || substr(line, i + 1, 1) ~ /[ \t]/)) return substr(line, 1, i - 1)
  return ""
}
function valof(line,   k, v) {
  k = keyof(line); if (k == "") return ""
  v = substr(line, length(k) + 2); gsub(/^[ \t]+|[ \t]+$/, "", v)
  if (v ~ /^".*"$/) v = substr(v, 2, length(v) - 2)
  return v
}
'

# upsert_bundle_config <file> <content> <owner> <group>
#   - File absent             → create it ("---" header + Endor block); ~/.bundle owned by the user
#   - Block present           → replace only the block; everything else untouched
#   - Stale Endor lines       → removed (same key and value as the block, no sentinels —
#                               what a `bundle config` rewrite leaves), so keys are never duplicated
#   - User fallback_timeout for rubygems.org → the same key is repeated inside the block with "0"
#                               (last key wins), so a dead mirror never falls back to rubygems.org
#   - DRY_RUN=1               → print intent, write nothing
upsert_bundle_config() {
  local file="$1" content="$2" owner="$3" group="$4"
  local tmp contentfile exists=0 has_block=0 stale=0 fallback_keys="" k

  if [[ -f "$file" ]]; then
    exists=1
    grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null && has_block=1
    fallback_keys=$(awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v re="$_BUNDLE_FALLBACK_KEY_RE" "$_BUNDLE_AWK"'
      index($0, s) { skip = 1; next }
      index($0, e) { skip = 0; next }
      !skip { k = keyof($0); if (k != "" && toupper(k) ~ re && !seen[k]++) print k }' "$file")
  fi
  while IFS= read -r k; do
    if [[ -n "$k" ]]; then content="${content}"$'\n'"${k}: \"0\""; fi
  done <<< "$fallback_keys"

  # Content via temp file + getline: BSD awk rejects multi-line -v values.
  contentfile=$(mktemp); printf '%s\n' "$content" > "$contentfile"
  if [[ "$exists" == "1" ]]; then
    stale=$(awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v cf="$contentfile" "$_BUNDLE_AWK"'
      BEGIN { while ((getline l < cf) > 0) { k = keyof(l); if (k != "") want[k] = valof(l) } close(cf) }
      index($0, s) { skip = 1; next }
      index($0, e) { skip = 0; next }
      !skip { k = keyof($0); if (k != "" && (k in want) && valof($0) == want[k]) n++ }
      END { print n + 0 }' "$file")
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    if   [[ "$exists" == "0" ]];    then echo "[dry-run]   action : CREATE file with Endor block"
    elif [[ "$has_block" == "1" ]]; then echo "[dry-run]   action : REPLACE existing Endor block"
    else                                 echo "[dry-run]   action : APPEND Endor block to existing file"
    fi
    if [[ "$stale" -gt 0 ]]; then
      echo "[dry-run]   note   : ${stale} stale Endor line(s) (left by 'bundle config') replaced by the block"
    fi
    if [[ -n "$fallback_keys" ]]; then
      echo "[dry-run]   note   : rubygems.org fallback_timeout found — pinned to 0 inside the Endor block"
    fi
    echo "[dry-run]   file   : $file"
    echo "[dry-run]   content:"
    sed 's/^/[dry-run]     /' "$contentfile"
    echo ""
    rm -f "$contentfile"
    return 0
  fi

  # ~/.bundle must stay the user's: Bundler writes its cache there. chown of a
  # dir the user already owns is a no-op.
  mkdir -p "$(dirname "$file")"
  chown "$owner:$group" "$(dirname "$file")"

  tmp=$(mktemp)
  if [[ "$exists" == "1" ]]; then
    awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v cf="$contentfile" "$_BUNDLE_AWK"'
      BEGIN { while ((getline l < cf) > 0) { k = keyof(l); if (k != "") want[k] = valof(l) } close(cf) }
      index($0, s) { skip = 1; next }
      index($0, e) { skip = 0; next }
      skip { next }
      { k = keyof($0); if (k != "" && (k in want) && valof($0) == want[k]) next; print }' "$file" > "$tmp"
  else
    printf -- '---\n' > "$tmp"
  fi
  printf '%s\n%s\n%s\n' "$ENDOR_BLOCK_START" "$content" "$ENDOR_BLOCK_END" >> "$tmp"
  mv "$tmp" "$file"; rm -f "$contentfile"
  chown "$owner:$group" "$file"; chmod 600 "$file"

  if [[ "$stale" -gt 0 ]]; then
    echo "[endor] NOTE: ${stale} stale Endor line(s) in ${file} (left by 'bundle config') replaced by the block"
  fi
  if [[ -n "$fallback_keys" ]]; then
    echo "[endor] NOTE: rubygems.org fallback_timeout in ${file} pinned to 0 inside the Endor block (a dead mirror must not fall back to rubygems.org)"
  fi
}

# remove_bundle_config <file> <mirror_url> <owner> <group>
# Strips the Endor block plus any stale Endor lines outside it (a `bundle config`
# rewrite drops the sentinels but keeps the keys): the rubygems.org mirror keys
# pointing at <mirror_url> and a rubygems.org fallback_timeout pinned to 0. The
# credential lives in env.sh, not here. User lines are left alone — a pre-existing
# user mirror becomes active again. The file is deleted when only "---" remains.
remove_bundle_config() {
  local file="$1" mirror_url="$2" owner="$3" group="$4"
  local tmp counts stale has_block remaining

  [[ -f "$file" ]] || { echo "[endor-remove] skip (not found)    : $file"; return 0; }

  tmp=$(mktemp)
  counts=$(awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v url="$mirror_url" \
               -v mre="$_BUNDLE_MIRROR_KEY_RE" -v fre="$_BUNDLE_FALLBACK_KEY_RE" -v out="$tmp" "$_BUNDLE_AWK"'
    index($0, s) { skip = 1; blk = 1; next }
    index($0, e) { skip = 0; next }
    skip { next }
    {
      k = keyof($0)
      if (k != "") {
        K = toupper(k); v = valof($0)
        if ((K ~ mre && v == url) || (K ~ fre && v == "0")) { n++; next }
      }
      print > out
    }
    END { printf "%d %d", n + 0, blk + 0 }' "$file")
  read -r stale has_block <<< "$counts"

  if [[ "$has_block" == "0" && "$stale" == "0" ]]; then
    rm -f "$tmp"
    echo "[endor-remove] skip (no Endor block): $file"
    return 0
  fi
  remaining=$(awk '!/^---[[:space:]]*$/' "$tmp" | tr -d '[:space:]')

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    if [[ -z "$remaining" ]]; then echo "[dry-run]   action : REMOVE Endor lines → file would be empty → DELETE file"
    else                          echo "[dry-run]   action : REMOVE Endor block/lines, preserve remaining content"
    fi
    if [[ "$stale" -gt 0 ]]; then
      echo "[dry-run]   note   : ${stale} stale Endor line(s) outside the block (left by 'bundle config') removed too"
    fi
    echo "[dry-run]   file   : $file"; echo ""
    rm -f "$tmp"; return 0
  fi

  if [[ -z "$remaining" ]]; then
    rm -f "$file" "$tmp"
    echo "[endor-remove] deleted (was empty) : $file"
  else
    mv "$tmp" "$file"; chown "$owner:$group" "$file"; chmod 600 "$file"
    echo "[endor-remove] block removed       : $file"
  fi
}

# warn_if_bundle_mirror_conflict <file> <mirror_url>
# Warns when, outside the Endor block, the file already mirrors rubygems.org
# somewhere else (Artifactory, Nexus) or sets mirror.all. The Endor keys still
# go in last and win for rubygems.org; a mirror.all beats every per-source
# mirror and must be removed by the admin.
warn_if_bundle_mirror_conflict() {
  local file="$1" mirror_url="$2" found all other
  [[ -f "$file" ]] || return 0
  found=$(awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v url="$mirror_url" -v mre="$_BUNDLE_MIRROR_KEY_RE" "$_BUNDLE_AWK"'
    index($0, s) { skip = 1; next }
    index($0, e) { skip = 0; next }
    skip { next }
    {
      k = keyof($0); if (k == "") next
      K = toupper(k)
      if (K == "BUNDLE_MIRROR__ALL") all = 1
      else if (K ~ mre && valof($0) != url) other = 1
    }
    END { printf "%d %d", all + 0, other + 0 }' "$file")
  read -r all other <<< "$found"
  if [[ "$all" == "1" ]]; then
    echo "[endor] WARNING: mirror.all in ${file} wins over every per-source mirror, the Endor one included —" >&2
    echo "[endor]          remove it (bundle config unset --global mirror.all) or Bundler bypasses the firewall." >&2
    _ENDOR_WARNED=1
  fi
  if [[ "$other" == "1" ]]; then
    echo "[endor] WARNING: ${file} already mirrors rubygems.org elsewhere outside the Endor block — the Endor keys" >&2
    echo "[endor]          are appended last and win; customers routing through a registry should use the registry-side integration." >&2
    _ENDOR_WARNED=1
  fi
}

# ── gem CLI (~/.gemrc) helpers ────────────────────────────────────────────────
# ~/.gemrc is YAML read by every Ruby on the machine (RubyGems >= 3.2 falls back
# to ~/.config/gem/gemrc only when ~/.gemrc is absent; older ones read ~/.gemrc
# only). gem queries EVERY url in :sources: and installs from any of them, so the
# firewall must be the only one: the user's :sources: key is removed, not kept.
# The original file is backed up verbatim to <file>.endor-bak, because a
# successful `gem sources --add/--remove` rewrites the file from memory and drops
# every comment — an in-file backup would not survive it. Only the block-list,
# symbol-key form is written: it is what both RubyGems parsers accept (Psych up
# to 3.4.20, RubyGems' own line parser from 3.4.21).

# _gemrc_hostpath <mirror_url> — scheme-less form that identifies our source line whatever userinfo it carries
_gemrc_hostpath() { printf '%s' "${1#*://}"; }

# upsert_gemrc <file> <xdg_file> <content> <mirror_url> <owner> <group>
#   - <file> exists                       → backed up once to <file>.endor-bak (unless it is already ours),
#                                           its :sources: key (block or flow form) removed, Endor block appended last
#   - <file> absent, <xdg_file> exists    → <file> BUILT from a copy of <xdg_file> (sources replaced) + block,
#                                           so RubyGems < 3.2 (no XDG lookup) is covered too; <xdg_file> untouched
#   - neither exists                      → <file> created ("---" + block)
#   - Stale Endor line (after a `gem sources` rewrite: our url in a plain :sources: list, no sentinels)
#                                         → gone with the :sources: key, never duplicated
#   - A disabled non-rubygems.org source  → WARNING + exit 1 (a private gem server is unreachable through gem)
#   - DRY_RUN=1                           → print intent, write nothing
upsert_gemrc() {
  local file="$1" xdg="$2" content="$3" mirror_url="$4" owner="$5" group="$6"
  local hostpath base="" action tmp removed backup="$1.endor-bak" do_backup=0 private=0
  hostpath=$(_gemrc_hostpath "$mirror_url")

  if [[ -f "$file" ]]; then
    base="$file"
    if grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then action="REPLACE existing Endor block"
    else                                                       action="REPLACE :sources: with the Endor block"
    fi
    # Back the user's original up once: never over an existing backup, never a file that is already ours.
    if [[ ! -e "$backup" ]] && ! grep -qF "$ENDOR_BLOCK_START" "$file" && ! grep -qF "$hostpath" "$file"; then
      do_backup=1
    fi
  elif [[ -n "$xdg" && -f "$xdg" ]]; then
    base="$xdg"; action="BUILD $file from $xdg (its :sources: replaced; the XDG file itself is left untouched)"
  else
    action="CREATE file with Endor block"
  fi

  # The user's :sources: key and its items go; the items are collected for the report (ours excluded).
  removed=$(mktemp); tmp=$(mktemp)
  if [[ -n "$base" ]]; then
    awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v rm="$removed" -v hp="$hostpath" '
      index($0, s) { skip = 1; next }
      index($0, e) { skip = 0; next }
      skip { next }
      /^[[:space:]]*:?sources:[[:space:]]*(\[.*\])?[[:space:]]*(#.*)?$/ {
        insrc = ($0 !~ /\[/); if (!insrc && index($0, hp) == 0) print $0 > rm; next
      }
      insrc && /^[[:space:]]*-([[:space:]]|$)/ { if (index($0, hp) == 0) print $0 > rm; next }
      { insrc = 0; print }
    ' "$base" > "$tmp"
  else
    printf -- '---\n' > "$tmp"
  fi
  # Private = any disabled url that is not rubygems.org (urls, not lines: a flow-style list is one line).
  if [[ -s "$removed" ]] && grep -oE 'https?://[^] ,"[:space:]]+' "$removed" | grep -v -q 'rubygems\.org'; then private=1; fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "[dry-run]   action : $action"
    if [[ "$do_backup" == "1" ]]; then echo "[dry-run]   backup : $file → $backup (restored on removal)"; fi
    if [[ -s "$removed" ]]; then
      echo "[dry-run]   note   : existing gem source(s) disabled (gem queries every source):"
      sed -E 's#//[^/@[:space:]]+@#//***@#g; s/^/[dry-run]            /' "$removed"
    fi
    echo "[dry-run]   file   : $file"
    echo "[dry-run]   content:"
    printf '%s\n' "$content" | sed 's/^/[dry-run]     /'
    echo ""
    rm -f "$removed" "$tmp"
    return 0
  fi

  mkdir -p "$(dirname "$file")"
  if [[ "$do_backup" == "1" ]]; then
    cp -p "$file" "$backup"; chown "$owner:$group" "$backup"; chmod 600 "$backup"
    echo "[endor] original $file backed up to $backup (restored on removal)"
  fi
  printf '%s\n%s\n%s\n' "$ENDOR_BLOCK_START" "$content" "$ENDOR_BLOCK_END" >> "$tmp"
  mv "$tmp" "$file"; chown "$owner:$group" "$file"; chmod 600 "$file"

  if [[ -s "$removed" ]]; then
    echo "[endor] NOTE: existing gem source(s) in $file disabled — gem queries every source, so the firewall must be the only one:"
    sed -E 's#//[^/@[:space:]]+@#//***@#g; s/^/[endor]         /' "$removed"
  fi
  if [[ "$private" == "1" ]]; then
    echo "[endor] WARNING: a non-rubygems.org gem source (private gem server?) was disabled in $file —" >&2
    echo "[endor]          it is unreachable through gem until removal; gems from it must come via the firewall or Bundler source blocks." >&2
    _ENDOR_WARNED=1
  fi
  rm -f "$removed"
}

# remove_gemrc <file> <mirror_url> <owner> <group>
#   - <file>.endor-bak exists → the user's original is put back over <file> and the backup deleted
#   - no backup, <file> is ours (Endor block or our source url) → <file> deleted (it was created by Endor;
#                               when it was built from the XDG file, that file becomes active again)
#   - no backup, not ours      → skipped
remove_gemrc() {
  local file="$1" mirror_url="$2" owner="$3" group="$4" backup="$1.endor-bak" hostpath
  hostpath=$(_gemrc_hostpath "$mirror_url")

  if [[ -e "$backup" ]]; then
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      echo "[dry-run]   action : RESTORE $file from $backup, then delete the backup"; echo ""; return 0
    fi
    mv -f "$backup" "$file"; chown "$owner:$group" "$file"; chmod 600 "$file"
    echo "[endor-remove] original restored   : $file"
    return 0
  fi
  [[ -f "$file" ]] || { echo "[endor-remove] skip (not found)    : $file"; return 0; }
  if ! grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null && ! grep -qF "$hostpath" "$file" 2>/dev/null; then
    echo "[endor-remove] skip (no Endor block): $file"; return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "[dry-run]   action : DELETE $file (created by Endor — no pre-install backup exists)"; echo ""; return 0
  fi
  rm -f "$file"
  echo "[endor-remove] deleted (Endor-made) : $file"
}

# warn_if_gemrc_source_override <file>...
# Command-default keys (`gem:`, `install:`, …) apply on top of :sources:; one carrying
# --source / -s / --clear-sources lets gem reach another server. Checked for the user
# file, the XDG file and every Ruby's system-wide gemrc — those are never edited.
# Lines inside the Endor block are ignored; missing files are skipped.
warn_if_gemrc_source_override() {
  local f
  for f in "$@"; do
    [[ -f "$f" ]] || continue
    if awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" '
        index($0, s) { skip = 1; next }
        index($0, e) { skip = 0; next }
        skip { next }
        /^[[:space:]]*[A-Za-z][A-Za-z_]*:[[:space:]]/ && (/--source/ || /--clear-sources/ || /(^|[[:space:]])-s([[:space:]]|$)/) { found = 1 }
        END { exit(found ? 0 : 1) }' "$f" 2>/dev/null; then
      echo "[endor] WARNING: $f sets gem command defaults with --source / -s / --clear-sources outside the Endor block —" >&2
      echo "[endor]          they add or replace sources on every gem command and bypass the firewall; remove that option." >&2
      _ENDOR_WARNED=1
    fi
  done
}

# ── Cargo (~/.cargo/config.toml) helpers ──────────────────────────────────────
# TOML allows a table once and Cargo refuses a config file that repeats one, so
# the Endor tables cannot simply be appended next to the user's own.
# The token is not in this file. env.sh exports it, because `cargo login` rewrites
# credentials.toml from memory and drops every comment.

# cargo_config_path <cargo_home>
# Cargo reads <cargo_home>/config instead of config.toml when that legacy file exists.
# A config that is only a link to config.toml counts as config.toml.
cargo_config_path() {
  local cargo_home="$1"
  if [[ -f "$cargo_home/config" && ! "$cargo_home/config" -ef "$cargo_home/config.toml" ]]; then
    printf '%s' "$cargo_home/config"
  else
    printf '%s' "$cargo_home/config.toml"
  fi
}

# upsert_cargo_config <file> <content> <registry_content> <owner> <group>
#   - <content> tables            → one Endor block at the end of the file
#   - User table of the same name → every line disabled with '#endor-bak#' (remove_block restores them)
#   - User [registry] table       → <registry_content> keys go in a second block right under its header
#   - Key the user already sets   → left alone
#   - No user [registry] table    → <registry_content> joins the block at the end
#   - Dotted keys or inline tables for registry / registries / source, or TOML that
#     cannot be read line by line → warn and leave untouched
#   - DRY_RUN=1                   → print intent, write nothing
upsert_cargo_config() {
  local file="$1" content="$2" registry_content="$3" owner="$4" group="$5"
  local dir src out contentfile registryfile notes action rc=0 what name detail replaced=0

  dir=$(dirname "$file")
  src=$(mktemp); out=$(mktemp); contentfile=$(mktemp); registryfile=$(mktemp); notes=$(mktemp)
  # Fragments via temp file + getline: BSD awk rejects multi-line -v values.
  printf '%s\n' "$content" > "$contentfile"
  printf '%s\n' "$registry_content" > "$registryfile"

  if [[ ! -f "$file" ]]; then                                   action="CREATE file with Endor block"
  elif grep -qF "$ENDOR_BLOCK_START" "$file" 2>/dev/null; then  action="REPLACE existing Endor block"
  else                                                          action="APPEND Endor block to existing file"
  fi
  if [[ -f "$file" ]]; then
    awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" '
      index($0, s) { skip = 1; next }
      index($0, e) { skip = 0; next }
      !skip        { print }
    ' "$file" > "$src"
  fi

  # Lines the user disabled earlier start with #endor-bak#, so they read as comments here.
  awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" -v cf="$contentfile" -v rf="$registryfile" \
      -v notes="$notes" -v sq="'" '
    # key(t): the first key of t, bare or quoted. klen is how much of t it takes, 0 when t does not start with a key.
    function key(t,   lead, c, i, n) {
      klen = 0
      lead = t; sub(/^[ \t]+/, "", lead); lead = length(t) - length(lead)
      t = substr(t, lead + 1); c = substr(t, 1, 1)
      if (c == "\"" || c == sq) {
        n = length(t)
        for (i = 2; i <= n; i++) {
          if (c == "\"" && substr(t, i, 1) == "\\") { i++; continue }
          if (substr(t, i, 1) == c) { klen = lead + i; return substr(t, 2, i - 2) }
        }
        return ""
      }
      if (match(t, /^[A-Za-z0-9_-]+/)) { klen = lead + RLENGTH; return substr(t, 1, RLENGTH) }
      return ""
    }
    # table(line): the path of a [table] header, keys joined by SUBSEP. A [[table]] header gets "[" in front. "" when it is not a header.
    function table(line,   t, seg, path, arr) {
      t = line; sub(/^[ \t]+/, "", t); sub(/\r$/, "", t)
      if (substr(t, 1, 1) != "[") return ""
      t = substr(t, 2); arr = 0
      if (substr(t, 1, 1) == "[") { arr = 1; t = substr(t, 2) }
      path = ""
      for (;;) {
        seg = key(t); if (klen == 0) return ""
        t = substr(t, klen + 1); sub(/^[ \t]+/, "", t)
        path = (path == "" ? seg : path SUBSEP seg)
        if (substr(t, 1, 1) != ".") break
        t = substr(t, 2)
      }
      if (substr(t, 1, arr + 1) != (arr ? "]]" : "]")) return ""
      if (substr(t, arr + 2) !~ /^[ \t]*(#.*)?$/) return ""
      return (arr ? "[" : "") path
    }
    function dotted(path) { gsub(SUBSEP, ".", path); return path }
    function trimmed(line) { gsub(/^[ \t]+|[ \t\r]+$/, "", line); return line }
    function fail(why) { if (bad == "") bad = why }
    # scan(line): follows strings, arrays and inline tables, so a value that spans lines is never read as a header.
    function scan(line,   i, n, c, three) {
      n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1); three = substr(line, i, 3)
        if (ml != "") {
          if (three == ml) { ml = ""; i += 3 }
          else if (c == "\\" && ml == "\"\"\"") i += 2
          else i++
          continue
        }
        if (c == "#") return
        if (three == "\"\"\"" || three == sq sq sq) { ml = three; i += 3; continue }
        if (c == "\"" || c == sq) {
          for (i++; i <= n && substr(line, i, 1) != c; i++) if (c == "\"" && substr(line, i, 1) == "\\") i++
          if (i > n) { fail("line " NR " has a string that is not closed"); return }
        }
        else if (c == "[" || c == "{") depth++
        else if (c == "]" || c == "}") { if (--depth < 0) { fail("line " NR " closes a bracket that is not open"); return } }
        i++
      }
    }
    BEGIN {
      while ((getline l < cf) > 0) {
        block[++nblock] = l; ours[trimmed(l)] = 1
        t = table(l)
        if (t != "") { own[t] = 1; split(t, part, SUBSEP); top[part[1]] = 1 }
      }
      close(cf)
      while ((getline l < rf) > 0) {
        reg[++nreg] = l
        t = table(l)
        if (t != "") { regtable = t; top[t] = 1; continue }
        k = key(l); if (klen > 0) regkey[nreg] = k
      }
      close(rf)
      cur = ""; depth = 0; ml = ""; bad = ""
    }
    {
      L[NR] = $0
      line = $0
      # A byte order mark hides the first header. Cargo accepts it.
      if (NR == 1) sub(/^[^ -~\t]+/, "", line)
      if (ml == "" && depth == 0) {
        t = line; sub(/^[ \t]+/, "", t)
        if (substr(t, 1, 1) == "[") {
          cur = table(line)
          if (cur == "") fail("line " NR " is not a table header")
          else if (substr(cur, 1, 1) == "[" && ((substr(cur, 2) in own) || substr(cur, 2) == regtable))
            fail("[[" dotted(substr(cur, 2)) "]] is an array of tables")
          else if (cur == regtable) { if (regline) fail("[" dotted(cur) "] is there twice"); regline = NR }
          T[NR] = cur; H[NR] = 1
          next
        }
        k = key(line)
        if (klen > 0 && substr(line, klen + 1) ~ /^[ \t]*[.=]/) {
          if (cur == "" && (k in top)) fail("\"" k "\" is set with a dotted key or an inline table at the top of the file")
          else if ((cur SUBSEP k) in own) fail("\"" k "\" is set with a dotted key or an inline table under [" dotted(cur) "]")
          else if (cur == regtable) have[k] = 1
        }
      }
      T[NR] = cur
      scan(line)
    }
    END {
      if (bad == "" && (ml != "" || depth != 0)) bad = "a value is not closed at the end of the file"
      if (bad != "") { print "unsupported " bad > notes; exit 2 }
      nmiss = 0
      for (i = 1; i <= nreg; i++) {
        if (!(i in regkey)) continue
        if (regkey[i] in have) print "kept " dotted(regtable) "." regkey[i] > notes
        else miss[++nmiss] = reg[i]
      }
      # A user table that says what the block says is a hand-made copy, any other one is a different setup.
      for (i = 1; i <= NR; i++) {
        active[i] = ((T[i] in own) && L[i] !~ /^[ \t\r]*(#.*)?$/)
        if (H[i]) head = i
        if (active[i] && !(trimmed(L[i]) in ours)) differs[head] = 1
      }
      for (i = 1; i <= NR; i++) {
        if (active[i]) {
          print "#endor-bak#" L[i]
          if (H[i]) print "disabled " dotted(T[i]) " " (differs[i] ? "other" : "same") > notes
        } else print L[i]
        if (i == regline && nmiss > 0) {
          print s; for (j = 1; j <= nmiss; j++) print miss[j]; print e
          print "merged " dotted(regtable) > notes
        }
      }
      print s
      for (i = 1; i <= nblock; i++) print block[i]
      if (!regline) { print ""; for (i = 1; i <= nreg; i++) print reg[i] }
      print e
    }
  ' "$src" > "$out" || rc=$?

  if [[ "$rc" != "0" ]]; then
    echo "[endor] WARNING: ${file} has a layout this script cannot merge ($(sed -n 's/^unsupported //p' "$notes")) - left untouched." >&2
    echo "[endor]          Cargo does NOT use the firewall for this user. Write registry, registries and source as [table] sections and run this again." >&2
    _ENDOR_WARNED=1
    rm -f "$src" "$out" "$contentfile" "$registryfile" "$notes"
    return 0
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "[dry-run]   action : $action"
    while read -r what name detail; do
      case "$what" in
        disabled) echo "[dry-run]   note   : existing [${name}] disabled via '#endor-bak#' (restored on removal)" ;;
        merged)   echo "[dry-run]   note   : [${name}] keys merged into the existing [${name}] table" ;;
        kept)     echo "[dry-run]   note   : existing ${name} kept" ;;
      esac
    done < "$notes"
    echo "[dry-run]   file   : $file"
    echo "[dry-run]   content:"
    awk -v s="$ENDOR_BLOCK_START" -v e="$ENDOR_BLOCK_END" '
      index($0, s) { inblock = 1; next }
      index($0, e) { inblock = 0; next }
      inblock      { print "[dry-run]     " $0 }
    ' "$out"
    echo ""
    rm -f "$src" "$out" "$contentfile" "$registryfile" "$notes"
    return 0
  fi

  # A root-created ~/.cargo would break the user's registry cache and cargo install.
  if [[ ! -d "$dir" ]]; then mkdir -p "$dir"; chown "$owner:$group" "$dir"; fi
  mv "$out" "$file"; chown "$owner:$group" "$file"; chmod 600 "$file"

  while read -r what name detail; do
    case "$what" in
      disabled)
        echo "[endor] NOTE: existing [${name}] in ${file} disabled with '#endor-bak#' (restored on removal)"
        if [[ "$name" == "source.crates-io" && "$detail" == "other" ]]; then replaced=1; fi ;;
      kept) echo "[endor] NOTE: ${name} in ${file} is already set and stays as it is" ;;
    esac
  done < "$notes"
  if [[ "$replaced" == "1" ]]; then
    echo "[endor] WARNING: ${file} already replaced crates-io with another source - that table is disabled and Cargo now uses the firewall." >&2
    echo "[endor]          Customers routing through a registry should use the registry-side integration." >&2
    _ENDOR_WARNED=1
  fi
  rm -f "$src" "$contentfile" "$registryfile" "$notes"
}
