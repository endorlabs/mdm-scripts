# templates/cargo.sh
# Rust ecosystem - Cargo (cargo build · fetch · add · update · install)
#
# Config file: ~/.cargo/config.toml, Cargo's user-level config. Block content:
# shared/blocks/cargoconfig.txt and shared/blocks/cargoconfig_registry.txt.
# Mechanism: source replacement. `replace-with` under [source.crates-io] sends
# every crates.io index and download request to the firewall's sparse registry.
# Cargo.toml and Cargo.lock stay untouched, and the lock never names the firewall.
# `default = "crates-io"` under [registry] keeps cargo search, publish, owner and
# yank working. Without it Cargo stops them with "crates-io is replaced with
# remote registry endor". They use the crates.io API, which the firewall does not
# serve. Every crate they download still comes through the firewall.
# Credentials are NOT in this file: env.sh exports CARGO_REGISTRIES_ENDOR_TOKEN and
# Cargo sends its value as the Authorization header. Same model as npm / bundler,
# and the same limit: only processes that source env.sh get it. The others fail
# closed with "no token found for `endor`".
# Needs Cargo 1.74 or newer, the first release that authenticates to a sparse index.

echo ""
echo "[endor-cargo] ── Rust / Cargo ───────────────────────────────────────────────"

# Cargo reads the legacy ~/.cargo/config instead of config.toml when it exists.
CARGO_CONFIG=$(cargo_config_path "$USER_HOME/.cargo")

upsert_cargo_config "$CARGO_CONFIG" "$CARGO_BLOCK" "$CARGO_REGISTRY_BLOCK" "$CONSOLE_USER" "$USER_GROUP"

echo "[endor-cargo] cargo config    → $CARGO_CONFIG"
echo "[endor-cargo]    source: crates-io → {{CARGO_INDEX_URL}}"
echo "[endor-cargo]   covers: cargo build / fetch / add / update / install (Cargo 1.74+)"
echo "[endor-cargo]   search / publish: crates.io directly (registry.default)"
echo "[endor-cargo]   credentials: via env.sh (CARGO_REGISTRIES_ENDOR_TOKEN)"
echo "[endor-cargo]   NOTE: open a new terminal (or run 'source ~/.zshrc') for Cargo's token to take effect."
echo "[endor-cargo] ✓ Cargo done"
