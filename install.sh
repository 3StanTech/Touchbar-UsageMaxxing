#!/bin/zsh
# Build the app into ~/Applications and run its launcher at login. --uninstall removes both.
set -euo pipefail
ROOT="${0:A:h}"
LABEL=local.agents.usagetouchbar
APP="${HOME}/Applications/UsageTouchBar.app"
EXE="${APP}/Contents/MacOS/UsageTouchBar"
LAUNCHER="${APP}/Contents/Library/LoginItems/UsageTouchBarLauncher.app/Contents/MacOS/UsageTouchBarLauncher"
PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
DOMAIN="gui/$(id -u)"
UI_RECORD="${HOME}/Library/Application Support/UsageTouchBar/ui-instance.json"
# A space-free path terminal status lines can call (Claude Code, Grok CLI); it points at the reader inside the app.
STATUSLINE_LINK="${HOME}/.local/bin/usage-touchbar-statusline"
BUNDLED_READER="${APP}/Contents/Resources/statusline.sh"
# The reader's cache, shared by the app and terminal status lines.
NEW_CACHE="${HOME}/Library/Application Support/UsageTouchBar/cache"
# Written once an older install's cache has been imported into NEW_CACHE.
IMPORT_MARKER="${HOME}/Library/Application Support/UsageTouchBar/legacy-cache-imported"

# Empty output, not a failure, when the agent is not loaded (pipefail would otherwise end the script).
loaded_program() { launchctl print "${DOMAIN}/${LABEL}" 2>/dev/null | awk -F' = ' '/^\tprogram = /{print $2; exit}' || true; }
loaded_pid() { launchctl print "${DOMAIN}/${LABEL}" 2>/dev/null | awk -F' = ' '/^\tpid = /{print $2; exit}' || true; }
plist_program() { [[ -f "$PLIST" ]] && plutil -extract ProgramArguments.0 raw "$PLIST" 2>/dev/null || true; }

# Never take over an agent of the same name that runs a different copy. Installs from before
# the launcher ran the UI directly; both belong to this app.
for current in "$(loaded_program)" "$(plist_program)"; do
 [[ -z "$current" || "$current" == "$EXE" || "$current" == "$LAUNCHER" ]] \
  || { print -u2 "${LABEL} already runs ${current}; leaving it alone."; exit 1; }
done

# launchctl bootout returns before the job's process has exited, and bootstrapping the same
# label in that window fails with error 5. Wait until the label is gone and the process exited.
stop_agent() {
 local pid n=0
 pid="$(loaded_pid)"
 launchctl bootout "${DOMAIN}/${LABEL}" || return 1
 while launchctl print "${DOMAIN}/${LABEL}" >/dev/null 2>&1 || { [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; }; do
  (( ++n <= 100 )) || { print -u2 "${LABEL} did not stop within 10 seconds."; return 1; }
  sleep 0.1
 done
}

# The launcher opens the UI through LaunchServices, so stopping the agent leaves the UI running.
# Stop exactly the UI this app recorded, and only while that PID still runs this app's executable.
stop_ui() {
 local pid n=0
 [[ -f "$UI_RECORD" ]] || return 0
 pid="$(plutil -extract process.pid raw "$UI_RECORD" 2>/dev/null)" || return 0
 [[ "$pid" == <-> && "$(ps -o comm= -p "$pid" 2>/dev/null)" == "$EXE" ]] || return 0
 kill -TERM "$pid" 2>/dev/null || return 0
 while kill -0 "$pid" 2>/dev/null; do
  (( ++n <= 100 )) || { kill -KILL "$pid" 2>/dev/null || true; break; }
  sleep 0.1
 done
}

if [[ "${1:-}" == --uninstall ]]; then
 if [[ -n "$(loaded_program)" ]]; then
  stop_agent || { print -u2 "Could not stop ${LABEL}; nothing was removed."; exit 1; }
 fi
 stop_ui
 rm -f "$PLIST"
 rm -rf "$APP"
 # Also the link older installs made into the checkout.
 case "$(readlink "$STATUSLINE_LINK" 2>/dev/null || true)" in
  "$BUNDLED_READER"|"${ROOT}/statusline/statusline.sh") rm -f "$STATUSLINE_LINK";;
 esac
 print 'Removed UsageTouchBar.'
 exit 0
fi

xcrun --find swiftc >/dev/null 2>&1 || { print -u2 'Install the Xcode Command Line Tools first: xcode-select --install'; exit 1; }
[[ -x /usr/bin/python3 ]] || { print -u2 'python3 is missing; it comes with the Xcode Command Line Tools.'; exit 1; }

mkdir -p "${APP:h}" "${PLIST:h}"

# Build and verify the replacement beside the installed app first, so a failed build
# never touches the running agent.
STAGE="$(mktemp -d "${APP:h}/.UsageTouchBar-install.XXXXXX")"
preparing=0
LINK_STAGE="${STATUSLINE_LINK}.installing.$$"
IMPORT_STAGE="${NEW_CACHE:h}/.cache-import.$$"
trap 'rm -rf "$STAGE" "$IMPORT_STAGE"; rm -f "$LINK_STAGE"; if (( preparing )) && [[ -n "${RECOVERY:-}" ]]; then rm -rf "$RECOVERY"; fi' EXIT
NEW_APP="${STAGE}/UsageTouchBar.app"
"${ROOT}/build-provider.sh" --output "$NEW_APP"
[[ -x "${NEW_APP}/Contents/MacOS/UsageTouchBar" && -x "${NEW_APP}/${LAUNCHER#${APP}/}" ]] \
 || { print -u2 'The new build is missing the app or its launcher; nothing was changed.'; exit 1; }
codesign --verify --deep --strict "$NEW_APP" || { print -u2 'The new build is not validly signed; nothing was changed.'; exit 1; }
[[ -x "${NEW_APP}/Contents/Resources/statusline.sh" ]] && cmp -s "${ROOT}/statusline/statusline.sh" "${NEW_APP}/Contents/Resources/statusline.sh" \
 || { print -u2 'The new build does not carry this folder'"'"'s reader; nothing was changed.'; exit 1; }
cat > "${STAGE}/agent.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>KeepAlive</key>
	<true/>
	<key>Label</key>
	<string>${LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${LAUNCHER}</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>
</dict>
</plist>
PLIST
plutil -lint -s "${STAGE}/agent.plist"

# Rollback state is prepared before anything is stopped. It lives outside STAGE, so the
# exit cleanup can never delete it once the swap begins; it is removed after a clean install
# or restore, and also when preparation fails before anything has been stopped.
RECOVERY="$(mktemp -d "${TMPDIR:-/tmp}/usagetouchbar-recovery.XXXXXX")"
preparing=1
was_loaded=0
previous_program="$(loaded_program)"
[[ -z "$previous_program" ]] || was_loaded=1
if [[ -e "$APP" ]]; then cp -Rp "$APP" "${RECOVERY}/previous.app"; fi
if [[ -f "$PLIST" ]]; then cp -p "$PLIST" "${RECOVERY}/previous.plist"; fi
# Restarts a loaded agent that had no plist, with the program it was running (UI or launcher).
sed "s|<string>${LAUNCHER}</string>|<string>${previous_program:-$LAUNCHER}</string>|" "${STAGE}/agent.plist" > "${RECOVERY}/restart.plist"
# The terminal link is staged now and swapped in by rename, so it changes with the app.
mkdir -p "${STATUSLINE_LINK:h}"
if [[ -e "$STATUSLINE_LINK" || -L "$STATUSLINE_LINK" ]]; then cp -Pp "$STATUSLINE_LINK" "${RECOVERY}/previous-link"; fi
ln -sfn "$BUNDLED_READER" "$LINK_STAGE"
# Older installs read through a checkout's reader and kept the cache beside it. Its throttle
# state and request logs are imported once (IMPORT_MARKER); the old folder is never changed.
OLD_CACHE=''
if [[ ! -e "$IMPORT_MARKER" && -f "${APP}/Contents/Info.plist" ]]; then
 OLD_READER="$(plutil -extract UsageReaderPath raw "${APP}/Contents/Info.plist" 2>/dev/null || true)"
 [[ -z "$OLD_READER" || ! -d "${OLD_READER:h}/cache" ]] || OLD_CACHE="${OLD_READER:h}/cache"
fi
# Exactly what this run changed, so restore() undoes only that.
link_swapped=0
created_cache_dir=0
created_marker=0
imported=()

# Waits until no old reader holds a lock in the old cache (an in-flight terminal request
# finishes writing first). Opens the lock files read-only and never creates one.
drain_old_cache() {
 python3 - "$OLD_CACHE" <<'PY'
import fcntl, glob, os, sys, time
deadline = time.monotonic() + 20
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.lock"))):
    fd = os.open(path, os.O_RDONLY)
    try:
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    sys.exit("An old usage reader still holds " + os.path.basename(path))
                time.sleep(0.1)
    finally:
        os.close(fd)
PY
}

# Copies the old cache's files that the new cache does not have yet; never replaces a file.
import_old_cache() {
 local file name
 drain_old_cache || return 1
 [[ -d "$NEW_CACHE" ]] || { mkdir -p "$NEW_CACHE" && created_cache_dir=1; } || return 1
 mkdir "$IMPORT_STAGE" || return 1
 # "/." copies the folder's contents, also when the old cache is itself a symlink.
 cp -Rp "${OLD_CACHE}/." "$IMPORT_STAGE" || return 1
 for file in "$IMPORT_STAGE"/*(DN); do
  name="${file:t}"
  [[ -e "${NEW_CACHE}/${name}" || -L "${NEW_CACHE}/${name}" ]] && continue
  mv -n "$file" "${NEW_CACHE}/${name}" || return 1
  imported+=("${NEW_CACHE}/${name}")
 done
 rm -rf "$IMPORT_STAGE" || return 1
 print -r -- "${OLD_CACHE}" > "$IMPORT_MARKER" || return 1
 created_marker=1
}

previous_pid=''
swap() {
 previous_pid="$(loaded_pid)"
 if (( was_loaded )); then stop_agent || return 1; fi
 stop_ui
 rm -rf "$APP" || return 1
 mv "$NEW_APP" "$APP" || return 1
 cp "${STAGE}/agent.plist" "$PLIST" || return 1
 chmod 644 "$PLIST" || return 1
 # Terminal status lines move to the new reader before the import, so no new old-reader
 # request starts while the old cache is copied.
 mv -f "$LINK_STAGE" "$STATUSLINE_LINK" || return 1
 link_swapped=1
 if [[ -n "$OLD_CACHE" ]]; then import_old_cache || return 1; fi
 launchctl bootstrap "$DOMAIN" "$PLIST" || return 1
}

restore() {
 local ok=1
 # The previous job may have left launchd but still be exiting; never replace files under it.
 if { [[ -n "$(loaded_program)" ]] && ! stop_agent; } || { [[ -n "$previous_pid" ]] && kill -0 "$previous_pid" 2>/dev/null; }; then
  print -u2 "Could not stop ${LABEL}; the previous install's files are kept in ${RECOVERY} (previous.app, previous.plist, restart.plist)."
  return
 fi
 stop_ui
 # Undo the import (only the files this run added), so the next install imports again.
 if (( created_marker )); then rm -f "$IMPORT_MARKER" || ok=0; fi
 if (( ${#imported} )); then rm -f -- "${imported[@]}" || ok=0; fi
 rm -rf "$IMPORT_STAGE" || ok=0
 if (( created_cache_dir )); then rmdir "$NEW_CACHE" 2>/dev/null || true; fi
 if (( link_swapped )); then
  if [[ -e "${RECOVERY}/previous-link" || -L "${RECOVERY}/previous-link" ]]; then mv -f "${RECOVERY}/previous-link" "$STATUSLINE_LINK" || ok=0
  else rm -f "$STATUSLINE_LINK" || ok=0
  fi
 fi
 rm -rf "$APP" || ok=0
 if [[ -e "${RECOVERY}/previous.app" ]]; then cp -Rp "${RECOVERY}/previous.app" "$APP" || ok=0; fi
 if [[ -f "${RECOVERY}/previous.plist" ]]; then cp -p "${RECOVERY}/previous.plist" "$PLIST" || ok=0
 elif (( was_loaded )); then cp "${RECOVERY}/restart.plist" "$PLIST" || ok=0
 else rm -f "$PLIST" || ok=0
 fi
 if (( ok && was_loaded )); then launchctl bootstrap "$DOMAIN" "$PLIST" || ok=0; fi
 if (( ok )); then
  rm -rf "$RECOVERY"
  print -u2 'The previous install is back in place.'
 else
  print -u2 "Restoring the previous install failed. Its files are kept in ${RECOVERY} (previous.app, previous.plist, restart.plist)."
 fi
}

preparing=0
if ! swap; then
 print -u2 'Installing the new build failed; restoring the previous install.'
 restore
 exit 1
fi
rm -rf "$RECOVERY"
print "Installed ${APP}. Its launcher starts at login and opens the Touch Bar strip when Claude, Codex or Grok work starts; Quit keeps it closed until new work or a manual open."
print "The usage reader ships inside the app, and its cache is in ${NEW_CACHE}; this folder can move or go away (run ./install.sh again to update)."
print "Terminal status lines can call ${STATUSLINE_LINK}."
