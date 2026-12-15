# Drives the Cargo (.cargo\config.toml) helpers from lib/common.ps1 against fixture
# files (the generated installer itself needs SYSTEM / console-user detection and
# registry writes), then checks the generator wires Cargo in.
# Python's tomllib validates the TOML, and when Cargo is installed `cargo config get`
# validates what Cargo actually resolves.
# Mirrors tests/test-cargo.sh case for case.
$ErrorActionPreference = 'Stop'

$TestDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$PfDir     = (Resolve-Path (Join-Path $TestDir '..')).Path
$IndexUrl  = 'sparse+https://factory.endorlabs.com/v1/namespaces/ci-smoke/firewall/cargo/'
$TempDir   = Join-Path ([IO.Path]::GetTempPath()) "endor-cargo-tests-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $TempDir | Out-Null

$EndorWarned = $false
# Read as UTF-8 like generate.ps1 does. Windows PowerShell 5.1 reads a file without a BOM in the ANSI code page.
. ([scriptblock]::Create((Get-Content (Join-Path $PfDir 'powershell/lib/common.ps1') -Raw -Encoding UTF8)))
$Owner = if ($env:USERNAME) { $env:USERNAME } else { $env:USER }

$Block = (Get-Content (Join-Path $PfDir 'shared/blocks/cargoconfig.txt') -Raw -Encoding UTF8).Replace('{{CARGO_INDEX_URL}}', $IndexUrl).TrimEnd()

function Assert { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "ASSERT: $Message" } }
function Get-Sha      { param([string]$File) (Get-FileHash -Algorithm SHA256 -LiteralPath $File).Hash }
function Get-Markers  { param([string]$File) @(Get-Content -LiteralPath $File -Encoding UTF8 | Where-Object { $_ -eq $ENDOR_BLOCK_START }).Count }
# Line-ending agnostic: Write-EndorFile uses the platform newline (CRLF on Windows) while the
# fixtures are written with LF, and Cargo accepts either.
function Get-Text     { param([string]$File) (Get-Content -LiteralPath $File -Raw -Encoding UTF8).Replace("`r`n", "`n") }
function Test-SameContent { param([string]$A, [string]$B) (Get-Text $A) -eq (Get-Text $B) }
function Write-Fixture {
    param([string]$File, [string]$Content)
    New-Item -ItemType Directory -Path (Split-Path $File) -Force | Out-Null
    [System.IO.File]::WriteAllText($File, $Content.Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
    Copy-Item -LiteralPath $File -Destination "$File.orig" -Force
}
# New-Fixture <case> <content> -- a .cargo\config.toml for one case, with a .orig copy beside it
# A here-string has no final newline, so one is added.
function New-Fixture {
    param([string]$Case, [string]$Content)
    $file = Join-Path $TempDir "$Case/.cargo/config.toml"
    Write-Fixture $file ($Content.TrimEnd("`r", "`n") + "`n")
    $file
}
# Invoke-WithEnv <hashtable> <scriptblock> -- runs the block with env vars set ($null = removed), then restores them
function Invoke-WithEnv {
    param([hashtable]$Vars, [scriptblock]$Body)
    $saved = @{}
    foreach ($n in $Vars.Keys) {
        $saved[$n] = [Environment]::GetEnvironmentVariable($n)
        if ($null -eq $Vars[$n]) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue } else { Set-Item "Env:$n" $Vars[$n] }
    }
    try { & $Body } finally {
        foreach ($n in $saved.Keys) {
            if ($null -eq $saved[$n]) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue } else { Set-Item "Env:$n" $saved[$n] }
        }
    }
}

# Get-TomlValue <file> <dotted.key> -- the value a TOML parser reads (a byte order mark is legal for Cargo). $null when it cannot.
$TomlScript = Join-Path $TempDir 'toml_get.py'
[System.IO.File]::WriteAllText($TomlScript, @'
import sys, tomllib
value = tomllib.loads(open(sys.argv[1], 'rb').read().decode('utf-8-sig'))
for part in sys.argv[2].split('.'):
    value = value[part]
print(value)
'@)
function Get-TomlValue {
    param([string]$File, [string]$Key)
    $out = @(& $Python -I $TomlScript $File $Key 2>$null)
    if ($LASTEXITCODE -ne 0 -or $out.Count -eq 0) { return $null }
    ([string]$out[0]).Trim()
}
# Get-CargoValue <file> <dotted.key> -- what Cargo resolves with <file>'s folder as CARGO_HOME
# Runs from the drive root: Cargo also reads .cargo\config.toml in every parent folder, and the temp folder can sit under the profile.
function Get-CargoValue {
    param([string]$File, [string]$Key)
    $vars = @{ CARGO_HOME = (Split-Path $File -Parent); RUSTC_BOOTSTRAP = '1' }
    foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^CARGO_(REGISTRY|REGISTRIES|SOURCE|BUILD|NET)_' })) { $vars[$e.Name] = $null }
    Invoke-WithEnv $vars {
        Push-Location ([IO.Path]::GetPathRoot($TempDir))
        try {
            $line = @(& $CargoBin -Z unstable-options config get $Key 2>$null | Where-Object { ([string]$_).StartsWith("$Key = ") })[0]
            if ($null -eq $line) { return $null }
            ([string]$line).Substring($Key.Length + 3).Trim('"')
        } finally { Pop-Location }
    }
}

$Python = $null
foreach ($name in 'python3', 'python') {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { continue }
    try { & $cmd.Source -I -c 'import tomllib' 2>$null; if ($LASTEXITCODE -eq 0) { $Python = $cmd.Source; break } } catch { $Python = $null }
}
$HaveToml = [bool]$Python
# rustup's cargo is a proxy, so take the toolchain's own binary.
$CargoBin = $null
if (Get-Command rustup -ErrorAction SilentlyContinue) {
    try { $CargoBin = @(& rustup which cargo 2>$null)[0] } catch { $CargoBin = $null }
}
if (-not $CargoBin) {
    $cmd = Get-Command cargo -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $CargoBin = $cmd.Source }
}
# `cargo config get` is unstable, so it validates only where a probe shows it works.
$HaveCargo = $false
if ($CargoBin) {
    $probe = New-Fixture 'probe' "[registry]`ndefault = `"probe`"`n"
    try { $HaveCargo = ((Get-CargoValue $probe 'registry.default') -eq 'probe') } catch { $HaveCargo = $false }
}

# Assert-Key <file> <dotted.key> <expected> -- each validator is skipped when its tool is missing
function Assert-Key {
    param([string]$File, [string]$Key, [string]$Expected)
    if ($HaveToml) {
        $got = Get-TomlValue $File $Key
        Assert ($null -ne $got) "$File is not valid TOML, or has no $Key"
        Assert ($got -ceq $Expected) "TOML has $Key = '$got', expected '$Expected'"
    }
    if ($HaveCargo) {
        $got = Get-CargoValue $File $Key
        Assert ($got -ceq $Expected) "cargo resolves $Key to '$got', expected '$Expected'"
    }
}
# Assert-Routed <file> -- crates.io is replaced by the firewall registry
function Assert-Routed {
    param([string]$File)
    Assert-Key $File 'source.crates-io.replace-with' 'endor'
    Assert-Key $File 'registries.endor.index' $IndexUrl
    Assert-Key $File 'registries.endor.credential-provider' 'cargo:token'
    Assert-Key $File 'registry.default' 'crates-io'
}

# Mirrors templates/cargo.ps1 and templates/remove.ps1. Output and warnings come back as one string.
# Off Windows there is no Get-Acl, so Set-FileRestrictedAcl warns on every write. That line is dropped.
# Out-String wraps at the console width in Windows PowerShell 5.1, so the width is set past any line.
function Invoke-CargoApply {
    param([string]$File, [switch]$DryRun)
    & {
        if (-not (Test-CargoTableConflict -FilePath $File)) {
            Invoke-UpsertBlock -FilePath $File -Content $Block -Username $Owner -DryRun:$DryRun
        }
    } 3>&1 6>&1 | Where-Object { ([string]$_) -notmatch 'Could not set restrictive permissions' } | Out-String -Width 4096
}
function Invoke-CargoRemove { param([string]$File, [switch]$DryRun) Invoke-RemoveBlock -FilePath $File -DryRun:$DryRun 6>&1 | Out-String -Width 4096 }

Write-Host 'test: fresh machine -- created, idempotent, dry-run inert, no secret in the file, removal deletes'
$f = Join-Path $TempDir 'fresh/.cargo/config.toml'
$out = Invoke-CargoApply $f -DryRun; Assert (($out -match 'CREATE file') -and -not (Test-Path (Join-Path $TempDir 'fresh'))) 'dry-run wrote something'
$null = Invoke-CargoApply $f
Assert ((Get-Markers $f) -eq 1) 'expected one block'
Assert (-not ((Get-Text $f) -match 'Basic |(?m)^token')) 'the token must not be in config.toml'
Assert-Routed $f
# Invoke-UpsertBlock adds a blank line before the block on every run (all ecosystems), so blank lines are ignored.
$before = Get-Content $f | Where-Object { $_ }
$EndorWarned = $false; $null = Invoke-CargoApply $f; Assert ((Get-Markers $f) -eq 1) 're-run added a block'
Assert (-not $EndorWarned) 're-run warned about the Endor block''s own tables'
Assert (-not (Compare-Object $before @(Get-Content $f | Where-Object { $_ }))) 're-run changed the content'
$sha = Get-Sha $f; $null = Invoke-CargoApply $f -DryRun; Assert ((Get-Sha $f) -eq $sha) 'dry-run changed the file'
$out = Invoke-CargoRemove $f; Assert (($out -match 'deleted \(was empty\)') -and -not (Test-Path $f)) 'Endor-only file not deleted'
$out = Invoke-CargoRemove $f; Assert ($out -match 'skip \(not found\)') 'second removal not a no-op'

Write-Host 'test: unrelated user config -- block appended, user lines kept, removal restores'
$f = New-Fixture 'unrelated' @'
[build]
jobs = 4

[net]
git-fetch-with-cli = true

[registries.my-corp]
index = "sparse+https://cargo.corp.example.com/index/"
'@
$EndorWarned = $false; $null = Invoke-CargoApply $f; Assert (-not $EndorWarned) 'unrelated config warned'
Assert ((Get-Markers $f) -eq 1) 'expected one block'
Assert-Routed $f; Assert-Key $f 'build.jobs' '4'; Assert-Key $f 'registries.my-corp.index' 'sparse+https://cargo.corp.example.com/index/'
# Invoke-UpsertBlock leaves the blank line it put before the block, so trailing blank lines are ignored.
$null = Invoke-CargoRemove $f; Assert ((Get-Text $f).TrimEnd() -eq (Get-Text "$f.orig").TrimEnd()) 'original not restored'

Write-Host 'test: a table the block adds is already set -- warned, left untouched, also on dry-run'
$i = 0
foreach ($fixture in @("[registry]`ntoken = `"x`"", "[source.crates-io]`nreplace-with = `"mirror`"",
                       "[registries.endor]`nindex = `"sparse+https://other.example.com/`"", 'registry.default = "my-corp"',
                       "[ source.crates-io ]`nreplace-with = `"mirror`"", "[registry]`r`ntoken = `"x`"")) {
    $i++; $f = New-Fixture "conflict-$i" $fixture
    $EndorWarned = $false; $out = Invoke-CargoApply $f -DryRun
    Assert ($EndorWarned -and ($out -match 'left untouched') -and (Test-SameContent $f "$f.orig")) "dry-run, case $i"
    $EndorWarned = $false; $out = Invoke-CargoApply $f
    Assert ($EndorWarned -and ($out -match 'Cargo does NOT use the firewall') -and (Test-SameContent $f "$f.orig")) "case $i"
}
# A user table added after the install is caught on the next run, and the Endor block's own tables are not.
$f = Join-Path $TempDir 'later/.cargo/config.toml'
$null = Invoke-CargoApply $f; Add-Content -LiteralPath $f -Value "[registry]`ntoken = `"x`""
$EndorWarned = $false; $null = Invoke-CargoApply $f; Assert $EndorWarned 'a later user [registry] not caught'

Write-Host 'test: legacy .cargo\config -- the file Cargo reads is the one written'
$d = Join-Path $TempDir 'legacy/.cargo'; New-Item -ItemType Directory -Path $d -Force | Out-Null
$toml = Join-Path $d 'config.toml'; $legacy = Join-Path $d 'config'
Assert ((Get-CargoConfigPath $d) -eq $toml) 'nothing there yet: expected config.toml'
[System.IO.File]::WriteAllText($legacy, "[build]`njobs = 2`n")
Assert ((Get-CargoConfigPath $d) -eq $legacy) 'legacy present: expected config'
$null = Invoke-CargoApply (Get-CargoConfigPath $d)
Assert (((Get-Markers $legacy) -eq 1) -and -not (Test-Path $toml)) 'wrong file written'
$null = Invoke-CargoRemove $legacy; Assert ((Get-Text $legacy).TrimEnd() -eq "[build]`njobs = 2") 'legacy file not restored'

# ================================================================== generator
Write-Host 'test: generator emits endor-cargo.ps1 and wires Cargo into endor-all.ps1 / endor-remove.ps1'
$env:ENDOR_NAMESPACE = 'ci-smoke'; $env:ENDOR_API_KEY_ID = 'ci-smoke-key-id'; $env:ENDOR_API_SECRET = 'ci-smoke-secret'; Remove-Item Env:ENDOR_FQDN -ErrorAction SilentlyContinue
# generate.ps1 sets no exit code when it succeeds, so one left by a validator above must not count.
$global:LASTEXITCODE = 0
& (Join-Path $PfDir 'powershell/generate.ps1') *> $null
if ($LASTEXITCODE) { throw "generator failed with exit code $LASTEXITCODE" }
$out = Join-Path $PfDir 'powershell/out/ci-smoke'
foreach ($name in @('endor-cargo.ps1', 'endor-all.ps1', 'endor-remove.ps1')) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $out $name), [ref]$tokens, [ref]$errors) | Out-Null
    Assert ($errors.Count -eq 0) "$name has parse errors: $($errors[0].Message)"
}
$cargo = Get-Content (Join-Path $out 'endor-cargo.ps1') -Raw
$apply = 'Invoke-UpsertBlock -FilePath $_cargoConfig -Content $CARGO_BLOCK'
Assert ($cargo.Contains("index = `"$IndexUrl`"")) 'index url not substituted'
Assert ($cargo.Contains($apply) -and $cargo.Contains('default = "crates-io"')) 'cargo section missing'
Assert ($cargo.Contains("'CARGO_REGISTRIES_ENDOR_TOKEN'") -and $cargo.Contains('= $ENDOR_CARGO_TOKEN') -and $cargo.Contains('= "Basic $ENDOR_AUTH_B64"')) 'HKCU token var missing'
Assert (-not ($cargo -match '(?m)^token = |Basic [A-Za-z0-9+/]{8}')) 'literal token in the script'
Assert (-not $cargo.Contains('{{CARGO_INDEX_URL}}')) 'unresolved token in endor-cargo.ps1'
Assert ((Get-Content (Join-Path $out 'endor-all.ps1') -Raw).Contains($apply)) 'endor-all.ps1 lacks Cargo'
$rm = Get-Content (Join-Path $out 'endor-remove.ps1') -Raw
Assert ($rm.Contains("@('.cargo\config.toml', '.cargo\config')") -and $rm.Contains("    'CARGO_REGISTRIES_ENDOR_TOKEN'")) 'endor-remove.ps1 lacks Cargo'

Write-Host 'test: index url follows the firewall host (EU host with port)'
$env:ENDOR_NAMESPACE = 'ci-smoke-eu'; $env:ENDOR_FQDN = 'https://factory.eu.endorlabs.com:8443'; $env:ENDOR_API_KEY_ID = 'fake-key-id'; $env:ENDOR_API_SECRET = 'fake-secret'
& (Join-Path $PfDir 'powershell/generate.ps1') *> $null
$eu = Get-Content (Join-Path $PfDir 'powershell/out/ci-smoke-eu/endor-cargo.ps1') -Raw
Assert ($eu.Contains('index = "sparse+https://factory.eu.endorlabs.com:8443/v1/namespaces/ci-smoke-eu/firewall/cargo/"')) 'EU index url wrong'
Remove-Item -LiteralPath (Join-Path $PfDir 'powershell/out/ci-smoke-eu') -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item Env:ENDOR_FQDN -ErrorAction SilentlyContinue

Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "ok: cargo tests passed (toml validation: $(if ($HaveToml) { 'on' } else { 'skipped' }); cargo validation: $(if ($HaveCargo) { "on -- $CargoBin" } else { 'skipped' }))"
exit 0
