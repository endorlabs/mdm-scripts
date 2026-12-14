#!/usr/bin/env bash
# Drives the ~/.cargo/config.toml helpers from lib/common.sh against fixture files
# (the generated installer itself needs root + a console user), then checks
# the generator wires Cargo in. Python's tomllib validates the TOML, and when
# Cargo is installed `cargo config get` validates what Cargo actually resolves.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PF_DIR="$(cd "$TEST_DIR/.." && pwd)"
INDEX_URL="sparse+https://factory.endorlabs.com/v1/namespaces/ci-smoke/firewall/cargo/"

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

# Mirrors templates/cargo.sh and templates/remove.sh.
apply()  { if warn_if_cargo_table_conflict "$1"; then upsert_block "$1" "$BLOCK" "$OWNER" "$GROUP"; fi; }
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
# assert_routed <file> - crates.io is replaced by the firewall registry
assert_routed() {
  assert_key "$1" 'source.crates-io.replace-with' 'endor'
  assert_key "$1" 'registries.endor.index' "$INDEX_URL"
  assert_key "$1" 'registries.endor.credential-provider' 'cargo:token'
  assert_key "$1" 'registry.default' 'crates-io'
}
new_fixture() { f="$TMP_DIR/$1/.cargo/config.toml"; mkdir -p "$(dirname "$f")"; cat > "$f"; cp "$f" "$f.orig"; }

echo "test: fresh machine - created, idempotent, dry-run inert, no secret in the file, removal deletes"
f="$TMP_DIR/fresh/.cargo/config.toml"
DRY_RUN=1 capture apply "$f"; has "$out" 'CREATE file'; gone "$TMP_DIR/fresh"
apply "$f"
is "$(markers "$f")" 1; is "$(mode "$f")" 600
lacks "$f" '^token|Basic '
assert_routed "$f"
before=$(sha "$f"); _ENDOR_WARNED=0; apply "$f"; is "$(sha "$f")" "$before"; is "$_ENDOR_WARNED" 0
remove "$f" >/dev/null; gone "$f"

echo "test: unrelated user config - block appended, user lines kept, removal restores"
new_fixture unrelated <<'FIXTURE'
[build]
jobs = 4

[net]
git-fetch-with-cli = true

[registries.my-corp]
index = "sparse+https://cargo.corp.example.com/index/"
FIXTURE
_ENDOR_WARNED=0; apply "$f"; is "$_ENDOR_WARNED" 0
is "$(markers "$f")" 1; assert_routed "$f"
assert_key "$f" 'build.jobs' 4; assert_key "$f" 'registries.my-corp.index' 'sparse+https://cargo.corp.example.com/index/'
remove "$f" >/dev/null; cmp -s "$f" "$f.orig"

echo "test: a table the block adds is already set - warned, left untouched, also on dry-run"
for fixture in '[registry]\ntoken = "x"' '[source.crates-io]\nreplace-with = "mirror"' \
               '[registries.endor]\nindex = "sparse+https://other.example.com/"' 'registry.default = "my-corp"' \
               '[ source.crates-io ]\nreplace-with = "mirror"'; do
  f="$TMP_DIR/conflict/.cargo/config.toml"; mkdir -p "$(dirname "$f")"; printf "$fixture\n" > "$f"; cp "$f" "$f.orig"
  _ENDOR_WARNED=0; DRY_RUN=1 capture apply "$f"; is "$_ENDOR_WARNED" 1; has "$out" 'left untouched'; cmp -s "$f" "$f.orig"
  _ENDOR_WARNED=0; capture apply "$f"; is "$_ENDOR_WARNED" 1; has "$out" 'Cargo does NOT use the firewall'; cmp -s "$f" "$f.orig"
done
# A user table added after the install is caught on the next run, and the Endor block's own tables are not.
f="$TMP_DIR/later/.cargo/config.toml"; mkdir -p "$(dirname "$f")"
apply "$f"; printf '[registry]\ntoken = "x"\n' >> "$f"
_ENDOR_WARNED=0; capture apply "$f"; is "$_ENDOR_WARNED" 1

echo "test: legacy ~/.cargo/config - the file Cargo reads is the one written"
d="$TMP_DIR/legacy/.cargo"; mkdir -p "$d"
is "$(cargo_config_path "$d")" "$d/config.toml"
printf '[build]\njobs = 2\n' > "$d/config"
is "$(cargo_config_path "$d")" "$d/config"
apply "$(cargo_config_path "$d")"; is "$(markers "$d/config")" 1; gone "$d/config.toml"
remove "$d/config" >/dev/null; is "$(cat "$d/config")" $'[build]\njobs = 2'

echo "test: generator emits endor-cargo.sh, exports the token from env.sh, wires Cargo into endor-all.sh / endor-remove.sh"
ENDOR_NAMESPACE=ci-smoke ENDOR_API_KEY_ID=ci-smoke-key-id ENDOR_API_SECRET=ci-smoke-secret bash "$PF_DIR/bash/generate.sh" >/dev/null
gen="$PF_DIR/bash/out/ci-smoke"
bash -n "$gen/endor-cargo.sh"
grep -qxF "index = \"$INDEX_URL\"" "$gen/endor-cargo.sh"; grep -qxF "index = \"$INDEX_URL\"" "$gen/endor-all.sh"
grep -qF 'upsert_block "$CARGO_CONFIG" "$CARGO_BLOCK"' "$gen/endor-all.sh"
grep -qxF 'default = "crates-io"' "$gen/endor-cargo.sh"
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
