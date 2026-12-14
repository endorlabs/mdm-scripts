# templates/cargo.ps1
# Rust ecosystem -- Cargo (cargo build . fetch . add . update . install)
#
# Config file: %USERPROFILE%\.cargo\config.toml, or the legacy .cargo\config when it exists.
# Block content: shared/blocks/cargoconfig.txt.
# Mechanism: source replacement. [source.crates-io] replace-with sends every crates.io
# index and download request to the firewall. Cargo.toml and Cargo.lock stay untouched.
# [registry] default = "crates-io" keeps cargo search and publish working against crates.io.
# TOML allows a table once, so a file that already sets one of these tables is left
# untouched with a warning.
# Credentials are NOT in this file: envvars.ps1 writes CARGO_REGISTRIES_ENDOR_TOKEN to
# HKCU:\Environment and Cargo sends it as the Authorization header (same model as npm / bundler).
# Needs Cargo 1.74 or newer, the first release that authenticates to a sparse index.

Write-Host '[endor-cargo] -- Rust / Cargo ------------------------------------------------'

$_cargoConfig = Get-CargoConfigPath (Join-Path $UserHome '.cargo')

if (-not (Test-CargoTableConflict -FilePath $_cargoConfig)) {
    Invoke-UpsertBlock -FilePath $_cargoConfig -Content $CARGO_BLOCK -Username $ConsoleUser -DryRun:$DryRun
    Write-Host "[endor-cargo] cargo config  -> $_cargoConfig"
    Write-Host '[endor-cargo]    source: crates-io -> {{CARGO_INDEX_URL}}'
    Write-Host '[endor-cargo]   search / publish: crates.io directly (registry.default)'
    Write-Host '[endor-cargo]   credentials: HKCU env var CARGO_REGISTRIES_ENDOR_TOKEN (written above)'
}
Write-Host '[endor-cargo] [done] Cargo done'
Remove-Variable _cargoConfig
