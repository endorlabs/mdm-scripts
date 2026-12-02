# templates/maven.ps1
# Java / Maven ecosystem
#
# Config file written to the console user's Maven user-settings:
#   %USERPROFILE%\.m2\settings.xml
#
# Entries are defined in shared/blocks/mavensettings_{server,mirror}.txt.
# {{MAVEN_REGISTRY_URL}} is substituted at generation time. Credentials are NOT
# baked in -- settings.xml references ${env.ENDOR_ATTR_USER} / ${env.ENDOR_API_SECRET},
# which Maven expands at runtime from the env vars already set in HKCU:\Environment.
#
# Maven rejects a settings.xml with two <servers> or <mirrors> sections, so the
# entries are merged into the user's existing sections -- see Invoke-UpsertMavenSettings.

Write-Host '[endor-maven] -- Maven ----------------------------------------------------'

$mavenSettings = Join-Path $UserHome '.m2\settings.xml'

# Warn if the admin already defines a mirror outside an Endor block -- ours are
# placed first (mirrorOf * and central), but a mirror naming any other
# repository id exactly still wins for that repository.
Test-XmlKeyConflict `
    -FilePath $mavenSettings `
    -Pattern  '<mirror>' `
    -Label    'existing <mirror> (Maven)'

# A hand-copied endor-firewall entry outside our blocks would duplicate ours.
Test-XmlKeyConflict `
    -FilePath $mavenSettings `
    -Pattern  '<id>endor-firewall</id>' `
    -Label    'endor-firewall entry outside the managed block (Maven) -- delete it'

Invoke-UpsertMavenSettings `
    -FilePath $mavenSettings `
    -Server   $MAVEN_SERVER_BLOCK `
    -Mirror   $MAVEN_MIRROR_BLOCK `
    -Username $ConsoleUser `
    -DryRun:$DryRun

Write-Host "[endor-maven] settings.xml  -> $mavenSettings"
Write-Host '[endor-maven]   covers: maven (all versions), and Gradle when it reads ~/.m2'
Write-Host '[endor-maven]   mirror: {{MAVEN_REGISTRY_URL}} (mirrorOf=*)'
Write-Host '[endor-maven]   NOTE: credentials come from env vars (ENDOR_ATTR_USER/API_SECRET).'
Write-Host '[endor-maven] [done] Maven done'
