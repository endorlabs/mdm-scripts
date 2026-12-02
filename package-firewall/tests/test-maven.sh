#!/usr/bin/env bash
# Drives the settings.xml helpers from lib/common.sh against fixture files (the
# generated installer itself needs root + a console user), then checks the
# generator wires Maven in. check-maven-settings.py asserts what Maven needs:
# no duplicated section, endor-firewall as the first mirror, one server entry.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PF_DIR="$(cd "$TEST_DIR/.." && pwd)"
MIRROR_URL="https://factory.endorlabs.com/v1/namespaces/ci-smoke/firewall/maven"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
OWNER=$(id -un); GROUP=$(id -gn)

# Both are read by the sourced common.sh functions.
# shellcheck disable=SC2034
DRY_RUN=0
_ENDOR_WARNED=0
# shellcheck source=../bash/lib/common.sh
source "$PF_DIR/bash/lib/common.sh"

SERVER_BLOCK=$(cat "$PF_DIR/shared/blocks/mavensettings_server.txt")
MIRROR_BLOCK=$(sed "s|{{MAVEN_REGISTRY_URL}}|$MIRROR_URL|g" "$PF_DIR/shared/blocks/mavensettings_mirror.txt")

# The block layout shipped before entries were merged into existing sections.
LEGACY_BLOCK="$ENDOR_XML_BLOCK_START
  <servers>
    <server>
      <id>endor-firewall</id>
      <username>\${env.ENDOR_ATTR_USER}</username>
      <password>\${env.ENDOR_API_SECRET}</password>
    </server>
  </servers>
  <mirrors>
    <mirror>
      <id>endor-firewall</id>
      <name>Endor Package Firewall</name>
      <url>$MIRROR_URL</url>
      <mirrorOf>*</mirrorOf>
    </mirror>
  </mirrors>
$ENDOR_XML_BLOCK_END"

apply()   { upsert_maven_settings "$1" "$SERVER_BLOCK" "$MIRROR_BLOCK" "$OWNER" "$GROUP"; }
remove()  { remove_xml_block "$1" "$OWNER" "$GROUP"; }
check()   { local f="$1"; shift; python3 "$TEST_DIR/check-maven-settings.py" "$f" "$MIRROR_URL" "$@"; }
sha()     { shasum -a 256 "$1" | awk '{print $1}'; }
# refute <cmd...> — fails when cmd succeeds (a bare `! cmd` never trips set -e)
refute()  { if "$@" >/dev/null 2>&1; then echo "unexpected success: $*" >&2; return 1; fi; }
markers() { grep -cF "$ENDOR_XML_BLOCK_START" "$1" || true; }
new_fixture() { f="$TMP_DIR/$1/.m2/settings.xml"; mkdir -p "$(dirname "$f")"; cat > "$f"; cp "$f" "$f.orig"; }
# idempotent <file> — a re-run changes nothing; a dry run writes nothing
idempotent() {
  local before; before=$(sha "$1")
  apply "$1" >/dev/null; [[ "$(sha "$1")" == "$before" ]]
  DRY_RUN=1 apply "$1" >/dev/null; [[ "$(sha "$1")" == "$before" ]]
}

echo "test: fresh machine — created, idempotent, removal deletes the file"
f="$TMP_DIR/fresh/.m2/settings.xml"
out=$(DRY_RUN=1 apply "$f"); [[ "$out" == *'CREATE settings.xml'* && ! -e "$f" ]]
apply "$f"; check "$f"; [[ "$(markers "$f")" == "2" ]]
[[ "$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f")" == "600" ]]
idempotent "$f"
out=$(remove "$f"); [[ "$out" == *'deleted (was empty)'* && ! -e "$f" ]]

echo "test: customer report — existing <servers> + old appended block → merged, loads in Maven"
new_fixture customer <<'EOF2'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <servers>
    <server>
      <id>corp-nexus</id>
      <username>me</username>
      <password>secret</password>
    </server>
  </servers>
</settings>
EOF2
# Rebuild what the old installer produced: block inserted before </settings>.
sed '$d' "$f.orig" > "$f"; printf '%s\n</settings>\n' "$LEGACY_BLOCK" >> "$f"
refute check "$f" corp-nexus                            # reproduces "Duplicated tag: 'servers'"
out=$(DRY_RUN=1 apply "$f"); [[ "$out" == *'REPLACE old Endor block'* && "$out" == *'top of existing <servers>'* ]]
out=$(apply "$f"); [[ "$out" == *'replaced old Endor block'* ]]
check "$f" corp-nexus
[[ "$(grep -c '<servers>' "$f")" == "1" && "$(grep -c '<mirrors>' "$f")" == "1" ]]
idempotent "$f"
remove "$f" >/dev/null; cmp "$f" "$f.orig"                    # back to the pre-Endor file

echo "test: corporate mirrorOf=* and mirrorOf=central → ours lead both, warning, exact restore"
new_fixture corpmirror <<'EOF2'
<?xml version="1.0" encoding="UTF-8"?>
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0">
  <servers>
    <server><id>artifactory</id><username>u</username><password>p</password></server>
  </servers>
  <mirrors>
    <mirror>
      <id>artifactory</id>
      <url>https://artifactory.example.com/maven</url>
      <mirrorOf>*</mirrorOf>
    </mirror>
    <mirror>
      <id>central-proxy</id>
      <url>https://nexus.example.com/central</url>
      <mirrorOf>central</mirrorOf>
    </mirror>
  </mirrors>
</settings>
EOF2
_ENDOR_WARNED=0; warn_if_xml_key_conflict "$f" "<mirror>" "existing <mirror> (Maven)" 2>/dev/null; [[ "$_ENDOR_WARNED" == "1" ]]
_ENDOR_WARNED=0
apply "$f"; check "$f" artifactory
idempotent "$f"
_ENDOR_WARNED=0; warn_if_xml_key_conflict "$f" "<id>endor-firewall</id>" "x" 2>/dev/null; [[ "$_ENDOR_WARNED" == "0" ]]   # our own entries don't trip it
remove "$f" >/dev/null; cmp "$f" "$f.orig"

echo "test: Maven's stock settings.xml — commented-out sections ignored, valid, exact restore"
new_fixture stock < "$TEST_DIR/fixtures/maven-default-settings.xml"
out=$(DRY_RUN=1 apply "$f"); [[ "$out" == *'top of existing <servers>'* && "$out" == *'CREATE <mirrors>'* ]]
apply "$f"; check "$f"
idempotent "$f"
remove "$f" >/dev/null; cmp "$f" "$f.orig"

echo "test: self-closing sections → expanded"
new_fixture selfclose <<'EOF2'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <servers/>
  <mirrors />
  <offline>false</offline>
</settings>
EOF2
apply "$f"; check "$f"; grep -qF '<offline>false</offline>' "$f"
idempotent "$f"
remove "$f" >/dev/null; python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$f"
grep -qF '<offline>false</offline>' "$f"; refute grep -q 'endor-firewall' "$f"

echo "test: settings with only <localRepository> — removal keeps the user's file"
new_fixture localrepo <<'EOF2'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <localRepository>/opt/m2repo</localRepository>
</settings>
EOF2
apply "$f"; check "$f"
remove "$f" >/dev/null; cmp "$f" "$f.orig"

echo "test: single-line settings.xml — unsupported layout left untouched with a warning"
new_fixture oneline <<'EOF2'
<settings><servers><server><id>corp</id></server></servers></settings>
EOF2
_ENDOR_WARNED=0; out=$(apply "$f" 2>&1)
[[ "$_ENDOR_WARNED" == "1" && "$out" == *'own line'* ]]; cmp "$f" "$f.orig"
_ENDOR_WARNED=0

echo "test: existing settings without <servers>/<mirrors> — both created, exact restore"
new_fixture nosections <<'EOF2'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <localRepository>/opt/m2repo</localRepository>
  <profiles>
    <profile><id>corp</id></profile>
  </profiles>
</settings>
EOF2
out=$(DRY_RUN=1 apply "$f"); [[ "$out" == *'CREATE <servers>'* && "$out" == *'CREATE <mirrors>'* ]]
apply "$f"; check "$f"; grep -qF '<localRepository>/opt/m2repo</localRepository>' "$f"
idempotent "$f"
remove "$f" >/dev/null; cmp "$f" "$f.orig"

echo "test: CRLF settings.xml — merged, re-run stable"
new_fixture crlf < <(printf '<?xml version="1.0"?>\r\n<settings>\r\n  <servers>\r\n    <server><id>corp</id></server>\r\n  </servers>\r\n</settings>\r\n')
apply "$f"; check "$f" corp
idempotent "$f"

echo "test: blank file → scaffold created"
f="$TMP_DIR/blank/.m2/settings.xml"; mkdir -p "$(dirname "$f")"; printf '\n  \n' > "$f"
apply "$f"; check "$f"

echo "test: malformed file (no </settings>) is left untouched with a warning"
f="$TMP_DIR/bad/.m2/settings.xml"; mkdir -p "$(dirname "$f")"
printf '<?xml version="1.0"?>\n<settings>\n  <servers>\n' > "$f"
before=$(sha "$f"); _ENDOR_WARNED=0
apply "$f" 2>/dev/null; [[ "$_ENDOR_WARNED" == "1" && "$(sha "$f")" == "$before" ]]
_ENDOR_WARNED=0

echo "test: generator emits endor-maven.sh with both entries and the merge helper"
ENDOR_NAMESPACE=ci-smoke ENDOR_API_KEY_ID=ci-smoke-key-id ENDOR_API_SECRET=ci-smoke-secret bash "$PF_DIR/bash/generate.sh" >/dev/null
out="$PF_DIR/bash/out/ci-smoke"
for s in endor-maven.sh endor-all.sh; do
  bash -n "$out/$s"
  grep -qF "$MIRROR_URL" "$out/$s"; grep -qF 'MAVEN_SERVER_BLOCK=' "$out/$s"; grep -qF 'upsert_maven_settings' "$out/$s"
  refute grep -q '{{MAVEN_REGISTRY_URL}}' "$out/$s"
done
grep -qF 'remove_xml_block' "$out/endor-remove.sh"

echo "ok: maven tests passed"
