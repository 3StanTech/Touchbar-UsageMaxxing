#!/usr/bin/env python3
"""Launcher rules through the real built verification launcher (no login session or UI needed):
the UI crash budget, which state changes are written, the per-process argv cache and the
launcher log's rotation.

Run: USAGE_TEST_ROOT=<dir> python3 test_lifecycle_rules.py --app <verification .app under root> --out <dir under root>
"""
import argparse, json, os, plistlib, subprocess, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixture_usage import guard  # noqa: E402

p = argparse.ArgumentParser(); p.add_argument('--app', required=True); p.add_argument('--out', required=True); a = p.parse_args()
APP, OUT = guard(a.app), guard(a.out)
OUT.mkdir(parents=True, exist_ok=True)
LAUNCHER = APP / 'Contents/Library/LoginItems/UsageTouchBarLauncher.app'
assert plistlib.loads((LAUNCHER / 'Contents/Info.plist').read_bytes())['CFBundleIdentifier'] == 'local.agents.usagetouchbar.provider-verification.launcher', 'verification launcher required'
EXE = LAUNCHER / 'Contents/MacOS/UsageTouchBarLauncher'
results = []


def check(name, condition, detail=None):
    results.append({'case': name, 'result': 'pass' if condition else 'fail', **({'detail': detail} if not condition else {})})


def run(scenarios, tag, env=None):
    root = OUT / tag; root.mkdir(parents=True, exist_ok=True)
    inp, out = root / 'input.json', root / 'output.json'
    inp.write_text(json.dumps({'scenarios': scenarios}))
    r = subprocess.run([str(EXE), '--lifecycle-rules', str(inp), str(out)], capture_output=True, text=True, timeout=20,
                       env={**os.environ, **(env or {})})
    return r, ({row['name']: row for row in json.loads(out.read_text())} if r.returncode == 0 else {})


def budget(name, events):
    return {'name': name, 'kind': 'budget', 'events': [dict(zip(('at', 'event'), e[:2]), **({'start': e[2]} if len(e) > 2 else {})) for e in events]}


# Crash budget. Times are seconds from the first failure.
T = 1_800_000_000.0
EXHAUSTED_AT = T + 24
scenarios = [
    budget('three failures then new work', [
        (T, 'launch-failed'), (T + 12, 'launch-failed'), (T + 24, 'launch-failed'),
        (T + 300, 'new-identity', T + 299),                        # a CLI 5 min later
        (EXHAUSTED_AT + 599, 'new-identity', EXHAUSTED_AT + 599),  # 1 s short of the cooldown
        (EXHAUSTED_AT + 601, 'new-identity', EXHAUSTED_AT + 601),  # 10 min + 1 s after exhaustion
        (T + 700, 'launch-failed'), (T + 712, 'launch-failed'), (T + 724, 'launch-failed'),
    ]),
    budget('stable UI resets, a shorter run does not', [
        (T, 'launch-failed'), (T + 1, 'ui-up'), (T + 60, 'tick'), (T + 60, 'ui-down'),
        (T + 70, 'launch-failed'), (T + 71, 'ui-up'), (T + 131, 'tick'),
    ]),
    budget('a UI that crashes after 40 s still stops', [
        (T, 'launch-failed'), (T + 40, 'launch-failed'), (T + 80, 'launch-failed'), (T + 3600, 'tick'),
    ]),
    budget('launcher start and manual launch reset', [
        (T, 'launch-failed'), (T + 12, 'launch-failed'), (T + 24, 'launch-failed'), (T + 30, 'launcher-start'),
        (T + 40, 'launch-failed'), (T + 50, 'manual-launch'),
    ]),
    {'name': 'adoption', 'kind': 'adopt', 'cases': [
        {'case': 'manual'},
        {'case': 'launcher on time', 'token': 'a', 'pending': 'a'},
        {'case': 'launcher late', 'token': 'a'},                    # request already timed out
        {'case': 'launcher late, newer request pending', 'token': 'a', 'pending': 'b'},
    ]},
    {'name': 'commit rule', 'kind': 'commit', 'changes': ['identities', 'providers', 'quit', 'launch-request', 'recovery', 'session']},
]

# argv cache: a stable table of 500 processes over 10 scans; then one pid reused, one gone and
# one exec'd in place (same pid and start time, new exec version); unreadable argv is retried.
# A process whose exec version cannot be read is read on every scan and never cached.
NAMES = ['claude', 'codex', 'grok', 'zsh', 'node']
table = [{'pid': 1000 + i, 'start': 5_000_000 + i, 'version': 70_000 + i, 'name': NAMES[i % 5]} for i in range(500)]
changed = {1001: {'start': 5_000_000 + 1 + 99, 'version': 90_001, 'name': 'node'},  # pid reused
           1003: {'version': 90_003, 'name': 'claude'}}                              # zsh exec'd claude
after = [dict(row, **changed.get(row['pid'], {})) for row in table if row['pid'] != 1002]
newcomer = {'pid': 2000, 'start': 6_000_000, 'version': 90_100, 'name': 'claude'}
unreadable = after + [dict(newcomer, name=None)]                                     # its argv read fails once
scenarios.append({'name': 'argv cache', 'kind': 'scan-cache', 'scans': [table] * 10 + [after, after, unreadable, after + [newcomer]]})
scenarios.append({'name': 'argv cache without version', 'kind': 'scan-cache', 'scans': [[{'pid': 3000, 'start': 1, 'name': 'claude'}]] * 3})

# The real scanner path against a live process that execs the same interpreter twice under new
# argv[0] names (pid, start time and executable name all stay the same), as `claude` does when it
# runs its own `ugrep`. zsh, because it execs directly (python's framework stub re-execs itself).
# The child execs only after the sampler has acknowledged its current name, so no timing is assumed.
import tempfile
ACK = Path(tempfile.mkdtemp(prefix='exec-ack-', dir=OUT))   # fresh per run: stale markers would let the child race ahead
EXEC_CHILD = OUT / 'exec-child.zsh'
EXEC_CHILD.write_text(
    'stage=$1 ack=$2\n'
    'for i in {1..500}; do [[ -e $ack/$((stage + 1)) ]] && break; sleep 0.02; done\n'
    '[[ -e $ack/$((stage + 1)) ]] || exit 3\n'   # never advance unacknowledged
    'if (( stage < 2 )); then names=(claude probe-done); exec -a ${names[stage+1]} /bin/zsh -f $0 $((stage + 1)) $ack; fi\n'
    'sleep 5\n')
child = subprocess.Popen(['probe-wrapper', '-f', str(EXEC_CHILD), '0', str(ACK)], executable='/bin/zsh')
scenarios.append({'name': 'native exec', 'kind': 'native-names', 'pid': child.pid, 'expect': 3, 'ack': str(ACK)})

r, out = run(scenarios, 'rules')
child.kill(); child.wait()
check('lifecycle rules run', r.returncode == 0, r.stderr or r.returncode)


def steps(name):
    return [(s['attempts'], s['exhausted'], s['canLaunch'], s['reset']) for s in out.get(name, {}).get('steps', [])]


check('three failed launches exhaust; new work before 10 min does not reset; after 10 min allows one more round of three',
      steps('three failures then new work') == [
          (1, False, True, ''), (2, False, True, ''), (3, True, False, ''),
          (3, True, False, ''), (3, True, False, ''), (0, False, True, 'new-work-after-cooldown'),
          (1, False, True, ''), (2, False, True, ''), (3, True, False, ''),
      ], steps('three failures then new work'))
check('UI up 59 s keeps the attempts; up 60 s resets them',
      steps('stable UI resets, a shorter run does not') == [
          (1, False, True, ''), (1, False, True, ''), (1, False, True, ''), (1, False, True, ''),
          (2, False, True, ''), (2, False, True, ''), (0, False, True, 'stable-ui'),
      ], steps('stable UI resets, a shorter run does not'))
check('a UI that crashes 40 s after each launch is stopped after three tries and stays stopped',
      steps('a UI that crashes after 40 s still stops')[-2:] == [(3, True, False, ''), (3, True, False, '')],
      steps('a UI that crashes after 40 s still stops'))
check('launcher start and manual launch reset the budget',
      steps('launcher start and manual launch reset')[3:] == [(0, False, True, 'launcher-start'), (1, False, True, ''), (0, False, True, 'manual-launch')],
      steps('launcher start and manual launch reset'))

adoption = {c['case']: (c['mode'], c['event'], c['attempts'], c['exhausted'], c['pendingCleared']) for c in out.get('adoption', {}).get('cases', [])}
check('only a UI opened by hand resets a spent budget; a launcher-started UI that comes up late keeps it',
      adoption == {'manual': ('manual', 'manual-ui-launch', 0, False, True),
                   'launcher on time': ('launcher', 'ui-adopted', 3, True, True),
                   'launcher late': ('launcher', 'ui-adopted-late', 3, True, True),
                   'launcher late, newer request pending': ('launcher', 'ui-adopted-late', 3, True, True)}, adoption)

commits = {c['change']: c['needsCommit'] for c in out.get('commit rule', {}).get('commits', [])}
check('identity-only churn is not committed; provider set, Quit, launch, recovery and session changes are',
      commits == {'identities': False, 'providers': True, 'quit': True, 'launch-request': True, 'recovery': True, 'session': True}, commits)

scans = out.get('argv cache', {}).get('scans', [])
check('argv is read once per process: 500 reads, then none for 9 scans',
      [s['reads'] for s in scans[:10]] == [500] + [0] * 9 and all(s['namesMatch'] for s in scans), scans[:10])
check('a reused pid and an exec in place are read again; a vanished pid is dropped',
      len(scans) == 14 and scans[10]['reads'] == 2 and scans[10]['cached'] == 499 and scans[11]['reads'] == 0, scans[10:12])
check('a process without a readable exec version is read on every scan and never cached',
      [(s['reads'], s['cached']) for s in out.get('argv cache without version', {}).get('scans', [])] == [(1, 0)] * 3,
      out.get('argv cache without version'))
native = out.get('native exec', {}).get('names')
check('the live scanner sees each exec of the same executable under a new argv[0], with no stale name',
      native == ['probe-wrapper', 'claude', 'probe-done'], native)
check('a failed argv read is not cached: it is retried until it succeeds',
      len(scans) == 14 and scans[12]['reads'] == 1 and scans[12]['cached'] == 499 and scans[13]['reads'] == 1 and scans[13]['cached'] == 500, scans[12:])

# Launcher log: append and rotate above the size limit, keeping one older file.
CAP = 4096
LOG_ENV = {'USAGETOUCHBAR_TEST_LOG_MAX_BYTES': str(CAP)}


def log_run(tag, count, prepare=None):
    state_root = OUT / tag
    (state_root / 'logs').mkdir(parents=True, exist_ok=True)
    if prepare: prepare(state_root / 'logs')
    r, _ = run([{'name': 'log', 'kind': 'log', 'count': count}], tag, {**LOG_ENV, 'USAGETOUCHBAR_STATE_ROOT': str(state_root)})
    return r, state_root / 'logs'


r, log_dir = log_run('log-state', 60)
logs = sorted(log_dir.glob('launcher.jsonl*'))
lines = {f.name: f.read_text().splitlines() for f in logs}
valid = all(json.loads(line)['event'] == 'test-row' for rows in lines.values() for line in rows)
generations = [json.loads(line)['generation'] for name in ('launcher.jsonl.1', 'launcher.jsonl') for line in lines.get(name, [])]
rotated = log_dir / 'launcher.jsonl.1'
first_active = len(lines.get('launcher.jsonl', [''])[0].encode()) + 1   # the row that did not fit
check('launcher log rotates at its size limit, keeps one older file, every line valid JSON, newest rows kept in order',
      r.returncode == 0 and [f.name for f in logs] == ['launcher.jsonl', 'launcher.jsonl.1'] and valid
      and all(lines[f.name] and f.stat().st_size <= CAP for f in logs)
      and generations == list(range(60 - len(generations), 60)),
      r.stderr or {k: len(v) for k, v in lines.items()})
check('the older file was full when it rotated (one more row would have passed the limit)',
      rotated.exists() and rotated.stat().st_size + first_active > CAP, rotated.exists() and (rotated.stat().st_size, first_active))

# A row cut short earlier (a killed launcher, or a cut that failed) is closed before the next row.
TORN = '{"event":"torn'
r, log_dir = log_run('log-torn', 2, lambda d: (d / 'launcher.jsonl').write_text(TORN))
torn_lines = (log_dir / 'launcher.jsonl').read_text().splitlines()
check('a torn last line is ended before the next row, so new rows stay whole',
      r.returncode == 0 and torn_lines[0] == TORN and len(torn_lines) == 3
      and all(json.loads(line)['event'] == 'test-row' for line in torn_lines[1:]), r.stderr or torn_lines)

# A symlink at the log path is never written through, even when it points inside the test root.
target = OUT / 'log-link-target.txt'
target.write_text('')
r, log_dir = log_run('log-link', 1, lambda d: (d / 'launcher.jsonl').symlink_to(target))
check('a symlinked launcher log is not written through',
      r.returncode == 0 and target.read_text() == '' and (log_dir / 'launcher.jsonl').is_symlink(), r.stderr or target.read_text())

# A named pipe at the log path (no reader) is skipped, not waited on.
try:
    r, log_dir = log_run('log-fifo', 1, lambda d: os.mkfifo(d / 'launcher.jsonl'))
    fifo_ok = r.returncode == 0
except subprocess.TimeoutExpired:
    fifo_ok = False
check('a named pipe at the log path never stalls the launcher', fifo_ok)

# A torn tail that leaves exactly one row of room still respects the cap: the closing newline
# counts, so the log rotates instead of going one byte over.
r, probe_logs = log_run('log-probe', 1)
row_len = len((probe_logs / 'launcher.jsonl').read_bytes())
fill = '{"event":"torn' + 'x' * (CAP - row_len - len('{"event":"torn'))   # torn tail + one row == CAP exactly
r, log_dir = log_run('log-exact', 1, lambda d: (d / 'launcher.jsonl').write_text(fill))
# (The row's time can format a byte shorter than the probe's, so the check is on the limit and on
# keeping both lines, not on which file each landed in.)
kept = [line for f in sorted(log_dir.glob('launcher.jsonl*'), reverse=True) for line in f.read_text().splitlines()]
check('a torn tail with one row of room: the closing newline counts toward the limit and both lines are kept',
      r.returncode == 0 and all(f.stat().st_size <= CAP for f in log_dir.glob('launcher.jsonl*'))
      and kept[0] == fill and len(kept) == 2 and json.loads(kept[1])['event'] == 'test-row',
      r.stderr or [(f.name, f.stat().st_size) for f in log_dir.glob('launcher.jsonl*')])

# A state root outside the test root is refused before anything is created there, including one
# reached through an in-root folder symlink whose target is outside and whose child does not exist.
import shutil, tempfile
outside_dir = Path(tempfile.mkdtemp(prefix='usage-touchbar-guard-'))
(OUT / 'outside-link').symlink_to(outside_dir)
r, _ = run([{'name': 'log', 'kind': 'log', 'count': 1}], 'log-outside-link', {**LOG_ENV, 'USAGETOUCHBAR_STATE_ROOT': str(OUT / 'outside-link' / 'state')})
check('a log state root behind an in-root symlink to outside is refused and left uncreated',
      r.returncode != 0 and not any(outside_dir.iterdir()), (r.returncode, list(outside_dir.iterdir())))
shutil.rmtree(outside_dir)

# A state root outside the test root is refused before anything is created there.
outside = Path('/private/tmp') / f'usage-touchbar-guard-{os.getpid()}'
r, _ = run([{'name': 'log', 'kind': 'log', 'count': 1}], 'log-outside', {**LOG_ENV, 'USAGETOUCHBAR_STATE_ROOT': str(outside)})
check('a log state root outside the test root is refused and left uncreated',
      r.returncode != 0 and not outside.exists(), r.returncode)

(OUT / 'lifecycle-rules-results.json').write_text(json.dumps({'checks': results}, indent=2))
failed = [x for x in results if x['result'] != 'pass']
print(f'lifecycle rules: {len(results) - len(failed)}/{len(results)} passed')
for x in failed: print('FAIL', json.dumps(x)[:600])
sys.exit(1 if failed else 0)
