#!/usr/bin/env python3
"""Window identity and reset validation through the real reader CLI: Codex windows are
placed by their duration (never by primary/secondary position), and an invalid or ended
reset never overwrites a useful cached window or its provenance.

Run: USAGE_TEST_ROOT=<dir> python3 test_reader_windows.py --script <reader under root> --out <dir under root>
"""
import argparse
import json
import os
import runpy
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Event
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixture_usage import Fixture, guard, iso  # noqa: E402

CHECKS = []


def passed(name):
    CHECKS.append({'case': name, 'result': 'pass'})


def body(windows):
    return {'rate_limit': dict(zip(('primary_window', 'secondary_window'), windows))}


def codex_window(duration, pct=21, reset=None):
    window = {'used_percent': pct, 'reset_at': time.time() + 3600 if reset is None else reset}
    if duration != 'missing':
        window['limit_window_seconds'] = duration
    return window


def grok_partial_publication(f):
    f.reset()
    original = f.command("grok")["grok"]["seven_day"]
    cache = f.cache / "statusline-weekly.json"
    before = cache.read_bytes()
    barrier = f.root / "pause-metadata.py"
    marker = f.root / "snapshot-published"
    release = f.root / "release-metadata"
    barrier.write_text("""import os, runpy, sys, time
from pathlib import Path

cache = Path(sys.argv.pop(1))
marker = cache.parent.parent / 'snapshot-published'
release = cache.parent.parent / 'release-metadata'
before = cache.read_bytes()
metadata = str(cache) + '.refresh.json'

def hold_metadata(event, args):
    if event == 'os.rename' and os.fspath(args[1]) == metadata and cache.read_bytes() != before:
        marker.touch()
        deadline = time.monotonic() + 6
        while not release.exists():
            if time.monotonic() >= deadline:
                raise RuntimeError('metadata publication was not released')
            time.sleep(0.01)

sys.addaudithook(hold_metadata)
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name='__main__')
""")
    f.sequence["grok"] = [{"rows": (None, None)}]
    with subprocess.Popen([sys.executable, str(barrier), str(cache), *f.args("grok", "manual")],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
        try:
            deadline = time.monotonic() + 5
            while not marker.exists():
                assert proc.poll() is None and time.monotonic() < deadline, "partial snapshot was never published"
                time.sleep(0.01)
            intermediate = f.command("grok", only=True)["grok"]
            meter = intermediate["seven_day"]
            assert meter["pct"] == original["pct"] and meter["fetched_at"] == original["fetched_at"]
            assert meter["observed_at"] == original["observed_at"] and not meter["is_fresh"]
            assert intermediate["diagnostics"]["current_failure"] == "partial_response"
        finally:
            release.touch()
            stdout, stderr = proc.communicate(timeout=8)
    assert proc.returncode == 0, stderr
    assert json.loads(stdout)["grok"]["seven_day"] == intermediate["seven_day"]
    passed("Grok partial cache publication preserves measurement age and stale state before metadata lands")

    f.advance("grok")
    f.sequence["grok"] = [{"rows": (None, 19)}]
    replaced = f.command("grok", "wake")["grok"]
    assert replaced["seven_day"]["is_fresh"] and replaced["seven_day"]["pct"] == 19
    assert replaced["seven_day"]["fetched_at"] > original["fetched_at"]
    f.advance("grok")
    f.ends["grok"] = (None, int(time.time() + 6 * 86400))
    f.sequence["grok"] = [{"rows": (None, None)}]
    cleared = f.command("grok", "wake")["grok"]
    assert cleared["seven_day"]["pct"] is None and cleared["seven_day"]["fetched_at"] is None
    assert cleared["seven_day"]["resets_at"] == f.ends["grok"][1]
    passed("Grok complete replacement refreshes acquisition and a new partial period clears old values")


def windows():
    f = Fixture(SCRIPT, OUT, 'windows-fixture')
    try:
        for durations in [(18000, 604800), (604800, 18000), (18000,), (604800,),
                          (900, 86400), ('missing',), (True,), (18000.9,),
                          ('18000',), (float('inf'),), (10**400,)]:
            f.reset()
            windows = [codex_window(duration, pct=21+i) for i, duration in enumerate(durations)]
            f.sequence['codex'] = [{'raw': json.dumps(body(windows))}]
            row = f.command('codex')['codex']
            for duration, slot in [(18000, 'five_hour'), (604800, 'seven_day')]:
                expected = next((21+i for i, value in enumerate(durations)
                                 if value == duration or value == str(duration)), None)
                assert row[slot]['pct'] == expected, (durations, row)
                assert row[slot]['is_fresh'] == (expected is not None)
            passed('Codex duration identity: ' + str(durations))

        # Every malformed/reset boundary is run against the actual provider CLI.
        for provider, key in [('claude', 'week'), ('codex', 'codex')]:
            invalids = [time.time()+8*86400, 'invalid-reset', None, float('nan'), float('inf'), 10**400,
                        True, time.time()-1, '2020-01-01T00:00:00Z']
            for index, reset in enumerate(invalids):
                f.reset()
                prior = f.command(provider)[key]
                f.advance(provider)
                before = f.command(provider, only=True)[key]['five_hour']
                if provider == 'claude':
                    payload = {'five_hour': {'utilization': 99, 'resets_at': reset},
                               'seven_day': {'utilization': 51, 'resets_at': f.ends[provider][1]}}
                else:
                    payload = body([{'used_percent': 99, 'limit_window_seconds': 18000, 'reset_at': reset},
                                    codex_window(604800, 51, f.ends[provider][1])])
                f.sequence[provider] = [{'raw': json.dumps(payload)}]
                row = f.command(provider, 'manual')[key]
                for field in ('pct', 'resets_at', 'fetched_at', 'observed_at', 'freshness_basis', 'reading_source'):
                    assert row['five_hour'][field] == before[field], (provider, index, field, row)
                assert row['seven_day']['pct'] == 51 and row['seven_day']['is_fresh']
                assert row['diagnostics']['current_failure'] == 'partial_response'
                assert row['five_hour']['pct'] == prior['five_hour']['pct']
                passed(f'{provider}: invalid reset boundary {index} retains old provenance; peer updates')

        f.reset()
        prior = f.command('claude')['week']['five_hour']
        f.command('codex', payload={'rate_limits': {'five_hour': {'utilization': 99, 'resets_at': 'bad'}}})
        current = f.command('claude', only=True)['week']['five_hour']
        assert all(current[k] == prior[k] for k in ('pct', 'resets_at', 'fetched_at', 'freshness_basis'))
        passed('Malformed Claude native receipt cannot overwrite a valid API window')

        f.reset()
        f.enable_desktop()
        baseline = f.command('claude')['week']
        assert baseline['five_hour']['warning_account']
        f.advance('claude', age=63)
        f.sequence['claude'] = [{'status': 429, 'retry': 120}]
        failed = f.command('claude', 'manual')['week']
        assert failed['server_retry_at'] > time.time()
        sample = f.desktop_sample(fh=92, sd=57)
        f.desktop_samples([sample])
        merged = f.command('claude', only=True)['week']
        assert merged['five_hour']['pct'] == 92
        assert merged['five_hour']['fetched_at'] == sample['t'] / 1000
        assert merged['five_hour']['resets_at'] == baseline['five_hour']['resets_at']
        assert merged['five_hour']['warning_account'] == baseline['five_hour']['warning_account']
        assert merged['server_retry_at'] == failed['server_retry_at'] and merged['fetch_error'] == 'rate_limited'
        assert f.count['claude'] == 2
        passed('S1: Desktop file replacement updates measured age while preserving real Retry-After')
        f.desktop_samples([sample, f.desktop_sample(org='12345678-0000-4000-8000-000000000099', fh=100)])
        replay = f.command('claude', 'manual')['week']
        assert replay['five_hour'] == merged['five_hour']
        # The refusal opened recovery at 120 s, so the tap floor and Retry-After 120 end together.
        assert replay['request']['deferred_by'] in ('server_retry', 'manual_floor') and f.count['claude'] == 2
        assert replay['request']['deferred_until'] >= failed['server_retry_at']
        passed('S1: replays and wrong organizations do not advance age or issue requests')

        path = f.cache / 'statusline-claude-weekly.json'
        ended = json.loads(path.read_text())
        ended['five_hour_end'] = '2020-01-01T00:00:00Z'
        ended['five_hour_fetched_at'] -= 60
        path.write_text(json.dumps(ended))
        for version in (1, 3, True):
            f.desktop_samples([f.desktop_sample(fh=99)], version=version)
            row = f.command('claude', only=True)['week']['five_hour']
            assert row['expired'] and row['pct'] == 92 and not row['is_fresh'] and row['resets_at'] is None
        newer = f.desktop_sample(fh=93, sd=float('inf'))
        bad = [f.desktop_sample(stamp=time.time() + 120, fh=100), f.desktop_sample(fh=True)]
        f.desktop_samples([newer, *bad])
        row = f.command('claude', only=True)['week']['five_hour']
        assert row['pct'] == 93 and row['fetched_at'] == newer['t'] / 1000 and row['resets_at'] is None
        passed('S1: post-reset Desktop observation keeps measured percent and omits an unproven reset')
        f.cfg.pop('claude_desktop_account')
        f.config.write_text(json.dumps(f.cfg))
        row = f.command('claude', only=True)['week']['five_hour']
        assert row['pct'] is None and row['warning_account'] is None
        passed('S1: losing current account evidence invalidates the Desktop association')

        f.reset()
        f.enable_desktop()
        active = f.cfg['claude_credentials'][0]
        alternate = dict(active, accessToken='synthetic-other-workspace',
                         organizationUuid='12345678-0000-4000-8000-000000000099')
        f.cfg.update(claude_desktop_credentials=[active], claude_credentials=[alternate, active])
        f.config.write_text(json.dumps(f.cfg))
        baseline = f.command('claude')['week']
        assert f.requests[-1]['auth'] == 'Bearer synthetic-primary'
        assert baseline['five_hour']['warning_account']
        f.advance('claude')
        f.cfg['claude_credentials'] = [alternate]
        f.config.write_text(json.dumps(f.cfg))
        native = f.desktop_sample(fh=63, sd=47)
        f.desktop_samples([native])
        row = f.command('claude', 'manual')['week']
        assert row['five_hour']['pct'] == 63 and row['five_hour']['resets_at'] == baseline['five_hour']['resets_at']
        assert f.count['claude'] == 1 and row['fetch_error'] == 'account_mismatch'
        passed('S1: conflicting direct account leaves the active Desktop percent and reset intact')

        f.reset()
        helper = f.root / 'codex-provider-fixture'
        helper.write_text("""#!/usr/bin/env python3
import json
import sys
from pathlib import Path
payload = json.loads(Path(__file__).with_suffix('.json').read_text())
for line in sys.stdin:
    request = json.loads(line)
    method = request['method']
    if method == 'initialized':
        continue
    result = {'initialize': {}, 'account/read': {'account': {'type': 'chatgpt'}},
              'account/rateLimits/read': payload}[method]
    print(json.dumps({'id': request['id'], 'result': result}), flush=True)
""")
        helper.chmod(0o700)
        f.cfg['codex_app_server'] = str(helper)
        f.config.write_text(json.dumps(f.cfg))
        good = f.command('codex')['codex']
        result = {
            'accountId': 'fixture',
            'rateLimitsByLimitId': {'codex': {
                'limitId': 'codex',
                'primary': {'windowDurationMins': 10080, 'usedPercent': 87, 'resetsAt': f.ends['codex'][1]},
                'secondary': {'windowDurationMins': 300, 'usedPercent': 91, 'resetsAt': f.ends['codex'][0]},
            }},
        }
        helper.with_suffix('.json').write_text(json.dumps(result))
        f.advance('codex')
        f.sequence['codex'] = [{'status': 401}]
        recovered = f.command('codex', 'manual')['codex']
        assert recovered['five_hour']['pct'] == 91 and recovered['seven_day']['pct'] == 87
        assert recovered['five_hour']['resets_at'] == good['five_hour']['resets_at']
        assert recovered['seven_day']['resets_at'] == good['seven_day']['resets_at']
        assert recovered['five_hour']['warning_account'] == good['five_hour']['warning_account']
        assert recovered['five_hour']['freshness_basis'] == 'app_server_acquisition'
        assert recovered['last_http_status'] == 401 and recovered['diagnostics'].get('current_failure') is None
        passed('S3 fixture: on one 401, use account-matched RPC durations and original resets')
        result['accountId'] = 'other-account'
        helper.with_suffix('.json').write_text(json.dumps(result))
        f.advance('codex')
        f.sequence['codex'] = [{'status': 401}]
        wrong = f.command('codex', 'manual')['codex']
        assert wrong['five_hour']['pct'] == 91 and not wrong['five_hour']['is_fresh']
        assert wrong['error'] == 'sign_in_expired' and f.count['codex'] == 3
        passed('S3 fixture: an RPC account mismatch cannot advance either window')
        for label, period_type, reset, pct, expected in [
            ("explicit zero", "USAGE_PERIOD_TYPE_WEEKLY", time.time()+3600, 0, 0),
            ("decimal percentage", "USAGE_PERIOD_TYPE_WEEKLY", time.time()+3600, 0.345, 0.345),
            ("reset without aggregate", "USAGE_PERIOD_TYPE_WEEKLY", time.time()+3600, None, None),
            ("monthly pool", "USAGE_PERIOD_TYPE_MONTHLY", time.time()+3600, 50, None),
            ("overlong week", "USAGE_PERIOD_TYPE_WEEKLY", time.time()+8*86400, 17, None),
            ("ended period", "USAGE_PERIOD_TYPE_WEEKLY", time.time()-1, 81, None),
            ("invalid percentage", "USAGE_PERIOD_TYPE_WEEKLY", time.time()+3600, True, None),
        ]:
            f.reset()
            payload = {"config": {"creditUsagePercent": pct, "productUsage": [{"usagePercent": 88}],
                                  "currentPeriod": {"type": period_type, "end": iso(reset)}}}
            f.sequence["grok"] = [{"raw": json.dumps(payload)}]
            row = f.command("grok")["grok"]
            assert row["seven_day"]["pct"] == expected and row["seven_day"]["is_fresh"] == (expected is not None), row
            assert "five_hour" not in row
            passed("Grok weekly identity: " + label)
        grok_partial_publication(f)
    finally:
        f.close()


def claude_cli_only(f):
    active = f.cfg['claude_credentials'][0]
    active.update(accountUuid='12345678-0000-4000-8000-000000000001',
                  organizationUuid='12345678-0000-4000-8000-000000000002')
    f.config.write_text(json.dumps(f.cfg))
    acquired = f.command('claude')['week']
    assert f.count['claude'] == 1
    for window in ('five_hour', 'seven_day'):
        assert acquired[window]['is_fresh'] and acquired[window]['warning_account']

    # Exercise the normal identity probe with no Desktop history or saved
    # provider-level account. A stub security command isolates the Keychain.
    home = f.root / 'cli-only-home'
    home.mkdir()
    (home / '.credentials.json').write_text(json.dumps({'claudeAiOauth': active}))
    security = f.root / 'security'
    security.write_text('#!/bin/sh\nexit 1\n')
    security.chmod(0o700)
    reader = f.root / 'cli-only-reader' / 'statusline.sh'
    reader.parent.mkdir()
    # Outside test mode the reader keeps its cache under HOME's Application Support.
    cache = home / 'Library/Application Support/UsageTouchBar/cache'
    cache.mkdir(parents=True)
    shutil.copyfile(SCRIPT, reader)
    name = 'statusline-claude-weekly.json'
    cached = json.loads((f.cache / name).read_text())
    cached.pop('active_account')
    (cache / name).write_text(json.dumps(cached))
    env = {key: value for key, value in os.environ.items() if not key.startswith('USAGE_TEST_')}
    env.update(HOME=str(home), CLAUDE_CONFIG_DIR=str(home),
               PATH=str(f.root) + os.pathsep + env['PATH'])
    result = subprocess.run(
        [sys.executable, str(reader), '--format', 'slots', '--provider', 'claude', '--cache-only'],
        input='{}', text=True, capture_output=True, timeout=10, env=env,
    )
    assert result.returncode == 0, result.stderr
    observed = json.loads(result.stdout)['week']
    assert not observed['request']['attempted']
    for window in ('five_hour', 'seven_day'):
        assert observed[window] == acquired[window], (window, observed)
    passed('S1: CLI-only account supports first acquisition and cache-only warning identity')


def claude_account_continuity():
    f = Fixture(SCRIPT, OUT, 'claude-account-continuity')
    try:
        claude_cli_only(f)
        f.enable_desktop()
        active = f.cfg['claude_credentials'][0]
        alternate = {
            'accessToken': 'synthetic-alternate',
            'accountUuid': '12345678-0000-4000-8000-000000000098',
            'organizationUuid': '12345678-0000-4000-8000-000000000099',
        }
        credentials = {'A': [active], 'B': [alternate], 'unknown': []}
        cases = (('A', 'A'), ('A', 'B'), ('A', 'unknown'),
                 ('unknown', 'A'), ('unknown', 'B'), ('unknown', 'unknown'))
        for start, end in cases:
            f.reset()
            # Ambiguous starting evidence still allows the ordinary direct
            # request to use its first credential, A.
            f.cfg.update(claude_desktop_account=active['accountUuid'],
                         claude_credentials=[active, alternate] if start == 'unknown' else [active])
            f.config.write_text(json.dumps(f.cfg))
            if start == 'A':
                f.command('claude')
                f.advance('claude', age=63)
                before = f.command('claude', only=True)['week']
                assert before['five_hour']['warning_account']

            expected_requests = 2 if start == 'A' else 1
            f.sequence['claude'] = [{'rows': (96, 99)}]
            held = f.hold['claude'] = Event()
            with ThreadPoolExecutor(max_workers=1) as workers:
                pending = workers.submit(f.command, 'claude', 'manual')
                try:
                    f.wait_requests('claude', expected_requests)
                    assert f.requests[-1]['auth'] == 'Bearer synthetic-primary'
                    f.cfg['claude_credentials'] = credentials[end]
                    f.cfg['claude_desktop_account'] = credentials[end][0]['accountUuid'] if credentials[end] else None
                    f.config.write_text(json.dumps(f.cfg))
                    released_at = time.time()
                finally:
                    held.set()
                row = pending.result(timeout=10)['week']
            assert f.count['claude'] == expected_requests, (start, end)

            for window, percent in (('five_hour', 96), ('seven_day', 99)):
                reading = row[window]
                outcome = (start, end, window, reading)
                if end == 'B':
                    assert row['fetch_error'] == 'account_mismatch' and reading['pct'] is None, outcome
                    assert reading['warning_account'] is None, outcome
                elif start == 'A' and end == 'unknown':
                    assert row['fetch_error'] == 'account_mismatch' and reading['warning_account'] is None, outcome
                    for field in ('pct', 'resets_at', 'fetched_at', 'observed_at', 'freshness_basis'):
                        assert reading[field] == before[window][field], (outcome, field)
                else:
                    assert row['fetch_error'] is None and reading['pct'] == percent and reading['is_fresh'], outcome
                    assert released_at <= reading['fetched_at'] <= time.time(), outcome
                    assert reading['freshness_basis'] == 'api_acquisition', outcome
                    expected_binding = before[window]['warning_account'] if start == 'A' else None
                    assert reading['warning_account'] == expected_binding, outcome
            passed(f'S1: direct request account {start} to {end} preserves age and warning eligibility')
    finally:
        f.close()


def claude_switch_before_merge():
    """A sign-in switch after the post-request account check, before the merge takes
    the cache lock, merges nothing for the account that left; an unchanged account
    whose files were rewritten still merges."""
    f = Fixture(SCRIPT, OUT, 'claude-switch-before-merge')
    path = f.cache / 'statusline-claude-weekly.json'
    try:
        claude_cli_only(f)
        f.enable_desktop()
        active = f.cfg['claude_credentials'][0]
        alternate = {
            'accessToken': 'synthetic-alternate',
            'accountUuid': '12345678-0000-4000-8000-000000000098',
            'organizationUuid': '12345678-0000-4000-8000-000000000099',
        }
        for late, merges in (([alternate], False), ([active], True)):
            f.reset()
            f.cfg.update(claude_desktop_account=active['accountUuid'], claude_credentials=[active])
            f.config.write_text(json.dumps(f.cfg))
            f.command('claude')
            f.advance('claude', age=63)
            before = json.loads(path.read_text())
            reader = runpy.run_path(str(SCRIPT))
            namespace = reader['fetch_claude_weekly'].__globals__
            # The same test-mode globals the CLI sets, so the request goes to the fixture.
            namespace.update(TEST_CONFIG=json.loads(f.config.read_text()), TEST_CONFIG_PATH=f.config,
                             CLAUDE_USAGE_URL=f.cfg['claude_url'], CLAUDE_ACTIVE_ACCOUNT=before['active_account'])
            observe = namespace['observe_desktop']

            def observe_then_switch(target, stamp=None, late=late):
                observe(target, stamp)
                f.cfg.update(claude_credentials=late, claude_desktop_account=late[0]['accountUuid'])
                f.config.write_text(json.dumps(f.cfg))

            namespace['observe_desktop'] = observe_then_switch
            f.sequence['claude'] = [{'rows': (96, 99)}]
            merged = namespace['fetch_claude_weekly']()
            after = json.loads(path.read_text())
            assert f.count['claude'] == 2, (f.count, namespace['ATTEMPT'])
            if merges:
                assert merged and after['five_hour_percent'] == 96 and after.get('error') is None, after
            else:
                assert merged is None and after['error'] == 'account_mismatch', after
                for key in ('five_hour_percent', 'percent', 'five_hour_fetched_at', 'active_account'):
                    assert after.get(key) == before.get(key), (key, before.get(key), after.get(key))
        passed('S1: a sign-in switch just before the merge keeps the departed account\'s response out')
    finally:
        f.close()


def claude_desktop_stamp_and_deferral():
    """Cache-only reads observe Desktop only after its files change, keep the account
    binding when they skip, and a fresh account-matched Desktop sample with a known
    reset delays the next automatic Claude poll."""
    f = Fixture(SCRIPT, OUT, 'desktop-stamp-fixture')
    reads_file = f.root / 'os-reads.json'
    stamp_file = f.cache / 'statusline-claude-desktop-stamp.json'
    try:
        f.reset()
        f.enable_desktop()
        f.cfg['os_reads_file'] = str(reads_file)
        f.config.write_text(json.dumps(f.cfg))

        def read(*args, **kwargs):
            reads_file.unlink(missing_ok=True)
            row = f.command(*args, **kwargs)['week']
            return row, json.loads(reads_file.read_text())['desktop_observe']

        baseline = f.command('claude')['week']
        account = baseline['five_hour']['warning_account']
        assert account and stamp_file.exists()
        row, observed = read('claude', only=True)
        assert observed == 0 and row['five_hour']['warning_account'] == account
        assert row['seven_day']['warning_account'] == account
        passed('Desktop stamp: unchanged files skip observation and keep the warning account')

        before = json.loads(stamp_file.read_text())
        f.desktop_samples([f.desktop_sample(fh=71, sd=52)])
        row, observed = read('claude', only=True)
        after = json.loads(stamp_file.read_text())
        assert observed == 1 and row['five_hour']['pct'] == 71 and row['five_hour']['warning_account'] == account
        assert after['stamp']['history'] != before['stamp']['history'] and after['active_account'] == account
        row, observed = read('claude', only=True)
        assert observed == 0 and row['five_hour']['pct'] == 71
        passed('Desktop stamp: a history change is observed once and the stamp moves with it')

        f.cfg.pop('claude_desktop_account')
        f.config.write_text(json.dumps(f.cfg))
        row, observed = read('claude', only=True)
        # Without Desktop's account the Desktop readings lose their association.
        assert observed == 1 and row['five_hour']['pct'] is None and row['five_hour']['warning_account'] is None
        assert row['seven_day']['pct'] is None
        passed('Desktop stamp: an identity change re-observes and drops the Desktop association')

        # An observation whose inputs changed before it took the cache lock writes nothing.
        f.desktop_samples([f.desktop_sample(fh=81, sd=53)])
        reader = runpy.run_path(str(SCRIPT))
        namespace = reader['observe_claude_desktop'].__globals__
        namespace.update(TEST_CONFIG=json.loads(f.config.read_text()), TEST_CONFIG_PATH=f.config)
        cache_before, stamp_before = (f.cache / 'statusline-claude-weekly.json').read_bytes(), stamp_file.read_bytes()
        stale = dict(reader['desktop_stamp'](), history=[0, 0, 0, 0])
        assert reader['observe_claude_desktop'](f.cache / 'statusline-claude-weekly.json', stale) is False
        assert (f.cache / 'statusline-claude-weekly.json').read_bytes() == cache_before
        assert stamp_file.read_bytes() == stamp_before
        passed('Desktop stamp: an observation whose files changed meanwhile writes neither readings nor stamp')

        path = f.cache / 'statusline-claude-weekly.json'

        def desktop_round(sample_age, *, drop_reset=False):
            f.reset()
            f.enable_desktop()
            f.command('claude')
            f.advance('claude', age=sample_age + 60)
            if drop_reset:
                data = json.loads(path.read_text())
                for key in ('five_hour_end', 'period_end'):
                    data.pop(key)
                path.write_text(json.dumps(data))
            sample = f.desktop_sample(stamp=time.time() - sample_age, fh=30, sd=40)
            f.desktop_samples([sample])
            return f.command('claude')['week'], sample['t'] / 1000

        row, sample_at = desktop_round(1)
        assert not row['request']['attempted'] and f.count['claude'] == 1, row['request']
        assert row['five_hour']['freshness_basis'] == 'desktop_acquisition' and row['five_hour']['resets_at']
        assert abs(row['request']['deferred_until'] - (sample_at + row['poll_interval_seconds'])) < 0.01, row['request']
        assert abs(row['next_refresh_at'] - (sample_at + row['poll_interval_seconds'])) < 1
        passed('Desktop deferral: a fresh account-matched sample with a known reset delays the poll to sample + interval')

        row, _ = desktop_round(61)
        assert row['request']['attempted'] and f.count['claude'] == 2
        passed('Desktop deferral: a 61 s old sample does not delay the poll')

        row, _ = desktop_round(1, drop_reset=True)
        assert row['request']['attempted'] and f.count['claude'] == 2
        passed('Desktop deferral: a sample without a known reset does not delay the poll')
    finally:
        f.close()


def claude_desktop_process_layout():
    reader = runpy.run_path(str(SCRIPT))
    uid = os.getuid()
    root = Path.home() / 'Library/Application Support/Claude'
    desktop = '/Applications/Claude.app/Contents/MacOS/Claude'
    helper = '/Applications/Claude.app/Contents/Helpers/disclaimer'
    child = root / 'claude-code-fixed/a/claude.app/Contents/MacOS/claude'
    legacy = root / 'claude-code/version/claude'
    processes = (
        (11, 1, uid, desktop),
        (12, 11, uid, helper),
        (13, 12, uid, child),
        (14, 1, uid, legacy),
        (15, 1, uid, child),
        (16, 12, uid + 1, child),
        (17, 12, uid, child.with_name('other')),
        (18, 12, uid, child),
        (19, 1, uid, desktop),
        (20, 19, uid, child),
    )
    output = '\n'.join(f'{pid} {ppid} {owner} {path}'
                       for pid, ppid, owner, path in processes)
    signatures = {11: 'com.anthropic.claudefordesktop', 13: 'com.anthropic.claude-code'}
    detect = reader['desktop_code_pids']
    calls = []

    def ps(args, **_):
        calls.append(args[1])
        return output if args[1] == '-axo' else 'claude CLAUDE_CODE_ENTRYPOINT=cli'

    with patch.object(subprocess, 'check_output', side_effect=ps):
        with patch.dict(detect.__globals__, signed_claude_process=lambda pid, label: signatures.get(pid) == label):
            assert detect() == [13, 14]
            assert detect() == [13, 14] and reader['claude_desktop_oauth']() == [] and reader['claude_desktop_oauth']() == []
    assert calls == ['-axo', 'eww', 'eww'], calls
    assert detect.__globals__['OS_READS']['ps'] == 1 and detect.__globals__['OS_READS']['ps_env'] == 2
    passed('Desktop Code keeps the legacy layout and requires same-user signed ancestry for the slot layout')
    passed('OS reads: one process scan and one environment probe per Desktop Code process per run, all counted')


if __name__ == '__main__':
    p = argparse.ArgumentParser(); p.add_argument('--script', required=True); p.add_argument('--out', required=True); a = p.parse_args()
    SCRIPT, OUT = guard(a.script), guard(a.out)
    OUT.mkdir(parents=True, exist_ok=True)
    try:
        windows()
        claude_account_continuity()
        claude_switch_before_merge()
        claude_desktop_stamp_and_deferral()
        claude_desktop_process_layout()
    except AssertionError as exc:
        print('FAIL:', repr(exc)[:2000]); sys.exit(1)
    finally:
        (OUT / 'windows-results.json').write_text(json.dumps(CHECKS, indent=2) + '\n')
    print(f'reader windows: {len(CHECKS)} passed')
