"""Asserts a Maven settings.xml is loadable and routes through the firewall.

Usage: check-maven-settings.py <settings.xml> <mirror-url> [extra-server-id ...]
Maven fails on a repeated top-level section ("Duplicated tag"), so each may
appear at most once; endor-firewall must be the FIRST mirror (Maven picks the
first wildcard match) and must have exactly one <server>.
"""
import sys
import xml.etree.ElementTree as ET

path, url, *extra_servers = sys.argv[1:]
root = ET.parse(path).getroot()
ns = root.tag[: root.tag.index("}") + 1] if root.tag.startswith("{") else ""
tags = [child.tag for child in root]
dupes = {t for t in tags if tags.count(t) > 1}
assert not dupes, f"duplicated sections: {sorted(dupes)}"

server_ids = [s.findtext(f"{ns}id") for s in root.iterfind(f"{ns}servers/{ns}server")]
assert server_ids.count("endor-firewall") == 1, f"server ids: {server_ids}"
for sid in extra_servers:
    assert sid in server_ids, f"lost server {sid!r}: {server_ids}"

mirrors = list(root.iterfind(f"{ns}mirrors/{ns}mirror"))
assert mirrors and mirrors[0].findtext(f"{ns}id") == "endor-firewall", "endor-firewall is not the first mirror"
assert mirrors[0].findtext(f"{ns}url") == url, "mirror url mismatch"
assert mirrors[0].findtext(f"{ns}mirrorOf") == "*", "mirrorOf is not *"
