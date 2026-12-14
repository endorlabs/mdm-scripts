#!/usr/bin/env bash
# Drives the ~/.cargo/config.toml helpers from lib/common.sh against fixture files
# (the generated installer itself needs root + a console user), then checks
# the generator wires Cargo in. Python's tomllib validates the TOML, and when
# Cargo is installed `cargo config get` validates what Cargo actually resolves.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PF_DIR="$(cd "$TEST_DIR/.." && pwd)"
INDEX_URL="sparse+https://factory.endorlabs.com/v1/namespaces/ci-smoke/firewall/cargo/"
MIRROR_URL="sparse+https://mirror.example.com/crates.io-index/"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
OWNER=$(id -un); GROUP=$(id -gn)

# Both are read by the sourced common.sh functions.
# shellcheck disable=SC2034
DRY_RUN=0
_ENDOR_WARNED=0
# shellcheck source=../bash/lib/common.sh
source "$PF_DIR/bash/lib/common.sh"

BLOCK=$(sed -e "s|{{CARGO_INDEX_URL}}|$INDEX_URL|g" "$PF_DIR/shared/blocks/cargoconfig.txt")
REGISTRY_BLOCK=$(cat "$PF_DIR/shared/blocks/cargoconfig_registry.txt")

# Mirrors templates/cargo.sh and templates/remove.sh.
apply()  { upsert_cargo_config "$1" "$BLOCK" "$REGISTRY_BLOCK" "$OWNER" "$GROUP"; }
remove() { remove_block "$1" "$OWNER" "$GROUP"; }

# macOS bash 3.2 does not stop a `set -e` script on a failing [[ ]] or on `! cmd`, so every check is a function call.
is()       { [[ "$1" == "$2" ]] || { echo "expected '$2', got '$1'"; return 1; }; }
has()      { [[ "$1" == *"$2"* ]] || { echo "expected to find '$2' in: $1"; return 1; }; }
lacks()    { if grep -qE "$2" "$1"; then echo "$1 must not match $2"; return 1; fi; }
gone()     { if [[ -e "$1" ]]; then echo "$1 should not exist"; return 1; fi; }
# capture <command...> - runs in this shell, so _ENDOR_WARNED survives. Output goes to $out.
capture()  { "$@" > "$TMP_DIR/capture.out" 2>&1; out=$(cat "$TMP_DIR/capture.out"); }
sha()      { shasum -a 256 "$1" | awk '{print $1}'; }
markers()  { grep -cF "$ENDOR_BLOCK_START" "$1" || true; }
disabled() { grep -c '^#endor-bak#' "$1" || true; }
# GNU stat (Linux) takes -c and BSD stat (macOS) takes -f. GNU `stat -f` is "file system" mode and
# would print fs info to stdout while failing, so detect the flavour instead of falling through.
mode()     { if stat --version >/dev/null 2>&1; then stat -c %a "$1"; else stat -f %Lp "$1"; fi; }

# toml_get <file> <dotted.key> - the value a TOML parser reads (a byte order mark is legal for Cargo)
toml_get() {
  python3 -I -c 'import sys, tomllib
value = tomllib.loads(open(sys.argv[1], "rb").read().decode("utf-8-sig"))
for part in sys.argv[2].split("."):
    value = value[part]
print(value)' "$1" "$2"
}
# cargo_get <file> <dotted.key> - what Cargo resolves with <file>'s folder as CARGO_HOME
# Runs from /: Cargo also reads .cargo/config.toml in every parent folder of where it runs.
cargo_get() {
  ( cd / && env -i PATH="$PATH" HOME="$TMP_DIR" CARGO_HOME="$(dirname "$1")" RUSTC_BOOTSTRAP=1 \
      "$CARGO_BIN" -Z unstable-options config get "$2" 2>/dev/null | sed -n "s|^$2 = ||p" | sed 's/^"\(.*\)"$/\1/' )
}

HAVE_TOML=0
if python3 -I -c 'import tomllib' 2>/dev/null; then HAVE_TOML=1; fi
# rustup's cargo is a proxy that needs the real HOME, so take the toolchain's own binary.
CARGO_BIN=""
if command -v rustup >/dev/null 2>&1; then CARGO_BIN=$(rustup which cargo 2>/dev/null || true); fi
if [[ -z "$CARGO_BIN" ]]; then CARGO_BIN=$(command -v cargo || true); fi
# `cargo config get` is unstable, so it validates only where a probe shows it works.
HAVE_CARGO=0
if [[ -n "$CARGO_BIN" ]]; then
  mkdir -p "$TMP_DIR/probe/.cargo"
  printf '[registry]\ndefault = "probe"\n' > "$TMP_DIR/probe/.cargo/config.toml"
  if [[ "$(cargo_get "$TMP_DIR/probe/.cargo/config.toml" registry.default)" == "probe" ]]; then HAVE_CARGO=1; fi
fi

# assert_key <file> <dotted.key> <expected> - each validator is skipped when its tool is missing
assert_key() {
  local got
  if [[ "$HAVE_TOML" == "1" ]]; then
    got=$(toml_get "$1" "$2") || { echo "$1 is not valid TOML, or has no $2"; return 1; }
    if [[ "$got" != "$3" ]]; then echo "TOML has $2 = '$got', expected '$3'"; return 1; fi
  fi
  if [[ "$HAVE_CARGO" == "1" ]]; then
    got=$(cargo_get "$1" "$2")
    if [[ "$got" != "$3" ]]; then echo "cargo resolves $2 to '$got', expected '$3'"; return 1; fi
  fi
}
# assert_routed <file> [<registry default>] - crates.io is replaced by the firewall registry
assert_routed() {
  assert_key "$1" 'source.crates-io.replace-with' 'endor'
  assert_key "$1" 'registries.endor.index' "$INDEX_URL"
  assert_key "$1" 'registries.endor.credential-provider' 'cargo:token'
  assert_key "$1" 'registry.default' "${2:-crates-io}"
}
new_fixture() { f="$TMP_DIR/$1/.cargo/config.toml"; mkdir -p "$(dirname "$f")"; cat > "$f"; cp "$f" "$f.orig"; }

echo "test: fresh machine - created, idempotent, dry-run inert, no secret in the file, removal deletes"
f="$TMP_DIR/fresh/.cargo/config.toml"
DRY_RUN=1 capture apply "$f"; has "$out" 'CREATE file'; gone "$TMP_DIR/fresh"
apply "$f"
is "$(markers "$f")" 1; is "$(mode "$f")" 600
is "$(head -1 "$f")" "$ENDOR_BLOCK_START"; is "$(tail -1 "$f")" "$ENDOR_BLOCK_END"
grep -qxF 'default = "crates-io"' "$f"
lacks "$f" 'Basic |^token'                                      # the token is env.sh's job
assert_routed "$f"
before=$(sha "$f"); apply "$f"; is "$(sha "$f")" "$before"
DRY_RUN=1 capture apply "$f"; is "$(sha "$f")" "$before"
capture remove "$f"; has "$out" 'deleted (was empty)'; gone "$f"
capture remove "$f"; has "$out" 'skip (not found)'
apply "$f"; is "$(markers "$f")" 1                              # re-install after removal

echo "test: unrelated user config - block appended, values that span lines are not read as headers, removal restores"
new_fixture unrelated <<'FIXTURE'
# my cargo settings
[build]
jobs = 4

[alias]
b = [
  "build",
  "--release",
]

[package-firewall-test]
basic = """
[registry]
[source.crates-io]
replace-with = "nope"
"""
literal = '''
[registries.endor]
'''

[target.'cfg(target_os = "linux")']
linker = "clang"

[target."cfg(all(unix, target_arch = \"x86_64\"))"]
rustflags = ["-C", "link-arg=-fuse-ld=lld"]   # [registry]
FIXTURE
_ENDOR_WARNED=0; capture apply "$f"
is "$out" ''; is "$_ENDOR_WARNED" 0
is "$(markers "$f")" 1; is "$(disabled "$f")" 0
is "$(tail -1 "$f")" "$ENDOR_BLOCK_END"
assert_routed "$f"; assert_key "$f" 'build.jobs' '4'
before=$(sha "$f"); apply "$f"; is "$(sha "$f")" "$before"
capture remove "$f"; has "$out" 'block removed'; cmp -s "$f" "$f.orig"
# Cargo 1.74 refuses a nested array in its config, so only the TOML parser validates this one.
new_fixture nested <<'FIXTURE'
[package-firewall-test]
nested = [
  ["registry"],
  [ "source", "crates-io" ],
]
FIXTURE
apply "$f"; is "$(markers "$f")" 1; is "$(disabled "$f")" 0; is "$(grep -c '^\[registry\]' "$f")" 1
if [[ "$HAVE_TOML" == "1" ]]; then is "$(toml_get "$f" 'registry.default')" 'crates-io'; fi
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: user [registry] without default - the key is merged under the user's header, removal restores"
new_fixture registry <<'FIXTURE'
[registry]
global-credential-providers = ["cargo:token", "cargo:macos-keychain"]

[net]
retry = 3
FIXTURE
DRY_RUN=1 capture apply "$f"; has "$out" 'merged into the existing [registry] table'; cmp -s "$f" "$f.orig"
apply "$f"
is "$(markers "$f")" 2; is "$(grep -c '^\[registry\]' "$f")" 1
is "$(sed -n '2p' "$f")" "$ENDOR_BLOCK_START"; is "$(sed -n '3p' "$f")" 'default = "crates-io"'
grep -qxF 'global-credential-providers = ["cargo:token", "cargo:macos-keychain"]' "$f"   # user's line kept
assert_routed "$f"; assert_key "$f" 'net.retry' '3'
before=$(sha "$f"); apply "$f"; is "$(sha "$f")" "$before"
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: user registry.default - kept, because another value could send a private publish to crates.io"
new_fixture default <<'FIXTURE'
[registries.my-corp]
index = "sparse+https://cargo.corp.example.com/index/"

[registry]
default = "my-corp"
FIXTURE
_ENDOR_WARNED=0; capture apply "$f"
has "$out" 'registry.default'; has "$out" 'already set'; is "$_ENDOR_WARNED" 0
is "$(markers "$f")" 1; is "$(grep -c '^default' "$f")" 1
assert_routed "$f" 'my-corp'
before=$(sha "$f"); apply "$f" >/dev/null; is "$(sha "$f")" "$before"
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: user crates.io mirror - table disabled with #endor-bak#, warned once, removal restores"
new_fixture mirror <<FIXTURE
[source.crates-io]
replace-with = "mirror"   # corp mirror
# keep this comment

[source.mirror]
registry = "$MIRROR_URL"
FIXTURE
DRY_RUN=1 capture apply "$f"; has "$out" '[source.crates-io] disabled'; cmp -s "$f" "$f.orig"
_ENDOR_WARNED=0; capture apply "$f"
is "$_ENDOR_WARNED" 1; has "$out" 'NOTE: existing [source.crates-io]'; has "$out" 'already replaced crates-io'
is "$(disabled "$f")" 2
grep -qxF '#endor-bak#[source.crates-io]' "$f"; grep -qxF '# keep this comment' "$f"
assert_routed "$f"; assert_key "$f" 'source.mirror.registry' "$MIRROR_URL"
before=$(sha "$f"); _ENDOR_WARNED=0; capture apply "$f"
is "$(sha "$f")" "$before"; is "$_ENDOR_WARNED" 0; is "$out" ''   # a re-run neither warns nor rewrites
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: hand-made firewall setup - its tables are disabled without a warning, and odd header spelling is understood"
new_fixture manual <<FIXTURE
[registries.endor]
index = "$INDEX_URL"
credential-provider = "cargo:token"

[source.crates-io]
replace-with = "endor"

[registry]
default = "crates-io"
FIXTURE
_ENDOR_WARNED=0; capture apply "$f"
is "$_ENDOR_WARNED" 0; has "$out" '[registries.endor]'; has "$out" '[source.crates-io]'; is "$(disabled "$f")" 5
assert_routed "$f"
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"
new_fixture spelling <<FIXTURE
[ source . "crates-io" ] # mirror
replace-with = 'mirror'
[source.mirror]
registry = "$MIRROR_URL"
[ 'registry' ]
global-credential-providers = ["cargo:token"]
FIXTURE
capture apply "$f"
is "$(disabled "$f")" 2; is "$(markers "$f")" 2
is "$(sed -n '6p' "$f")" "$ENDOR_BLOCK_START"; is "$(sed -n '7p' "$f")" 'default = "crates-io"'
assert_routed "$f"
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: CRLF line endings and a byte order mark - still merged into the user's [registry]"
f="$TMP_DIR/crlf/.cargo/config.toml"; mkdir -p "$(dirname "$f")"
printf '[registry]\r\nglobal-credential-providers = ["cargo:token"]\r\n\r\n[source.crates-io]\r\nreplace-with = "mirror"\r\n\r\n[source.mirror]\r\nregistry = "%s"\r\n' "$MIRROR_URL" > "$f"; cp "$f" "$f.orig"
capture apply "$f"
is "$(markers "$f")" 2; is "$(disabled "$f")" 2
assert_routed "$f"
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"
f="$TMP_DIR/bom/.cargo/config.toml"; mkdir -p "$(dirname "$f")"
printf '\357\273\277[registry]\nglobal-credential-providers = ["cargo:token"]\n' > "$f"; cp "$f" "$f.orig"
apply "$f"
is "$(markers "$f")" 2; is "$(grep -c 'registry\]' "$f")" 1
assert_routed "$f"
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: layouts that cannot be merged line by line - warned, left untouched, also on dry-run"
unsupported() {
  new_fixture "$1"
  _ENDOR_WARNED=0; capture apply "$f"
  is "$_ENDOR_WARNED" 1; has "$out" 'left untouched'; has "$out" "$2"
  cmp -s "$f" "$f.orig"
  _ENDOR_WARNED=0; DRY_RUN=1 capture apply "$f"
  is "$_ENDOR_WARNED" 1; has "$out" 'left untouched'
  cmp -s "$f" "$f.orig"
}
unsupported dotted-root 'at the top of the file' <<'FIXTURE'
registry.default = "my-corp"

[build]
jobs = 2
FIXTURE
unsupported inline-root 'at the top of the file' <<'FIXTURE'
source = { crates-io = { replace-with = "mirror" } }
FIXTURE
unsupported dotted-source 'under [source]' <<'FIXTURE'
[source]
crates-io.replace-with = "mirror"
mirror.registry = "sparse+https://mirror.example.com/crates.io-index/"
FIXTURE
unsupported inline-registries 'under [registries]' <<'FIXTURE'
[registries]
endor = { index = "sparse+https://example.com/index/" }
FIXTURE
unsupported array-of-tables 'array of tables' <<'FIXTURE'
[[registry]]
default = "crates-io"
FIXTURE
unsupported twice 'twice' <<'FIXTURE'
[registry]
default = "crates-io"
[registry]
global-credential-providers = ["cargo:token"]
FIXTURE
unsupported open-string 'not closed' <<'FIXTURE'
[build]
rustflags = "-C target-cpu=native
FIXTURE
unsupported open-array 'not closed' <<'FIXTURE'
[build]
rustflags = [
  "-C", "target-cpu=native",
FIXTURE
unsupported bad-header 'not a table header' <<'FIXTURE'
[build
jobs = 2
FIXTURE
# Other tables under the same parents are fine.
new_fixture parents <<'FIXTURE'
[source]
mirror.registry = "sparse+https://mirror.example.com/crates.io-index/"

[registries]
my-corp = { index = "sparse+https://cargo.corp.example.com/index/" }
FIXTURE
_ENDOR_WARNED=0; apply "$f"; is "$_ENDOR_WARNED" 0
assert_routed "$f"; assert_key "$f" 'registries.my-corp.index' 'sparse+https://cargo.corp.example.com/index/'
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"
# TOML keys are case-sensitive: [Registry] is not Cargo's [registry].
new_fixture case <<'FIXTURE'
[Registry]
default = "my-corp"
FIXTURE
apply "$f"; is "$(markers "$f")" 1; is "$(grep -c '^\[registry\]' "$f")" 1
assert_routed "$f"

echo "test: legacy ~/.cargo/config - the file Cargo reads is the one written"
d="$TMP_DIR/legacy/.cargo"; mkdir -p "$d"
is "$(cargo_config_path "$d")" "$d/config.toml"                  # nothing there yet
printf '[build]\njobs = 2\n' > "$d/config"
is "$(cargo_config_path "$d")" "$d/config"                       # legacy only
printf '[build]\njobs = 8\n' > "$d/config.toml"
is "$(cargo_config_path "$d")" "$d/config"                       # both: Cargo uses the legacy file
apply "$(cargo_config_path "$d")"
is "$(markers "$d/config")" 1; is "$(markers "$d/config.toml")" 0
if [[ "$HAVE_CARGO" == "1" ]]; then is "$(cargo_get "$d/config" 'source.crates-io.replace-with')" 'endor'; fi
remove "$d/config" >/dev/null; is "$(cat "$d/config")" $'[build]\njobs = 2'
d="$TMP_DIR/legacy-link/.cargo"; mkdir -p "$d"
printf '[build]\njobs = 2\n' > "$d/config.toml"; ln -s config.toml "$d/config"
is "$(cargo_config_path "$d")" "$d/config.toml"                  # a link to config.toml is config.toml
apply "$(cargo_config_path "$d")"; test -L "$d/config"; is "$(markers "$d/config")" 1

echo "test: generator emits endor-cargo.sh, exports the token from env.sh, wires Cargo into endor-all.sh / endor-remove.sh"
ENDOR_NAMESPACE=ci-smoke ENDOR_API_KEY_ID=ci-smoke-key-id ENDOR_API_SECRET=ci-smoke-secret bash "$PF_DIR/bash/generate.sh" >/dev/null
gen="$PF_DIR/bash/out/ci-smoke"
bash -n "$gen/endor-cargo.sh"
grep -qxF "index = \"$INDEX_URL\"" "$gen/endor-cargo.sh"; grep -qxF "index = \"$INDEX_URL\"" "$gen/endor-all.sh"
grep -qF 'upsert_cargo_config "$CARGO_CONFIG" "$CARGO_BLOCK" "$CARGO_REGISTRY_BLOCK"' "$gen/endor-all.sh"
lacks "$gen/endor-cargo.sh" '^token = |Basic [A-Za-z0-9+/]{8}'                             # no literal token in the script
grep -qxF 'export CARGO_REGISTRIES_ENDOR_TOKEN="{{CARGO_TOKEN}}"' "$gen/endor-cargo.sh"    # env.sh block, filled at install time
grep -qxF 'export CARGO_REGISTRIES_ENDOR_TOKEN="{{CARGO_TOKEN}}"' "$gen/endor-js.sh"       # env.sh is shared by every script
grep -qF "ENVSH_BLOCK=\${ENVSH_BLOCK//'{{CARGO_TOKEN}}'" "$gen/endor-cargo.sh"
grep -qxF 'ENDOR_CARGO_TOKEN="Basic ${ENDOR_AUTH_B64}"' "$gen/endor-cargo.sh"
grep -qF 'remove_block "$cargo_config" "$CONSOLE_USER"' "$gen/endor-remove.sh"
grep -qF '"$USER_HOME/.cargo/config.toml"' "$gen/endor-remove.sh"
lacks "$gen/endor-cargo.sh" '\{\{CARGO_INDEX_URL\}\}'; lacks "$gen/endor-all.sh" '\{\{CARGO_INDEX_URL\}\}'

echo "test: index url follows the firewall host (EU host with port)"
ENDOR_NAMESPACE=ci-smoke-eu ENDOR_FQDN=https://factory.eu.endorlabs.com:8443 ENDOR_API_KEY_ID=fake-key-id ENDOR_API_SECRET=fake-secret \
  bash "$PF_DIR/bash/generate.sh" >/dev/null
grep -qxF 'index = "sparse+https://factory.eu.endorlabs.com:8443/v1/namespaces/ci-smoke-eu/firewall/cargo/"' "$PF_DIR/bash/out/ci-smoke-eu/endor-cargo.sh"
rm -rf "$PF_DIR/bash/out/ci-smoke-eu"

echo "ok: cargo tests passed (toml validation: $([[ "$HAVE_TOML" == "1" ]] && echo on || echo skipped), cargo validation: $([[ "$HAVE_CARGO" == "1" ]] && echo "on with $CARGO_BIN" || echo skipped))"
