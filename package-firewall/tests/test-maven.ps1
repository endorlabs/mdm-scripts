# Drives the settings.xml helpers from lib/common.ps1 against fixture files
# (the generated installer itself needs a console user), then checks the
# generator wires Maven in. Mirrors tests/test-maven.sh.
$ErrorActionPreference = 'Stop'

$TestDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$PfDir     = (Resolve-Path (Join-Path $TestDir '..')).Path
$MirrorUrl = 'https://factory.endorlabs.com/v1/namespaces/ci-smoke/firewall/maven'
$TempDir   = Join-Path ([IO.Path]::GetTempPath()) "endor-maven-tests-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $TempDir | Out-Null

. (Join-Path $PfDir 'powershell/lib/common.ps1')
function Set-FileRestrictedAcl { param([string]$FilePath, [string]$Username) }  # ACLs are not under test

$Server = Get-Content (Join-Path $PfDir 'shared/blocks/mavensettings_server.txt') -Raw
$Mirror = (Get-Content (Join-Path $PfDir 'shared/blocks/mavensettings_mirror.txt') -Raw).Replace('{{MAVEN_REGISTRY_URL}}', $MirrorUrl)
$Server = $Server.TrimEnd(); $Mirror = $Mirror.TrimEnd()

function Invoke-Apply { param([string]$Path, [switch]$DryRun)
    Invoke-UpsertMavenSettings -FilePath $Path -Server $Server -Mirror $Mirror -Username 'test' -DryRun:$DryRun 6>&1 | Out-String }
function Invoke-Remove { param([string]$Path) Remove-XmlBlock -FilePath $Path 6>&1 | Out-String }
function Get-Sha { param([string]$Path) (Get-FileHash $Path -Algorithm SHA256).Hash }
function Assert { param([bool]$Cond, [string]$Msg) if (-not $Cond) { throw "assertion failed: $Msg" } }

# Assert-Settings <path> [server ids that must survive] — what Maven needs:
# no duplicated section, endor-firewall first mirror, exactly one server.
function Assert-Settings {
    param([string]$Path, [string[]]$KeepServers = @())
    [xml]$doc = Get-Content $Path -Raw
    $root = $doc.DocumentElement
    $tags = @($root.ChildNodes | Where-Object NodeType -eq 'Element' | ForEach-Object LocalName)
    $dupes = @($tags | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
    Assert ($dupes.Count -eq 0) "duplicated sections in ${Path}: $dupes"
    $ids = @($root.ChildNodes | Where-Object LocalName -eq 'servers' | ForEach-Object { $_.ChildNodes } |
        Where-Object LocalName -eq 'server' | ForEach-Object { $_['id'].InnerText })
    Assert (@($ids | Where-Object { $_ -eq 'endor-firewall' }).Count -eq 1) "server ids: $ids"
    foreach ($k in $KeepServers) { Assert ($ids -contains $k) "lost server $k" }
    $mirrors = @($root.ChildNodes | Where-Object LocalName -eq 'mirrors' | ForEach-Object { $_.ChildNodes } |
        Where-Object LocalName -eq 'mirror')
    # Ours must lead: Maven takes the first exact-id match (central), then the
    # first wildcard match (*), each in file order.
    $ours = @(for ($i = 0; $i -lt $mirrors.Count; $i++) { if ($mirrors[$i]['id'].InnerText -eq 'endor-firewall') { $i } })
    Assert ($ours.Count -gt 0 -and $ours[-1] -eq $ours.Count - 1) 'a user mirror precedes an endor-firewall mirror'
    $of = @($ours | ForEach-Object { $mirrors[$_]['mirrorOf'].InnerText } | Sort-Object)
    Assert (($of -join ',') -eq '*,central') "endor-firewall mirrorOf set: $of"
    foreach ($i in $ours) { Assert ($mirrors[$i]['url'].InnerText -eq $MirrorUrl) 'mirror url mismatch' }
}
function Assert-Idempotent { param([string]$Path)
    $before = Get-Sha $Path
    Invoke-Apply $Path | Out-Null;          Assert ((Get-Sha $Path) -eq $before) 're-run changed the file'
    Invoke-Apply $Path -DryRun | Out-Null;  Assert ((Get-Sha $Path) -eq $before) 'dry run changed the file'
}
function New-Fixture { param([string]$Name, [string]$Content)
    $p = Join-Path $TempDir "$Name/.m2/settings.xml"
    New-Item -ItemType Directory -Path (Split-Path $p) -Force | Out-Null
    Write-EndorFile -FilePath $p -Lines ($Content -split "\r?\n")
    Copy-Item $p "$p.orig"
    $p
}
function Assert-Restored { param([string]$Path)
    Assert ((Get-Content $Path -Raw) -eq (Get-Content "$Path.orig" -Raw)) "$Path not restored" }

try {
    Write-Host 'test: fresh machine - created, idempotent, removal deletes the file'
    $f = Join-Path $TempDir 'fresh/.m2/settings.xml'
    $o = Invoke-Apply $f -DryRun; Assert ($o -match 'CREATE settings.xml' -and -not (Test-Path $f)) 'dry-run created file'
    Invoke-Apply $f | Out-Null; Assert-Settings $f; Assert-Idempotent $f
    $o = Invoke-Remove $f; Assert ($o -match 'deleted \(was empty\)' -and -not (Test-Path $f)) 'file not deleted'

    Write-Host 'test: customer report - existing <servers> + old appended block -> merged'
    $f = New-Fixture 'customer' @'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <servers>
    <server>
      <id>corp-nexus</id>
    </server>
  </servers>
</settings>
'@
    $legacy = @($ENDOR_XML_BLOCK_START, '  <servers>', '    <server><id>endor-firewall</id></server>', '  </servers>',
        '  <mirrors>', '    <mirror><id>endor-firewall</id><mirrorOf>*</mirrorOf></mirror>', '  </mirrors>', $ENDOR_XML_BLOCK_END)
    $orig = @(Get-Content "$f.orig")
    Write-EndorFile -FilePath $f -Lines ($orig[0..($orig.Count - 2)] + $legacy + '</settings>')
    $o = Invoke-Apply $f -DryRun; Assert ($o -match 'REPLACE old Endor block' -and $o -match 'top of existing <servers>') "dry-run: $o"
    Invoke-Apply $f | Out-Null; Assert-Settings $f @('corp-nexus'); Assert-Idempotent $f
    Invoke-Remove $f | Out-Null; Assert-Restored $f

    Write-Host 'test: corporate mirrorOf=* and mirrorOf=central - ours lead both, warning, exact restore'
    $f = New-Fixture 'corpmirror' @'
<?xml version="1.0" encoding="UTF-8"?>
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0">
  <servers>
    <server><id>artifactory</id><username>u</username><password>p</password></server>
  </servers>
  <mirrors>
    <mirror><id>artifactory</id><url>https://artifactory.example.com/maven</url><mirrorOf>*</mirrorOf></mirror>
    <mirror><id>central-proxy</id><url>https://nexus.example.com/central</url><mirrorOf>central</mirrorOf></mirror>
  </mirrors>
</settings>
'@
    $script:EndorWarned = $false
    Test-XmlKeyConflict -FilePath $f -Pattern '<mirror>' -Label 'x' 3>$null
    Assert $script:EndorWarned 'mirror warning did not fire'
    Invoke-Apply $f | Out-Null; Assert-Settings $f @('artifactory'); Assert-Idempotent $f
    $script:EndorWarned = $false
    Test-XmlKeyConflict -FilePath $f -Pattern '<id>endor-firewall</id>' -Label 'x' 3>$null
    Assert (-not $script:EndorWarned) 'own entries tripped the duplicate warning'
    Invoke-Remove $f | Out-Null; Assert-Restored $f

    Write-Host "test: Maven's stock settings.xml - commented-out sections ignored"
    $f = New-Fixture 'stock' (Get-Content (Join-Path $TestDir 'fixtures/maven-default-settings.xml') -Raw).TrimEnd()
    $o = Invoke-Apply $f -DryRun; Assert ($o -match 'top of existing <servers>' -and $o -match 'CREATE <mirrors>') "dry-run: $o"
    Invoke-Apply $f | Out-Null; Assert-Settings $f; Assert-Idempotent $f
    Invoke-Remove $f | Out-Null; Assert-Restored $f

    Write-Host 'test: self-closing sections'
    $f = New-Fixture 'selfclose' "<?xml version=`"1.0`"?>`n<settings>`n  <servers/>`n  <mirrors />`n</settings>"
    Invoke-Apply $f | Out-Null; Assert-Settings $f; Assert-Idempotent $f

    Write-Host 'test: existing settings without <servers>/<mirrors> - both created, exact restore'
    $f = New-Fixture 'nosections' "<?xml version=`"1.0`"?>`n<settings>`n  <localRepository>/opt/m2repo</localRepository>`n</settings>"
    $o = Invoke-Apply $f -DryRun; Assert ($o -match 'CREATE <servers>' -and $o -match 'CREATE <mirrors>') "dry-run: $o"
    Invoke-Apply $f | Out-Null; Assert-Settings $f; Assert-Idempotent $f
    Invoke-Remove $f | Out-Null; Assert-Restored $f

    Write-Host 'test: single-line file - unsupported layout left untouched with a warning'
    $f = New-Fixture 'oneline' '<settings><servers><server><id>corp</id></server></servers></settings>'
    $before = Get-Sha $f; $script:EndorWarned = $false
    Invoke-Apply $f 3>$null | Out-Null
    Assert ($script:EndorWarned -and (Get-Sha $f) -eq $before) 'one-line file modified or no warning'

    Write-Host 'test: malformed file (no </settings>) is left untouched with a warning'
    $f = New-Fixture 'bad' "<?xml version=`"1.0`"?>`n<settings>`n  <servers>"
    $before = Get-Sha $f; $script:EndorWarned = $false
    Invoke-Apply $f 3>$null | Out-Null
    Assert ($script:EndorWarned -and (Get-Sha $f) -eq $before) 'malformed file modified or no warning'

    Write-Host 'test: generator emits endor-maven.ps1 with both entries'
    $env:ENDOR_NAMESPACE = 'ci-smoke'; $env:ENDOR_API_KEY_ID = 'ci-smoke-key-id'; $env:ENDOR_API_SECRET = 'ci-smoke-secret'
    & (Join-Path $PfDir 'powershell/generate.ps1') *> $null
    foreach ($s in 'endor-maven.ps1', 'endor-all.ps1') {
        $text = Get-Content (Join-Path $PfDir "powershell/out/ci-smoke/$s") -Raw
        Assert ($text.Contains($MirrorUrl) -and $text.Contains('$MAVEN_SERVER_BLOCK = @') -and
            $text.Contains('Invoke-UpsertMavenSettings') -and -not $text.Contains('{{MAVEN_REGISTRY_URL}}')) "$s not wired"
        $tokens = $null; $errors = $null
        [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors) | Out-Null
        Assert ($errors.Count -eq 0) "$s does not parse"
    }

    Write-Host 'ok: maven tests passed'
} finally {
    Remove-Item -Recurse -Force $TempDir -ErrorAction SilentlyContinue
}
