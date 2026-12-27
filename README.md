# Touchbar UsageMaxxing

A macOS menu-bar accessory that keeps Claude, Codex, and Grok plan usage on the MacBook Pro Touch Bar as three meter tiles. Claude and Codex show both windows, and Grok shows its weekly allowance.

![The Touch Bar strip as three tiles: Claude at 51% of its 5-hour window with 59m left and 30% weekly; Codex at 27% with 59m left and 17% weekly; Grok at 18% weekly](docs/touchbar-strip.png)

## What it shows

- **Tiles:** Claude and Codex each get two fifths of the strip and Grok one fifth (243.5, 243.5 and 122 points on a 621-point Touch Bar). A tile's background fills with its weekly usage, with a brighter rail along the bottom, and a pair of white **pace notches** marks how much of the week has passed. Fill past the notches means you are spending faster than the week.
- **Inside a tile:** the 5-hour window as five thin segments (20% each), its percent and time until reset; then the time left to that provider's weekly reset (`4d`, under a day `20h`, under an hour `45m`; `7D` when the reset is unknown) and the weekly percent. Grok keeps one decimal (its page shows the exact value). When a tile runs short of room it drops that weekly label first, then shows one `↻` for two stale windows (and Grok a whole percent, so its name stays), and finally drops the 5-hour segments.
- **Colors** come from the reader: weekly usage turns yellow at 70% and red at 80% on the strip and in the terminal. Whole weekly percentages round down. Five-hour colors still change at 50% and 80%. Fresh Claude and Codex readings at 100% with a known reset show `Limit` and the reset time (the weekly one as its day when space is short).
- **Freshness:** each stale meter keeps its last percentage, dims, and shows an amber `↻`; its age, such as `↻ 12m`, is on the provider pages and in the Usage menu. The tile says `Loading` while its first reading runs and `↻` while it waits to retry with nothing to show; Grok shows `7D —` after its weekly reset until the next reading. The Usage menu explains missing or expired windows, reader credential failures, and retry timing.
- **Pace:** each provider is read every 60 seconds (30 near a limit). When Claude's usage endpoint refuses a request (HTTP 429), Claude slows to 2 minutes or more and keeps the pace that works; after a run of successes (10 at first) it tries the next faster pace; each refused try doubles the run it waits for next time (up to 120 successes), a try that holds halves it, and Claude goes back to its 60 or 30 second target by itself when the endpoint allows. A reading counts as fresh at the pace it is allowed, never when older than 5 minutes, and a tap while Claude is slowed down makes no request before its next allowed time, which the Usage menu shows.
- **Tap the left half of Claude** to refresh all three, or join a reading already in progress. The tiles brighten for a moment; once all three readings have landed (at most 1.5 seconds), the rings sweep Claude, Codex, Grok: green when the reading is fresh, amber when the refresh failed, the server asked to wait, or the reading it kept is past its freshness target. A Grok CLI that is closed does not turn Grok's ring amber while its sign-in is missing or expired. **Refresh now** in the Usage menu rings the tiles the same way.
- **Tap the right half of Claude, or Codex or Grok,** to open its page: the tile grows to fill the strip and quietly refreshes that provider. Claude's halves meet at the exact middle of its tile, with no marker. Claude and Codex show time left before each exact local reset. If space runs short, the weekly countdown goes first. Opening Usage updates ages and retry times from cached readings. The Grok page shows the weekly total with Grok Bot's share inside the fill (light blue), the other products that used some of the allowance (rows that do not fit are counted as `+N`), and the reset time; it says "Bot share unavailable" when the reader has no product data for this week, and shows a stale share dimmed with its age. A page returns to the tiles after 6 seconds (no countdown is drawn), or at once on a tap. With Reduce Motion on, pages switch without animating and rings show for a moment without fading.
- **Control Strip button** (a two-bar glyph of Claude and Codex weekly windows) brings the strip back.
- **Claude and Codex notifications** (optional): a banner at 90% of the 5-hour window or 98% of the weekly window, and a "monitoring delayed" banner when a provider near its limit has gone without fresh data for two and a half times its pace, but never less than three or more than five minutes: three minutes at the normal pace, five minutes while Claude is slowed to 2 minutes or more. Limit warnings require a fresh reading tied to the current account and reset window. App logs record acquisition, scheduling, and any delivery time reported by macOS.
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

An unrecognized app, reader link or login agent stops the install or removal. Check ownership before moving any conflicting file. If the UI cannot be identified or stays open after ten seconds, quit UsageTouchBar and retry. The installer never forces it to quit.

`install.sh` builds the app into `~/Applications/UsageTouchBar.app`, ad-hoc signs it, and registers a LaunchAgent (`local.agents.usagetouchbar`) that runs a small launcher inside the app (`Contents/Library/LoginItems/UsageTouchBarLauncher.app`) at login. The launcher watches for Claude, Codex and Grok work, opens the app when work starts, and reopens it after a crash: after three tries without the app staying up for a minute (each reopen is a try, and so is an open that fails or times out) it stops, and tries again only when Claude, Codex or Grok work starts at least 10 minutes later (or when you open it yourself or log in again). The app ships its own copy of the reader (`statusline/statusline.sh`, in `Contents/Resources`), so moving or deleting this folder does not affect it; run `./install.sh` again to update. `./install.sh --uninstall` removes the app and the agent.

**Quit** closes the app and keeps it closed while the sessions already open keep running, across wake and launcher restarts. A newly started desktop app or CLI session opens it again, as does opening `UsageTouchBar.app` yourself (Finder, Spotlight or `open`). To clear the strip for a moment without quitting, use **Hide Touch Bar overlay** from the `Usage` menu. To get banners, click the notifications item in the same menu; if notifications were declined earlier, it opens System Settings → Notifications.

Logs: `~/Library/Logs/UsageTouchBar/events.jsonl` (app events, one JSON object per line, appended; about 1 MB plus one older file, `events.jsonl.1`) and `launcher.jsonl` beside it. A cache re-read is logged only when it changed what the strip (or an open page) shows, with a count of the quiet ones since. Older versions wrote `events.json`, which is left in place and no longer written. State: `~/Library/Application Support/UsageTouchBar/`.

## Sign-in and privacy

The reader (`statusline/statusline.sh`) asks each provider's own usage endpoint for your plan usage and keeps the results in `~/Library/Application Support/UsageTouchBar/cache/`. It needs no API keys of its own; it uses the sign-ins already on this Mac:

- **Claude:** Claude Code's sign-in (the `Claude Code-credentials` Keychain item, or `~/.claude/.credentials.json`), or the token of a Claude desktop app Code session that is running, read in memory and never stored. When the terminal sign-in has expired, the reader can renew it the way Claude Code does and save it back to the same Keychain item (off by default; see below); macOS may ask once to allow Keychain access. The app also watches Claude Desktop’s local version 2 usage history for newer readings matched to the Claude account and organization. These samples can appear during direct-reader cooldowns. Desktop may pause sampling, and its history omits resets. A sample without a verified reset can show its percentage and age, with threshold warnings withheld.
- **Codex:** `~/.codex/auth.json` from the Codex CLI or app. After a direct 401, a compatible native Codex app-server can supply a bounded read using `account/rateLimits/read` if the workspace and both usage windows can be verified. That helper uses a temporary local profile with the current access grant and no refresh credential. It connects to the same ChatGPT backend as the direct reader.
- **Grok:** its CLI sign-in in `$GROK_HOME/auth.json`, by default `~/.grok/auth.json`.

The Touch Bar's requests go only to `api.anthropic.com`, `platform.claude.com` (renewal), `chatgpt.com` and `cli-chat-proxy.grok.com` (Grok weekly usage). Only the detailed Grok CLI statusline also asks `grok.com/rest/subscriptions` (plan details) with the Grok sign-in. Tokens are never printed or logged. Reset times are shown in the Mac's time zone.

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

For the same 50-column footer in Claude Code, Grok and Codex, run `install.sh` first, then install the terminal formatter from this checkout:

```sh
install -m 755 statusline/terminal.py ~/.local/bin/usage-terminal
```

Use `~/.local/bin/usage-terminal` as the command in Claude Code's `statusLine` and Grok's `[ui.status_line]` (both use type `command`). For Codex CLI with custom status line support, run `codex mcp add usage-terminal -- "$HOME/.local/bin/usage-terminal" --codex`, restart Codex and select **Usage · Quiet track** under `/statusline` → **Choose a status line provider**. Codex sends the local provider a snapshot of the current thread and account. The provider formats it in memory without additional network requests.

The meters show percent used and time until reset for five hours and seven days (weekly only for Grok). `ctx` is the percentage of the current conversation's context window used. A dash means unavailable, including before the first context report. The terminal formatter depends on the installed reader link. Recopy it after formatter updates. Before uninstalling the app, restore the old commands or remove them, select Codex's default status line, run `codex mcp remove usage-terminal` and remove the optional formatter.

### Detailed statusline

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
python3 -B tests/test_installer.py  # disposable home, launchctl substitute and fixture processes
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
