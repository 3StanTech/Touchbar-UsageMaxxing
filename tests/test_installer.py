"""Standalone macOS installer exercise. All destinations and processes are disposable."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import select
import shutil
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
child = r'''
#include <libproc.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>
static volatile sig_atomic_t stopped;
void stop(int sig) { stopped = 1; }
int main(int argc, char **argv) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, sizeof info) != sizeof info) return 2;
    signal(SIGTERM, argv[1][0]=='r' ? SIG_IGN : stop);
    printf("%llu %llu\n", info.pbi_start_tvsec, info.pbi_start_tvusec);
    fflush(stdout);
    while (!stopped) pause();
    if (argv[1][0]=='d') usleep(500000);
    return 0;
}
'''


def manifest(folder):
    return {str(p.relative_to(folder)): os.readlink(p) if p.is_symlink() else
            hashlib.sha256(p.read_bytes()).hexdigest()
            for p in folder.rglob('*') if p.is_symlink() or p.is_file()}


with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp).resolve()
    home, work = base/'home', base/'checkout'
    home.mkdir()
    work.mkdir()
    shutil.copy2(repo/'install.sh', work)
    (work/'statusline').mkdir()
    shutil.copy2(repo/'statusline/statusline.sh', work/'statusline')
    app = home/'Applications/UsageTouchBar.app'
    exe = app/'Contents/MacOS/UsageTouchBar'
    info = app/'Contents/Info.plist'
    link = home/'.local/bin/usage-touchbar-statusline'
    record = home/'Library/Application Support/UsageTouchBar/ui-instance.json'
    record.parent.mkdir(parents=True)
    link.parent.mkdir(parents=True)
    app.parent.mkdir()
    staged = base/'UsageTouchBar.app'
    subprocess.run([repo/'build-provider.sh', '--output', staged], check=True, timeout=150)
    subprocess.run(['cc', '-x', 'c', '-', '-o', base/'child'], input=child, text=True, check=True, timeout=30)
    for name, script in {
        'build-provider.sh': 'cp -Rp "$TMPDIR/UsageTouchBar.app" "$2"',
        'launchctl': '''echo "$1" >> "$TMPDIR/actions"
case "$1" in
 print) test -f "$TMPDIR/loaded" || exit 1
        printf '\\tprogram = %s\\n' "$HOME/Applications/UsageTouchBar.app/Contents/Library/LoginItems/UsageTouchBarLauncher.app/Contents/MacOS/UsageTouchBarLauncher" ;;
 bootout) rm "$TMPDIR/loaded" ;;
 bootstrap) exit "$FAIL" ;;
 *) exit 2 ;;
esac''',
    }.items():
        (work/name).write_text('#!/bin/sh\n'+script+'\n')
        (work/name).chmod(0o755)
    env = dict(PYTHONDONTWRITEBYTECODE='1', CLANG_MODULE_CACHE_PATH=str(base/'modules'), PATH=f'{work}:/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(home), TMPDIR=str(base))
    if subprocess.check_output(['/bin/zsh','-fc','whence -p launchctl'], env=env, text=True).strip() != str(work/'launchctl'):
        raise RuntimeError('launchctl is not isolated')

    def run(name, uninstall=False, failure=False, rollback=False):
        loaded = (base/"loaded").exists()
        before = manifest(home)
        (base/'actions').write_text('')
        result = subprocess.run(['/bin/zsh', '-f', work/'install.sh'] + (['--uninstall'] if uninstall else []),
                                env=dict(env, FAIL=str(int(rollback))), cwd=work, text=True,
                                capture_output=True, timeout=55)
        assert (result.returncode != 0) == failure, (name, result.stderr)
        if failure:
            after = manifest(home)
            assert before == after, (name, [k for k in before.keys() | after.keys() if before.get(k) != after.get(k)][:6], result.stderr)
        actions = (base/'actions').read_text().splitlines()
        assert actions.count('bootstrap') == int(loaded or rollback or not (failure or uninstall)), (name, actions, result.stderr)
        if loaded:
            assert actions.count('bootout') == 1 and actions.index('bootout') < actions.index('bootstrap')
        print('PASS', name, 'unchanged' if failure else 'updated', sorted(set(actions)), flush=True)

    app.write_text('foreign')
    run('file', failure=True)
    app.unlink()
    app.symlink_to(staged)
    run('symlink app', True, True)
    app.unlink()
    shutil.copytree(staged, app)
    metadata = plistlib.loads(info.read_bytes())
    info.write_bytes(plistlib.dumps(dict(metadata, CFBundleIdentifier='foreign')))
    run('foreign app', failure=True)
    info.write_bytes(plistlib.dumps(metadata))
    link.write_text('foreign')
    run('foreign reader', failure=True)
    link.unlink()
    link.symlink_to(base/'foreign')
    run('foreign link', True, True)
    link.unlink()
    legacy = base/'old/statusline/statusline.sh'
    info.write_bytes(plistlib.dumps(dict(metadata, UsageReaderPath=str(legacy))))
    link.symlink_to(legacy)
    run('rollback', failure=True, rollback=True)
    run('legacy upgrade')
    assert os.readlink(link) == str(app/'Contents/Resources/statusline.sh')
    run('current upgrade')
    for mode in ('normal', 'delayed', 'refused', 'stale'):
        exe.unlink()
        shutil.copy2(base/'child', exe)
        proc = subprocess.Popen([exe, mode], stdout=subprocess.PIPE, text=True)
        try:
            if not select.select([proc.stdout], [], [], 5)[0]:
                raise TimeoutError('fixture process did not report its start time')
            seconds, micros = map(int, proc.stdout.readline().split())
            record.write_text(json.dumps(dict(process=dict(pid=proc.pid, startSeconds=seconds,
                startMicroseconds=micros + int(mode == 'stale'), executablePath=str(exe)))))
            refuse = mode in ('refused', 'stale')
            if mode == 'refused':
                (base/'loaded').touch()
            run(mode, uninstall=mode == 'stale', failure=refuse)
            if refuse:
                assert proc.poll() is None
            else:
                assert proc.wait(timeout=2) == 0
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    run('uninstall', True)
    assert not app.exists() and not link.is_symlink()
