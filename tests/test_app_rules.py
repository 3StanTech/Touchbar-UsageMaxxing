#!/usr/bin/env python3
"""App rules through the real built verification executable (no Touch Bar or GUI needed):
limit-notification eligibility and its restart ledger, monitoring-gap warnings, and the
Touch Bar health label and menu line for each reader state.

Run: USAGE_TEST_ROOT=<dir> python3 test_app_rules.py --app <verification .app under root> --out <dir under root>
"""
import argparse, json, os, plistlib, re, struct, subprocess, sys, time, zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixture_usage import Fixture, guard, iso  # noqa: E402

p = argparse.ArgumentParser(); p.add_argument('--app', required=True); p.add_argument('--out', required=True); a = p.parse_args()
APP, OUT = guard(a.app), guard(a.out)
OUT.mkdir(parents=True, exist_ok=True)
assert plistlib.loads((APP / 'Contents/Info.plist').read_bytes())['CFBundleIdentifier'] == 'local.agents.usagetouchbar.provider-verification', 'verification bundle required'
EXE = APP / 'Contents/MacOS/UsageTouchBar'
results = []


def check(name, condition, detail=None):
    results.append({'case': name, 'result': 'pass' if condition else 'fail', **({'detail': detail} if not condition else {})})


def run(flag, data, tag):
    root = OUT / tag; root.mkdir(parents=True, exist_ok=True)
    inp, out = root / 'input.json', root / 'output.json'
    inp.write_text(json.dumps(data))
    r = subprocess.run([str(EXE), '--' + flag, str(inp), str(out)], capture_output=True, text=True, timeout=20)
    return r, (json.loads(out.read_text()) if r.returncode == 0 else None)


# Limit notifications: 90 % five-hour / 98 % weekly from fresh measured readings only.
now = time.time(); cases = []; expected = []; counter = 0


def add(name, expected_schedule=True, expected_eligible=None, **changes):
    global counter
    counter += 1
    window = {'provider': 'claude', 'kind': 'five_hour', 'percent': 90, 'reset': now + 3600 + counter * 3, 'acquired': now, 'basis': 'api_acquisition', 'interval': 30, 'fresh': True, 'account': 'test-account'}
    window.update(changes)
    cases.append({'case': name, 'now': now, 'window': window})
    expected.append((expected_schedule, expected_schedule if expected_eligible is None else expected_eligible))


for provider in ['claude', 'codex']:
    for kind, values in [('five_hour', [87.99, 88, 89.99, 90, 100]), ('seven_day', [96.99, 97, 97.99, 98, 100])]:
        for pct in values: add(f'{provider}/{kind}/{pct}', pct >= (90 if kind == 'five_hour' else 98), provider=provider, kind=kind, percent=pct)
reset = now + 7200
add('high startup/jump', reset=reset); add('restart persisted dedup', False, True, reset=reset)
add('independent weekly window', kind='seven_day', percent=98, reset=reset); add('independent other provider', provider='codex', reset=reset)
add('one-second drift', False, True, reset=reset + 1)
add('same reset on a different account', reset=reset, account='another-account')
add('unknown account', False, False, account=None)
add('matched Desktop acquisition', reset=reset + 5, basis='desktop_acquisition')
add('Desktop acquisition without a reset', False, False, reset=None, basis='desktop_acquisition')
add('genuine new period', reset=reset + 5400)
for status, name in [(0, 'permission undetermined'), (1, 'permission denied'), (2, 'authorized'), (3, 'provisional')]:
    add(name, status in (2, 3), True); cases[-1]['authorization'] = status
for name, changes in [('stale', {'fresh': False}), ('age exceeds fast allowance', {'acquired': now - 36}), ('age exceeds normal allowance', {'acquired': now - 66, 'interval': 60}),
                      ('future', {'acquired': now + 1}), ('unknown native age', {'acquired': None, 'basis': 'unverified_native_receipt'}), ('reset missing', {'reset': None}),
                      ('window ended', {'reset': now}), ('unknown percentage', {'percent': None}), ('unknown source', {'basis': 'unknown'}), ('invalid provider', {'provider': 'other'})]:
    add(name, False, **changes)
add('fast freshness boundary', acquired=now - 35); add('normal freshness boundary', interval=60, acquired=now - 65)
r, actual = run('notification-rules', {'cases': cases}, 'notification-rules')
ok = actual is not None and [row['case'] for row in actual] == [c['case'] for c in cases]
for row, (schedule, eligible) in zip(actual or [], expected):
    ok = ok and row['schedules'] == schedule and row['eligible'] == eligible
check(f'limit notification rules ({len(cases)} cases)', ok, r.stderr or actual)
(OUT / 'notification-rules/rules-ledger.json').write_text('{corrupt')
r, _ = run('notification-rules', {'cases': cases}, 'notification-rules')
check('corrupt notification ledger fails closed', r.returncode != 0, r.returncode)
legacy_id = f'usage-limit.claude.five_hour.{int(reset)}'
old_schedule = now - 30
legacy_cases = [
    {'case': 'legacy drift suppressed', 'now': now,
     'window': dict(cases[20]['window'], reset=reset + 1)},
    {'case': 'corrected period remains active after original reset', 'now': int(reset) + .5,
     'window': dict(cases[20]['window'], reset=int(reset) + 1, acquired=int(reset) - .5)},
    {'case': 'after actual rollover', 'now': reset + 2,
     'window': dict(cases[20]['window'], reset=reset + 3600, acquired=reset + 2)},
]
r, rows = run('notification-rules', {'cases': legacy_cases, 'seed': {
    'version': 1, 'scheduled': {legacy_id: old_schedule}}}, 'legacy-limit')
ledger = json.loads((OUT / 'legacy-limit/rules-ledger.json').read_text()) if rows else {}
check('legacy reset identity suppresses drift, allows genuine rollover and keeps original time',
      rows is not None and [row['schedules'] for row in rows] == [False, False, True]
      and ledger['scheduled'].get(legacy_id) == old_schedule, r.stderr or rows)


uncertain = dict(cases[20]['window'], reset=reset)
r, rows = run('notification-rules', {'seed': {
    'version': 2, 'scheduled': {}, 'intents': {legacy_id: now - 1}, 'nativeSeen': {}, 'delivery': {},
    'warningAccounts': {legacy_id: 'test-account'}, 'episodes': {}, 'readings': {},
}, 'cases': [
    {'case': 'interrupted send suppresses repeat', 'now': now, 'window': uncertain},
    {'case': 'another account can warn', 'now': now, 'window': dict(uncertain, account='different-account')},
    {'case': 'genuine rollover can warn', 'now': reset + 2,
     'window': dict(uncertain, acquired=reset + 2, reset=reset + 3600)},
]}, 'interrupted-send')
check('durable send intent prevents a repeat with no surviving native record',
      rows is not None and [row['schedules'] for row in rows] == [False, True, True], r.stderr or rows)

# Monitoring-gap warnings: three active minutes without fresh data near a limit, once per outage.
base = {'provider': 'claude', 'kind': 'five_hour', 'percent': 88, 'reset': now + 3600, 'acquired': now - 180, 'basis': 'api_acquisition', 'interval': 30, 'fresh': False, 'account': 'test-account'}
cases, expected = [], []


def gap(name, scheduled, windows=None, **changes):
    row = {'case': name, 'now': now, 'active_age': 180, 'authorized': True, 'windows': windows or []}
    row.update(changes); cases.append(row); expected.append(scheduled)


gap('179.999 active grace', 0, [base], active_age=179.999)
gap('denied permission', 0, authorized=False)
gap('idle cancels warning', 0, active_age=None)
gap('180 boundary sends one', 1)
gap('restart/permission/focus preserve sent', 0)
gap('same acquisition replay', 0, [base])
gap('partial other window does not recover five', 0, [dict(base, kind='seven_day', percent=20, acquired=now)])
gap('future acquisition rejected', 0, [dict(base, percent=1, acquired=now + 1)])
gap('native update does not erase evidence', 0, [dict(base, percent=1, basis='unverified_native_receipt', acquired=None)])
gap('low trusted acquisition closes episode', 0, [dict(base, percent=10, acquired=now)])
gap('later near reading gets new outage', 1, [dict(base, acquired=now + 1)], now=now + 181)
r, rows = run('monitoring-rules', {'seed': {'version': 1, 'scheduled': {'usage-limit.claude.five_hour.legacy': now}}, 'cases': cases}, 'monitoring-episode')
ok = rows is not None and [row['case'] for row in rows] == [c['case'] for c in cases] and all(len(row['scheduled']) == n for row, n in zip(rows, expected))
ok = ok and all('usage-limit.claude.five_hour.legacy' in row['ledger']['scheduled'] for row in rows) and rows[3]['scheduled'] != rows[-1]['scheduled']
check(f'monitoring episode rules ({len(cases)} cases)', ok, r.stderr or rows)
count = 0
for provider in ['claude', 'codex']:
    for kind, threshold in [('five_hour', 88), ('seven_day', 97)]:
        for name, changes, n in [('below', {'percent': threshold - .01}, 0), ('threshold', {'percent': threshold}, 1), ('179.999 reading', {'acquired': now - 179.999}, 0),
                                 ('missing reset', {'reset': None}, 0), ('expired reset', {'reset': now}, 0), ('future reading', {'acquired': now + 1}, 0), ('missing reading', {'acquired': None}, 0)]:
            win = dict(base, provider=provider, kind=kind, percent=threshold); win.update(changes)
            r, rows = run('monitoring-rules', {'seed': {'version': 1, 'scheduled': {}}, 'cases': [{'case': name, 'now': now, 'active_age': 180, 'authorized': True, 'windows': [win]}]}, f'monitoring-{provider}-{kind}-{count}')
            check(f'monitoring boundary {provider}/{kind}/{name}', rows is not None and len(rows) == 1 and rows[0]['case'] == name and len(rows[0]['scheduled']) == n, r.stderr or rows)
            count += 1


# Health labels: what the strip and menu say for each reader state.
def meter(pct, age, fresh=True):
    return {'pct': pct, 'end': '', 'color': '48,209,88', 'fetched_at': now - age, 'observed_at': now - age, 'freshness_basis': 'api_acquisition', 'is_fresh': fresh}


def card(failure=None, age=10, fresh=True, **extra):
    row = {'name': 'Claude', 'five_hour': meter(40, age, fresh), 'seven_day': meter(20, age, fresh), 'fetched_at': now - age, 'poll_interval_seconds': 60,
           'next_refresh_at': now + 50, 'diagnostics': {'current_failure': failure} if failure else {}}
    if failure: row.update(error='usage_unavailable', fetch_error=failure)
    row.update(extra); return row


labels = [
    ('healthy', card(), [None, None], 'up to date'),
    ('credential expired', card('sign_in_expired', 700, False), ['↻\u202f11m', '↻\u202f11m'], 'usage reader credential expired'),
    ('credential rejected', card('sign_in_expired', 700, False, last_http_status=401), ['↻\u202f11m', '↻\u202f11m'], 'endpoint rejected'),
    ('credential missing', card('sign_in_required', 700, False), ['↻\u202f11m', '↻\u202f11m'], 'usage reader credential unavailable'),
    ('local retry', card('rate_limited', 400, False, next_refresh_at=now + 245), ['↻\u202f6m', '↻\u202f6m'], 'local retry in 4m'),
    ('server retry', card('rate_limited', 400, False, server_retry_at=now + 240), ['↻\u202f6m', '↻\u202f6m'], 'server asked to wait 4m'),
    ('expired window', card(five_hour=dict(meter(90, 30, False), expired=True)), ['↻\u202f<1m', None], 'reset elapsed'),
    ('weekly only', card('partial_response', five_hour=dict(meter(92, 720, False), unavailable_reason='missing_window')),
     ['↻\u202f12m', None], 'missing from response'),
    ('Desktop with unknown reset', card(five_hour=dict(meter(45, 12), freshness_basis='desktop_acquisition')),
     ['↻\u202f<1m', None], 'Desktop reset unknown'),
    ('access denied', card('access_denied', 700, False), ['↻\u202f11m', '↻\u202f11m'], 'usage access denied'),
    ('stale without failure', card(None, 720, False), ['↻\u202f12m', '↻\u202f12m'], 'waiting for fresh usage'),
] + [(f'{failure}, cached reading kept', card(failure, 700, False), ['↻\u202f11m', '↻\u202f11m'], text) for failure, text in [
    ('transport_timeout', 'usage request timed out'), ('renewal_transport_timeout', 'usage request timed out'),
    ('malformed_response', 'usage response incomplete or invalid'), ('renewal_malformed_response', 'usage response incomplete or invalid'),
    ('partial_response', 'usage response incomplete or invalid'), ('operation_timeout', 'usage read timed out'),
    ('budget_timeout', 'usage read timed out'), ('app_timeout', 'usage read timed out'),
    ('network_error', 'connection failed'), ('usage_unavailable', 'usage unavailable')]] + [
    ('Grok sign-in expired, last reading kept',
     {'name': 'Grok', 'seven_day': dict(meter(30, 700, False), resets_at=now + 86400), 'fetched_at': now - 700,
      'poll_interval_seconds': 60, 'next_refresh_at': now + 120, 'error': 'sign_in_required',
      'sign_in_configured': True, 'diagnostics': {}},
     [None, '↻\u202f11m'], 'sign-in expired; showing the last reading'),
    ('Grok sign-in expired, kept week already reset',
     {'name': 'Grok', 'seven_day': dict(meter(30, 700, False), resets_at=now - 60), 'fetched_at': now - 700,
      'poll_interval_seconds': 60, 'next_refresh_at': now + 120, 'error': 'sign_in_required',
      'sign_in_configured': True, 'diagnostics': {}},
     [None, '↻\u202f11m'], 'usage reader credential unavailable'),
    ('network error, no cached reading', dict(card('network_error'), five_hour={}, seven_day={}), [None, None], 'connection failed')]
r, rows = run('health-labels', {'cases': [{'case': n, 'now': now, 'card': c} for n, c, _, _ in labels]}, 'health-labels')
check('health labels: one result per case, in order', rows is not None and [row['case'] for row in rows] == [n for n, _, _, _ in labels], r.stderr or rows)
for (name, _, ages, text), row in zip(labels, rows or [{}] * len(labels)):
    check(f'health label: {name}', row.get('ages') == ages and text in (row.get('description') or ''), r.stderr or row)
check('provider fallback when both windows are unavailable', rows is not None and rows[-1]['empty'] == '↻', rows[-1] if rows else None)


def png_rows(path):
    """Width, height and RGBA rows of the app's 8-bit RGBA, non-interlaced PNG snapshot."""
    data, pos, idat = path.read_bytes(), 8, b''
    while pos < len(data):
        size, kind = struct.unpack('>I4s', data[pos:pos + 8]); body = data[pos + 8:pos + 8 + size]; pos += 12 + size
        if kind == b'IHDR': width, height, depth, color, _, _, interlace = struct.unpack('>IIBBBBB', body)
        elif kind == b'IDAT': idat += body
    assert (depth, color, interlace) == (8, 6, 0), 'snapshot must be 8-bit RGBA'
    raw, stride, rows, prev = zlib.decompress(idat), width * 4, [], bytearray(width * 4)
    for y in range(height):
        kind, line = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            left, up, corner = (line[i - 4] if i >= 4 else 0), prev[i], (prev[i - 4] if i >= 4 else 0)
            if kind == 4:
                guess = left + up - corner
                pick = min((abs(guess - left), 0, left), (abs(guess - up), 1, up), (abs(guess - corner), 2, corner))[2]
            else:
                pick = [0, left, up, (left + up) // 2][kind]
            line[i] = (line[i] + pick) & 255
        rows.append(line); prev = line
    return width, height, rows


def grok_age_label_width(path):
    """Width of the stale-amber text right of Grok's blue mark in the strip snapshot, in widths of
    that 8-point mark (both share the strip's scaling). Claude and Codex sit left of the mark.
    An age label such as '↻ 11m' measures about 4; the arrow alone about 1; none 0."""
    width, height, rows = png_rows(path)
    pixels = [(x, rows[y][4 * x:4 * x + 4]) for y in range(height) for x in range(width)]
    mark = [x for x, (r, g, b, a) in pixels if a == 255 and r <= 60 and 90 <= g <= 150 and b >= 230]
    if not mark: return None
    amber = [x for x, (r, g, b, a) in pixels if x > max(mark) and a == 255 and r >= 230 and 170 <= g <= 220 and b <= 60]
    return (max(amber) - min(amber) + 1) / (max(mark) - min(mark) + 1) if amber else 0


def grok_overview(*, signed_in=True, grok_active=True, expired=False):
    tag = ("grok-overview" if signed_in else "grok-unsigned") if not expired else "grok-expired"
    tag += "" if signed_in and not expired else f"-{'active' if grok_active else 'idle'}"
    fixture = Fixture(guard(APP.parent / "reader/statusline.sh"), OUT, tag)
    state = fixture.root / "state"
    state.mkdir()
    activity = fixture.root / "activity.json"
    if not signed_in:
        fixture.cfg.pop("grok_token")
        fixture.config.write_text(json.dumps(fixture.cfg))
    kept = after = None
    if expired:
        # A reading taken while the sign-in was valid, then the same sign-in expires.
        fixture.cfg.pop("grok_token")
        auth = fixture.grok_auth_file()
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-expiring", "expires_at": iso(time.time() + 3600)}}))
        kept = fixture.command("grok")["grok"]["seven_day"]["pct"]
        fixture.advance("grok", age=700)
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-expiring", "expires_at": iso(time.time() - 60)}}))
        after = fixture.command("grok", only=True)["grok"]
        kept = kept if after["seven_day"]["pct"] == kept and not after["seven_day"]["is_fresh"] else None
        fixture.count["grok"] = 0
    activity.write_text(json.dumps([
        {"after": 0.01, "providers": ["grok"] if grok_active else []},
        {"after": 1.2, "snapshot": "overview-at-limit"},
        {"after": 1.3, "health": True},
        {"after": 1.5, "tap": True},
    ]))
    fixture.rows.update(claude=(91, 100), codex=(100, 98), grok=(None, 100))
    env = os.environ | {"USAGE_TEST_STATE": str(state), "USAGE_TEST_ACTIVITY": str(activity),
                        "USAGE_TEST_CONFIG": str(fixture.config), "USAGE_TEST_READER": str(fixture.script)}
    try:
        with subprocess.Popen([str(EXE)], env=env, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE) as app:
            try:
                deadline = time.monotonic() + 8
                path = state / "events.json"
                events = []
                while time.monotonic() < deadline and app.poll() is None:
                    if path.is_file():
                        events = json.loads(path.read_text())
                        # The tap can settle on Grok's result just before Grok's own completion row lands.
                        tap = next((i for i, row in enumerate(events) if row["event"] == "tap"), len(events))
                        if any(row["event"] == "tap-feedback" for row in events) and any(
                                row["event"] == "refresh-complete" and row["provider"] == "grok" for row in events[tap:]):
                            break
                    time.sleep(0.04)
                health_row = next((row for row in events if row["event"] == "health"), None)
                health = health_row["detail"].split(" | ")[-1] if health_row else ""
                providers = {row["provider"] for row in events if row["event"] == "refresh-complete"}
                feedback = [row["detail"] for row in events if row["event"] == "tap-feedback"]
                # For Grok the app logs the strip's own row, so week= is the percentage on screen.
                grok_done = [row["detail"] for row in events if row["event"] == "refresh-complete" and row["provider"] == "grok"]
                weeks = {float(m.group(1)) for d in grok_done if (m := re.search(r" week=(-?[\d.]+)$", d))}
                snapshot = state / "overview-at-limit.png"
                label_width = grok_age_label_width(snapshot) if snapshot.is_file() else None
                if expired:
                    # The age label the shipping parser and label rule give the reader's own kept card at the
                    # menu's moment, and an amber label right of Grok's mark in the live strip wider than the arrow alone.
                    age = re.search(r"weekly (\d+)s old", health)
                    labels = None
                    if age and after is not None:
                        _, rows = run("health-labels", {"cases": [{"case": tag, "now": health_row["time"], "card": after}]}, tag + "-labels")
                        labels = rows[0]["ages"] if rows else None
                    check(f"{'active' if grok_active else 'inactive'} expired Grok shows the kept weekly percentage and its strip age label",
                          kept is not None and grok_done != [] and all(d.startswith("sign_in_required ") for d in grok_done)
                          and weeks == {float(kept)} and health.startswith("Grok:")
                          and "sign-in expired; showing the last reading" in health
                          and age is not None and 700 <= int(age.group(1)) < 760
                          and labels == [None, f"↻\u202f{int(age.group(1)) // 60}m"]
                          and label_width is not None and label_width >= 2.5,
                          {"kept": kept, "grok": grok_done, "health": health, "labels": labels, "label_width": label_width})
                if expired and grok_active:
                    check("active expired Grok settles amber without a Grok request",
                          len(feedback) == 1 and "grok=sign_in_required" in feedback[0]
                          and fixture.count["grok"] == 0, feedback)
                elif expired:
                    check("inactive expired Grok keeps its last reading with its age and taps stay fresh",
                          kept is not None and feedback == ["fresh"] and fixture.count["grok"] == 0
                          and health.startswith("Grok:") and "sign-in expired; showing the last reading" in health
                          and age is not None and 700 <= int(age.group(1)) < 760,
                          {"feedback": feedback, "health": health, "kept": kept})
                elif signed_in:
                    check("native 621-point overview renders and Grok menu reports its reset",
                          (state / "overview-at-limit.png").is_file() and health.startswith("Grok:")
                          and "resets " in health and "5-hour" not in health
                          and re.search(r"\d{1,2}:\d{2}:\d{2}", health) is not None, health)
                    check("Grok-only startup reads all windows and a tap settles once",
                          providers == {"claude", "codex", "grok"} and len(feedback) == 1,
                          {"providers": sorted(providers), "feedback": feedback})
                    check("signed-in Grok shows the served weekly percentage with no stale age label",
                          grok_done != [] and all(d.startswith("ok ") for d in grok_done)
                          and weeks == {float(fixture.rows["grok"][1])} and label_width == 0,
                          {"grok": grok_done, "label_width": label_width})
                elif grok_active:
                    check("active unsigned Grok settles amber without a Grok request",
                          len(feedback) == 1 and "grok=sign_in_required" in feedback[0]
                          and fixture.count["grok"] == 0, feedback)
                else:
                    check("inactive unsigned Grok does not suppress fresh Claude and Codex feedback",
                          feedback == ["fresh"] and fixture.count["grok"] == 0, feedback)
            finally:
                if app.poll() is None:
                    app.terminate()
                app.communicate(timeout=5)
    finally:
        fixture.close()


grok_overview()
grok_overview(signed_in=False)
grok_overview(signed_in=False, grok_active=False)
grok_overview(expired=True)
grok_overview(expired=True, grok_active=False)

# The app ships its own reader: the bundled copy equals the repository reader and no path is recorded.
bundled = APP / 'Contents/Resources/statusline.sh'
source = Path(__file__).resolve().parent.parent / 'statusline/statusline.sh'
info = plistlib.loads((APP / 'Contents/Info.plist').read_bytes())
check('bundle carries the reader in Resources, executable and identical to the source',
      bundled.is_file() and os.access(bundled, os.X_OK) and bundled.read_bytes() == source.read_bytes(), str(bundled))
check('Info.plist records no reader path', 'UsageReaderPath' not in info, sorted(info))
(OUT / 'app-rules-results.json').write_text(json.dumps({'checks': results}, indent=2))
failed = [x for x in results if x['result'] != 'pass']
print(f'app rules: {len(results) - len(failed)}/{len(results)} passed')
for x in failed: print('FAIL', json.dumps(x)[:600])
sys.exit(1 if failed else 0)
