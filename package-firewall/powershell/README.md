# Endor Package Firewall — MDM Script Generator (Windows / PowerShell)

Generates self-contained PowerShell scripts for IT admins to push via MDM (Intune or any generic MDM tool). Once deployed, scripts configure developer machines to route package installations through the Endor Package Firewall — without overwriting existing custom configuration.

---

## Directory layout

```
powershell/
├── generate.ps1
├── lib/
│   ├── attribution.ps1      ← the user attribution label; VS Code's worker carries it too
│   └── common.ps1
├── templates/
│   ├── script-header.ps1    ← generated script preamble (user detection, arg parsing)
│   ├── envvars.ps1          ← orchestration: writes persistent env vars to HKCU registry
│   ├── js.ps1               ← orchestration: npm / yarn config file writes
│   ├── python.ps1           ← orchestration: pip / uv config file writes
│   ├── go.ps1               ← orchestration: go env file write
│   ├── maven.ps1            ← orchestration: .m2\settings.xml write (XML-aware)
│   ├── nuget.ps1            ← orchestration: %APPDATA%\NuGet\NuGet.Config write (section-aware XML)
│   ├── ruby.ps1             ← orchestration: .bundle\config (Bundler mirror) and .gemrc (gem source) writes
│   ├── cargo.ps1            ← orchestration: .cargo\config.toml write (warns on a table it would repeat)
│   ├── vscode.ps1           ← VS Code: product.json patch + scheduled remediation, HKLM policy
│   └── remove.ps1           ← orchestration: sentinel block + registry env var removal
└── out/                     ← generated scripts (gitignore this)
    └── <namespace>/
        ├── endor-js.ps1
        ├── endor-python.ps1
        ├── endor-go.ps1
        ├── endor-maven.ps1
        ├── endor-nuget.ps1
        ├── endor-ruby.ps1
        ├── endor-cargo.ps1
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
├── mavensettings_mirror.txt ← %USERPROFILE%\.m2\settings.xml <mirror> entry  (merged into <mirrors>)
├── bundleconfig.txt         ← .bundle\config keys  (Bundler mirror)
├── gemrc.txt                ← .gemrc :sources: block  (gem)
├── cargoconfig.txt          ← .cargo\config.toml [registries.endor], [source.crates-io] and [registry] tables  (Cargo)
├── nugetconfig_sources.txt        ← NuGet.Config <packageSources> items  (clear + Endor source)
├── nugetconfig_credentials.txt    ← NuGet.Config <packageSourceCredentials> item
└── nugetconfig_sourcemapping.txt  ← NuGet.Config <packageSourceMapping> items  (only when the section exists)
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

`ENDOR_VSCODE_ENABLE_PATCH` and `ENDOR_VSCODE_ENABLE_POLICY` choose how `endor-vscode.ps1` and `endor-all.ps1` configure VS Code: patch `product.json`, set VS Code's `ExtensionGalleryServiceUrl` policy, or both. Both are off by default, so without them the scripts leave VS Code alone. Each takes `true`, `false`, `1` or `0`, in any case; any other value makes `generate.ps1` exit non-zero. `ENDOR_VSCODE_POLICY_AUTH` (`github` or `microsoft`) is optional and allowed only with the policy. It has no default: unset, the script sets no sign-in provider (and removes one it set before), so VS Code uses its own default. Read [the comparison](../README.md#vs-code) and [`endor-vscode.ps1`](#endor-vscodeps1) before enabling either. **The policy turns the Extensions Marketplace off for anyone who isn't signed in with an eligible account.**

```powershell
$env:ENDOR_VSCODE_ENABLE_PATCH  = 'true'       # patch product.json, with a SYSTEM scheduled task
$env:ENDOR_VSCODE_ENABLE_POLICY = 'true'       # set the ExtensionGalleryServiceUrl policy in HKLM
$env:ENDOR_VSCODE_POLICY_AUTH   = 'microsoft'  # optional, with the policy: sign in with Entra ID
```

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
| `endor-nuget.ps1` | Team uses .NET / NuGet only |
| `endor-ruby.ps1` | Team uses Ruby (Bundler, gem) only |
| `endor-cargo.ps1` | Team uses Rust (Cargo) only |
| `endor-vscode.ps1` | Team uses Microsoft VS Code Stable extensions |
| `endor-all.ps1` | Team uses multiple ecosystems — single-script deploy |
| `endor-vscode-disable-patch.ps1`, `endor-vscode-disable-policy.ps1` | Turning off one VS Code method, for example when switching to the other. They run as SYSTEM and need no signed-in user |



Upload the script file. Ensure it runs as **SYSTEM** — the script detects the logged-in console user internally via `explorer.exe` and writes config files to the correct user profile. Windows setup's account (`defaultuser0`, during OOBE and Autopilot) doesn't count as a user, so a script that runs before anyone has signed in exits 1 without changing anything; run it again once the user has.

Intune runs platform scripts in 32-bit PowerShell unless "Run script in 64 bit PowerShell Host" is set to Yes. The scripts work either way: `endor-vscode.ps1` finds the 64-bit VS Code install through `ProgramW6432` as well as `ProgramFiles`.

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
BUNDLE_FACTORY__ENDORLABS__COM            = <attributed-user>:<secret>   (percent-encoded; Bundler reads any BUNDLE_* variable as a setting)
CARGO_REGISTRIES_ENDOR_TOKEN              = Basic <ENDOR_AUTH_B64>   (Cargo sends it as the Authorization header to the endor registry)
```

Config files reference these as `${ENDOR_...}` env var placeholders — the tools expand them at runtime from the process environment.

**Windows advantage over macOS:** `HKCU:\Environment` variables are inherited by every process the user starts — including Makefiles, git hooks, IDE terminals, and scheduled tasks. No shell profile sourcing required. This natively covers the non-interactive context gap.

**When the values take effect:** Windows hands each process a copy of the environment when it starts, so anything already running — an open terminal, VS Code, an IDE — keeps the old values until it is restarted. After writing the registry the script broadcasts `WM_SETTINGCHANGE`, so Explorer reloads its environment and apps launched afterwards from the Start menu or taskbar see the new values. That broadcast cannot cross sessions: when the script runs as SYSTEM (the Intune default) the values apply at the developer's **next sign-in**. To make them live immediately, run the script in the user's context instead (Intune: *Run this script using the logged on credentials* = Yes). A new tab inside an already-open terminal host inherits the host's environment unless the host reloads it itself (Windows Terminal 1.18+ does, the VS Code integrated terminal does not). Until the new values are loaded, tools send the old credentials and get a `401`/`403` from the firewall — never a silent bypass.

**Credential rotation**: redeploy the MDM script with new credentials. `HKCU:\Environment` and `pip.ini` (which contains literal credentials) are both updated in place. The same take-effect rules apply: open windows keep the old key until restarted, SYSTEM deployments switch at the next sign-in.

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

### `endor-nuget.ps1`

Writes registry env vars and Endor-managed blocks to:

| File | Covers | Credentials |
|---|---|---|
| `%APPDATA%\NuGet\NuGet.Config` | dotnet CLI, NuGet CLI, Visual Studio, Rider — every tool that reads the user-level NuGet config | `%ENDOR_ATTR_USER%` / `%ENDOR_API_SECRET%` env var refs |

The block content and behaviour are identical to the macOS version (see [`bash/README.md`](../bash/README.md#endor-nugetsh)): `<clear />` supersedes every other source, the block is merged *into* the existing section, a pre-existing user `<clear />` is disabled reversibly, `<packageSourceMapping>` gets a `*` → `endor-firewall` block only when the section already exists, and a non-nuget.org source outside the block warns and exits 1.

Windows-specific notes:
- **Credentials come from `HKCU:\Environment`**, which every user process inherits — Visual Studio and Rider launched from the Start menu included. The macOS gap for IDEs launched outside a shell does not exist here.
- **`ClearTextPassword` is still used**, not NuGet's encrypted `Password`. Encryption is DPAPI-bound to the user who wrote it; a script running as SYSTEM would produce a value the developer cannot decrypt. The `%VAR%` reference keeps the secret out of the file anyway.
- **Removal** strips only the Endor blocks, restores a disabled user `<clear />`, keeps every section and never deletes the file. If `<packageSources>` ends up with no item, the dotnet default `nuget.org` entry is put back; nuget.org is never added next to a surviving private feed.
- **Limits**: a repo-level `nuget.config` overrides the user file for that repo (commit the firewall as the only source there too — snippet in the bash README); `dotnet nuget add source` appends after our block, so a developer-added source is live until the next MDM run.

---

### `endor-ruby.ps1`

Writes the `HKCU:\Environment` variables and Endor-managed blocks to:

| File | Covers | Credentials |
|---|---|---|
| `%USERPROFILE%\.bundle\config` | Bundler (`bundle install` / `add` / `update` / `lock`) under every Ruby on the machine (RubyInstaller, uru, …) | `BUNDLE_FACTORY__ENDORLABS__COM` in `HKCU:\Environment` — Bundler reads any `BUNDLE_*` variable as a setting and applies it to every request to that host |
| `%USERPROFILE%\.gemrc` | `gem install` / `update` / `fetch` under every Ruby (RubyGems ≥ 3.2 reads `%USERPROFILE%\.config\gem\gemrc` only when `.gemrc` is absent, so `.gemrc` is always the file written) | Literal, percent-encoded `user:password` in the source URL — gemrc cannot expand env vars and RubyGems has no other credential channel for downloads |

The block content and behaviour are identical to the macOS version (see [`bash/README.md`](../bash/README.md#endor-rubysh)): the firewall is Bundler's *mirror* for rubygems.org, so Gemfiles and `Gemfile.lock` stay untouched and private `source "…" do` blocks are not redirected; stale Endor lines left by a `bundle config set --global` rewrite are replaced on re-run; a user `fallback_timeout` for rubygems.org is pinned to `0`; a pre-existing rubygems.org mirror or `mirror.all` warns and exits 1. For `gem`, the user's `:sources:` is replaced by the firewall (every source would otherwise be queried), the pre-install file is backed up verbatim to `.gemrc.endor-bak` and restored on removal, a `.gemrc` built from an XDG-only setup or created from scratch is deleted on removal, a disabled private gem server warns and exits 1, and `gem:` / `install:` defaults carrying `--source` / `-s` / `--clear-sources` in the user file, the XDG file or any Ruby's system-wide gemrc (`gem env` → SYSTEM CONFIGURATION DIRECTORY, incl. RubyInstaller's `<drive>:\RubyXX-x64`) warn and exit 1.

Windows differences:
- **The Bundler credential reaches IDEs.** It is an `HKCU` env var like the others, so Visual Studio Code, RubyMine and build scripts inherit it — the macOS "Dock / IDE gap" of `env.sh` does not exist here. The take-effect rules of the registry env vars apply (new processes only; next sign-in when deployed as SYSTEM).
- **No root copy of `.gemrc`.** An elevated PowerShell keeps the user's `USERPROFILE`, so there is no `sudo gem install` case; the macOS script's `/var/root/.gemrc` has no Windows equivalent.
- **Removal** deletes `BUNDLE_FACTORY__ENDORLABS__COM` from `HKCU:\Environment`, strips the Endor keys from `.bundle\config` (user keys kept) and restores or deletes `.gemrc`.
- **Limits** (same as macOS): a project `.bundle\config` with its own mirror, `BUNDLE_IGNORE_CONFIG`, `gem install -s URL …` / `--config-file` / `--norc` / `GEMRC`, `gem sources --add https://rubygems.org/` until the next MDM run, a `.gem` already in the gem cache, `git:` / `path:` sources.

---

### `endor-cargo.ps1`

Writes the `HKCU:\Environment` variables and Endor-managed blocks to:

| File | Covers | Credentials |
|---|---|---|
| `%USERPROFILE%\.cargo\config.toml` (the legacy `.cargo\config` when that file exists, because Cargo then reads it instead) | `cargo build` / `fetch` / `add` / `update` / `install` and every other command that resolves or downloads crates from crates.io, under every toolchain rustup manages | `CARGO_REGISTRIES_ENDOR_TOKEN` in `HKCU:\Environment`. Cargo sends its value as the `Authorization` header |

Needs Cargo 1.74 or newer, the first release that authenticates to a sparse registry.

The block content and behaviour are identical to the macOS version (see [`bash/README.md`](../bash/README.md#endor-cargosh)).
crates.io is *replaced* by the firewall's sparse registry, so `Cargo.toml` and `Cargo.lock` stay untouched.
`[registry] default = "crates-io"` keeps `cargo search` and `cargo publish` working.
A file that already sets `[registry]`, `[source.crates-io]` or `[registries.endor]` is left unchanged, with a warning and exit 1, because TOML allows a table once.

Windows differences:
- **The token reaches IDEs.**
  It is an `HKCU` env var like the others, so rust-analyzer in Visual Studio Code, RustRover and build scripts inherit it.
  The macOS "Dock / IDE gap" of `env.sh` does not exist here.
  The take-effect rules of the registry env vars apply (new processes only; next sign-in when deployed as SYSTEM).
- **Line endings.**
  The file is written with CRLF, which Cargo accepts.
- **Removal** deletes `CARGO_REGISTRIES_ENDOR_TOKEN` from `HKCU:\Environment` and strips the block from `.cargo\config.toml` and `.cargo\config`.
- **Limits** (same as macOS): a project `.cargo\config.toml`, `cargo --config …` and `CARGO_*` environment variables, a relocated `CARGO_HOME`, `git` / `path` dependencies and other registries, a crate already in the registry cache, Cargo older than 1.74 (every fetch fails with a 401), `cargo info <crate>` inside a project that depends on that crate.

---

### `endor-vscode.ps1`

Routes Microsoft VS Code Stable's extension gallery through the firewall, by the
methods `endor-vscode.ps1` was generated with (see [the comparison](../README.md#vs-code)):

- **The patch** (`ENDOR_VSCODE_ENABLE_PATCH=true`): edits `product.json`, and
  keeps it edited across VS Code updates.
- **The policy** (`ENDOR_VSCODE_ENABLE_POLICY=true`): sets VS Code's
  `ExtensionGalleryServiceUrl` policy.

With neither, the script prints a skip line and changes nothing. Either method
needs SYSTEM or an elevated administrator; otherwise the script warns and skips
VS Code. In Intune, set **Run script in 64-bit PowerShell host** to **Yes** if
you can; the script also works from the default 32-bit host.

#### User attribution

The credential carries the same label as the user's other ecosystems, so the
firewall's logs and notifications show who installed an extension. Every
generated script takes the label from one function in `lib/attribution.ps1`,
`Get-EndorAttrLabel`: `<user>@<machine>` for the logged-in user. `product.json`
and the policy are machine-wide, so they carry one label per machine, User
Installer copies in other profiles included:

- The scheduled task calls `Get-EndorAttrLabel` once a minute, so
  `product.json` takes the label within a minute of the user logging in. At
  enrollment, before anyone has, the URL carries none.
- With no one logged in, the task keeps the label it had last, in `attr-label`
  beside its state, so logging out changes nothing. Attribution assumes one user
  per machine: with several users signed in at once, VS Code carries the one
  whose session Windows lists first.
- The policy takes the label at `endor-vscode.ps1`'s runs, and keeps it beside
  its record. With the policy, run `endor-vscode.ps1` on a schedule, for example
  as an Intune remediation.
- To label users another way, by email or by looking the machine up, change
  only `Get-EndorAttrLabel` in `lib/attribution.ps1` before generating. Every
  script carries that file, and the worker that `endor-vscode.ps1` installs
  carries it alone, so anything the function calls must be in that file too.
  A label that needs no logged-in user attributes VS Code from enrollment on.
  No line of the file can start with `'@`, because the worker carries it inside
  a here-string.
- A policy you deliver yourself (Group Policy, ADMX or the Intune Settings
  Catalog) carries no label.
- Each method's kept label goes with its state when the method is turned off or
  removed.

#### The patch

Patches Microsoft VS Code Stable's installation-level `product.json`. It sets
`extensionsGallery.serviceUrl` to:

```
https://factory.endorlabs.com/v1/namespaces/<namespace>/firewall/vscode/_ak/<base64url-token>
```

The token is the unpadded Base64 URL encoding of `<username>:ENDOR_API_SECRET`,
where the username is the attributed username the package-manager scripts use,
or `ENDOR_API_KEY_ID` until someone has logged in (see
[User attribution](#user-attribution)). The structural JSON edit preserves
unrelated product and gallery fields and removes
`extensionsGallery.extensionUrlTemplate` entirely to disable VS Code's direct
upstream fallback.

The script:

- Finds system installs in Program Files, User Installer copies under
  `C:\Users\<user>\AppData\Local\Programs\Microsoft VS Code`, and current
  ten-character versioned resource directories.
- Installs the **Endor VS Code Extension Firewall** scheduled task as SYSTEM,
  at normal priority rather than Task Scheduler's below-normal default, so a
  busy machine doesn't hold it back during an update.
  It watches each install, and the folders new installs appear in, and
  patches a changed `product.json` within about a second. It also rescans
  every minute, as a backstop. It logs what it changes to
  `%ProgramData%\Endor Labs\vscode-firewall\worker.log` (rotated at 1 MiB).
- Modifies only `serviceUrl` and `extensionUrlTemplate`, preserving all other
  current `product.json` values during updates, credential rotation and a new
  user attribution. VS
  Code reads some of them, such as `target` and `win32VersionedUpdate`, to
  decide how to update itself.

How VS Code updates, and how the task keeps up:

- Each update installs a new `<commit>\resources\app\product.json`, in a
  folder named after the first ten characters of the new commit.
- A **system install** (Program Files) updates in the foreground: VS Code
  quits, Setup writes the new version, then starts VS Code again a few seconds
  later. The task patches the new `product.json` before that.
- A **user install** updates in the background while VS Code runs, then
  switches over when VS Code restarts. The new `product.json` is patched long
  before then.
- After an update, VS Code's updater deletes old version folders and anything
  else it doesn't recognise in the install folder. The scripts keep nothing of
  their own there, and the task's reads don't block those deletions.

Run through Intune as SYSTEM. Restart VS Code after initial deployment if it is
open. Supported scope is Microsoft VS Code Stable native installs only;
Insiders, VSCodium/Code OSS, Store/packaged variants, and arbitrary portable
locations are excluded.

#### The policy

> [!IMPORTANT]
> Once the policy is set, VS Code turns the Extensions Marketplace off until the
> user signs in with an eligible account. With VS Code's default sign-in
> provider (GitHub, as of VS Code 1.142), which applies when
> `ENDOR_VSCODE_POLICY_AUTH` is unset, or with `ENDOR_VSCODE_POLICY_AUTH=github`,
> that is a GitHub account with a Copilot Business or Enterprise seat, or a
> GitHub Enterprise account. With `ENDOR_VSCODE_POLICY_AUTH=microsoft`, it is a
> Microsoft Entra ID work or school account. It doesn't fall back to
> `product.json`. See [the comparison](../README.md#vs-code).

The script writes `ExtensionGalleryServiceUrl`, and `ExtensionGalleryAuthProvider`
when `ENDOR_VSCODE_POLICY_AUTH` is set, as `REG_SZ` values in
`HKLM\SOFTWARE\Policies\Microsoft\VSCode`. That is where the `VSCode.admx` that
ships with VS Code defines them. It writes the 64-bit registry view, whichever
PowerShell runs it. Other values under the key are kept. A URL that isn't Endor's,
or a sign-in provider the script didn't set, is left alone with a warning and
exit 1. A record in `%ProgramData%\Endor Labs\vscode-policy` (SYSTEM and
Administrators only) says whether the script created the key and which provider
it wrote, so removal takes only what Endor set. The record never holds the URL.

If you already manage VS Code with Group Policy, an ADMX-based Intune profile or
the Intune Settings Catalog, set the URL there instead: whichever writes last
wins, and Group Policy writes again at every refresh.

The script warns when an installed VS Code is too old for the policy: older than
1.99, or than 1.137 with `ENDOR_VSCODE_POLICY_AUTH`. With the patch enabled too,
an old VS Code is only a note for the first, because the patch covers it until
it's updated.

For defense in depth, block `marketplace.visualstudio.com/_apis` and
`www.vscode-unpkg.net` at your web gateway, so a session that isn't using the
firewall can't find or update extensions. This matters with the policy alone:
`code --install-extension` ignores the policy.

Don't block `*.gallery.vsassets.io` or `*.gallerycdn.vsassets.io`. The firewall
checks each extension download, then redirects VS Code to those hosts for the
file, and VS Code reads each extension's manifest and signature from
`*.gallerycdn.vsassets.io` directly. Blocking either breaks installs and updates
through the firewall. Because these hosts stay reachable, a `.vsix` downloaded
by hand can still be installed.

#### A method left by an earlier deployment

`endor-vscode.ps1` never removes a method it wasn't generated with: that would
turn the firewall off. If the patch (the scheduled task, the worker, or an Endor
URL in a `product.json`) or the policy (an Endor URL in the registry) is still in
place from an earlier deployment, the script leaves it, warns and exits 1. To
clear the warning, regenerate with that method's variable to keep it, or remove
it with `endor-vscode-disable-patch.ps1` or `endor-vscode-disable-policy.ps1`.
See [Switching methods](../README.md#switching-methods-and-turning-one-off) for
the order that keeps the firewall on.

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
| `../shared/blocks/nugetconfig_sources.txt` | `%APPDATA%\NuGet\NuGet.Config` → `<packageSources>` |
| `../shared/blocks/nugetconfig_credentials.txt` | `%APPDATA%\NuGet\NuGet.Config` → `<packageSourceCredentials>` |
| `../shared/blocks/nugetconfig_sourcemapping.txt` | `%APPDATA%\NuGet\NuGet.Config` → `<packageSourceMapping>` (only when the section exists) |
| `../shared/blocks/bundleconfig.txt` | `%USERPROFILE%\.bundle\config` |
| `../shared/blocks/gemrc.txt` | `%USERPROFILE%\.gemrc` |
| `../shared/blocks/cargoconfig.txt` | `%USERPROFILE%\.cargo\config.toml` → `[registries.endor]`, `[source.crates-io]` and `[registry]` |

To change orchestration logic (which files get written, in what order), edit the relevant `templates/*.ps1` file directly.

Both support the same placeholder syntax as the macOS version:

| Syntax | When resolved | Use for |
|---|---|---|
| `{{PLACEHOLDER}}` | Generation time by `generate.ps1` | Values baked into the config file (e.g. registry host) |
| `${ENDOR_VAR}` | Runtime by the tool reading the config file | Credential values — resolved from registry env vars |

Available placeholders: `{{API_KEY_ID}}`, `{{API_SECRET}}`, `{{NPM_REGISTRY_URL}}`, `{{NPM_REGISTRY_HOST}}`, `{{NPM_AUTH_B64}}`, `{{PYPI_URL}}`, `{{PIP_INDEX_URL}}`, `{{TRUSTED_HOST}}`, `{{GO_PROXY_URL}}`, `{{MAVEN_REGISTRY_URL}}`, `{{NUGET_SOURCE_URL}}`, `{{CARGO_INDEX_URL}}`, `{{VSCODE_SERVICE_URL}}`, `{{NAMESPACE}}`, `{{FQDN}}`, and `{{ATTR_USER}}` (filled at install time by the templates that support it)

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

- Removes the sentinel block from `.npmrc`, `.yarnrc.yml`, `pip.ini`, `uv.toml`, the go env file, `.m2\settings.xml`, `NuGet.Config`, `.bundle\config` and `.cargo\config.toml`; restores `.gemrc` from `.gemrc.endor-bak` (or deletes it if Endor created it)
- Deletes all `ENDOR_*`, `POETRY_HTTP_BASIC_ENDOR_FIREWALL_*`, `BUNDLE_<FIREWALL_HOST>` and `CARGO_REGISTRIES_ENDOR_TOKEN` keys from `HKCU:\Environment`
- Stops and removes the VS Code scheduled task, then restores the stable defaults for the two managed gallery properties
- Removes Endor's values from `HKLM\SOFTWARE\Policies\Microsoft\VSCode`, and the key if `endor-vscode.ps1` created it and nothing else is in it. If the machine has no record of setting the URL, it warns: Group Policy or Intune may set it again
- Deletes config files that are empty after block removal

To remove only one VS Code method, deploy `endor-vscode-disable-patch.ps1` or
`endor-vscode-disable-policy.ps1` instead.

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
| `NuGet.Config` | Contains `%ENDOR_*%` references only — no credentials baked in. ACL-restricted to owner. |
| `.bundle\config` | Mirror keys only — no credentials baked in (the credential is the `BUNDLE_<HOST>` registry var). ACL-restricted to owner. |
| `.gemrc` | Contains credentials in the source URL (gem cannot use env var references). ACL-restricted to owner; `gem sources`, `gem env` and `gem install -V` print it. |
| `.cargo\config.toml` | Routing only, no credentials baked in (the token is the `CARGO_REGISTRIES_ENDOR_TOKEN` registry var). ACL-restricted to owner. |
| VS Code `product.json` | Contains the authenticated `_ak/<token>` gallery URL and is readable by local users because VS Code must consume it. |
| `%ProgramData%\Endor Labs\vscode-firewall` | ACL-restricted to SYSTEM and Administrators; contains the remediation worker, and the label it carried last (`attr-label`). |
| `HKLM\SOFTWARE\Policies\Microsoft\VSCode` | Contains the authenticated `_ak/<token>` gallery URL and is readable by local users, like every policy key. |
| `%ProgramData%\Endor Labs\vscode-policy` | ACL-restricted to SYSTEM and Administrators. Records whether the script created the policy key and which sign-in provider it wrote, and the label the policy carried last; never the URL. |
| API secret in MDM | Generated scripts contain the API key and secret in plaintext (used to write registry env vars). Restrict access to the Intune policy and the generated `out/` directory. |
| `out/` directory | Add to `.gitignore`. Do not commit generated scripts to source control. |
