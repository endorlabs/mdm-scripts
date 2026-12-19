#!/usr/bin/env pwsh
# generate.ps1 — Endor Package Firewall MDM Script Generator (Windows / PowerShell)
#
# Produces self-contained, MDM-deployable PowerShell scripts that configure
# developer machines to route package installations through the Endor Package Firewall.
#
# Usage:
#   $env:ENDOR_NAMESPACE='my-team'
#   $env:ENDOR_API_KEY_ID='key-id'
#   $env:ENDOR_API_SECRET='key-secret'
#   ./generate.ps1
#
# Or with a .env file (add .env to .gitignore):
#   Get-Content .env | ForEach-Object {
#     $k, $v = $_ -split '=', 2
#     [System.Environment]::SetEnvironmentVariable($k, $v)
#   }
#   ./generate.ps1
#
# Environment variables:
#   ENDOR_NAMESPACE    Required. Your Endor namespace (e.g. my-team).
#                      Letters, digits, dots, hyphens, underscores only.
#   ENDOR_API_KEY_ID   Required. API key ID (Basic Auth username)
#   ENDOR_API_SECRET   Required. API secret  (Basic Auth password)
#   ENDOR_FQDN         Optional. Base URL - https:// + host, optional numeric
#                      port, no path, no userinfo, no query/fragment.
#                      http:// is rejected: both hosted tenants are https, and
#                      the generated scripts send Basic Auth credentials.
#                      US (default): https://factory.endorlabs.com
#                      EU:           https://factory.eu.endorlabs.com
#   ENDOR_VSCODE_ENABLE_PATCH
#                      Optional. true or false (default; 1 and 0 also work).
#                      Patch VS Code's product.json and keep it patched with a
#                      SYSTEM scheduled task.
#   ENDOR_VSCODE_ENABLE_POLICY
#                      Optional. true or false (default; 1 and 0 also work).
#                      Set VS Code's ExtensionGalleryServiceUrl policy in HKLM.
#                      VS Code then turns the Marketplace off for anyone not
#                      signed in with an eligible account.
#   ENDOR_VSCODE_POLICY_AUTH
#                      Optional, with the policy only. github or microsoft:
#                      the account VS Code asks users to sign in with. Unset
#                      by default: the scripts then set no provider, and VS
#                      Code uses its own default.
#                      With neither VS Code flag, endor-vscode.ps1 and endor-all.ps1
#                      leave VS Code alone. Read the endor-vscode.ps1 section of
#                      README.md first.
#
# To customise config blocks, edit shared/blocks/*.txt directly.
# To customise orchestration logic, edit templates/*.ps1 directly.
#
# Output (out/<namespace>/):
#   endor-js.ps1       — JavaScript: npm . pnpm . yarn classic · yarn 2+ . bun
#   endor-python.ps1   — Python:     pip . uv . poetry
#   endor-go.ps1       — Go:         go modules (GOPROXY -> %APPDATA%\go\env)
#   endor-maven.ps1    — Maven:      Maven (settings.xml -> %USERPROFILE%\.m2\settings.xml)
#   endor-nuget.ps1    — .NET:       NuGet / dotnet (NuGet.Config -> %APPDATA%\NuGet\NuGet.Config)
#   endor-ruby.ps1     — Ruby:       Bundler (mirror -> %USERPROFILE%\.bundle\config) . gem (source -> %USERPROFILE%\.gemrc)
#   endor-cargo.ps1    -- Rust:       Cargo (source replacement -> %USERPROFILE%\.cargo\config.toml)
#   endor-vscode.ps1   — VS Code:    extension gallery firewall + update watcher
#   endor-all.ps1      — All of the above (single-script MDM deploy)
#   endor-remove.ps1   — Offboarding: strips Endor config + registry env vars
#   endor-vscode-disable-patch.ps1, endor-vscode-disable-policy.ps1
#                      — Turn off one VS Code method, and leave everything else
#
# All scripts accept -DryRun: prints what would change without writing anything.
# All scripts are idempotent — safe to re-push on MDM check-in cycles.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$ScriptDir       = Split-Path -Parent $MyInvocation.MyCommand.Path
$LibDir          = Join-Path $ScriptDir 'lib'
$TmplDir         = Join-Path $ScriptDir 'templates'
$SharedBlocksDir = Join-Path $ScriptDir '..\shared\blocks'

# -- Validate required env vars ------------------------------------------------
foreach ($var in @('ENDOR_NAMESPACE', 'ENDOR_API_KEY_ID', 'ENDOR_API_SECRET')) {
    if (-not (Get-Item "Env:$var" -ErrorAction SilentlyContinue)) {
        Write-Error "$var is required"
        exit 1
    }
}

$ENDOR_NAMESPACE  = $env:ENDOR_NAMESPACE
$ENDOR_API_KEY_ID = $env:ENDOR_API_KEY_ID
$ENDOR_API_SECRET = $env:ENDOR_API_SECRET
$FQDN = if ($env:ENDOR_FQDN) { $env:ENDOR_FQDN.TrimEnd('/') } else { 'https://factory.endorlabs.com' }

# Guard order below is ENDOR_NAMESPACE -> credentials -> ENDOR_FQDN, matching
# generate.sh. With more than one variable invalid, both platforms then report
# the same first error for the same .env.

# Reject namespace characters that would escape $OutDir or inject syntax into the
# generated scripts. Real Endor namespaces are letters, digits, dots, hyphens and
# underscores (e.g. lab.team_x, my-team.2_x). '.' and '..' pass the charset check
# but still break $OutDir, so they are rejected explicitly. Mirrors generate.sh.
if ($ENDOR_NAMESPACE -cmatch '[^A-Za-z0-9._-]' -or
    $ENDOR_NAMESPACE -eq '' -or $ENDOR_NAMESPACE -eq '.' -or $ENDOR_NAMESPACE -eq '..') {
    # Same masking as the ENDOR_FQDN message below.
    $NsRaw   = [string]$env:ENDOR_NAMESPACE
    $NsShown = $NsRaw -creplace '[^\x20-\x7E]', '?'
    $NsHint  = if ($NsShown -cne $NsRaw) { " (non-ASCII or non-printable characters shown as '?')" } else { '' }
    Write-Error ("ENDOR_NAMESPACE must be letters, digits, dots, hyphens or " +
                 "underscores (e.g. my-team, lab.team_x) - and not '.' or '..'. " +
                 "got: $NsShown$NsHint")
    exit 1
}

# Reject credential characters that would corrupt generated scripts/URLs.
if ("${ENDOR_API_KEY_ID}${ENDOR_API_SECRET}" -cmatch '[^A-Za-z0-9+/=_.-]') {
    Write-Error 'ENDOR_API_KEY_ID / ENDOR_API_SECRET contain unsupported characters'
    exit 1
}

# Accept only https:// + host[:port]. This is an allowlist, not a denylist: the
# value is interpolated into generated scripts pushed fleet-wide, so every
# character outside [A-Za-z0-9.-] (plus one optional numeric port) is rejected
# rather than escaped. Ports are allowed - TRUSTED_HOST strips them below.
# -cnotmatch (not -notmatch) keeps this case-sensitive so 'HTTPS://' is rejected
# here exactly as the case statement in generate.sh rejects it. \z (not $) anchors
# at the true end of the string; .NET's $ also matches before a trailing newline.
# .NET character ranges are ordinal, so this guard is locale-independent as
# written; generate.sh has to force LC_ALL=C to get the same behaviour.
#
# http:// is rejected, not accepted-and-downgraded. Both hosted base URLs are
# https; the generated config carries Basic Auth credentials on every request,
# so plaintext transport is not something this generator should bless; and no
# working setup is lost, because templates/envvars.ps1 hardcodes https:// in
# $ENDOR_PYPI_URL (pip and uv) and $ENDOR_GO_PROXY_URL - an http:// value only
# ever produced a half-broken fleet deploy: npm/maven/VS Code on http, pip/uv/go
# on https, and exit 0 to tell the admin it worked.
#
# The 'got:' value is rendered with every character outside printable ASCII
# replaced by '?'. Without that, a CRLF .env prints a value indistinguishable
# from the correct one, an ANSI escape in the value repaints the operator's
# console, and a Cyrillic homoglyph host (factory with U+0430) prints a line
# visually identical to the real one. generate.sh renders the same way with
# ${var//[![:print:]]/?} evaluated under LC_ALL=C. Both mask the same set of
# characters - everything outside U+0020-U+007E - but only with the
# case-sensitive operators: .NET's default IgnoreCase folds the input into ASCII
# before testing a class (U+212A KELVIN SIGN folds to 'k'), so -replace would
# leave such characters unmasked and -match would let them through a negated
# ASCII class. Hence -creplace for masking and -cmatch/-cnotmatch in the guards.
# The two differ only in how many '?' one masked character produces - bash
# substitutes per byte of UTF-8, .NET per UTF-16 code unit - which does not
# affect what this rendering is for: no masked value can be misread as correct.
if ($FQDN -cnotmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?\z') {
    $FqdnRaw   = [string]$env:ENDOR_FQDN
    $FqdnShown = $FqdnRaw -creplace '[^\x20-\x7E]', '?'
    $FqdnHint  = if ($FqdnShown -cne $FqdnRaw) { " (non-ASCII or non-printable characters shown as '?')" } else { '' }
    Write-Error ("ENDOR_FQDN must be https:// + host[:port], e.g. " +
                 "https://factory.endorlabs.com (US) or " +
                 "https://factory.eu.endorlabs.com (EU) - " +
                 "letters, digits, dots, hyphens only. http:// is not accepted. " +
                 "got: $FqdnShown$FqdnHint")
    exit 1
}

# -- Feature flags -------------------------------------------------------------
# Get-FlagValue <name>: '1' or '0'. Accepts true, false, 1 and 0 in any case; unset or empty is
# '0'. Mirrors flag_value in generate.sh.
function Get-FlagValue {
    param([string]$Name)
    $raw = [string][Environment]::GetEnvironmentVariable($Name)
    $value = $raw.ToLowerInvariant()
    if ($value -ceq '1' -or $value -ceq 'true') { return '1' }
    if ($value -ceq '' -or $value -ceq '0' -or $value -ceq 'false') { return '0' }
    $shown = $raw -creplace '[^\x20-\x7E]', '?'
    Write-Error "$Name must be true, false, 1 or 0. got: $shown"
    exit 1
}
$VSCODE_ENABLE_PATCH  = Get-FlagValue 'ENDOR_VSCODE_ENABLE_PATCH'
$VSCODE_ENABLE_POLICY = Get-FlagValue 'ENDOR_VSCODE_ENABLE_POLICY'
$VSCODE_POLICY_AUTH   = ([string]$env:ENDOR_VSCODE_POLICY_AUTH).ToLowerInvariant()
if ($VSCODE_POLICY_AUTH -cnotin '', 'github', 'microsoft') {
    Write-Error 'ENDOR_VSCODE_POLICY_AUTH must be github or microsoft'
    exit 1
}
if ($VSCODE_POLICY_AUTH -and $VSCODE_ENABLE_POLICY -ne '1') {
    Write-Error 'ENDOR_VSCODE_POLICY_AUTH applies only with ENDOR_VSCODE_ENABLE_POLICY=true'
    exit 1
}

# -- Compute derived values ----------------------------------------------------
# Package-manager attribution credentials are computed at install time because
# <console-user>@<machine> exists only on the endpoint. Machine-independent
# values, including the VS Code path token, are derived here. The token is
# unattributed: templates/vscode.ps1 puts the label into it on the endpoint.
$FQDN_HOST        = $FQDN -replace '^https://', ''
$TRUSTED_HOST     = $FQDN_HOST -replace ':.*', ''

$NPM_REGISTRY_URL  = "$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/npm/"
$NPM_REGISTRY_HOST = "$FQDN_HOST/v1/namespaces/$ENDOR_NAMESPACE/firewall/npm/"
$PYPI_URL          = "$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/pypi/simple/"
$MAVEN_REGISTRY_URL = "$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/maven/"
$NUGET_SOURCE_URL   = "$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/nuget/v3/index.json"
$GEM_MIRROR_URL     = "$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/gem/"
# Bundler keys credentials by host name: upper-case, '.' -> '__', '-' -> '___', no port. Mirrors generate.sh.
$BUNDLE_HOST_KEY    = $TRUSTED_HOST.ToUpperInvariant().Replace('-', '___').Replace('.', '__')
# Cargo takes the sparse protocol from the sparse+ prefix.
$CARGO_INDEX_URL    = "sparse+$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/cargo/"
$VSCODE_TOKEN =[System.Convert]::ToBase64String(
    [System.Text.Encoding]::UTF8.GetBytes("${ENDOR_API_KEY_ID}:${ENDOR_API_SECRET}")
).TrimEnd('=').Replace('+', '-').Replace('/', '_')
$VSCODE_SERVICE_URL = "$FQDN/v1/namespaces/$ENDOR_NAMESPACE/firewall/vscode/_ak/$VSCODE_TOKEN"

# -- Output directory ----------------------------------------------------------
$OutDir = Join-Path $ScriptDir "out\$ENDOR_NAMESPACE"
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

# -- Template substitution -----------------------------------------------------
# Every script inlines lib/attribution.ps1, then lib/common.ps1. templates/vscode.ps1's worker
# carries lib/attribution.ps1 alone, at its "# {{LIB_ATTRIBUTION}}" line, so it labels users as
# every script does. The worker is a single-quoted here-string, so that file can't hold a line that
# would end it.
$LibAttributionText = Get-Content (Join-Path $LibDir 'attribution.ps1') -Raw -Encoding UTF8
if ($LibAttributionText -match "(?m)^'@") {
    Write-Error "lib/attribution.ps1 has a line that starts with '@, which would end endor-vscode.ps1's worker early"
    exit 1
}
$LibCommonText = $LibAttributionText.TrimEnd() + "`n`n" + (Get-Content (Join-Path $LibDir 'common.ps1') -Raw -Encoding UTF8)
$LibAttributionEmbedded = "# -- User attribution (inlined from lib/attribution.ps1) --`n" + $LibAttributionText.TrimEnd() + "`n# --"

# Uses String.Replace() (literal, not regex) to avoid issues with $ in values.
function Invoke-Substitute {
    param([string]$Content)
    $r = $Content
    # Attribution tokens ({{PIP_INDEX_URL}}, {{ENDOR_PYPI_URL}}, {{GO_PROXY_URL}},
    # {{NPM_AUTH_B64}}) are NOT substituted here — the generated scripts fill
    # them at install time from the values computed in envvars.ps1.
    $r = $r.Replace('{{NAMESPACE}}',          $ENDOR_NAMESPACE)
    $r = $r.Replace('{{API_KEY_ID}}',         $ENDOR_API_KEY_ID)
    $r = $r.Replace('{{API_SECRET}}',         $ENDOR_API_SECRET)
    $r = $r.Replace('{{FQDN}}',               $FQDN)
    $r = $r.Replace('{{FQDN_HOST}}',          $FQDN_HOST)
    $r = $r.Replace('{{NPM_REGISTRY_URL}}',   $NPM_REGISTRY_URL)
    $r = $r.Replace('{{NPM_REGISTRY_HOST}}',  $NPM_REGISTRY_HOST)
    $r = $r.Replace('{{PYPI_URL}}',           $PYPI_URL)
    $r = $r.Replace('{{TRUSTED_HOST}}',       $TRUSTED_HOST)
    $r = $r.Replace('{{MAVEN_REGISTRY_URL}}', $MAVEN_REGISTRY_URL)
    $r = $r.Replace('{{NUGET_SOURCE_URL}}',   $NUGET_SOURCE_URL)
    $r = $r.Replace('{{GEM_MIRROR_URL}}',     $GEM_MIRROR_URL)
    $r = $r.Replace('{{BUNDLE_HOST_KEY}}',    $BUNDLE_HOST_KEY)
    $r = $r.Replace('{{CARGO_INDEX_URL}}',    $CARGO_INDEX_URL)
    $r = $r.Replace('{{VSCODE_SERVICE_URL}}',  $VSCODE_SERVICE_URL)
    $r = $r.Replace('{{VSCODE_ENABLE_PATCH}}',  $VSCODE_ENABLE_PATCH)
    $r = $r.Replace('{{VSCODE_ENABLE_POLICY}}', $VSCODE_ENABLE_POLICY)
    $r = $r.Replace('{{VSCODE_POLICY_AUTH}}',   $VSCODE_POLICY_AUTH)
    $r = $r.Replace('{{VSCODE_REMOVE_SCOPE}}',  'all')
    # The whole line only, and literally: the file is code, full of $.
    $r = [regex]::Replace($r, '(?m)^# \{\{LIB_ATTRIBUTION\}\}(?=\r?$)', { param($m) $LibAttributionEmbedded })
    $r
}

# Get-BlockAssignment <varname> <filepath>
# Reads a block file, applies substitutions, and emits a PowerShell single-quoted
# here-string assignment. Single-quoted delimiter leaves ${ENDOR_VAR} refs
# literal in the output file -- tools expand them at runtime from process env vars.
function Get-BlockAssignment {
    param([string]$VarName, [string]$FilePath)
    $raw         = Get-Content $FilePath -Raw -Encoding UTF8
    $substituted = (Invoke-Substitute $raw).TrimEnd()
    # Backtick-dollar produces a literal '$' in the output string
    "`$$VarName = @'`n$substituted`n'@`n"
}

function Get-AllBlocks {
    (
        '# -- Block content (from shared/blocks/) --',
        (Get-BlockAssignment 'NPMRC_BLOCK'          (Join-Path $SharedBlocksDir 'npmrc.txt')),
        (Get-BlockAssignment 'YARNRC_CLASSIC_BLOCK' (Join-Path $SharedBlocksDir 'yarnrc_classic.txt')),
        (Get-BlockAssignment 'YARNRC_BLOCK'         (Join-Path $SharedBlocksDir 'yarnrc.txt')),
        (Get-BlockAssignment 'PIP_BLOCK'            (Join-Path $SharedBlocksDir 'pipconf.txt')),
        (Get-BlockAssignment 'UV_BLOCK'             (Join-Path $SharedBlocksDir 'uvtoml.txt')),
        (Get-BlockAssignment 'GO_BLOCK'             (Join-Path $SharedBlocksDir 'goenv.txt')),
        (Get-BlockAssignment 'MAVEN_SERVER_BLOCK'   (Join-Path $SharedBlocksDir 'mavensettings_server.txt')),
        (Get-BlockAssignment 'MAVEN_MIRROR_BLOCK'   (Join-Path $SharedBlocksDir 'mavensettings_mirror.txt')),
        (Get-BlockAssignment 'NUGET_SOURCES_BLOCK'  (Join-Path $SharedBlocksDir 'nugetconfig_sources.txt')),
        (Get-BlockAssignment 'NUGET_CREDENTIALS_BLOCK' (Join-Path $SharedBlocksDir 'nugetconfig_credentials.txt')),
        (Get-BlockAssignment 'NUGET_SOURCEMAPPING_BLOCK' (Join-Path $SharedBlocksDir 'nugetconfig_sourcemapping.txt')),
        (Get-BlockAssignment 'BUNDLE_BLOCK'         (Join-Path $SharedBlocksDir 'bundleconfig.txt')),
        (Get-BlockAssignment 'GEMRC_BLOCK'          (Join-Path $SharedBlocksDir 'gemrc.txt')),
        (Get-BlockAssignment 'CARGO_BLOCK'          (Join-Path $SharedBlocksDir 'cargoconfig.txt')),
        '# --',
        ''
    ) -join "`n"
}

# Get-ScriptHeader <scriptname> <description>
# Reads script-header.ps1 template, substitutes {{...}} values, and inserts
# the inlined common.ps1 content at {{COMMON_CONTENT}}.
function Get-ScriptHeader {
    param([string]$ScriptName, [string]$Description)
    $tpl    = Get-Content (Join-Path $TmplDir 'script-header.ps1') -Raw -Encoding UTF8
    $common = $LibCommonText
    $r = Invoke-Substitute $tpl
    $r = $r.Replace('{{DESCRIPTION}}',    $Description)
    $r = $r.Replace('{{SCRIPTNAME}}',     $ScriptName)
    $r = $r.Replace('{{COMMON_CONTENT}}', $common)
    $r
}

# Get-SystemScriptHeader <scriptname> <description> [-WithCommon]
# Machine-level integrations must run even when no interactive user is logged in. With
# -WithCommon, it inlines lib/attribution.ps1 and lib/common.ps1 too: endor-vscode.ps1 attributes
# VS Code's gallery URL with their functions.
function Get-SystemScriptHeader {
    param([string]$ScriptName, [string]$Description, [switch]$WithCommon)
    $common = ''
    if ($WithCommon) {
        $common = "`n# -- Common functions (inlined from lib/attribution.ps1 and lib/common.ps1) --`n" +
            $LibCommonText.TrimEnd() + "`n# --`n"
    }
    @"
#!/usr/bin/env pwsh
# MDM-deployable: $Description
# Generated for namespace=$ENDOR_NAMESPACE fqdn=$FQDN.
# Do not edit -- regenerate with generate.ps1.
# Usage: .\$ScriptName [-DryRun]
#
# Requirements : Windows PowerShell 5.1+ or PowerShell Core 7+
# MDM context  : Run as SYSTEM (Intune default) or Administrator

[CmdletBinding()]
param([switch]`$DryRun)

`$ErrorActionPreference = 'Stop'
`$EndorWarned = `$false
$common
if (`$DryRun) {
    Write-Host '[endor] DRY RUN -- no files, services, or scheduled tasks will be modified.'
}
"@
}

# Warning footer appended to install scripts (MDM alert hook, mirrors bash).
$ScriptFooter = @'

# -- Exit non-zero if any warnings were emitted (MDM alert hook) --
if ($EndorWarned) {
    Write-Host ''
    Write-Warning '[endor] Script completed with warnings -- review output above.'
    exit 1
}
'@

# Write-GeneratedScript <path> <lines>
# UTF-8 with a byte-order mark, so Windows PowerShell 5.1 reads the marker's em dash right.
function Write-GeneratedScript {
    param([string]$Path, [string[]]$Lines)
    [System.IO.File]::WriteAllText($Path, ($Lines -join "`n") + "`n", [System.Text.UTF8Encoding]::new($true))
}

# Build-Script <template> <outputpath> <description>
function Build-Script {
    param([string]$Template, [string]$OutputPath, [string]$Description)
    $name   = Split-Path $OutputPath -Leaf
    $parts  = @(
        (Get-ScriptHeader -ScriptName $name -Description $Description),
        (Get-AllBlocks),
        '# == Env vars setup =====================================================',
        (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'envvars.ps1') -Raw -Encoding UTF8)),
        '',
        (Invoke-Substitute (Get-Content $Template -Raw -Encoding UTF8)),
        $ScriptFooter
    )
    Write-GeneratedScript -Path $OutputPath -Lines $parts
}

# Build-SystemScript <template> <outputpath> <description>
function Build-SystemScript {
    param([string]$Template, [string]$OutputPath, [string]$Description)
    $name  = Split-Path $OutputPath -Leaf
    $parts = @(
        (Get-SystemScriptHeader -ScriptName $name -Description $Description -WithCommon),
        (Invoke-Substitute (Get-Content $Template -Raw -Encoding UTF8)),
        $ScriptFooter
    )
    Write-GeneratedScript -Path $OutputPath -Lines $parts
}

# Build-RemoveScript <outputpath>
# Remove script needs no block variables — skips Get-AllBlocks and env vars setup.
function Build-RemoveScript {
    param([string]$OutputPath)
    $name  = Split-Path $OutputPath -Leaf
    $parts = @(
        (Get-ScriptHeader -ScriptName $name -Description 'Removes Endor Package Firewall configuration from all managed files and registry env vars.'),
        (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'remove.ps1') -Raw -Encoding UTF8))
    )
    Write-GeneratedScript -Path $OutputPath -Lines $parts
}

# -- Generate per-ecosystem install scripts ------------------------------------
Build-Script `
    (Join-Path $TmplDir 'js.ps1') `
    (Join-Path $OutDir  'endor-js.ps1') `
    'Configures JavaScript package managers (npm, pnpm, yarn, bun) for Endor Package Firewall.'

Build-Script `
    (Join-Path $TmplDir 'python.ps1') `
    (Join-Path $OutDir  'endor-python.ps1') `
    'Configures Python package managers (pip, uv, poetry) for Endor Package Firewall.'

Build-Script `
    (Join-Path $TmplDir 'go.ps1') `
    (Join-Path $OutDir  'endor-go.ps1') `
    'Configures Go modules (GOPROXY) for Endor Package Firewall.'

Build-Script `
    (Join-Path $TmplDir 'maven.ps1') `
    (Join-Path $OutDir  'endor-maven.ps1') `
    'Configures Maven (~\.m2\settings.xml) for Endor Package Firewall.'

Build-Script `
    (Join-Path $TmplDir 'nuget.ps1') `
    (Join-Path $OutDir  'endor-nuget.ps1') `
    'Configures NuGet / .NET (%APPDATA%\NuGet\NuGet.Config) for Endor Package Firewall.'

Build-Script `
    (Join-Path $TmplDir 'ruby.ps1') `
    (Join-Path $OutDir  'endor-ruby.ps1') `
    'Configures Ruby -- Bundler (%USERPROFILE%\.bundle\config) and gem (%USERPROFILE%\.gemrc) -- for Endor Package Firewall.'

Build-Script `
    (Join-Path $TmplDir 'cargo.ps1') `
    (Join-Path $OutDir  'endor-cargo.ps1') `
    'Configures Rust / Cargo (%USERPROFILE%\.cargo\config.toml) for Endor Package Firewall.'

Build-SystemScript `
    (Join-Path $TmplDir 'vscode.ps1') `
    (Join-Path $OutDir  'endor-vscode.ps1') `
    'Configures Microsoft VS Code Stable extensions for Endor Package Firewall and installs update remediation.'

# -- Generate remove script ----------------------------------------------------
Build-RemoveScript (Join-Path $OutDir 'endor-remove.ps1')

# -- Generate the VS Code disable scripts --------------------------------------
# Each turns off one VS Code method, whichever the scripts were generated with, so admins can
# switch methods without endor-remove.ps1, which also removes the package-manager configuration.
# They are the VS Code section of templates/remove.ps1 with its scope filled in, so that section
# must be marked exactly once. Mirrors generate.sh.
$_removeTemplate = Get-Content (Join-Path $TmplDir 'remove.ps1') -Raw -Encoding UTF8
$_vscodeSections = [regex]::Matches($_removeTemplate,
    '(?ms)^# >>> endor-vscode-remove\r?$.*?^# <<< endor-vscode-remove\r?$')
if ($_vscodeSections.Count -ne 1 -or
        ([regex]::Matches($_removeTemplate, '(?m)^# >>> endor-vscode-remove\r?$')).Count -ne 1 -or
        ([regex]::Matches($_removeTemplate, '(?m)^# <<< endor-vscode-remove\r?$')).Count -ne 1 -or
        ($_vscodeSections[0].Value -split "`n").Count -lt 3) {
    Write-Error ("templates/remove.ps1 must mark one non-empty VS Code section with " +
                 "'# >>> endor-vscode-remove' and '# <<< endor-vscode-remove'.")
    exit 1
}

# Build-VSCodeDisableScript <scope> <outputpath> <description> <what is off> <its flag>
function Build-VSCodeDisableScript {
    param([string]$Scope, [string]$OutputPath, [string]$Description, [string]$What, [string]$Flag)
    $name = Split-Path $OutputPath -Leaf
    $closing = @"

Write-Host ''
if (`$DryRun) {
    Write-Host '[endor] [done] Dry run complete -- nothing changed.'
} elseif (-not `$EndorWarned) {
    Write-Host '[endor] [done] $What is off.'
    Write-Host '[endor]   An endor-vscode.ps1 generated with $Flag turns it on again: replace it in your MDM'
    Write-Host '[endor]   with one generated without it.'
}
"@
    $parts = @(
        (Get-SystemScriptHeader -ScriptName $name -Description $Description),
        (Invoke-Substitute $_vscodeSections[0].Value.Replace('{{VSCODE_REMOVE_SCOPE}}', $Scope)),
        $closing,
        $ScriptFooter
    )
    Write-GeneratedScript -Path $OutputPath -Lines $parts
}

Build-VSCodeDisableScript 'patch' (Join-Path $OutDir 'endor-vscode-disable-patch.ps1') `
    'Turns off the Endor VS Code product.json patch and its scheduled task, and restores Microsoft''s gallery settings.' `
    'The VS Code product.json patch' 'ENDOR_VSCODE_ENABLE_PATCH'
Build-VSCodeDisableScript 'policy' (Join-Path $OutDir 'endor-vscode-disable-policy.ps1') `
    'Removes the Endor VS Code ExtensionGalleryServiceUrl policy from HKLM.' `
    'The VS Code ExtensionGalleryServiceUrl policy' 'ENDOR_VSCODE_ENABLE_POLICY'
Remove-Variable _removeTemplate, _vscodeSections

# -- Generate combined all.ps1 -------------------------------------------------
$_allName  = 'endor-all.ps1'
$_allParts = @(
    (Get-ScriptHeader -ScriptName $_allName -Description 'Configures all package managers and Microsoft VS Code Stable for Endor Package Firewall.'),
    (Get-AllBlocks),
    '# == Env vars setup =====================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'envvars.ps1') -Raw -Encoding UTF8)),
    '',
    '# == JavaScript =========================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'js.ps1') -Raw -Encoding UTF8)),
    '',
    '# == Python =============================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'python.ps1') -Raw -Encoding UTF8)),
    '',
    '# == Go =================================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'go.ps1') -Raw -Encoding UTF8)),
    '',
    '# == Maven ==============================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'maven.ps1') -Raw -Encoding UTF8)),
    '',
    '# == NuGet / .NET =======================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'nuget.ps1') -Raw -Encoding UTF8)),
    '',
    '# == Ruby ===============================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'ruby.ps1') -Raw -Encoding UTF8)),
    '',
    '# == Rust / Cargo =======================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'cargo.ps1') -Raw -Encoding UTF8)),
    '',
    '# == VS Code extensions ==================================================',
    (Invoke-Substitute (Get-Content (Join-Path $TmplDir 'vscode.ps1') -Raw -Encoding UTF8)),
    '',
    "Write-Host ''",
    $(if ($VSCODE_ENABLE_PATCH -eq '0' -and $VSCODE_ENABLE_POLICY -eq '0') {
        "Write-Host '[endor] [done] All package managers configured for $ENDOR_NAMESPACE. VS Code: not enabled.'"
    } else {
        "Write-Host '[endor] [done] All package managers and VS Code configured for $ENDOR_NAMESPACE.'"
    }),
    $ScriptFooter
)
Write-GeneratedScript -Path (Join-Path $OutDir $_allName) -Lines $_allParts
Remove-Variable -Name _allName, _allParts

# -- Summary -------------------------------------------------------------------
Write-Host ''
Write-Host "OK  Generated -> $OutDir"
Write-Host ''
Write-Host ('   {0,-31}  {1}' -f 'endor-js.ps1',     'npm . pnpm . yarn classic . yarn 2+ . bun')
Write-Host ('   {0,-31}  {1}' -f 'endor-python.ps1', 'pip . uv . poetry')
Write-Host ('   {0,-31}  {1}' -f 'endor-go.ps1',     'go modules (GOPROXY)')
Write-Host ('   {0,-31}  {1}' -f 'endor-maven.ps1',  'maven (~\.m2\settings.xml)')
Write-Host ('   {0,-31}  {1}' -f 'endor-nuget.ps1',  'nuget / dotnet (%APPDATA%\NuGet\NuGet.Config)')
Write-Host ('   {0,-31}  {1}' -f 'endor-ruby.ps1',   'bundler (%USERPROFILE%\.bundle\config) . gem (%USERPROFILE%\.gemrc)')
Write-Host ('   {0,-31}  {1}' -f 'endor-cargo.ps1',  'cargo (%USERPROFILE%\.cargo\config.toml)')
Write-Host ('   {0,-31}  {1}' -f 'endor-vscode.ps1', 'VS Code extension gallery + update remediation')
Write-Host ('   {0,-31}  {1}' -f 'endor-all.ps1',    'all of the above (single-script deploy)')
Write-Host ('   {0,-31}  {1}' -f 'endor-remove.ps1', 'offboarding -- strips all Endor config + registry env vars')
Write-Host ('   {0,-31}  {1}' -f 'endor-vscode-disable-patch.ps1', 'turns off the VS Code product.json patch only')
Write-Host ('   {0,-31}  {1}' -f 'endor-vscode-disable-policy.ps1', 'turns off the VS Code policy only')
Write-Host ''
if ($VSCODE_ENABLE_PATCH -eq '0' -and $VSCODE_ENABLE_POLICY -eq '0') {
    Write-Warning 'VS Code: no method enabled, so endor-vscode.ps1 and endor-all.ps1 leave VS Code alone.'
    Write-Warning 'Set ENDOR_VSCODE_ENABLE_PATCH=true and/or ENDOR_VSCODE_ENABLE_POLICY=true (see README.md).'
} else {
    $_policyShown = if ($VSCODE_ENABLE_POLICY -ne '1') { 'off' } elseif ($VSCODE_POLICY_AUTH) { "on (sign-in: $VSCODE_POLICY_AUTH)" } else { "on (sign-in: VS Code's default)" }
    Write-Host ("   VS Code: product.json patch {0}, policy {1}." -f $(if ($VSCODE_ENABLE_PATCH -eq '1') { 'on' } else { 'off' }), $_policyShown)
    if ($VSCODE_ENABLE_POLICY -eq '1') {
        Write-Host '   With the policy, VS Code turns the Extensions Marketplace off for anyone not signed in'
        Write-Host '   with an eligible account. See README.md before deploying.'
    }
    Remove-Variable _policyShown
}
Write-Host '   All scripts accept -DryRun to preview changes without writing anything.'
Write-Host '   Upload to your MDM tool (Intune). Each script is self-contained and idempotent.'
Write-Host ''
Write-Host '   To customise: edit shared/blocks/*.txt (shared config content)'
Write-Host '                 or templates/*.ps1 (orchestration logic)'
Write-Host ''
Write-Host '   Re-running overwrites the same output directory.'
