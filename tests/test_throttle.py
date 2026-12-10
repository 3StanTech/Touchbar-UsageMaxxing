#!/usr/bin/env python3
"""Claude throttle contract through the real reader CLI and its own functions: the learned pace
(429 spacing 120/240/480/900 s above the 60/30 s target; a level holds for `hold` complete
successes before the reader tries one level faster; a refused try doubles `hold` up to 120, a
try that holds halves it down to 10, and `hold` is kept across episodes), manual taps (a floor
at the current pace; a refused tap never escalates or changes `hold`), real Retry-After as the
only server backoff, the bounded episode tally, legacy metadata repair, and S5: the error rate
of the learned pace against a server that accepts one request per 100 s, then one per 60 s.

Some boundaries age isolated metadata instead of waiting real minutes.
Run: USAGE_TEST_ROOT=<dir> python3 test_throttle.py --script <reader under root> --out <new dir under root>
"""
import argparse, hashlib, importlib.machinery, importlib.util, json, re, sys, time, traceback
from email.utils import formatdate
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixture_usage import Fixture, guard  # noqa: E402


def sha(path): return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def clean(value):
    if isinstance(value, dict): return {k: clean(v) for k, v in value.items() if k not in ('auth', 'accessToken', 'access_token', 'account_id')}
    if isinstance(value, list): return [clean(v) for v in value]
    if isinstance(value, str): return re.sub(r"synthetic-(?:primary|codex)", "[synthetic credential]", re.sub(r"Bearer \S+", "Bearer [redacted]", value))
    return value


def save(path, value): Path(path).write_text(json.dumps(clean(value), indent=2))
def meta_path(f, provider='claude'): return f.cache / f'statusline-{provider}-weekly.json.refresh.json'
def meta(f, provider='claude'): return json.loads(meta_path(f, provider).read_text())


def seed(f, provider='claude', **changes):
    d = meta(f, provider); d.update(changes); meta_path(f, provider).write_text(json.dumps(d))


def age_attempt(f, provider='claude', by=61):
    """Metadata boundary: pretend the last attempt started `by` seconds earlier."""
    d = meta(f, provider); d['last_attempt_started_at'] = d['last_attempt_started_at'] - by
    for a in d.get('attempts') or []:  # the floor reads attempt history (latest start or finish)
        a['started_at'] -= by
        if 'completed_at' in a: a['completed_at'] -= by
    meta_path(f, provider).write_text(json.dumps(d))


def expire_gates(f, provider='claude'):
    """Metadata boundary: the reader's own spacing has elapsed (server deadlines untouched)."""
    cp = f.cache / f'statusline-{provider}-weekly.json'; d = json.loads(cp.read_text()); d['retry_at'] = time.time() - 1; cp.write_text(json.dumps(d))
    seed(f, provider, next_attempt_at=time.time() - 1, recovery_next_at=time.time() - 1)


def reqs(f, provider='claude'): return [r for r in f.requests if r['provider'] == provider]
def near(value, target, tol=3): return abs(value - target) <= tol


def load_reader():
    loader = importlib.machinery.SourceFileLoader('reader_under_test', str(SCRIPT))
    spec = importlib.util.spec_from_loader('reader_under_test', loader)
    module = importlib.util.module_from_spec(spec); loader.exec_module(module)
    return module


def fast(root):
    checks = []
    reader = load_reader()
    now = time.time()
    cases = {None: 0, '': 0, '0': 0, '0.0': 0, '-5': 0, 'nan': 0, 'inf': 0, 'soon': 0, '120': 120, '1.2': 2,
             formatdate(now - 60, usegmt=True): 0}
    for raw, want in cases.items():
        assert reader.retry_seconds(raw) == want, (raw, reader.retry_seconds(raw), want)
    future = reader.retry_seconds(formatdate(now + 300, usegmt=True)); assert 295 <= future <= 301, future
    assert [reader.recovery_spacing(n) for n in range(6)] == [60, 120, 240, 480, 900, 900]
    assert [reader.recovery_spacing(n, 30) for n in range(6)] == [30, 120, 240, 480, 900, 900]
    checks.append('retry_seconds: absent/0/past/invalid -> 0, real seconds/HTTP-date -> positive; '
                  'spacing table 60/120/240/480/900/900 (target 30: 30/120/...)')

    # A fresh Desktop sample only ever delays the poll; it never beats server or recovery spacing or an error.
    account = 'a' * 64
    end = reader.datetime.fromtimestamp(now + 3600, reader.timezone.utc).isoformat()

    def desktop(age, owner=account, reset=end):
        return {'active_account': account, 'five_hour_percent': 10, 'five_hour_end': reset,
                'five_hour_fetched_at': now - age, 'five_hour_freshness_basis': 'desktop_acquisition',
                'five_hour_account': owner}

    due = {'next_attempt_at': now - 1}
    assert near(reader.provider_deadline(desktop(1), due, 60), now + 59, .5)
    for snap in (desktop(61), desktop(1, owner='b' * 64), desktop(1, reset=None), {**desktop(1), 'active_account': None}):
        assert reader.provider_deadline(snap, due, 60) == now - 1, snap
    assert reader.provider_deadline(desktop(1), {'next_attempt_at': now + 500}, 60) == now + 500
    assert reader.provider_deadline(desktop(1), {**due, 'server_retry_at': now + 300}, 60) == now + 300
    assert reader.provider_deadline(desktop(1), {**due, 'recovery_next_at': now + 400}, 60) == now + 400
    assert reader.provider_deadline(desktop(1), {**due, 'current_failure': 'rate_limited'}, 60) == now - 1
    assert reader.provider_deadline({**desktop(1), 'error': 'rate_limited', 'retry_at': now + 90}, due, 60) == now + 90
    mixed = {**desktop(15), 'seven_day_fetched_at': now - 5, 'seven_day_freshness_basis': 'api_acquisition'}
    assert near(reader.provider_deadline(mixed, due, 60), now + 55, .5)
    checks.append('Desktop deferral: only a <60 s, account-matched sample with a known reset delays the poll; never earlier '
                  '(an older Desktop sample beside a newer API reading keeps the API deadline), '
                  'never past server Retry-After or recovery spacing, and not while an error stands')

    f = Fixture(SCRIPT, root, 'fast-fixture'); out = {}
    try:
        # A real Retry-After longer than the pace (300 s here) blocks every caller, including manual, and says why.
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 300}]
        first = f.command('claude')['week']; m = meta(f)
        assert first['request']['attempted'] and first['fetch_error'] == 'rate_limited'
        assert near(m['server_retry_at'] - time.time(), 300), m
        rows = {r: f.command('claude', r)['week'] for r in ('manual', 'automatic', 'wake', 'provider-start')}
        age_attempt(f, by=121); rows['manual-after-floor'] = f.command('claude', 'manual')['week']
        assert len(reqs(f)) == 1, f.requests
        for name in ('manual', 'manual-after-floor'):
            q = rows[name]['request']; assert q['reason'] == 'manual' and not q['attempted'] and q['deferred_by'] == 'server_retry', q
            assert near(q['deferred_until'], m['server_retry_at'], .01), q
        assert rows['automatic']['request']['deferred_by'] == 'server_retry'
        out['retry_after_300'] = {'first': first['request'], 'deferred': {k: v['request'] for k, v in rows.items()}}
        checks.append('real Retry-After 300: manual/automatic/wake/provider-start make no request; manual reports deferred_by=server_retry until the server deadline (also after the 120 s floor)')

        # Retry-After 0 and absent are local spacing only: manual bypasses it after the 120 s floor.
        for label, retry in (('retry_after_0', 0), ('retry_after_absent', None)):
            f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': retry}, {}]
            first = f.command('claude')['week']; m = meta(f)
            assert 'server_retry_at' not in m and m['rate_limit_failures'] == 1 and m['recovery_state'] == 'recovering', m
            assert near(first['retry_at'] - time.time(), 120), first
            early = f.command('claude', 'manual')['week']['request']
            auto = f.command('claude')['week']['request']
            assert early['deferred_by'] == 'manual_floor' and near(early['deferred_until'], m['attempts'][-1]['completed_at'] + 120, .05), early
            assert not auto['attempted'] and auto['deferred_by'] is None, auto
            assert len(reqs(f)) == 1
            age_attempt(f, by=121)
            manual = f.command('claude', 'manual')['week']
            assert manual['request']['attempted'] and len(reqs(f)) == 2, (manual['request'], f.requests)
            taps = [f.command('claude', 'manual')['week']['request'] for _ in range(5)]
            assert len(reqs(f)) == 2 and all(t['deferred_by'] == 'manual_floor' for t in taps), taps
            m = meta(f)
            assert m['rate_limit_failures'] == 1 and m['recovery_successes'] == 1 and manual['request_interval_seconds'] == 120, m
            out[label] = {'first_retry_in': first['retry_at'] - time.time(), 'early_manual': early, 'manual': manual['request'], 'taps': taps}
        checks.append('Retry-After 0 / absent: no server_retry_at; level 1 waits 120 s; manual inside the 120 s floor deferred (manual_floor); '
                      'after the floor exactly one manual request, which holds level 1; five rapid taps add none')

        # Escalation L1..L5 with cap, each step a real automatic 429 (spacing aged = metadata boundary).
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 0}] * 6
        levels = []
        slot = f.command('claude')['week']
        for i in range(6):
            m = meta(f); levels.append({'level': m['rate_limit_failures'], 'interval': slot['request_interval_seconds'], 'retry_in': slot['retry_at'] - time.time()})
            if i < 5: expire_gates(f); slot = f.command('claude')['week']
        assert [l['level'] for l in levels] == [1, 2, 3, 4, 5, 5], levels
        assert [l['interval'] for l in levels] == [120, 240, 480, 900, 900, 900], levels
        assert all(near(l['retry_in'], l['interval']) for l in levels), levels
        assert len(reqs(f)) == 6 and 'server_retry_at' not in meta(f)
        out['escalation'] = levels
        assert meta(f)['throttle_episodes'][-1]['refused'] == 6
        checks.append('automatic 429 escalation L1->L5 (120/240/480/900/900) with cap at 5; no server_retry_at; one episode tallies all 6 refusals')

        # A refused tap inside an episode neither escalates nor restarts the long spacing.
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 0}] * 3
        f.command('claude'); expire_gates(f); f.command('claude')
        due = meta(f)['recovery_next_at']; assert meta(f)['rate_limit_failures'] == 2 and near(due - time.time(), 240)
        seed(f, recovery_hold=40)
        age_attempt(f, by=200); early = f.command('claude', 'manual')['week']['request']
        assert early['deferred_by'] == 'manual_floor' and near(early['deferred_until'] - time.time(), 40), early
        age_attempt(f, by=41); slot = f.command('claude', 'manual')['week']; m = meta(f); now = time.time()
        assert slot['request']['attempted'] and m['rate_limit_failures'] == 2 and m['recovery_successes'] == 0, m
        assert m['recovery_hold'] == 40 and m['recovery_probe'] is False, m
        assert near(slot['next_refresh_at'], max(due, now + 240), 2), (slot['next_refresh_at'] - now, due - now)
        ep = m['throttle_episodes'][-1]; assert (ep['refused'], ep['manual_refused'], ep.get('ended_at')) == (3, 1, None), ep
        expire_gates(f); f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.command('claude'); m = meta(f)
        assert m['rate_limit_failures'] == 3 and m['throttle_episodes'][-1]['refused'] == 4, m
        checks.append('a tap inside an episode waits for the current pace (240 s at level 2); a refused tap keeps level 2 and hold, resets successes, '
                      'keeps the next request the pace away; a later automatic 429 still escalates')
        f.reset(); f.command('claude'); seed(f, next_manual_at=time.time() - 1); f.sequence['claude'] = [{'status': 429, 'retry': 0}]
        f.command('claude', 'manual'); m = meta(f)
        assert m['rate_limit_failures'] == 1 and m['throttle_episodes'][-1]['manual_refused'] == 1, m
        checks.append('a 429 from a tap while healthy opens the episode at level 1')
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=0, recovery_successes=9, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1,
             throttle_episodes=[{'started_at': time.time() - 600, 'refused': 2, 'manual_refused': 0}])
        f.command('claude'); m = meta(f); ep = m['throttle_episodes'][-1]
        assert 'recovery_state' not in m and near(ep['duration_seconds'], 600) and ep['ended_at'] > 0, m
        seed(f, recovery_state='recovering', rate_limit_failures=3, recovery_successes=0, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1,
             throttle_episodes=[{'started_at': 1, 'ended_at': 2, 'refused': 1, 'manual_refused': 0}] * 120)
        f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.advance(age=1000); f.command('claude'); m = meta(f)
        assert len(m['throttle_episodes']) == 100 and m['throttle_episodes'][-1].get('started_before_tally') is True, m['throttle_episodes'][-1]
        checks.append('episode tally: exit closes the episode with duration; history bounded to 100; an episode already running before the tally is marked started_before_tally')
        # Slow refusals, pre-tally recovery and malformed tally rows.
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 0, 'delay': 1.2}]; f.command('claude'); f.sequence['claude'] = [{'status': 429, 'retry': 0}]
        d = meta(f); a = d['attempts'][-1]; assert a['completed_at'] - a['started_at'] >= 1.1, a
        # Start well past the floor, completion well inside it: the floor must count from completion.
        a['started_at'] -= 70; a['completed_at'] -= 50
        d['last_attempt_started_at'] -= 70; meta_path(f).write_text(json.dumps(d))
        q = f.command('claude', 'manual')['week']['request']; assert q['deferred_by'] == 'manual_floor' and near(q['deferred_until'], a['completed_at'] + 120, .05), q
        checks.append('the tap floor counts from the end of a slow refused request, never less than the pace after a refusal')
        f.reset(); f.sequence['claude'] = []; f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=0, recovery_successes=9, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        f.command('claude'); m = meta(f); ep = m['throttle_episodes'][-1]
        assert 'recovery_state' not in m and ep.get('started_before_tally') is True and ep['ended_at'] > 0 and 'duration_seconds' not in ep, m
        checks.append('a pre-tally recovery that exits without another 429 is still recorded (start unknown)')
        f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=0, recovery_successes=9, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1,
             throttle_episodes=[{}, 'x', {'started_at': -5, 'refused': 3}, {'started_at': time.time() + 500, 'ended_at': time.time(), 'refused': -4}]
                               + [{'started_at': 1, 'ended_at': 2, 'refused': 1}] * 120 + [{'started_at': time.time() - 300, 'refused': 2, 'manual_refused': -1}])
        f.command('claude'); rows = meta(f)['throttle_episodes']
        assert len(rows) == 100 and all(r['refused'] >= 0 and r['manual_refused'] >= 0 for r in rows), rows[-1]
        assert rows[-1]['manual_refused'] == 0 and near(rows[-1]['duration_seconds'], 300) and all(r.get('started_at', 1) > 0 for r in rows)
        checks.append('malformed tally rows dropped or normalized (no negative counts or durations); bound 100 enforced on close')
        f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=0, recovery_successes=9, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1,
             throttle_episodes=[{'started_at': time.time() + 1000, 'refused': 1}])
        f.command('claude'); ep = meta(f)['throttle_episodes'][-1]
        assert ep['ended_at'] > 0 and 'duration_seconds' not in ep, ep
        checks.append('closing an open row with a future start writes no negative duration')

        # Persisted-state migration from a real earlier shape {level 5, successes 1}.
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=5, recovery_successes=1, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        before = f.command('claude', only=True)['week']
        assert before['recovery_state'] == 'recovering' and before['recovery_successes'] == 1 and before['request_interval_seconds'] == 900, before
        after = f.command('claude')['week']; m = meta(f)
        assert after['request']['attempted'] and m['rate_limit_failures'] == 5 and m['recovery_successes'] == 2 and m['recovery_hold'] == 10, m
        assert after['request_interval_seconds'] == 900 and near(after['next_refresh_at'] - time.time(), 900), after
        out['migration'] = {'before_interval': before['request_interval_seconds'], 'after_level': 5, 'after_interval': 900}
        checks.append('live persisted shape {level 5, successes 1} loads with hold 10 and holds level 5 (900 s) on one success')

        # A 429 mid-decay re-escalates from the current level.
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=3, recovery_successes=2, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        f.sequence['claude'] = [{'status': 429, 'retry': 0}]
        slot = f.command('claude')['week']; m = meta(f)
        assert m['rate_limit_failures'] == 4 and m['recovery_successes'] == 0 and slot['request_interval_seconds'] == 900, m
        checks.append('429 at level 3 re-escalates to level 4 (900 s) and resets successes')

        # Partial success keeps the level and resets successes; malformed metadata loads conservatively.
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=2, recovery_successes=1, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        f.sequence['claude'] = [{'partial': 'seven_day'}]
        slot = f.command('claude')['week']; m = meta(f)
        assert m['rate_limit_failures'] == 2 and m['recovery_successes'] == 0 and slot['diagnostics']['current_failure'] == 'partial_response', m
        seed(f, recovery_successes=999, rate_limit_failures='bad')
        slot = f.command('claude', only=True)['week']
        assert slot['recovery_successes'] == 0 and slot['request_interval_seconds'] == 900 and slot['request']['reason'] == 'cache-only', slot
        seed(f, recovery_successes=2, rate_limit_failures=0)
        slot = f.command('claude', only=True)['week']; assert slot['recovery_state'] == 'recovering' and slot['request_interval_seconds'] == 60, slot
        checks.append('partial response keeps level and resets successes; malformed level/successes load as level 5 / 0; level 0 is valid')

        # Legacy metadata written by readers before the current throttle contract.
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.command('claude')
        d = meta(f); d.pop('last_attempt_started_at'); d['server_retry_at'] = time.time() + 830
        meta_path(f).write_text(json.dumps(d))
        q = f.command('claude', 'manual')['week']['request']
        assert q['deferred_by'] == 'manual_floor' and near(q['deferred_until'], d['attempts'][-1]['completed_at'] + 120, .05), q
        d = meta(f); d['attempts'][-1]['started_at'] -= 121; d['attempts'][-1]['completed_at'] -= 121; meta_path(f).write_text(json.dumps(d))
        q = f.command('claude', 'manual')['week']['request']
        assert q['attempted'] and 'server_retry_at' not in meta(f), (q, meta(f))
        checks.append('legacy server_retry_at written from local spacing (latest 429 asked Retry-After 0) is dropped; missing last_attempt_started_at falls back to attempt history for the tap floor')
        # Deadlines this reader marked are kept; legacy ones are rebuilt from the recorded Retry-After.
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.command('claude')
        d = meta(f); d.update(server_retry_at=time.time() + 300, server_retry_basis='retry_after'); d['attempts'][-1]['started_at'] -= 61
        d['last_attempt_started_at'] -= 61; meta_path(f).write_text(json.dumps(d))
        q = f.command('claude', 'manual')['week']['request']; assert q['deferred_by'] == 'server_retry' and len(reqs(f)) == 1, q
        for age, want in ((130, 'attempted'), (10, 'server_retry')):
            f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 120}]; f.command('claude')
            d = meta(f); a = d['attempts'][-1]; a['started_at'] -= age; a['completed_at'] -= age; d['last_attempt_started_at'] -= age
            d.pop('server_retry_basis'); d['server_retry_at'] = a['completed_at'] + 900; meta_path(f).write_text(json.dumps(d))
            q = f.command('claude', 'manual')['week']['request']
            if want == 'attempted': assert q['attempted'], q
            else: assert q['deferred_by'] == 'server_retry' and near(q['deferred_until'], a['completed_at'] + 120, .01), q
        checks.append('marked server deadlines are never rebuilt; a legacy deadline inflated to 900 s after Retry-After 120 is cut back to completion+120 (blocks at 10 s, allows at 130 s)')
        f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 10}]; f.command('claude')
        q = f.command('claude', 'manual')['week']['request']; m = meta(f)
        assert q['deferred_by'] == 'manual_floor' and near(q['deferred_until'], m['attempts'][-1]['completed_at'] + 120, .05), q
        checks.append('server Retry-After 10 inside the 120 s floor reports the later deadline (manual_floor) instead of premature eligibility')
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=2, recovery_successes=8, recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        assert f.command('claude', only=True)['week']['recovery_successes'] == 8
        f.command('claude'); m = meta(f)
        assert (m['rate_limit_failures'], m['recovery_successes'], m['recovery_probe']) == (2, 9, False), m
        f.advance(age=1000); expire_gates(f); f.command('claude'); m = meta(f)
        assert (m['rate_limit_failures'], m['recovery_successes'], m['recovery_probe'], m['recovery_hold']) == (1, 0, True, 10), m
        checks.append('a level holds through hold-1 successes and steps down exactly at the hold-th, as a probe with a fresh count')

        # A refused probe doubles hold up to 120; a probe that holds halves it down to 10; hold outlives the episode.
        for before, after in ((10, 20), (80, 120), (120, 120)):
            f.reset(); f.command('claude'); f.advance(age=1000)
            seed(f, recovery_state='recovering', rate_limit_failures=0, recovery_successes=3, recovery_probe=True, recovery_hold=before,
                 recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
            f.sequence['claude'] = [{'status': 429, 'retry': 0}]; slot = f.command('claude')['week']; m = meta(f)
            assert (m['rate_limit_failures'], m['recovery_hold'], m['recovery_probe']) == (1, after, False), (before, m)
            assert slot['request_interval_seconds'] == 120 and slot['poll_interval_seconds'] == 120, slot
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=2, recovery_successes=3, recovery_probe=False, recovery_hold=40,
             recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.command('claude'); m = meta(f)
        assert (m['rate_limit_failures'], m['recovery_hold']) == (3, 40), m
        checks.append('a refused probe doubles hold (10->20, 80->120, capped at 120); a refusal that was not a probe keeps hold')
        for before, after, level in ((40, 20, 1), (10, 10, 1), (30, 15, 0)):
            f.reset(); f.command('claude'); f.advance(age=1000)
            seed(f, recovery_state='recovering', rate_limit_failures=level, recovery_successes=before - 1, recovery_probe=True, recovery_hold=before,
                 recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
            f.command('claude'); m = meta(f)
            if level:
                assert (m['rate_limit_failures'], m['recovery_hold'], m['recovery_probe'], m['recovery_successes']) == (0, after, True, 0), (before, m)
            else:
                assert 'recovery_state' not in m and 'rate_limit_failures' not in m and 'recovery_probe' not in m and m['recovery_hold'] == after, m
                assert m['throttle_episodes'][-1].get('ended_at'), m
        f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.advance(age=1000); f.command('claude'); m = meta(f)
        assert (m['rate_limit_failures'], m['recovery_hold']) == (1, 15), m
        checks.append('a probe that holds halves hold (40->20, floor 10) and tries the next level; the target holding exits recovery '
                      'and keeps hold (15), which the next episode starts from')
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_hold=500, recovery_state='recovering', rate_limit_failures=1, recovery_successes=0, recovery_probe='yes',
             recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        f.command('claude'); m = meta(f); assert (m['recovery_hold'], m['recovery_probe'], m['recovery_successes']) == (10, False, 1), m
        checks.append('malformed hold or probe loads as 10 / false')

        # Levels 5 and 4 are both 900 s: stepping between them is not a probe, so it cannot teach the hold.
        f.reset(); f.command('claude'); f.advance(age=1000)
        seed(f, recovery_state='recovering', rate_limit_failures=5, recovery_successes=9, recovery_hold=10, recovery_probe=False,
             recovery_next_at=time.time() - 1, next_attempt_at=time.time() - 1)
        f.command('claude'); m = meta(f); assert (m['rate_limit_failures'], m['recovery_probe']) == (4, False), m
        f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.advance(age=1000); expire_gates(f); f.command('claude'); m = meta(f)
        assert (m['rate_limit_failures'], m['recovery_hold']) == (5, 10), m
        checks.append('level 5 -> 4 (both 900 s) is not a probe: a refusal there keeps hold')
        # Metadata from the earlier ladder mid-episode: the next request still waits the new spacing,
        # whether the refusal reached the card or only the attempt history (card lock busy).
        for on_card in (True, False):
            f.reset(); f.sequence['claude'] = [{'status': 429, 'retry': 0}]; f.command('claude')
            cp = f.cache / 'statusline-claude-weekly.json'; d = json.loads(cp.read_text()); refused = time.time() - 70
            if on_card: d.update(error_at=refused, retry_at=refused + 60)
            else: [d.pop(k, None) for k in ('error', 'error_at', 'retry_at')]
            cp.write_text(json.dumps(d))
            m = meta(f); [m.pop(k, None) for k in ('recovery_hold', 'recovery_probe')]
            m.update(recovery_next_at=refused + 60, next_attempt_at=refused + 60, last_attempt_started_at=refused)
            for a in m['attempts']: a.update(started_at=refused, completed_at=refused)
            meta_path(f).write_text(json.dumps(m))
            q = f.command('claude')['week']['request']
            assert not q['attempted'] and len(reqs(f)) == 1 and near(q['deferred_until'] or 0, refused + 120, 1), (on_card, q)
        checks.append('a level-1 refusal recorded under the old 60 s spacing (on the card, or only in the attempt history) still waits 120 s after the upgrade')
        # A refused tap at the target waits the target the gate used, not an older persisted one.
        f.reset(); f.command('claude')
        seed(f, poll_interval_seconds=30, recovery_state='recovering', rate_limit_failures=0, recovery_successes=3, recovery_probe=True,
             recovery_hold=20, next_manual_at=time.time() - 1)
        age_attempt(f, by=61); f.sequence['claude'] = [{'status': 429, 'retry': 0}]
        slot = f.command('claude', 'manual')['week']; m = meta(f)
        assert slot['request']['attempted'] and (m['rate_limit_failures'], m['recovery_hold'], m['recovery_probe']) == (0, 20, True), m
        assert near(m['next_attempt_at'] - time.time(), 60, 2) and slot['poll_interval_seconds'] == 60, (m['next_attempt_at'] - time.time(), slot['poll_interval_seconds'])
        checks.append('a refused tap at level 0 waits the 60 s target its gate used (persisted 30 s ignored) and keeps level, hold and probe')

        # Codex: independent, same server/local split, no Claude recovery state.
        f.reset(); f.sequence['codex'] = [{'status': 429, 'retry': 0}]
        c = f.command('codex')['codex']; m = meta(f, 'codex')
        assert c['recovery_state'] == 'normal' and 'server_retry_at' not in m and near(c['retry_at'] - time.time(), 60), (c, m)
        q = f.command('codex', 'manual')['codex']['request']; assert q['deferred_by'] == 'manual_floor', q
        f.sequence['codex'] = [{'status': 429, 'retry': 120}]; age_attempt(f, 'codex')
        f.command('codex', 'manual'); m = meta(f, 'codex'); assert near(m['server_retry_at'] - time.time(), 120), m
        age_attempt(f, 'codex'); q = f.command('codex', 'manual')['codex']['request']
        assert q['deferred_by'] == 'server_retry' and len(reqs(f, 'codex')) == 2 and not reqs(f), (q, f.requests)
        checks.append('Codex: 429 Retry-After 0 is local 60 s (manual floor applies), Retry-After 120 is server authority; no Claude requests or recovery state')
        save(root / 'fast-trace.json', {'requests': f.requests, 'out': out})
    finally:
        f.close()
    return {'checks': checks}


def s5(root):
    """S5: the real reader against a server model that refuses any request less than `gap` seconds
    after its last accepted one. Virtual time advances by the wait the reader chose; metadata aging
    makes each wait elapse at once, so no real minutes pass. A wait is the reader's next deadline
    minus its last attempt's completion, so a slow machine does not shorten it; the model still
    allows 0.5 s for the few milliseconds between setting that deadline and completing."""
    f = Fixture(SCRIPT, root, 's5-fixture'); trace = []; clock = 0.0; accepted_at = 0.0
    try:
        f.command('claude')  # a healthy reading at virtual time 0
        done = meta(f)['attempts'][-1]['completed_at']  # completion of the request just made
        assert len(reqs(f)) == 1

        def attempt(gap, number):
            nonlocal clock, accepted_at, done
            card = f.command('claude', only=True)['week']
            # The card's deadline must belong to the request just made, never to an older one.
            assert card['last_attempt_completed_at'] == done, (number, card['last_attempt_completed_at'], done)
            clock += max(0.0, card['next_refresh_at'] - done)  # the wait the reader chose
            before = meta(f)
            level, hold, probe = int(before.get('rate_limit_failures', 0)), before.get('recovery_hold', 10), before.get('recovery_probe') is True
            refuse = clock - accepted_at < gap - 0.5
            f.sequence['claude'] = [{'status': 429, 'retry': 0} if refuse else {}]
            f.advance(age=1000); expire_gates(f)
            made = len(reqs(f))
            slot = f.command('claude')['week']
            assert slot['request']['attempted'] and len(reqs(f)) == made + 1, (number, slot['request'])
            latest = meta(f)['attempts'][-1]['completed_at']
            assert latest > done, (number, latest, done)  # a new completion record for this request
            done = latest
            if not refuse: accepted_at = clock
            after = meta(f)
            row = {'attempt': number, 'clock': round(clock, 1), 'level': level, 'hold': hold, 'probe': probe,
                   'outcome': 'refused' if refuse else 'accepted', 'level_after': int(after.get('rate_limit_failures', 0)),
                   'hold_after': after.get('recovery_hold', 10), 'recovering_after': after.get('recovery_state') == 'recovering'}
            trace.append(row)
            return row

        first = [attempt(100, n) for n in range(1, 301)]
        refused = [r for r in first if r['outcome'] == 'refused']
        assert len(refused) <= 6, [(r['attempt'], r['level'], r['hold']) for r in refused]
        assert refused and refused[0]['attempt'] == 1 and all(r['probe'] for r in refused[1:]), refused
        assert max(r['hold_after'] for r in first) == 120, first[-1]
        accepted = [0.0] + [r['clock'] for r in first if r['outcome'] == 'accepted']  # from the seed reading
        gaps = [b - a for a, b in zip(accepted, accepted[1:])]  # between readings, refusals included
        assert max(gaps) <= 300, max(gaps)
        # The endpoint relaxes: within the next `hold` successes the reader is back at the target, then exits.
        hold, second = first[-1]['hold_after'], []
        while not second or second[-1]['recovering_after']:
            second.append(attempt(60, 301 + len(second)))
            assert len(second) <= 2 * hold + 2, second[-1]
        assert all(r['outcome'] == 'accepted' for r in second), [r for r in second if r['outcome'] != 'accepted']
        back = next(i for i, r in enumerate(second) if r['level_after'] == 0)
        assert back < hold, (back, hold)
        assert second[-1]['hold_after'] == hold // 2 and meta(f)['recovery_hold'] == hold // 2, second[-1]
        summary = {'phase_1': {'attempts': len(first), 'refused': len(refused), 'refused_at': [r['attempt'] for r in refused],
                               'max_gap_s': max(gaps), 'final_hold': first[-1]['hold_after']},
                   'phase_2': {'attempts': len(second), 'refused': 0, 'level_0_after': back + 1, 'exit_hold': second[-1]['hold_after']}}
        (root / 's5-trace.json').write_text(json.dumps({'summary': summary, 'trace': trace}, indent=1))
        return [f'S5: 300 automatic attempts against one-per-100-s: {len(refused)} refusals (first from the normal pace, the rest at probes '
                f'{[r["attempt"] for r in refused[1:]]}), hold reached 120, longest gap between readings {max(gaps):.0f} s; '
                f'one-per-60-s afterwards: back at the target after {back + 1} successes, exit after {len(second)} with hold {hold // 2}, no refusal']
    finally:
        f.close()


if __name__ == '__main__':
    p = argparse.ArgumentParser(); p.add_argument('--script', required=True); p.add_argument('--out', required=True); a = p.parse_args()
    SCRIPT = guard(a.script); OUT = guard(a.out)
    OUT.mkdir(parents=True, exist_ok=False)
    report = {'reader_sha256': sha(SCRIPT), 'limits': ['synthetic loopback fixtures; no live provider readiness claim']}
    code = 0
    try:
        report['checks'] = fast(OUT / 'fast')['checks'] + s5(OUT / 's5'); report['result'] = 'pass'; print('throttle: pass', flush=True)
    except Exception as exc:
        report.update(result='fail', error=str(exc), traceback=traceback.format_exc()); code = 1; print(clean(report['traceback']), flush=True)
    finally:
        save(OUT / 'result.json', report)
    sys.exit(code)
