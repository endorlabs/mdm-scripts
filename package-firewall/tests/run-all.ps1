$ErrorActionPreference = 'Stop'

$TestDir = Split-Path -Parent $MyInvocation.MyCommand.Path
& (Join-Path $TestDir 'test-vscode.ps1')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& (Join-Path $TestDir 'test-vscode-policy.ps1')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& (Join-Path $TestDir 'test-blocks.ps1')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& (Join-Path $TestDir 'test-nuget.ps1')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& (Join-Path $TestDir 'test-ruby.ps1')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& (Join-Path $TestDir 'test-cargo.ps1')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& (Join-Path $TestDir 'test-maven.ps1')
exit $LASTEXITCODE
