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
# Names that older cache until its import completes, so an interrupted install resumes it.
PENDING_NOTE="${HOME}/Library/Application Support/UsageTouchBar/legacy-cache-pending"

# Empty output, not a failure, when the agent is not loaded (pipefail would otherwise end the script).
loaded_program() { launchctl print "${DOMAIN}/${LABEL}" 2>/dev/null | awk -F' = ' '/^\tprogram = /{print $2; exit}' || true; }
loaded_pid() { launchctl print "${DOMAIN}/${LABEL}" 2>/dev/null | awk -F' = ' '/^\tpid = /{print $2; exit}' || true; }
plist_program() { [[ -f "$PLIST" ]] && plutil -extract ProgramArguments.0 raw "$PLIST" 2>/dev/null || true; }

# Never take over an agent of the same name that runs a different copy. Installs from before
# the launcher ran the UI directly; both belong to this app.
legacy_reader=''
verify_targets() {
 local target recorded
 if [[ -e "$APP" || -L "$APP" ]]; then
  [[ ! -L "$APP" && -d "$APP" && -f "$EXE" && -x "$EXE" && ! -L "$EXE" &&
     "${EXE:A}" == "$EXE" && "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist" 2>/dev/null)" == "$LABEL" &&
     "$(plutil -extract CFBundleExecutable raw "$APP/Contents/Info.plist" 2>/dev/null)" == UsageTouchBar ]] || return 1
  recorded="$(plutil -extract UsageReaderPath raw "$APP/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$recorded" == /*/statusline/statusline.sh && -z "$legacy_reader" ]]; then legacy_reader="$recorded"; fi
 fi
 if [[ -e "$STATUSLINE_LINK" || -L "$STATUSLINE_LINK" ]]; then
  target="$(readlink "$STATUSLINE_LINK")" || return 1
  [[ "$target" == "$BUNDLED_READER" || "$target" == "${ROOT}/statusline/statusline.sh" || "$target" == "$legacy_reader" ]] || return 1
 fi
 [[ ! -L "$PLIST" && ( ! -e "$PLIST" || -n "$(plist_program)" ) ]] || return 1
 for target in "$(loaded_program)" "$(plist_program)"; do
  [[ -z "$target" || "$target" == "$EXE" || "$target" == "$LAUNCHER" ]] || return 1
 done
}
preflight() {
 verify_targets || { print -u2 'Unrecognized UsageTouchBar app, agent or reader link. Check ownership before retrying.'; return 1; }
}
preflight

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
 /usr/bin/swift - "$UI_RECORD" "$EXE" <<'SWIFT' || { print -u2 'Cannot confirm UI exit. Quit UsageTouchBar and retry.'; return 1; }
import Foundation
import Darwin

struct Record: Decodable {
    struct Process: Decodable {
        let pid: Int32
        let startSeconds, startMicroseconds: UInt64
        let executablePath: String
    }
    let process: Process
}
let executable = CommandLine.arguments[2]
func matches(_ pid: pid_t) -> Bool {
    var path = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path) == executable
}
func running() -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 65536)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard count > 0, count < pids.count else { exit(1) }
    return pids.prefix(Int(count)).filter(matches)
}
let size = Int32(MemoryLayout<proc_bsdinfo>.size)
func stillRunning(_ record: Record.Process) -> Bool {
    var info = proc_bsdinfo()
    guard proc_pidinfo(record.pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
        if kill(record.pid, 0) == -1 && errno == ESRCH { return false }
        exit(1)
    }
    // A reaped, zombie or recycled PID no longer executes this instance.
    if info.pbi_status == SZOMB || info.pbi_start_tvsec != record.startSeconds ||
       info.pbi_start_tvusec != record.startMicroseconds { return false }
    guard info.pbi_uid == getuid(), matches(record.pid) else { exit(1) }
    return true
}
let live = running()
guard let record = try? JSONDecoder().decode(Record.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))).process,
      record.pid > 1, record.executablePath == executable else { exit(live.isEmpty ? 0 : 1) }
if !stillRunning(record) { exit(live.isEmpty ? 0 : 1) }
// Register before TERM. An exit event also confirms exit while a parent has
// yet to reap the child and PID queries can return inconsistent results.
let exited = DispatchSemaphore(value: 0)
let ready = DispatchSemaphore(value: 0)
let source = DispatchSource.makeProcessSource(identifier: record.pid, eventMask: .exit, queue: .global())
source.setRegistrationHandler { ready.signal() }
source.setEventHandler { exited.signal() }
source.activate()
guard ready.wait(timeout: .now() + .seconds(2)) == .success, live == [record.pid],
      stillRunning(record), kill(record.pid, SIGTERM) == 0 else { exit(1) }
let deadline = DispatchTime.now() + .seconds(10)
guard exited.wait(timeout: deadline) == .success, running().isEmpty else { exit(1) }
source.cancel()
SWIFT
}

if [[ "${1:-}" == --uninstall ]]; then
 previous="$(loaded_program)"
 if [[ -n "$previous" ]]; then
  stop_agent || { print -u2 "Could not stop ${LABEL}; nothing was removed."; exit 1; }
 fi
 if ! stop_ui || ! preflight; then
  if [[ "$previous" == "$LAUNCHER" && "$(plist_program)" == "$previous" ]] && preflight; then
   launchctl bootstrap "$DOMAIN" "$PLIST" || print -u2 'Could not restart the launcher.'
  fi
  exit 1
 fi
 rm -f "$PLIST"
 rm -rf "$APP"
 if [[ -L "$STATUSLINE_LINK" ]]; then preflight && rm -f "$STATUSLINE_LINK" || exit 1; fi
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
# Also the cache step's temporary files, all named .legacy-import.<this PID>.*.
trap 'rm -rf "$STAGE"; rm -f -- "$LINK_STAGE" "$NEW_CACHE"/.legacy-import.$$.*(DN) "${NEW_CACHE:h}"/.legacy-import.$$.*(DN); if (( preparing )) && [[ -n "${RECOVERY:-}" ]]; then rm -rf "$RECOVERY"; fi' EXIT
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

# Older installs read through a checkout's reader and kept the cache beside it. One step owns
# importing that cache and switching the terminal link: `prepare` finds the old cache and notes
# it, `import` copies it and publishes the link, `undo` reverses exactly what `import` recorded
# in RECOVERY. The old folder is never written.
cache_step() {
 /usr/bin/python3 - "$1" "${RECOVERY}/cache-step.json" "${APP}/Contents/Info.plist" "$OLD_CACHE" "$NEW_CACHE" \
  "$LINK_STAGE" "$STATUSLINE_LINK" "${RECOVERY}/previous-link" "$IMPORT_MARKER" "$PENDING_NOTE" "$$" "$BUNDLED_READER" "$legacy_reader" "$ROOT/statusline/statusline.sh" <<'PY'
import errno, fcntl, json, os, plistlib, shutil, stat, sys, time

mode, state_path, info, old, cache, staged, link, backup, marker, pending, tag, bundled, legacy, checkout = sys.argv[1:]
# Errors that mean "not a regular file" when opening without following links or blocking.
NOT_REGULAR = (errno.ELOOP, errno.ENXIO, errno.EOPNOTSUPP)
state = {"link_published": False, "cache_created": False, "imported": [], "marker_written": False, "pending_removed": None}


def save():
    with open(state_path + ".tmp", "w") as handle:
        json.dump(state, handle)
    os.replace(state_path + ".tmp", state_path)


def temporary(path):
    """A fresh temporary name beside path. A stale one from a killed run may share its inode
    with a published file, so only its name is removed, never its content rewritten."""
    tmp = os.path.join(os.path.dirname(path), ".legacy-import." + tag + "." + os.path.basename(path))
    if os.path.lexists(tmp):
        os.unlink(tmp)
    return tmp


def write_note(path, text):
    # Rename never nests: a folder at path makes it fail.
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = temporary(path)
    try:
        with open(tmp, "x") as handle:
            handle.write(text + "\n")
        os.replace(tmp, path)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)


def read_note(path):
    try:
        with open(path) as handle:
            return handle.read().rstrip("\n")
    except FileNotFoundError:
        return ""


def hold_locks(folder):
    """LOCK_EX on every regular *.lock in folder, held until the caller closes the descriptors.
    Opens read-only without following links or blocking, so it never creates a lock or waits on
    a FIFO. It never waits while holding: on a busy lock it releases all and tries again, since
    a reader may hold one lock while it waits for another."""
    deadline = time.monotonic() + 20
    held, skipped = {}, set()
    while True:
        fresh = sorted(name for name in os.listdir(folder)
                       if name.endswith(".lock") and name not in held and name not in skipped)
        if not fresh:
            return held  # a re-scan found no new lock
        busy = None
        for name in fresh:
            try:
                fd = os.open(os.path.join(folder, name), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
            except FileNotFoundError:
                continue
            except OSError as error:
                if error.errno not in NOT_REGULAR:
                    raise
                skipped.add(name)
                continue
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                os.close(fd)
                skipped.add(name)
                continue
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                os.close(fd)
                busy = name
                break
            held[name] = fd
        if busy:
            for fd in held.values():
                os.close(fd)
            held.clear()
            if time.monotonic() > deadline:
                sys.exit("An old usage reader still holds " + busy + " after 20 seconds.")
            time.sleep(0.1)


def import_files(folder):
    """Copies each regular file except locks; a name the new cache already has is kept."""
    for name in sorted(os.listdir(folder)):
        if name.endswith(".lock"):
            continue
        tmp = temporary(os.path.join(cache, name))
        try:
            source = os.open(os.path.join(folder, name), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        except FileNotFoundError:
            continue
        except OSError as error:
            if error.errno not in NOT_REGULAR:
                raise
            continue
        try:
            meta = os.fstat(source)
            if not stat.S_ISREG(meta.st_mode):
                continue
            with open(source, "rb", closefd=False) as src, open(tmp, "xb") as dst:
                shutil.copyfileobj(src, dst)
                os.fchmod(dst.fileno(), stat.S_IMODE(meta.st_mode))
                copied = os.fstat(dst.fileno())
            os.utime(tmp, ns=(meta.st_atime_ns, meta.st_mtime_ns))
            try:
                os.link(tmp, os.path.join(cache, name))  # never replaces an existing name
            except FileExistsError:
                continue
            state["imported"].append({"name": name, "inode": copied.st_ino, "device": copied.st_dev})
            save()
        finally:
            os.close(source)
            if os.path.lexists(tmp):
                os.unlink(tmp)


def publish_link():
    if os.path.lexists(link) and (not os.path.islink(link) or os.readlink(link) not in (bundled, legacy, checkout)):
        sys.exit("Reader destination changed during installation.")
    os.replace(staged, link)
    state["link_published"] = True
    save()


if mode == "prepare":
    # The installed app's recorded reader names the old cache; else a note from an interrupted run.
    if os.path.lexists(marker):
        sys.exit(0)
    candidates = []
    try:
        with open(info, "rb") as handle:
            reader = plistlib.load(handle).get("UsageReaderPath")
        if isinstance(reader, str):
            candidates.append(os.path.join(os.path.dirname(reader), "cache"))
    except (OSError, ValueError):
        pass
    candidates.append(read_note(pending))
    found = next((path for path in candidates if os.path.isabs(path) and os.path.isdir(path)), "")
    if found:
        write_note(pending, found)
    print(found)
elif mode == "import":
    save()
    if not old:
        publish_link()
        sys.exit(0)
    held = hold_locks(old)
    try:
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        try:
            os.mkdir(cache)
            state["cache_created"] = True
            save()
        except FileExistsError:
            if not os.path.isdir(cache):
                raise
        import_files(old)
        # Terminal status lines move to the new reader only once the cache is seeded.
        publish_link()
        write_note(marker, old)
        state["marker_written"] = True
        save()
        if os.path.lexists(pending):
            os.unlink(pending)
            state["pending_removed"] = old
            save()
    finally:
        # Accepted: an old reader already blocked on one of these locks writes the old cache after release.
        for fd in held.values():
            os.close(fd)
elif mode == "undo":
    try:
        with open(state_path) as handle:
            state = json.load(handle)
    except FileNotFoundError:
        sys.exit(0)  # the import step never started

    def restore_link():
        if not state["link_published"]:
            return
        if os.path.lexists(link) and (not os.path.islink(link) or os.readlink(link) != bundled):
            raise OSError("Reader destination changed during rollback.")
        if os.path.lexists(backup):
            # Copied beside the link first, so the rename stays on one volume.
            if os.path.lexists(staged):
                os.unlink(staged)
            shutil.copy2(backup, staged, follow_symlinks=False)
            os.replace(staged, link)
        elif os.path.lexists(link):
            os.unlink(link)

    def remove_imported():
        for row in state["imported"]:
            path = os.path.join(cache, row["name"])
            try:
                current = os.lstat(path)
            except FileNotFoundError:
                continue
            # A reader that replaced the file since owns it now.
            if (current.st_ino, current.st_dev) == (row["inode"], row["device"]):
                os.unlink(path)

    def remove_marker():
        if state["marker_written"] and os.path.lexists(marker):
            os.unlink(marker)

    def keep_pending():
        if state["pending_removed"]:
            write_note(pending, state["pending_removed"])  # the next run imports again

    def remove_cache():
        if state["cache_created"]:
            try:
                os.rmdir(cache)
            except OSError as error:
                if error.errno not in (errno.ENOTEMPTY, errno.ENOENT):
                    raise

    failures = []
    for action in (restore_link, remove_imported, remove_marker, keep_pending, remove_cache):
        try:
            action()
        except OSError as error:
            failures.append(str(error))
    if failures:
        sys.exit("Undoing the cache import failed: " + "; ".join(failures))
else:
    sys.exit("unknown cache step " + mode)
PY
}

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
# The old cache, unless already imported (IMPORT_MARKER); noted now so an interrupted run resumes.
OLD_CACHE=''
OLD_CACHE="$(cache_step prepare)"

mutated=0
previous_pid=''
swap() {
 preflight || return 1
 previous_pid="$(loaded_pid)"
 if (( was_loaded )); then stop_agent || return 1; fi
 stop_ui && preflight || return 1
 mutated=1
 rm -rf "$APP" || return 1
 mv "$NEW_APP" "$APP" || return 1
 cp "${STAGE}/agent.plist" "$PLIST" || return 1
 chmod 644 "$PLIST" || return 1
 # Imports the old cache under its readers' locks, then moves terminal status lines to the new reader.
 cache_step import || return 1
 launchctl bootstrap "$DOMAIN" "$PLIST" || return 1
}

restore() {
 local ok=1
 preflight || { print -u2 "Recovery retained in $RECOVERY"; return 1; }
 if (( ! mutated )); then
  if (( was_loaded )) && [[ -z "$(loaded_program)" && "$previous_program" == "$LAUNCHER" ]]; then
   launchctl bootstrap "$DOMAIN" "$RECOVERY/restart.plist" || { print -u2 "Recovery retained in $RECOVERY"; return 1; }
  fi
  rm -rf "$RECOVERY"
  return 0
 fi
 # The previous job may have left launchd but still be exiting; never replace files under it.
 if { [[ -n "$(loaded_program)" ]] && ! stop_agent; } || { [[ -n "$previous_pid" ]] && kill -0 "$previous_pid" 2>/dev/null; }; then
  print -u2 "Could not stop ${LABEL}; the previous install's files are kept in ${RECOVERY} (previous.app, previous.plist, restart.plist)."
  return
 fi
 stop_ui && preflight || { print -u2 "Recovery retained in $RECOVERY"; return 1; }
 # Undo exactly what the cache step recorded (link, imported files, marker), so the next install imports again.
 cache_step undo || ok=0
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
