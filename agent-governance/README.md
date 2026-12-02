# agent-governance

Deploy Endor Labs audit hooks to every AI coding agent on your fleet — Claude Code, Cursor, Codex, GitHub Copilot, and Snowflake Cortex Code — through your MDM.

## What this is

Endor's AI governance works through **hooks** wired into developer AI tools. Whenever a developer does something — starts a session, runs a tool, edits a file — the hook calls `endorctl ai-audit`, which records the action and, when you turn enforcement on, blocks the ones your policies disallow.

This directory of the public [`mdm-scripts`](https://github.com/endorlabs/mdm-scripts) repo gets those hooks onto every laptop and keeps them current. You run one generator to produce a tool's config, then deliver it however your fleet is managed — an MDM profile, a recurring script, or your config-management tooling. The repo is **credential-free**: your Endor API credentials are supplied at generation time and never stored here.

## Quick start — try it on one machine

Generate a config and drop it in your own user directory. Nothing is enforced this way (a local file isn't tamper-proof), but it's the fastest way to see hooks fire and watch the audit log.

```sh
# Cursor — writes ~/.cursor/hooks.json
scripts/render.sh --agent cursor \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o ~/.cursor/hooks.json

# Claude Code — writes ~/.claude/settings.json
scripts/render.sh --agent claude \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o ~/.claude/settings.json

# Codex — writes ~/.codex/config.toml (overwrites; merge its [hooks]/[features] if you already have one)
scripts/render.sh --agent codex \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o ~/.codex/config.toml

# GitHub Copilot — writes ~/.copilot/hooks/endor.json (read by the Copilot CLI and VS Code agent mode)
mkdir -p ~/.copilot/hooks && scripts/render.sh --agent copilot \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o ~/.copilot/hooks/endor.json

# Snowflake Cortex Code — writes ~/.snowflake/cortex/hooks.json (overwrites; see its runbook to merge)
mkdir -p ~/.snowflake/cortex && scripts/render.sh --agent cortexcode \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o ~/.snowflake/cortex/hooks.json
```

Start a new session in the tool: the hook installs `endorctl` on first run and begins reporting to your Endor namespace. (Codex treats hooks from a *user* file as untrusted until you approve them once — the fleet paths below deliver them from a managed source, where they're trusted automatically.) When you're ready to roll this out to the fleet, pick a deployment path below.

## Choose how to deploy

Each tool is delivered the way it best supports it. On macOS, Claude Code and Codex take a tamper-resistant MDM **profile**; Cursor and Copilot are plain files delivered by a small **script** — though Copilot's file lands at a path Copilot itself treats as administrator policy, so it can't be switched off. Cortex Code has no managed path at all, so the script writes a file in each user's home. A laptop can run any combination.

| Tool | macOS delivery | Why | Runbook |
| --- | --- | --- | --- |
| **Claude Code** | MDM **Custom Profile** (`.mobileconfig`) | Claude reads a managed-settings profile payload (`com.anthropic.claudecode`), enforced by the OS | [Deploy Claude via profile](docs/deploy-claude-profile.md) |
| **Cursor** | MDM **Custom Script** (the runner) | `hooks.json` is a plain file, not a profile payload | [Deploy Cursor via the runner](docs/deploy-cursor-runner.md) |
| **Codex** | MDM **Custom Profile** (`.mobileconfig`) | Codex reads a Forced `com.openai.codex` preference (`requirements_toml_base64`); hooks from that managed source are auto-trusted | [Deploy Codex via profile](docs/deploy-codex-profile.md) |
| **GitHub Copilot** | MDM **Custom Script** (the runner) | Copilot has no profile payload, but its own **policy level** (`/etc/github-copilot/policy.d/`) outranks user config and can't be switched off | [Deploy Copilot via policy file](docs/deploy-copilot-policy.md) |
| **Snowflake Cortex Code** | MDM **Custom Script** (the runner) | Cortex Code reads hooks only from the user's `~/.snowflake/cortex/hooks.json`; the runner merges into it as the user. User-owned, so **not** tamper-resistant | [Deploy Cortex Code via the runner](docs/deploy-cortexcode-runner.md) |

**Linux** delivers the same config as a file — Cursor at `/etc/cursor/hooks.json`, Claude at `/etc/claude-code/managed-settings.json`, Codex at `/etc/codex/requirements.toml`, Copilot at `/etc/github-copilot/policy.d/endor.json` — via the runner or your config management (Ansible, Chef, …). Cortex Code is the exception: the runner writes each session user's `~/.snowflake/cortex/hooks.json` (untested on Linux so far).

**Windows** has no `.mobileconfig`. You pre-generate the config (`--target-os windows`) and push the file with **Intune** — Cursor/Claude as JSON, Codex as `%ProgramData%\OpenAI\Codex\requirements.toml`, Copilot as `%ProgramData%\GitHub\Copilot\policy.d\endor.json`, Cortex Code per user as `%USERPROFILE%\.snowflake\cortex\hooks.json` (untested); the hook is a self-contained `powershell` command that runs regardless of how the agent launches it. See [Deploy on Windows via Intune](docs/deploy-windows-intune.md).

**Claude Cowork** is not reached by any of the above: its tasks run their hooks in Anthropic's cloud workspace, not on the laptop. It takes the Claude hooks as a **plugin** that an organization Owner installs for every member. See [Deploy Claude Cowork via an organization plugin](docs/deploy-claude-cowork.md).

Other paths: [JumpCloud](docs/deploy-jumpcloud.md) (any OS), and [manual / enterprise-platform install](docs/deploy-manual-enterprise.md) for trials or orgs governing through Cursor Team hooks / Claude's admin console. The full agent × OS × MDM grid is the [support matrix](docs/support-matrix.md).

## The generator

[`scripts/render.sh`](scripts/render.sh) builds a tool's config — JSON for Claude, Cursor, Copilot, and Cortex Code, a `requirements.toml` for Codex. For a macOS profile, pipe that output through [`scripts/render-plist.sh`](scripts/render-plist.sh), which wraps it in the profile envelope and converts it to a `.mobileconfig` (`--style plist` for Claude's JSON payload, `--style mcx` for Codex's base64 TOML preference).

```sh
# Cursor hooks.json
scripts/render.sh --agent cursor \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o hooks.json

# Claude Code settings.json
scripts/render.sh --agent claude \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o settings.json

# Claude Code MDM profile (.mobileconfig) — upload to your MDM
scripts/render.sh --agent claude \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o - \
| scripts/render-plist.sh \
  --identifier com.acme.ai-governance.claudecode --organization "Acme Corp" \
  --name "Claude Code - Endor AI Governance" \
  -o com.anthropic.claudecode.mobileconfig

# Codex MDM profile (.mobileconfig) — upload to your MDM
scripts/render.sh --agent codex \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o - \
| scripts/render-plist.sh --style mcx \
  --identifier com.acme.ai-governance.codex --organization "Acme Corp" \
  --name "Codex - Endor AI Governance" \
  -o com.openai.codex.mobileconfig

# GitHub Copilot policy hook file (deliver to /etc/github-copilot/policy.d/)
scripts/render.sh --agent copilot \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o endor.json

# Snowflake Cortex Code hooks.json (the runner places it per user)
scripts/render.sh --agent cortexcode \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o cortexcode-hooks.json

# Windows config (push via Intune)
scripts/render.sh --agent cursor --target-os windows \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o cursor-hooks.json

# Claude Cowork plugin (ZIP for an organization Owner to upload; needs zip)
scripts/render.sh --agent claude-cowork \
  --api-key "$KEY" --api-secret "$SECRET" --namespace "$NS" -o endor-cowork-governance.zip
```

**`--agent claude-cowork`** is the one target that writes a plugin, not a single config file: `-o` ending in `.zip` writes a ZIP, any other `-o` path writes the plugin as a directory (for a private repository the organization syncs). Its hooks are one line each and call a script inside the plugin; the credentials go into the plugin's `endor.env`, not into `hooks.json`. `--target-os` does not apply.

**Credentials** resolve flag → environment variable → prompt (the prompt only appears on a TTY, so unattended runs never hang):

| Flag | Env fallback | Default |
| --- | --- | --- |
| `--api-key` | `ENDOR_API_CREDENTIALS_KEY` | — (required) |
| `--api-secret` | `ENDOR_API_CREDENTIALS_SECRET` | — (required) |
| `--namespace` | `ENDOR_NAMESPACE` | — (required) |
| `--api-url` | `ENDOR_API` | `https://api.endorlabs.com` |

`--api-url` is also the host the session hook downloads `endorctl` from, so a tenant on another host (`https://api.eu.endorlabs.com`, for example) gets that environment's build and its machines need to reach only that host.

**`--target-os {macos,linux,windows}`** (default `macos`; macOS and Linux are identical POSIX) chooses the hook form. `windows` inlines the PowerShell bootstrap as a base64 `powershell -NoProfile -EncodedCommand …` so it runs under Git Bash, PowerShell, or cmd alike.

**Behavior settings** go through `--env KEY=VALUE` (repeatable) and land in the right place per tool — Claude's `env` block, and inlined into every Cursor, Codex, Copilot, and Cortex Code hook command (none of which has a managed env block). Response caching is on by default; monitor-only mode is just `--env ENDOR_AI_AUDIT_NO_BLOCKING=true`.

**`--skip-endorctl-update`** makes the session hook use an already-installed `endorctl` instead of ever checking for a newer one — useful once the fleet is provisioned. It still installs when the binary is missing, and it passes through the runner too. (Without it the check is throttled to once every 24 h and runs in the background, so it costs a session nothing either way.)

`render.sh` also takes `-o/--output` (`-` for stdout). `render-plist.sh` is agent-agnostic — `--style plist` (default) with `--payload-type` (default `com.anthropic.claudecode`) selects a custom-settings app, or `--style mcx` with `--pref-domain`/`--pref-key` (defaults `com.openai.codex` / `requirements_toml_base64`) forces a managed preference; `--identifier`/`--organization` are required, with `--name`, `--profile-identifier`, and the UUID flags optional. Run either script with `--help` for the full list.

### Enforcing vs. monitor-only

- **Enforcing** (default): policy-violating actions get a "block" verdict and the agent halts.
- **Monitor-only** (`--env ENDOR_AI_AUDIT_NO_BLOCKING=true`): every action is still evaluated and recorded, but nothing is blocked.

A good rollout starts in monitor-only, watches the Endor audit log over a representative period to confirm the policies aren't catching false positives, then regenerates without the flag to enforce.

## How it works

**`endorctl` installs and updates itself.** It isn't shipped per tool — the generated session hook runs [`download_endorctl.sh`](scripts/download_endorctl.sh) (or [`download_endorctl.ps1`](scripts/download_endorctl.ps1) on Windows), which installs the binary on first run and refreshes it when a new version ships, verifying a SHA-256 each time. So the only things that change after setup are the config (when you regenerate it) and the governance rules (server-side at Endor, fetched at run time).

**Downloading never blocks a session (POSIX).** `endorctl` is a ~300 MB binary, so on a slow link a foreground download would stall agent startup for minutes. The POSIX bootstrap instead decides what's needed and hands the work to a detached background job:

- **Steady state** — a binary is installed and was checked within the TTL: no network at all, so the hook costs two file tests.
- **Update available** — the session audits immediately using the binary already on disk; the new one is fetched in the background and swaps in for the next session.
- **Nothing installed yet** — that one session is **not audited**; the download runs in the background and later sessions are covered.

Downloads resume across sessions rather than restarting, and a lock keeps concurrent agents (Claude, Cursor, Codex, Copilot, Cortex Code, or several windows) from each pulling their own copy. The version check is throttled to once every 24 h — override with `--env ENDORCTL_UPDATE_TTL_MINUTES=<minutes>`. Windows still downloads in the foreground; see [`download_endorctl.ps1`](scripts/download_endorctl.ps1).

**What needs re-delivery when it changes:**

| What changes | How it updates | Your action |
| --- | --- | --- |
| `endorctl` binary | Self-updates in the background, at most once every 24 h (SHA-256 verified); `--skip-endorctl-update` pins it | None |
| Governance rules | Server-side at Endor, fetched at run time | None |
| Claude / Codex profile config (macOS) | Regenerate the `.mobileconfig`, re-upload to the MDM | Re-upload |
| Cursor / Codex / Copilot / Cortex Code runner config (macOS/Linux) | Runner re-fetches `REF` and re-renders on each scheduled run | None after setup |
| Windows config | Regenerate (`--target-os windows`), re-push via Intune | Re-push |
| Claude Cowork plugin | Rebuild (`--agent claude-cowork`), re-upload the ZIP or push to the synced repository with a higher plugin `version` | Re-upload |

**Security properties:**

- **Tamper-resistance.** A profile-delivered config (Claude and Codex on macOS) is an OS-enforced managed setting — hard for a developer to override, and Codex additionally marks managed-source hooks trusted-by-policy so a user can't disable them. A script-delivered file (Cursor, and the file-based Linux/Windows paths) is not OS-enforced; a determined developer could override it. Cursor has no profile mechanism today.
- **Cortex Code is user-owned.** Cortex Code has no managed hooks path, so its file sits in the user's home, owned by and editable by the user, and its credentials are readable by the user — use an audit-only key (tracked under AI-955). The runner writes it as the user (never as root in a user-controlled directory), keeps the user's own hooks, and puts Endor's back on each run. It does not see a user's `CORTEX_HOME`/`SNOWFLAKE_HOME`. See [the Cortex Code runbook](docs/deploy-cortexcode-runner.md#limits--read-these-before-a-rollout).
- **Copilot is enforced by the app, not the OS.** Copilot has no profile payload, but `/etc/github-copilot/policy.d/` is its own administrator level: hooks there outrank user and project config, ignore a user's `disableAllHooks`, and run regardless of folder trust. Root ownership plus Copilot's own precedence rules do the work a profile does elsewhere. The limit is reach, not strength — **only the Copilot CLI reads that path**. VS Code's Copilot agent mode has no managed hook location (its enterprise `ChatHooks` policy only turns hooks on or off), so covering VS Code means a user-writable `~/.copilot/hooks/endor.json`, which is not tamper-resistant. See [the Copilot runbook](docs/deploy-copilot-policy.md#scope-the-cli-is-covered-vs-code-agent-mode-is-not).
- **One unaudited session per machine (POSIX).** Because the first install runs in the background rather than blocking startup, the session that triggers it isn't audited — nor is any other session started before the download lands. Coverage is complete from then on. To close that window, pre-provision `endorctl` (an MDM package, or your config management) so the binary is already present the first time an agent runs.
- **Least-privilege credentials.** A generated profile (or a Codex `requirements.toml` / Copilot policy file) carries the API key and secret to every laptop — scope it to an **audit-only** credential.
- **A shared key in Cowork.** The Cowork plugin carries the key in `endor.env`, and every member, Claude itself, and other plugins' hooks can read that file inside a task's workspace. There is no per-user credential yet, so the audit-only scope is the only limit on what that key can do. See [the Cowork runbook](docs/deploy-claude-cowork.md#what-this-does-not-cover) for the other gaps.
- **Pin the revision.** The runner executes this repo's code as root, so it fetches a specific revision: set `REF` (at the top of `runner.sh`) to a reviewed tag, branch, or commit and each device runs only that, not the moving branch tip. Bump `REF` to roll out a change; the default (`main`) tracks the latest.
- **Credential isolation (Claude).** The `env` block exports into every subprocess Claude spawns, including any `endorctl` the agent itself runs. To keep audit credentials out of the agent's process tree, hook-scoped variables use an `AGENT_HOOK_ENDOR_*` prefix that `endorctl` doesn't read natively, and the hook passes them through as `--api-key …` flags. Cursor, Codex, Copilot, and Cortex Code have no managed env block, so their credentials are passed as `--api-key …` flags directly on each hook command (never exported), which keeps them out of the agent's environment the same way.
- **Self-contained hooks (Cursor).** Every Cursor hook carries its own credentials and `--env` settings; none depends on state from an earlier hook. Cursor can inject env from a `sessionStart` hook's output, but that env is lost when a conversation is resumed after a restart and never reaches hooks fired inside subagents — so relying on it would leave those sessions unaudited and unenforced.
- **Escaped slashes (Cursor).** The Cursor `hooks.json` writes every `/` as `\/`. The Cursor CLI (`cursor-agent`) strips `//` and `/* */` comments from the file before parsing it, even inside a string, so a hook command with a bare `https://` makes the file unparseable and the CLI runs none of its hooks. `\/` is a standard JSON escape that the IDE and the CLI both decode to `/`. Deploy the file as generated: a JSON formatter such as `jq` rewrites `\/` back to `/`.
- **Robust quoting.** Credentials and `--env` values are escaped for their target — the shell (POSIX single-quoting), PowerShell (single-quote doubling), and JSON/TOML (an `awk`/`sed` escaper) — and `$VAR` references in the generated commands are quoted, so a value containing a space, quote, `$`, `;`, `*`, or `` ` `` never word-splits or breaks the hook.

## Prerequisites

Each script needs only what's standard to where it runs; the laptop paths stay light, and `plutil` is only the concern of the admin who builds Claude profiles.

| Script | Runs on | Needs |
| --- | --- | --- |
| [`download_endorctl.sh`](scripts/download_endorctl.sh) | developer laptop (inlined into the session hook) | POSIX `sh` + `curl` (plus `awk`/`sed`/`find`/`wc`/`uname`/`tr` and `sha256sum` or `shasum` — all standard on macOS & Linux) |
| [`download_endorctl.ps1`](scripts/download_endorctl.ps1) | Windows laptop (encoded into the session hook) | Windows PowerShell 5.1 (built in) |
| [`scripts/render.sh`](scripts/render.sh) | admin machine (macOS/Linux, or Windows via Git Bash/WSL), or laptop via the runner | POSIX `sh` + `awk` + `sed`; for `--target-os windows` also `iconv` + `base64`; for a `--agent claude-cowork` ZIP also `zip` |
| [`plugins/claude-cowork/scripts/endor-hook.sh`](plugins/claude-cowork/scripts/endor-hook.sh) | Cowork's cloud workspace (called by every plugin hook) | POSIX `sh` |
| [`scripts/render-plist.sh`](scripts/render-plist.sh) | admin machine (macOS) | `plutil` (native to macOS); `base64` for `--style mcx` |
| [`scripts/runner.sh`](scripts/runner.sh) | developer laptop (run by the MDM) | `curl` + `tar` + POSIX `sh`; for `AGENT=claude-cowork` also `zip` |
| [`scripts/install-cortexcode.sh`](scripts/install-cortexcode.sh) | developer laptop (via the runner, `AGENT=cortexcode`) | POSIX `sh`; `runuser` (Linux) or `sudo` (macOS) to write as the user; `stat` + `dscl` (macOS) or `loginctl`/`who` + `getent` (Linux) to find the user |
| [`scripts/cortexcode-merge.sh`](scripts/cortexcode-merge.sh) | developer laptop (called by `install-cortexcode.sh`) | `osascript` (macOS, runs `cortexcode-merge.js`) or `python3` (Linux, runs `cortexcode-merge.py`); without either, only a missing, empty, or already-current file is handled |

## Repository layout

```
scripts/
  download_endorctl.sh    endorctl bootstrap, POSIX (macOS/Linux session hook)
  download_endorctl.ps1   endorctl bootstrap, PowerShell (Windows session hook)
  render.sh               generate a tool's config (JSON, or Codex TOML)
  render-plist.sh         wrap a config (stdin) into a .mobileconfig profile
  runner.sh               MDM runner: clone → render → swap-if-changed
  install-cortexcode.sh   Cortex Code: find the user(s), merge, write as the user
  cortexcode-merge.sh     Cortex Code: merge Endor's hooks into a user's hooks.json
  cortexcode-merge.js     the merge, macOS engine (JXA)
  cortexcode-merge.py     the merge, Linux engine (python3)
plugins/claude-cowork/    static source of the Cowork plugin (plugin.json, endor-hook.sh)
examples/                 checked-in samples (demo creds, placeholder UUIDs)
tests/run-tests.sh        test suite (offline by default)
docs/                     deployment runbooks + the support matrix
```

## Tests

```sh
tests/run-tests.sh                 # offline; seconds
tests/run-tests.sh --network       # + assert the download endpoint's contract
tests/run-tests.sh --network-full  # + a real resume and install (~300 MB)
```

The offline suite drives `download_endorctl.sh` under a throwaway `HOME` with a stubbed `curl`, so branches that only occur on a bad network — a dead endpoint, a half-finished download, a corrupt one, two agents racing, a signal mid-transfer — are all reachable without waiting on a transfer. It also **regenerates every `examples/` artifact and fails if the checked-in copy differs**, which is the check that keeps the samples honest after a script change, and syntax-checks all 57 hook commands embedded across those artifacts to confirm they survived JSON/TOML escaping.

For Cortex Code it also runs the merge on fixtures (stale Endor hooks, a user's own hooks, malformed files, a re-run), runs the installer against stubbed OS tools to check who it targets, installs into a throwaway home to check owner, mode, and the symlink and mid-run-edit cases, and, when run as root, checks that a symlink planted by `nobody` reaches only what `nobody` can write. `node`, when present, runs the macOS merge engine's JavaScript on the same inputs and checks that it gives the same bytes as the Linux engine.

`--network` is worth running when the download endpoint might have changed: it pins the behavior resume depends on — a closed `bytes=A-B` range returns `206`, while an open-ended `bytes=A-` returns the whole body. That second one is why the bootstrap builds an explicit closed range instead of using `curl -C -`; if it ever starts returning `206`, the code can be simplified.

Everything needs only what ships with macOS/Linux; `plutil` (for the profile comparisons), `python3` (for the escaping check and the Cortex Code JSON checks), and `node` (for the macOS merge engine) are used when present and skipped when not.

## Examples

`examples/` holds one checked-in sample per output shape, generated with demo credentials (`PEPE` / `PAPA` / namespace `spiderman`) and placeholder profile UUIDs:

| Shape | Agent | File |
| --- | --- | --- |
| JSON (POSIX hooks) | Claude | `examples/claude/settings.json` |
| MDM profile (plist) | Claude | `examples/claude/com.anthropic.claudecode.mobileconfig` |
| JSON (encoded PowerShell hook) | Claude | `examples/claude/settings.windows.json` |
| JSON (POSIX hooks) | Cursor | `examples/cursor/hooks.json` |
| JSON (encoded PowerShell hook) | Cursor | `examples/cursor/hooks.windows.json` |
| TOML (POSIX hooks) | Codex | `examples/codex/requirements.toml` |
| MDM profile (plist, mcx) | Codex | `examples/codex/com.openai.codex.mobileconfig` |
| TOML (encoded PowerShell hook) | Codex | `examples/codex/requirements.windows.toml` |
| JSON (POSIX hooks) | Copilot | `examples/copilot/policy.json` |
| JSON (encoded PowerShell hook) | Copilot | `examples/copilot/policy.windows.json` |
| JSON (POSIX hooks) | Cortex Code | `examples/cortexcode/hooks.json` |
| JSON (encoded PowerShell hook) | Cortex Code | `examples/cortexcode/hooks.windows.json` |
| Plugin (directory form) | Claude Cowork | `examples/claude-cowork/` |

There's no separate Linux example: `settings.json` is exactly what Claude reads as the Linux `/etc/claude-code/managed-settings.json` and as the inner payload of the macOS profile, `requirements.toml` is what Codex reads at `/etc/codex/`, `policy.json` is what Copilot reads at `/etc/github-copilot/policy.d/`, Cortex Code's `hooks.json` is what the runner merges into `~/.snowflake/cortex/hooks.json` on both OSes, and JumpCloud reuses these same files. Only the Windows samples differ (the encoded `powershell` hook). After changing a script, regenerate the affected examples with the commands above so they stay in sync — `tests/run-tests.sh` fails if you forget.

## Extending

To add another agent: add a `build_<agent>` printf builder, a subcommand + compose arm, and a `case` arm in [`scripts/render.sh`](scripts/render.sh) (an agent delivered as a plugin follows `claude-cowork`: static files under `plugins/<agent>/` and an `emit_<agent>` that assembles them); a default-`DEST` `case` arm in [`scripts/runner.sh`](scripts/runner.sh) if it's file-delivered (or, for a per-user file like Cortex Code's, an installer like [`scripts/install-cortexcode.sh`](scripts/install-cortexcode.sh)); and, if its macOS profile isn't a custom-settings payload (as with Codex's Forced preference), a `--style` in [`scripts/render-plist.sh`](scripts/render-plist.sh).
