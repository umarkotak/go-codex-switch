# Go Codex Bar

A native macOS menu-bar companion for switching between saved Codex accounts and monitoring their usage.

## Features

- Live session and weekly usage with reset countdowns
- Automatic active-account quota refresh whenever the menu opens
- Claude Code session and weekly quota from file-backed OAuth credentials
- Gemini section with automatic Antigravity account detection and session/weekly quota refresh
- Saved Gemini accounts in macOS Keychain, native Google sign-in, and verified Antigravity account switching
- Available reset-credit count and individual expiry dates
- Active and recommended account badges
- One-click account switching
- **Next** and usage-aware **Maxing** selection
- Save the currently signed-in Codex account
- Refresh and save Codex credentials older than eight days across all saved accounts
- Optional ChatGPT restart after switching (enabled by default). The outgoing ChatGPT account’s local project list and sidebar states replace the incoming account’s, including project removals. Use **Restart ChatGPT** to sync a pending switch if automatic restart is off.
- Right-click a ChatGPT account to **Delete Projects…** or **Restore Projects…** from a backup for that account. A separate backup is saved before each change. These actions restart ChatGPT and change its sidebar entries. Restoring an inactive account does not exempt it from being overwritten on the next switch.
- **Stay Awake** toggle to keep the screen on and prevent idle sleep during long AI runs
- **Lid Awake** toggle to disable system sleep so work can continue with the lid closed (administrator approval required)
- Restart ChatGPT, log out, refresh, and open the saved-account folder
- Uses the same `~/.codex/auth.json` and `~/.go-codex-switch/*.auth.json` files as `go-codex-switch`

`Maxing` uses the same policy as the CLI: prefer accounts with more than 95% remaining, choosing the earliest upcoming reset; otherwise choose the nearest upcoming reset.

Enable **Stay Awake** below the header before a long AI run. It works while the panel is closed and remembers your choice when Go Codex Bar relaunches. It starts off by default. Turn it off or quit the app to restore normal idle sleep. Keeping the display on uses more battery; closing the lid, choosing Sleep, or a low battery can still put the Mac to sleep. This uses macOS's [display idle sleep assertion](https://developer.apple.com/documentation/iokit/kiopmassertiontypepreventuseridledisplaysleep), without changing your system sleep settings.

The **Claude Code** section shows every signed-in Claude Code login plus saved copies. On macOS Claude Code keeps its login in the Keychain item `Claude Code-credentials` (one suffixed item per custom `CLAUDE_CONFIG_DIR`); the bar reads these with `/usr/bin/security`, and falls back to `~/.claude/.credentials.json` (or `CLAUDE_CONFIG_DIR` / `CLAUDE_SECURESTORAGE_CONFIG_DIR`) when that file exists. Quota comes from Anthropic's OAuth usage endpoint. Use **Save Current Claude Code** to keep a copy under `~/.go-codex-switch/claude/`; choosing another card, **Next Claude Code** or **Maxing Claude Code** saves the outgoing login and writes the chosen one back to where Claude Code keeps it. Only the Claude login is swapped; MCP server sign-ins stored next to it stay as they are. Restart running `claude` sessions afterwards. A login that is currently signed in under a different `CLAUDE_CONFIG_DIR` is not switched to, so two places never share one refresh token. Keychain values longer than one `security` input line are written through the Keychain API instead, which macOS may ask you to allow once.

Claude access tokens last about 8 hours, and every renewal replaces the refresh token and retires the old one, so each login must be renewed by exactly one holder. Each time the panel opens, saved copies that no `claude` is signed in with are renewed when less than an hour is left, and written back to `~/.go-codex-switch/claude/`. A copy just switched away from waits until the `claude` sessions that were running at the switch have exited. The signed-in login is left to Claude Code, and renewed here only when no `claude` process is running. The saved copy of the signed-in account follows its newest token, so it keeps working after `claude /login`. A card shows when a sign-in has fewer than five days left or can no longer be renewed; that needs `claude /login` and **Save Current Claude Code**.

The **Claude Desktop** section is separate: one card per Claude app profile, labelled with the profile name. When a profile holds several claude.ai sessions (an old account's cookie can linger after signing in to another), the newest sign-in wins.

The **Gemini** section automatically detects usage sources and refreshes when the panel opens or you click Refresh. It detects the signed-in Antigravity desktop app and IDE; when the app is closed it asks Google directly with the app's login, and tries the `agy` CLI last. Cards show the account email and plan when the source supplies them, with Gemini session/weekly limits in the first row and Claude/GPT session/weekly limits in the second. Missing quota stays unavailable; weekly-only plans do not get an invented session limit. Use the eye buttons to collapse cards or hide the section.

When Antigravity is closed, its local server is gone, so the bar reads the app's login from the Keychain item `gemini` / `antigravity` and asks Google's Cloud Code quota service directly using the installed Antigravity Hub version (floor `2.38.0`); the card is labelled **Antigravity closed**. Expired access tokens are renewed in memory with the sign-in client bundled in Antigravity.app (Google keeps the refresh token valid, so the app's login is unaffected), and the Keychain item is never written. Desktop detection itself needs Antigravity open and signed in. Both older command-line CSRF tokens and newer `ANTIGRAVITY_SERVER_CSRF_TOKEN` process-environment tokens are supported. Only the current user's recognized Antigravity processes are inspected; local API tokens are never saved or logged. If that also fails, a signed-in `agy` 1.5.22+ supplies a structured `agy usage --json` report (older `agy` 1.1.11+ falls back to `-p /usage --output-format json`). Set `ANTIGRAVITY_CLI_PATH` if its executable is outside PATH; an explicit invalid override disables CLI discovery. CLI reports without account identity are labelled `agy CLI`. Passive checks disable CLI auto-updates and browser sign-in launchers.

Use **Gemini → … → Save Current Gemini Account** to keep the personal Google login currently used by the Antigravity desktop app. **Add Gemini Account…** saves the outgoing login and starts Antigravity's own Google sign-in flow; complete sign-in in your browser to save the new account. The bar verifies the resulting account email before saving it. A Cancel button cancels the native login request. Saved profiles are kept as separate generic-password items under `Go Codex Bar Gemini Account` in macOS Keychain. They preserve Antigravity's native credential format, including refresh tokens, rather than writing an `auth.json` file.

Choose **Open Antigravity** on a saved card to switch its actual desktop login. The bar backs up the outgoing profile, waits for Antigravity and its language server to exit, restores the selected profile, relaunches the app, and verifies the server's account email. A failed verification restores the outgoing login when possible. Concurrent sign-ins are left intact rather than overwritten. Quit running `agy` and Antigravity IDE sessions before adding or switching accounts because these surfaces share the same Keychain login. Only personal Google (`consumer`) profiles are supported by saved-account switching. Existing sessions are not force-killed if the app refuses to quit.

The active card refreshes live usage. Saved inactive cards show their last observed quota, labelled **Last checked**, until opened again; after relaunching Go Codex Bar, an inactive account's usage stays unavailable until it is opened. **Remove Saved Gemini Account** deletes only the bar's saved Keychain copy and leaves Antigravity's current login untouched. Account switching and login requests are explicit actions; opening the panel only detects accounts and reads quota.

**Lid Awake**, beside Stay Awake, uses `pmset -a disablesleep 1` to disable system sleep, including lid-close sleep, so processes and network activity can continue. macOS asks for administrator approval when you change it. The toggle reads the actual system setting whenever the panel opens; it does not save a separate app preference. **This is system-wide, affects battery and charger use, and remains active after quitting or uninstalling the app.** Turn Lid Awake off to restore sleep, or run `sudo pmset -a disablesleep 0` in Terminal. It also blocks normal system sleep, rather than only lid-close sleep. Keep the laptop ventilated and turn Lid Awake off before putting it in a bag. Closed-lid behavior must be checked on your Mac and macOS version. It cannot guarantee network connectivity or prevent shutdown from battery depletion or overheating.

## Requirements

- macOS 13 or newer
- Full Xcode (the standalone Xcode Command Line Tools package does not include the SwiftUI macro plugins this app requires)
- Go is required when building or packaging the menu bar app.
- ChatGPT installed as `ChatGPT.app` (older `Codex.app` installations also work; restart targets bundle ID `com.openai.codex`)

## Install

From the repository root:

```bash
make bar-install
```

This builds an optimized, ad-hoc-signed application, installs it at:

```text
~/Applications/Go Codex Bar.app
```

and launches it. Look for the bolt icon on the right side of the macOS menu bar.

## Update or reinstall

After pulling or editing the latest source:

```bash
make bar-reinstall
```

This quits the running app, removes the installed copy, rebuilds the latest source, installs it, and relaunches it. Saved Codex accounts and preferences are not removed.

## Uninstall

```bash
make bar-uninstall
```

This quits and removes the application. It intentionally preserves:

```text
~/.go-codex-switch/
~/.codex/
```

so uninstalling the menu-bar app cannot delete saved accounts or Codex authentication.

## Development

```bash
make bar-run
make bar-test
make bar-package
```

`make bar-test` builds the app, runs the Stay Awake lifecycle test against macOS power assertions, and tests Lid Awake authorization/state handling with simulated commands. Tests do not change the system sleep setting. The included build wrapper selects the SDK compatible with the installed Swift compiler and keeps compiler caches inside the project.

Gemini parser, discovery, source fallback, and command-limit tests use synthetic data. To check a running, signed-in Antigravity instance explicitly:

```bash
cd go-codex-bar
GO_CODEX_BAR_TEST_LIVE_GEMINI=1 ./Scripts/swift.sh test --disable-sandbox --filter GeminiUsageTests/testLiveDetectionWhenExplicitlyRequested
```

If Xcode is installed but the Command Line Tools are still active, select Xcode and complete its first-launch setup before building:

```bash
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -runFirstLaunch
```

If macOS blocks the locally built app after it has been copied between machines, build it locally with `make bar-reinstall`. The package is ad-hoc signed and is intended for personal/local installation.
