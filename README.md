# Touchbar UsageMaxxing

A macOS menu-bar accessory that keeps Claude, Codex, and Grok plan usage on the MacBook Pro Touch Bar. Claude and Codex show both windows, and Grok shows its weekly allowance.

Earlier two-provider layout:

![The Touch Bar strip: Claude at 51% of its 5-hour window (51m left) and 30% weekly; Codex at 27% (1h 10m left) and 17% weekly, resetting Wed 4:22pm](docs/touchbar-strip.png)

## What it shows

- **5-hour window:** five thin segments (20% each), percent, and time until reset.
- **Weekly window:** a pill with a white **pace tick** marking how much of the week has passed. Fill past the tick means you are spending faster than the week. The Grok reset time appears in the Usage menu.
- **Colors** come from the reader: green under 50%, yellow 50–79%, red 80% and over. Fresh Claude and Codex readings at 100% with a known reset show `Limit` and the reset time. Grok keeps its weekly percentage and meter.
- **Freshness:** each stale meter keeps its last percentage, dims, and shows its own age, such as `↻ 12m`. The Usage menu explains missing or expired windows, reader credential failures, and retry timing.
- **Tap the strip** to refresh or join a reading already in progress. The feedback line finishes green when all required readings are fresh and amber when one is still stale or deferred. A Grok CLI that is closed does not affect feedback while its sign-in is missing or expired. The Control Strip button (a two-bar glyph of Claude and Codex weekly windows) brings the strip back.
- **Claude and Codex notifications** (optional): a banner at 90% of the 5-hour window or 98% of the weekly window, and a "monitoring delayed" banner when a provider near its limit has gone three minutes without fresh data. Limit warnings require a fresh reading tied to the current account and reset window. App logs record acquisition, scheduling, and any delivery time reported by macOS.

The strip appears automatically while a Claude or Codex desktop app, or a Claude, Codex or Grok CLI, is running and steps aside when they close. With nothing running the app stays in the menu bar but stops reading usage until work starts again (Show and Refresh still work), then reads all providers. After a native Touch Bar popup (brightness, volume) the strip does not come back by itself; tap the Control Strip button or choose Show in the menu.

## Requirements

- A MacBook Pro with a Touch Bar, macOS 13 or later, Apple Silicon.
- Xcode Command Line Tools (`xcode-select --install`); they also provide the `python3` the reader runs on.
- Sign in on this Mac to each provider you want to read (see [Sign-in and privacy](#sign-in-and-privacy)).

## Install

```bash
git clone https://github.com/3StanTech/Touchbar-UsageMaxxing.git
cd Touchbar-UsageMaxxing
./install.sh
```

`install.sh` builds the app into `~/Applications/UsageTouchBar.app`, ad-hoc signs it, and registers a LaunchAgent (`local.agents.usagetouchbar`) that runs a small launcher inside the app (`Contents/Library/LoginItems/UsageTouchBarLauncher.app`) at login. The launcher watches for Claude, Codex and Grok work, opens the app when work starts, and reopens it after a crash: after three tries without the app staying up for a minute (each reopen is a try, and so is an open that fails or does not come up within 20 seconds) it stops, and tries again only when Claude, Codex or Grok work starts at least 10 minutes later (or when you open it yourself or log in again). The app ships its own copy of the reader (`statusline/statusline.sh`, in `Contents/Resources`), so moving or deleting this folder does not affect it; run `./install.sh` again to update. `./install.sh --uninstall` removes the app and the agent.

**Quit** closes the app and keeps it closed while the sessions already open keep running, across wake and launcher restarts. A newly started desktop app or CLI session opens it again, as does opening `UsageTouchBar.app` yourself (Finder, Spotlight or `open`). To clear the strip for a moment without quitting, use **Hide Touch Bar overlay** from the `Usage` menu. To get banners, click the notifications item in the same menu; if notifications were declined earlier, it opens System Settings → Notifications.

Logs: `~/Library/Logs/UsageTouchBar/events.json` (last 200 app events) and `launcher.jsonl` beside it. State: `~/Library/Application Support/UsageTouchBar/`.

## Sign-in and privacy

The reader (`statusline/statusline.sh`) asks each provider's own usage endpoint for your plan usage and keeps the results in `~/Library/Application Support/UsageTouchBar/cache/`. It needs no API keys of its own; it uses the sign-ins already on this Mac:

- **Claude:** Claude Code's sign-in (the `Claude Code-credentials` Keychain item, or `~/.claude/.credentials.json`), or the token of a Claude desktop app Code session that is running, read in memory and never stored. When the terminal sign-in has expired, the reader can renew it the way Claude Code does and save it back to the same Keychain item (off by default; see below); macOS may ask once to allow Keychain access. The app also watches Claude Desktop’s local version 2 usage history for newer readings matched to the Claude account and organization. These samples can appear during direct-reader cooldowns. Desktop may pause sampling, and its history omits resets. A sample without a verified reset can show its percentage and age, with threshold warnings withheld.
- **Codex:** `~/.codex/auth.json` from the Codex CLI or app. After a direct 401, a compatible native Codex app-server can supply a bounded read using `account/rateLimits/read` if the workspace and both usage windows can be verified. That helper uses a temporary local profile with the current access grant and no refresh credential. It connects to the same ChatGPT backend as the direct reader.
- **Grok:** its CLI sign-in in `$GROK_HOME/auth.json`, by default `~/.grok/auth.json`.

The Touch Bar's requests go only to `api.anthropic.com`, `platform.claude.com` (renewal), `chatgpt.com` and `cli-chat-proxy.grok.com` (Grok weekly usage). The Grok CLI statusline also asks `grok.com/rest/subscriptions` (plan details) with the Grok sign-in. Tokens are never printed or logged. Reset times are shown in the Mac's time zone.

For diagnosing throttling, the reader keeps a small request log per provider in `~/Library/Application Support/UsageTouchBar/cache/` (`statusline-<provider>-requests.jsonl`, rotated to a `.1` file at about 2 MB, keeping one older file): the time, caller (Touch Bar or terminal), result, HTTP status, which kind of sign-in was used and the reading's age. It holds no tokens, account IDs or response bodies and never leaves the Mac.

### Claude sign-in renewal (opt-in)

By default the reader only reads your Claude sign-in. If the terminal sign-in has expired and no valid token is available, the Usage menu reports the expired reader credential. A matching Desktop sample can still update the strip. To let the reader renew it instead, create the switch file:

```bash
mkdir -p ~/Library/Application\ Support/UsageTouchBar
touch ~/Library/Application\ Support/UsageTouchBar/renew-claude-signin
```

Delete the file to turn renewal off again. With it on, the reader uses Claude Code's public OAuth client ID and refresh token to request a new token, then writes the renewed sign-in back to the `Claude Code-credentials` Keychain item (`security add-generic-password -U`) under Claude Code's own refresh lock. Renewal rotates the refresh token, so before renewing the reader checks that the item, plus room for new tokens up to twice the size of the current ones, fits the 4 KB `security` standard-input limit. A very large sign-in (for example one carrying many MCP tokens) skips renewal (`store_too_large`) and the reader reports `sign_in_expired` until Claude Code renews it itself. An unusually large renewal response could still fail to save; if that happens, sign in to Claude Code again. Credentials are only ever passed to `security` on standard input, never as command-line arguments.

### Disclaimer

This is an unofficial project, not affiliated with or endorsed by Anthropic or OpenAI. It reads usage from undocumented endpoints that may change or stop working without notice. The optional Claude renewal mirrors the behavior of Claude Code 2.1.299 and, when enabled, rewrites that Keychain item; if Claude Code changes how it stores or refreshes sign-ins, the renewal may fail or need updating. Use it at your own risk.

## Terminal statusline (optional)

The same reader works as a statusline for Claude Code (and the Grok CLI). Claude Code’s terminal reports can supply usage values. Their acquisition time remains unknown. `install.sh` links it at `~/.local/bin/usage-touchbar-statusline`, a space-free path to the reader inside the installed app. In `~/.claude/settings.json`:

```json
"statusLine": { "type": "command", "command": "~/.local/bin/usage-touchbar-statusline" }
```

## Build only

```bash
./build-provider.sh --output "$PWD/build/UsageTouchBar.app"
```

The output path must be absolute and end in `.app`. The build copies `statusline/statusline.sh` into the bundle's `Contents/Resources` (only verification builds take `--test --reader PATH`), compiles `provider-ui/` and the nested launcher from `launcher/`, ad-hoc signs the launcher and then the bundle and verifies the signature.

## Tests

```bash
tests/run_all.sh
```

Runs the reader and app behaviour tests against a copy of the reader and a separately identified verification build, using synthetic data served on 127.0.0.1. No sign-ins or network access are needed; macOS with the Xcode Command Line Tools is. CI runs the same script on every push and pull request.

## Layout

| Path | Role |
|---|---|
| `provider-ui/main.swift` | The app: Touch Bar strip, menu, refresh scheduling, cache watcher. |
| `provider-ui/UsageNotifications.swift` | Limit and monitoring-gap notifications with a persistent de-duplication ledger. |
| `provider-ui/Lifecycle.swift` | Shared by app and launcher: single-instance lock, Quit intent, launcher state files, process detection. |
| `launcher/main.swift`, `launcher/Info.plist` | The nested launcher: detects work, opens the app, honours Quit, bounds crash recovery. |
| `statusline/statusline.sh` | The usage reader (Python 3): provider requests, back-off, cache, terminal statusline. |
| `install.sh`, `build-provider.sh` | Install/uninstall; the build. |
| `Info.plist`, `TouchBarPrivate.h` | Bundle metadata; private Touch Bar API declarations. |

## Private APIs

The system-modal strip and Control Strip button use undocumented AppKit and `DFRFoundation` calls (`presentSystemModalTouchBar:systemTrayItemIdentifier:`, `addSystemTrayItem:`, `DFRElementSetControlStripPresenceForIdentifier`). They are resolved at runtime and fail quietly if missing. The ✕ close box cannot be hidden for a background accessory app.

## License

MIT. See [LICENSE](LICENSE).
