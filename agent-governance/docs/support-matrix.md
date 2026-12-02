# Support matrix

Every combination of agent × installation mechanism × OS this repo covers, and how it's delivered.

| # | Agent | Mechanism | OS | Provider(s) | How it's delivered | Runbook |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Cursor | Manual / Enterprise | — | Cursor Team hooks | `render.sh --agent cursor` → drop the file, or paste into the Team-hooks dashboard | [manual / enterprise](deploy-manual-enterprise.md) |
| 2 | Cursor | MDM | macOS | Kandji, Jamf, JumpCloud | `runner.sh (AGENT=cursor)` → `/Library/Application Support/Cursor/hooks.json` | [runner](deploy-cursor-runner.md), [jumpcloud](deploy-jumpcloud.md) |
| 3 | Cursor | MDM | Linux | JumpCloud · config mgmt | `runner.sh (AGENT=cursor)` → `/etc/cursor/hooks.json` | [runner](deploy-cursor-runner.md), [jumpcloud](deploy-jumpcloud.md) |
| 4 | Cursor | MDM | Windows | Intune, JumpCloud | `--target-os windows` → push to `C:\ProgramData\Cursor\hooks.json` (system-wide) or `%USERPROFILE%\.cursor\hooks.json` (per-user) | [intune](deploy-windows-intune.md), [jumpcloud](deploy-jumpcloud.md) |
| 5 | Claude Code | Manual / Enterprise | — | Claude admin console | `render.sh --agent claude` → drop the file, or set as server-managed settings | [manual / enterprise](deploy-manual-enterprise.md) |
| 6 | Claude Code | MDM | macOS | Kandji, Jamf, JumpCloud | `render-plist.sh` → `.mobileconfig` profile (tamper-resistant) | [profile](deploy-claude-profile.md), [jumpcloud](deploy-jumpcloud.md) |
| 7 | Claude Code | MDM | Linux | JumpCloud · config mgmt | `runner.sh (AGENT=claude)` → `/etc/claude-code/managed-settings.json` | [profile](deploy-claude-profile.md#linux-and-windows-the-same-settings-as-a-file), [jumpcloud](deploy-jumpcloud.md) |
| 8 | Claude Code | MDM | Windows | Intune, JumpCloud | `--target-os windows` → push to `C:\Program Files\ClaudeCode\managed-settings.json` | [intune](deploy-windows-intune.md), [jumpcloud](deploy-jumpcloud.md) |
| 9 | Codex | MDM | macOS | Kandji, Jamf, JumpCloud | `render-plist.sh --style mcx` → `.mobileconfig` profile (`com.openai.codex` requirements_toml_base64, tamper-resistant) | [profile](deploy-codex-profile.md), [jumpcloud](deploy-jumpcloud.md) |
| 10 | Codex | MDM | Linux | JumpCloud · config mgmt | `runner.sh (AGENT=codex)` → `/etc/codex/requirements.toml` | [profile](deploy-codex-profile.md#linux-and-windows-the-same-requirements-as-a-file), [jumpcloud](deploy-jumpcloud.md) |
| 11 | Codex | MDM | Windows | Intune, JumpCloud | `--target-os windows` → push to `%ProgramData%\OpenAI\Codex\requirements.toml` | [intune](deploy-windows-intune.md), [jumpcloud](deploy-jumpcloud.md) |
| 12 | Copilot CLI | MDM | macOS | Kandji, Jamf, JumpCloud | `runner.sh (AGENT=copilot)` → `/etc/github-copilot/policy.d/endor.json` (policy level, non-bypassable) | [copilot policy](deploy-copilot-policy.md), [jumpcloud](deploy-jumpcloud.md) |
| 13 | Copilot CLI | MDM | Linux | JumpCloud · config mgmt | `runner.sh (AGENT=copilot)` → `/etc/github-copilot/policy.d/endor.json` (policy level, non-bypassable) | [copilot policy](deploy-copilot-policy.md), [jumpcloud](deploy-jumpcloud.md) |
| 14 | Copilot CLI | MDM | Windows | Intune, JumpCloud | `--target-os windows` → push to `C:\ProgramData\GitHub\Copilot\policy.d\endor.json` | [intune](deploy-windows-intune.md), [jumpcloud](deploy-jumpcloud.md) |
| 15 | Copilot in VS Code | Manual (per-user) | any | — | developer copies the same generated file to `~/.copilot/hooks/endor.json`; **not** tamper-resistant | [copilot policy](deploy-copilot-policy.md#scope-the-cli-is-covered-vs-code-agent-mode-is-not) |
| 16 | Claude Cowork | Organization plugin | any (hooks run in Anthropic's cloud workspace) | Claude organization settings | `render.sh --agent claude-cowork` → ZIP upload or private-repository sync, set to Required; **in validation** | [cowork plugin](deploy-claude-cowork.md) |
| 17 | Cortex Code | Manual (per-user) | macOS, Linux | — | `render.sh --agent cortexcode` → `~/.snowflake/cortex/hooks.json`, or `install-cortexcode.sh` to merge with existing hooks; **not** tamper-resistant | [cortex code runner](deploy-cortexcode-runner.md#manual-one-machine) |
| 18 | Cortex Code | MDM | macOS | Kandji, Jamf, JumpCloud | `runner.sh (AGENT=cortexcode)` → console user's `~/.snowflake/cortex/hooks.json`, merged, written as the user (user-owned, **not** tamper-resistant) | [cortex code runner](deploy-cortexcode-runner.md), [jumpcloud](deploy-jumpcloud.md) |
| 19 | Cortex Code | MDM | Linux (untested) | JumpCloud · config mgmt | `runner.sh (AGENT=cortexcode)` → each session user's `~/.snowflake/cortex/hooks.json`, merged, written as the user (user-owned, **not** tamper-resistant) | [cortex code runner](deploy-cortexcode-runner.md), [jumpcloud](deploy-jumpcloud.md) |
| 20 | Cortex Code | MDM | Windows (untested) | Intune, JumpCloud | `--target-os windows` → push to `%USERPROFILE%\.snowflake\cortex\hooks.json` as the signed-in user (overwrites, no merge) | [cortex code runner](deploy-cortexcode-runner.md#windows-pre-generate-untested) |

## How delivery differs by OS

- **macOS Claude and macOS Codex** are the **profile** paths (`.mobileconfig`, OS-enforced, tamper-resistant) — Claude embeds a managed-settings JSON payload; Codex embeds a base64 `requirements.toml` as a Forced `com.openai.codex` preference. Every other cell is a **plain file** (JSON, or Codex's TOML) at a system path.
- **Copilot has no profile payload for hooks on any OS**, but its file path is still enforced: `policy.d` is Copilot's own administrator level, which outranks user and project config, ignores `disableAllHooks`, and applies regardless of folder trust. So rows 12–14 get enforcement from a plain root-owned file — the same delivery mechanism as Cursor, with a much stronger guarantee.
- **macOS and Linux** can keep that file current automatically with `runner.sh` (re-render and swap-on-change, on the MDM's schedule).
- **Cortex Code is the one per-user file** (rows 17–20). It has no managed hooks path, so the file goes in each user's home, owned by and editable by that user. The runner writes it as the user and merges with the user's own hooks.
- **Windows** can't run the POSIX runner (no `sh`), so you **pre-generate** (`--target-os windows`) and push the file centrally.
- **Config management** (Ansible, Chef, Puppet, Salt, …) works for any file-based cell on any OS — the artifact is just a file (JSON, or Codex's TOML) at a known path. The exceptions are the macOS profiles (rows 6, 9), which need an MDM to install the `.mobileconfig`.

## Worth knowing

- **The runner needs only `curl` + `tar` on the endpoint** (rows 2, 3, 7, 10, 12, 13), both of which ship with macOS and Linux. Cortex Code (rows 18, 19) also needs `runuser` or `sudo` to write as the user, and `python3` on Linux to merge. The profile paths (rows 6, 9) and the Windows pre-generate paths (rows 4, 8, 11, 14) also need nothing beyond what ships with the OS. Prefer not to run the fetch-and-render on endpoints at all? Deliver the pre-generated file via config management instead.
- **Smoke-test Windows before a fleet rollout.** The encoded PowerShell hook is verified by decode/round-trip; confirm `endorctl.exe` installs and audits on a real Windows endpoint for each agent before going wide.
- **Codex hooks are auto-trusted only from a managed source.** Rows 9–11 (profile or root-owned `requirements.toml`) are treated as managed, so Codex runs them without a per-user trust prompt and users can't disable them; a `requirements.toml` a user could edit would not get that treatment.
- **Generation is POSIX-only** — `render.sh` needs `sh` + `awk` + `sed` (and `iconv` + `base64` for Windows targets; `base64` also for the Codex `--style mcx` profile). A Windows-only admin generates under WSL or Git Bash.
- **Cursor Team hooks** take a manual paste of the generated `hooks.json` — supported, not automated.
- **Copilot's two surfaces are not equally governable.** `endorctl ai-audit copilot` handles both the Copilot CLI and VS Code agent mode, but only the CLI reads the policy level, so only rows 12–14 are centrally enforced. VS Code reads hooks from the workspace, `~/.copilot/hooks`, `chat.hookFilesLocations`, and plugins — no administrator-owned path — and its enterprise `ChatHooks` policy can only turn hooks on or off, not deliver them. Row 15 is the per-user workaround and is user-writable. Re-check this if GitHub ships a managed hook path for VS Code.
- **Cortex Code credentials sit in a file the user can read**, and `CORTEX_HOME` / `SNOWFLAKE_HOME` are not honored unless you set `DEST`. Use an audit-only, least-privilege key (tracked under AI-955). See [the Cortex Code runbook](deploy-cortexcode-runner.md#limits--read-these-before-a-rollout).
- **Claude Cowork is governed by a plugin, not by anything on the device.** Rows 5–8 cover Claude Code on the laptop; none of them reaches a Cowork task, which runs its hooks in a cloud workspace. Row 16 is the only path there, it carries a key every member can read, and Claude Chat ignores plugin hooks altogether.
- **JumpCloud** delivers files via a Command (no native file-push) and recurs via *Run as Repeating* (which can miss a window during device sleep); macOS profiles go through its MDM Custom Configuration Profile policy, which rewrites the outer profile UUID/identifier.
