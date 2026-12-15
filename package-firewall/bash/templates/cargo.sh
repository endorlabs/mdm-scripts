# templates/cargo.sh
# Rust ecosystem - Cargo (cargo build · fetch · add · update · install)
#
# Config file: ~/.cargo/config.toml, or the legacy ~/.cargo/config when it exists.
# Block content: shared/blocks/cargoconfig.txt.
# Mechanism: source replacement. [source.crates-io] replace-with sends every crates.io
# index and download request to the firewall. Cargo.toml and Cargo.lock stay untouched.
# [registry] default = "crates-io" keeps cargo search and publish working against crates.io.
# TOML allows a table once, so a file that already sets one of these tables is left
# untouched with a warning.
# Credentials are NOT in this file: env.sh exports CARGO_REGISTRIES_ENDOR_TOKEN and
# Cargo sends it as the Authorization header. Same model as npm / bundler, and the same
# limit: only processes that source env.sh get it.
# Needs Cargo 1.74 or newer, the first release that authenticates to a sparse index.

echo ""
echo "[endor-cargo] ── Rust / Cargo ───────────────────────────────────────────────"

CARGO_CONFIG=$(cargo_config_path "$USER_HOME/.cargo")

if warn_if_cargo_table_conflict "$CARGO_CONFIG"; then
  upsert_block "$CARGO_CONFIG" "$CARGO_BLOCK" "$CONSOLE_USER" "$USER_GROUP"
  echo "[endor-cargo] cargo config    → $CARGO_CONFIG"
  echo "[endor-cargo]    source: crates-io → {{CARGO_INDEX_URL}}"
  echo "[endor-cargo]   search / publish: crates.io directly (registry.default)"
  echo "[endor-cargo]   credentials: via env.sh (CARGO_REGISTRIES_ENDOR_TOKEN)"
  echo "[endor-cargo]   NOTE: open a new terminal (or run 'source ~/.zshrc') for Cargo's token to take effect."
fi
echo "[endor-cargo] ✓ Cargo done"
