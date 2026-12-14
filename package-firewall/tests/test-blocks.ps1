# Checks the generic block writers in lib/common.ps1 give the same bytes on every run and that
# removal restores the user's file, then checks generate.ps1 writes UTF-8 with a byte-order mark.
$ErrorActionPreference = 'Stop'

$TestDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PfDir   = (Resolve-Path (Join-Path $TestDir '..')).Path
$TempDir = Join-Path ([IO.Path]::GetTempPath()) "endor-block-tests-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $TempDir | Out-Null

$EndorWarned = $false
# Read as UTF-8 like generate.ps1 does. Windows PowerShell 5.1 reads a file without a BOM in the ANSI code page.
. ([scriptblock]::Create((Get-Content (Join-Path $PfDir 'powershell/lib/common.ps1') -Raw -Encoding UTF8)))
$Owner = if ($env:USERNAME) { $env:USERNAME } else { $env:USER }
$NL    = [System.Environment]::NewLine

function Assert { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "ASSERT: $Message" } }
function Get-Sha { param([string]$File) (Get-FileHash -Algorithm SHA256 -LiteralPath $File).Hash }
# Warnings (3>) are dropped: Set-FileRestrictedAcl warns on non-Windows.
function Invoke-Upsert { param([string]$File, [string]$Content) Invoke-UpsertBlock -FilePath $File -Content $Content -Username $Owner 3>$null }
function Invoke-Remove { param([string]$File) Invoke-RemoveBlock -FilePath $File | Out-Null }

# Test-RoundTrip <case> <content> <original, '' for no file> -- three upserts give the same bytes and removal restores the original
function Test-RoundTrip {
    param([string]$Case, [string]$Content, [string]$Original)
    Write-Host "test: $Case"
    $file = Join-Path $TempDir "$Case.conf"
    # Fixtures use the platform newline because Write-EndorFile writes it.
    if ($Original) { [System.IO.File]::WriteAllText($file, $Original, [System.Text.UTF8Encoding]::new($false)) }
    Invoke-Upsert $file $Content
    $first = Get-Sha $file
    Invoke-Upsert $file $Content
    Invoke-Upsert $file $Content
    Assert ((Get-Sha $file) -eq $first) "$Case : the file changes on a rerun"
    Assert ((Get-Content -LiteralPath $file -Encoding UTF8 | Where-Object { $_ -eq $ENDOR_BLOCK_START }).Count -eq 1) "$Case : expected one block"
    Invoke-Remove $file
    if (-not $Original) {
        Assert (-not (Test-Path -LiteralPath $file)) "$Case : removal leaves the file Endor created"
    } else {
        Assert ([System.IO.File]::ReadAllText($file) -ceq $Original) "$Case : removal does not restore the original bytes"
    }
}

try {
    Test-RoundTrip 'new file'               "registry=https://example.invalid/`nalways-auth=true" ''
    Test-RoundTrip 'existing user settings' 'registry=https://example.invalid/' "color=false${NL}fund=false$NL"
    Test-RoundTrip 'pip.ini with no global section' "[global]`nindex-url = https://example.invalid/simple" "[install]${NL}user = true$NL"

    Write-Host 'test: generated scripts are UTF-8 with a byte-order mark'
    $env:ENDOR_NAMESPACE = 'ci-smoke-bom'; $env:ENDOR_API_KEY_ID = 'ci-smoke-key-id'; $env:ENDOR_API_SECRET = 'ci-smoke-secret'
    Remove-Item Env:ENDOR_FQDN -ErrorAction SilentlyContinue
    & (Join-Path $PfDir 'powershell/generate.ps1') | Out-Null
    $out = Join-Path $PfDir 'powershell/out/ci-smoke-bom'
    $scripts = @(Get-ChildItem -LiteralPath $out -Filter '*.ps1')
    Assert ($scripts.Count -gt 0) 'no generated scripts'
    foreach ($s in $scripts) {
        $head = [System.IO.File]::ReadAllBytes($s.FullName)[0..2]
        Assert (($head[0] -eq 0xEF) -and ($head[1] -eq 0xBB) -and ($head[2] -eq 0xBF)) "$($s.Name) has no byte-order mark"
    }
    Remove-Item -LiteralPath $out -Recurse -Force

    Write-Host 'ok: block writer tests passed'
} finally {
    Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
}
