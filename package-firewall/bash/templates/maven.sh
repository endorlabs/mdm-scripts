# templates/maven.sh
# Java / Maven ecosystem

# Config file written to the console user's Maven user-settings:
#     ~/.m2/settings.xml

# Entries are defined in shared/blocks/mavensettings_{server,mirror}.txt.
# {{MAVEN_REGISTRY_URL}} is substituted at generation time. Credentials are NOT
# baked in -- settings.xml references env vars, which Maven expands at runtime
# from the values provided by env.sh.
#
# Maven rejects a settings.xml with two <servers> or <mirrors> sections, so the
# entries are merged into the user's existing sections -- see upsert_maven_settings.

echo ""
echo "[endor-maven] ── Maven ────────────────────────────────────────────────────────"

MAVEN_SETTINGS="$USER_HOME/.m2/settings.xml"

# warn if the admin already defines a mirror outside an Endor block -- ours are
# placed first (mirrorOf * and central), but a mirror naming any other
# repository id exactly still wins for that repository.
warn_if_xml_key_conflict \
    "$MAVEN_SETTINGS" \
    "<mirror>" \
    "existing <mirror> (Maven)"

# A hand-copied endor-firewall entry outside our blocks would duplicate ours.
warn_if_xml_key_conflict \
    "$MAVEN_SETTINGS" \
    "<id>endor-firewall</id>" \
    "endor-firewall entry outside the managed block (Maven) -- delete it"

upsert_maven_settings \
    "$MAVEN_SETTINGS" \
    "$MAVEN_SERVER_BLOCK" \
    "$MAVEN_MIRROR_BLOCK" \
    "$CONSOLE_USER" \
    "$USER_GROUP"

echo "[endor-maven] settings.xml     -> $MAVEN_SETTINGS"
echo "[endor-maven]    covers: maven (all versions), and Gradle when it reads ~/.m2"
echo "[endor-maven]    mirror: {{MAVEN_REGISTRY_URL}} (mirrorOf=*)"
echo "[endor-maven]    NOTE: credentials come from env vars (ENDOR_ATTR_USER/API_SECRET) via env.sh"
echo "[endor-maven] ✓ Maven done"