# Endor Package Firewall — MDM Script Generator (Windows / PowerShell)

Generates self-contained PowerShell scripts for IT admins to push via MDM (Intune or any generic MDM tool). Once deployed, scripts configure developer machines to route package installations through the Endor Package Firewall — without overwriting existing custom configuration.

---

## Directory layout

```
powershell/
├── generate.ps1
├── lib/
│   └── common.ps1
├── templates/
│   ├── script-header.ps1    ← generated script preamble (user detection, arg parsing)
│   ├── envvars.ps1          ← orchestration: writes persistent env vars to HKCU registry
│   ├── js.ps1               ← orchestration: npm / yarn config file writes
│   ├── python.ps1           ← orchestration: pip / uv config file writes
│   ├── go.ps1               ← orchestration: go env file write
│   ├── maven.ps1            ← orchestration: .m2\settings.xml write (XML-aware)
│   ├── vscode.ps1           ← VS Code product.json patch + scheduled remediation
│   └── remove.ps1           ← orchestration: sentinel block + registry env var removal
└── out/                     ← generated scripts (gitignore this)
    └── <namespace>/
        ├── endor-js.ps1
        ├── endor-python.ps1
        ├── endor-go.ps1
        ├── endor-maven.ps1
        ├── endor-vscode.ps1
        ├── endor-all.ps1
        └── endor-remove.ps1

../shared/blocks/            ← edit these to customise what gets written to config files
├── npmrc.txt                ← %USERPROFILE%\.npmrc content
├── yarnrc_classic.txt       ← %USERPROFILE%\.yarnrc (yarn 1.x) content
├── yarnrc.txt               ← %USERPROFILE%\.yarnrc.yml (yarn 2+) content
├── pipconf.txt              ← %APPDATA%\pip\pip.ini content
├── uvtoml.txt               ← %APPDATA%\uv\uv.toml content
├── goenv.txt                ← go env file content  (path resolved via `go env GOENV`)
├── mavensettings_server.txt ← %USERPROFILE%\.m2\settings.xml <server> entry  (merged into <servers>)
└── mavensettings_mirror.txt ← %USERPROFILE%\.m2\settings.xml <mirror> entry  (merged into <mirrors>)
```

---

## Step 1 — Generate the MDM scripts

Requires PowerShell Core (`pwsh`). Run from macOS, Linux, or Windows.

Pass credentials as environment variables:

```powershell
$env:ENDOR_NAMESPACE  = 'my-team'
$env:ENDOR_API_KEY_ID = 'your-key-id'
$env:ENDOR_API_SECRET = 'your-key-secret'
./generate.ps1
```

Or with a `.env` file (add `.env` to `.gitignore`):

```
# .env
ENDOR_NAMESPACE=my-team
ENDOR_API_KEY_ID=your-key-id
ENDOR_API_SECRET=your-key-secret
```

```powershell
Get-Content .env | Where-Object { $_ -match '^\s*[^#\s]' } | ForEach-Object {
    $k, $v = $_ -split '=', 2
    [System.Environment]::SetEnvironmentVariable($k.Trim(), $v.Trim())
}
./generate.ps1
```

`ENDOR_FQDN` is optional and defaults to the US host. EU tenants must set it:

| Tenant | Base URL |
|---|---|
| US (default) | `https://factory.endorlabs.com` |
| EU | `https://factory.eu.endorlabs.com` |

```powershell
$env:ENDOR_FQDN       = 'https://factory.eu.endorlabs.com'
$env:ENDOR_NAMESPACE  = 'my-team'
$env:ENDOR_API_KEY_ID = 'your-key-id'
$env:ENDOR_API_SECRET = 'your-key-secret'
./generate.ps1
```

The value must be lowercase `https://` followed by a host of letters, digits, dots and hyphens, optionally followed by `:` and a numeric port — for example `https://factory.eu.endorlabs.com` or `https://factory.eu.endorlabs.com:8443`. Trailing `/` characters are stripped first, so `https://factory.eu.endorlabs.com/` and `https://factory.eu.endorlabs.com///` are both accepted.

Everything else makes `generate.ps1` exit non-zero rather than emit registry URLs that fail on the developer machine or inject the value into the generated scripts: a path, query string, fragment, userinfo, whitespace, a shell metacharacter or any other character outside that set; a missing or uppercased scheme; and `http://`. Plaintext `http://` is rejected rather than downgraded — both hosted base URLs are https, and the generated configuration sends Basic Auth credentials on every request.

`ENDOR_NAMESPACE` is checked separately, against a different rule: letters, digits, dots, hyphens and underscores — underscore is allowed here, and there is no scheme or port. Empty, `.` and `..` are rejected outright, because they would collapse the `out/<namespace>/` path. Names that merely look unusual, such as `.hidden` or `-rf`, are accepted: they stay inside `out/` and contain no character that could alter the generated scripts. Windows adds one wrinkle: Win32 path canonicalization strips trailing dots from the final path segment, so a name ending in a dot loses it — `my-team.` writes to `out/my-team`, and an all-dots name such as `...` collapses entirely, writing the scripts straight into `out/` rather than `out/.../`.

Re-running `generate.ps1` overwrites the same `out/<namespace>/` directory.

---

## Step 2 — Upload to your MDM tool

Each script in `out/<namespace>/` is **fully self-contained** — no external files or dependencies needed at runtime.

### Which script to upload

| Script | Use when |
|---|---|
| `endor-js.ps1` | Team uses JavaScript (npm, pnpm, yarn, bun) only |
| `endor-python.ps1` | Team uses Python (pip, uv, poetry) only |
| `endor-go.ps1` | Team uses Go only |
| `endor-maven.ps1` | Team uses Java / Maven only |
| `endor-vscode.ps1` | Team uses Microsoft VS Code Stable extensions |
| `endor-all.ps1` | Team uses multiple ecosystems — single-script deploy |



Upload the script file. Ensure it runs as **SYSTEM** — the script detects the logged-in console user internally via `explorer.exe` and writes config files to the correct user profile.

---

## How credentials are stored

All scripts share a common credential architecture:

**Registry** — persistent user-level environment variables written to `HKCU:\Environment`:

```
ENDOR_API_KEY_ID                          = <key-id>
ENDOR_API_SECRET                          = <secret>
ENDOR_AUTH_B64                            = <base64(key-id:secret)>
ENDOR_NPM_REGISTRY_URL                    = https://factory.endorlabs.com/v1/namespaces/my-team/firewall/npm/
ENDOR_PYPI_URL                            = https://<key-id>:<secret>@factory.endorlabs.com/v1/namespaces/my-team/firewall/pypi/simple/
POETRY_HTTP_BASIC_ENDOR_FIREWALL_USERNAME = <key-id>
POETRY_HTTP_BASIC_ENDOR_FIREWALL_PASSWORD = <secret>
```

Config files reference these as `${ENDOR_...}` env var placeholders — the tools expand them at runtime from the process environment.

**Windows advantage over macOS:** `HKCU:\Environment` variables are inherited by every process the user starts — including Makefiles, git hooks, IDE terminals, and scheduled tasks. No shell profile sourcing required. This natively covers the non-interactive context gap.

**Credential rotation**: redeploy the MDM script with new credentials. `HKCU:\Environment` and `pip.ini` (which contains literal credentials) are both updated in place.

---

## What the scripts do

### `endor-js.ps1`

Writes registry env vars and an Endor-managed block to:

| File | Covers | Credentials |
|---|---|---|
| `%USERPROFILE%\.npmrc` | npm (all), pnpm (8–11.x), yarn classic (1.x), bun | `${ENDOR_AUTH_B64}` env var ref |
| `%USERPROFILE%\.yarnrc.yml` | yarn 2+ / berry (v3.1+) | `${ENDOR_API_KEY_ID}:${ENDOR_API_SECRET}` env var refs |

### `endor-go.ps1`

Writes `ENDOR_GO_PROXY_URL` to `HKCU:\Environment` and an Endor-managed block to:

| File | Covers | Credentials |
|---|---|---|
| Go env file (path from `go env GOENV`) | go modules (all versions) | Literal — baked into `GOPROXY` URL at generation time |

Key behaviour:
- **Path detection**: the script runs `go env GOENV` (with the user's `APPDATA`) to find the correct path — Windows default is `%APPDATA%\go\env`. Falls back to this default if `go` is not installed.
- **GOPROXY** is set to `https://<key>:<secret>@factory.endorlabs.com/.../firewall/go/,direct` — the `,direct` suffix falls back to the upstream module proxy if a module is not blocked
- Credentials are baked in at generation time because Go env files do not support env var expansion
- The go env file is read by all `go` commands regardless of shell or terminal — covers IDE terminals, Makefiles, git hooks, and non-interactive scripts
- The go env file takes lower precedence than the `GOPROXY` process env var, so project-level overrides (`go env -w` in a workspace) remain possible
- Sentinel comment lines (`# ...`) are silently skipped by `go env` parsing

---

### `endor-python.ps1`

Writes registry env vars and an Endor-managed block to:

| File | Covers | Credentials |
|---|---|---|
| `%APPDATA%\pip\pip.ini` | pip | Literal — pip cannot expand env vars |
| `%APPDATA%\uv\uv.toml` | uv | `${ENDOR_PYPI_URL}` env var ref |

Poetry credentials (`POETRY_HTTP_BASIC_ENDOR_FIREWALL_*`) are written to the registry — no separate config file needed.

> For poetry, developers still need to add the source to `pyproject.toml` (URL only, no credentials):
> ```toml
> [[tool.poetry.source]]
> name     = "endor-firewall"
> url      = "https://factory.endorlabs.com/v1/namespaces/my-team/firewall/pypi/simple/"
> priority = "primary"
> ```

---

### `endor-maven.ps1`

Writes an Endor-managed block to:

| File | Covers | Credentials |
|---|---|---|
| `%USERPROFILE%\.m2\settings.xml` | Maven (all versions); Gradle when it reads `~/.m2` | `${env.ENDOR_API_KEY_ID}` / `${env.ENDOR_API_SECRET}` env var refs |

Key behaviour:
- **XML-aware writer**: `endor-maven.ps1` uses `Invoke-UpsertMavenSettings` (same behaviour as the bash `upsert_maven_settings`); the generic `Invoke-UpsertBlock` would append after `</settings>` and corrupt the file. Re-runs replace only the Endor entries (idempotent); everything else is preserved.
- **Merged, never duplicated**: Maven refuses to load a `settings.xml` that repeats a section (`Duplicated tag: 'servers'`), so the Endor `<server>` and `<mirror>` are inserted **inside** the user's existing `<servers>` / `<mirrors>` sections, each wrapped in XML-comment markers. A missing section is created before `</settings>` (markers around the whole section); a self-closing `<servers/>` is expanded. Commented-out sections — Maven's stock `settings.xml` is full of them — are ignored.
- **Mirror precedence**: the Endor mirror is the **first** child of `<mirrors>`, because Maven uses the first wildcard mirror that matches. A user mirror whose `<mirrorOf>` names a repository id exactly still wins for that repository, so an existing `<mirror>` triggers a warning.
- **Upgrade**: the old layout (one Endor block that carried its own `<servers>`/`<mirrors>`, which broke files that already had those sections) is stripped and replaced on the next run.
- **Fresh machine**: if `settings.xml` does not exist, a minimal schema-referenced file is created and the sections are added to it.
- **Malformed or unsupported layout** (no `</settings>`, or `<servers>` / `<mirrors>` / `</settings>` sharing a line with other markup, e.g. a one-line file): left untouched with a warning.
- **`<mirror>` with `<mirrorOf>*</mirrorOf>`** routes every repository request through the firewall — the Maven equivalent of npm's `registry=`.
- **No baked credentials**: Maven expands `${env.*}` from the process environment. `ENDOR_API_KEY_ID` / `ENDOR_API_SECRET` are already in `HKCU:\Environment`, and a matching `<server id="endor-firewall">` attaches them to the mirror.
- **Removal**: `endor-remove.ps1` strips only the Endor blocks, restoring the file as it was; if only an empty `<settings>` scaffold is left, it is deleted.

---

### `endor-vscode.ps1`

Patches Microsoft VS Code Stable's installation-level `product.json`. It sets
`extensionsGallery.serviceUrl` to:

```
https://factory.endorlabs.com/v1/namespaces/<namespace>/firewall/vscode/_ak/<base64url-token>
```

The token is the unpadded Base64 URL encoding of
`ENDOR_API_KEY_ID:ENDOR_API_SECRET`. The structural JSON edit preserves
unrelated product and gallery fields and removes
`extensionsGallery.extensionUrlTemplate` entirely to disable VS Code's direct
upstream fallback.

The script:

- Finds system installs in Program Files, User Installer copies under
  `C:\Users\<user>\AppData\Local\Programs\Microsoft VS Code`, and current
  ten-character versioned resource directories.
- Installs the **Endor VS Code Extension Firewall** scheduled task as SYSTEM.
  Its `FileSystemWatcher` responds to updater replacements and rescans every
  minute to recover missed events and discover later installs.
- Modifies only `serviceUrl` and `extensionUrlTemplate`, preserving all other
  current `product.json` values during updates and credential rotation.

Run through Intune as SYSTEM. Restart VS Code after initial deployment if it is
open. Supported scope is Microsoft VS Code Stable native installs only;
Insiders, VSCodium/Code OSS, Store/packaged variants, and arbitrary portable
locations are excluded.

---

## Customising

To change what gets written to a config file on target machines, edit the relevant file in `../shared/blocks/` directly:

| File | Written to |
|---|---|
| `../shared/blocks/npmrc.txt` | `%USERPROFILE%\.npmrc` |
| `../shared/blocks/yarnrc_classic.txt` | `%USERPROFILE%\.yarnrc` (yarn 1.x) |
| `../shared/blocks/yarnrc.txt` | `%USERPROFILE%\.yarnrc.yml` (yarn 2+) |
| `../shared/blocks/pipconf.txt` | `%APPDATA%\pip\pip.ini` |
| `../shared/blocks/uvtoml.txt` | `%APPDATA%\uv\uv.toml` |
| `../shared/blocks/goenv.txt` | `%APPDATA%\go\env` |
| `../shared/blocks/mavensettings_server.txt` | `%USERPROFILE%\.m2\settings.xml` `<server>` entry |
| `../shared/blocks/mavensettings_mirror.txt` | `%USERPROFILE%\.m2\settings.xml` `<mirror>` entry |

To change orchestration logic (which files get written, in what order), edit the relevant `templates/*.ps1` file directly.

Both support the same placeholder syntax as the macOS version:

| Syntax | When resolved | Use for |
|---|---|---|
| `{{PLACEHOLDER}}` | Generation time by `generate.ps1` | Values baked into the config file (e.g. registry host) |
| `${ENDOR_VAR}` | Runtime by the tool reading the config file | Credential values — resolved from registry env vars |

Available placeholders: `{{API_KEY_ID}}`, `{{API_SECRET}}`, `{{NPM_REGISTRY_URL}}`, `{{NPM_REGISTRY_HOST}}`, `{{NPM_AUTH_B64}}`, `{{PYPI_URL}}`, `{{PIP_INDEX_URL}}`, `{{TRUSTED_HOST}}`, `{{GO_PROXY_URL}}`, `{{MAVEN_REGISTRY_URL}}`, `{{VSCODE_SERVICE_URL}}`, `{{NAMESPACE}}`, `{{FQDN}}`

---

## Preserving existing configuration

Scripts use the same **sentinel block** pattern as the macOS version:

```ini
; existing admin config — never touched
legacy-peer-deps=true

# ===== BEGIN ENDOR PACKAGE FIREWALL (managed — do not edit) =====
registry=${ENDOR_NPM_REGISTRY_URL}
always-auth=true
//factory.endorlabs.com/v1/namespaces/my-team/firewall/npm/:_auth=${ENDOR_AUTH_B64}
# ===== END ENDOR PACKAGE FIREWALL =====
```

| Scenario | Behaviour |
|---|---|
| Fresh machine | File created with Endor block only |
| Existing file, no Endor block | Block appended; existing content preserved |
| Re-run / MDM check-in | Only the Endor block is replaced; rest untouched |
| Admin edits outside the block | Preserved forever |
| Admin edits inside the block | Overwritten on next MDM push — block is Endor-managed |
| Conflicting key outside block | Warning emitted to MDM log; admin resolves manually |

---

## Dry run

All generated scripts accept `-DryRun` to preview changes without writing anything:

```powershell
.\endor-all.ps1 -DryRun
```

Useful for validating what the script will do before deploying to devices.

---

## Removing the configuration

Deploy `endor-remove.ps1` to strip all Endor configuration from a machine. It:

- Removes the sentinel block from `.npmrc`, `.yarnrc.yml`, `pip.ini`, `uv.toml`, the go env file, and `.m2\settings.xml`
- Deletes all `ENDOR_*` and `POETRY_HTTP_BASIC_ENDOR_FIREWALL_*` keys from `HKCU:\Environment`
- Stops and removes the VS Code scheduled task, then restores the stable defaults for the two managed gallery properties
- Deletes config files that are empty after block removal

```powershell
.\endor-remove.ps1 -DryRun   # preview first
.\endor-remove.ps1            # apply
```

---

## Security notes

| Item | Note |
|---|---|
| `HKCU:\Environment` | Contains credentials as plain REG_SZ strings. Access is restricted to the owning user by default Windows ACLs. |
| `pip.ini` | Contains credentials in the `index-url`. File is ACL-restricted to owner. Credentials may appear in pip debug logs (`pip install -v`). pip cannot use env var references. |
| `.npmrc`, `.yarnrc.yml`, `uv.toml` | Contain `${VAR}` references only — no credentials baked in. |
| `.m2\settings.xml` | Contains `${env.*}` references only — no credentials baked in. ACL-restricted to owner. |
| VS Code `product.json` | Contains the authenticated `_ak/<token>` gallery URL and is readable by local users because VS Code must consume it. |
| `%ProgramData%\Endor Labs\vscode-firewall` | ACL-restricted to SYSTEM and Administrators; contains the remediation worker. |
| API secret in MDM | Generated scripts contain the API key and secret in plaintext (used to write registry env vars). Restrict access to the Intune policy and the generated `out/` directory. |
| `out/` directory | Add to `.gitignore`. Do not commit generated scripts to source control. |
