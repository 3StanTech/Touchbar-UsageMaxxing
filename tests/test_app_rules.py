#!/usr/bin/env python3
"""App rules through the real built verification executable (no Touch Bar or GUI needed):
limit-notification eligibility and its restart ledger, monitoring-gap warnings, the
Touch Bar health label and menu line for each reader state, the meter tiles and provider
pages for each strip state, tile taps and pages in the running app, recovering-Claude taps,
and the JSONL app log.

Run: USAGE_TEST_ROOT=<dir> python3 test_app_rules.py --app <verification .app under root> --out <dir under root>
"""
import argparse, json, os, plistlib, re, subprocess, sys, time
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


def read_events(path):
    """The app log, one JSON object per line; a line still being written is skipped."""
    rows = []
    if path.is_file():
        for line in path.read_text().splitlines():
            try:
                rows.append(json.loads(line))
            except ValueError:
                pass
    return rows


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
    # Only the signed-in overview checks the rendered strip.
    activity.write_text(json.dumps([
        {"after": 0.01, "providers": ["grok"] if grok_active else []},
        *([{"after": 1.2, "snapshot": "overview-at-limit"}] if signed_in and not expired else []),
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
                path = state / "events.jsonl"
                events = []
                while time.monotonic() < deadline and app.poll() is None:
                    if path.is_file():
                        events = read_events(path)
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
                if expired:
                    # The age label the shipping parser and label rule give the reader's own kept card at the menu's moment.
                    age = re.search(r"weekly (\d+)s old", health)
                    labels = None
                    if age and after is not None:
                        _, rows = run("health-labels", {"cases": [{"case": tag, "now": health_row["time"], "card": after}]}, tag + "-labels")
                        labels = rows[0]["ages"] if rows else None
                    check(f"{'active' if grok_active else 'inactive'} expired Grok keeps the weekly percentage in its strip row and its age label",
                          kept is not None and grok_done != [] and all(d.startswith("sign_in_required ") for d in grok_done)
                          and weeks == {float(kept)} and health.startswith("Grok:")
                          and "sign-in expired; showing the last reading" in health
                          and age is not None and 700 <= int(age.group(1)) < 760
                          and labels == [None, f"↻\u202f{int(age.group(1)) // 60}m"],
                          {"kept": kept, "grok": grok_done, "health": health, "labels": labels})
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
                    check("signed-in Grok strip row has the served weekly percentage",
                          grok_done != [] and all(d.startswith("ok ") for d in grok_done)
                          and weeks == {float(fixture.rows["grok"][1])},
                          {"grok": grok_done})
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

# Meter tiles and provider pages: what each strip state shows, through the shipping parser and builders.
NNBSP = ' '
# A stale Grok cannot keep its name beside the percentage and age in 122 pt; its marker stays.
GROK_STALE_KEEPS_NAME = False


def window(pct, age=10, fresh=True, reset=None, **extra):
    row = {'pct': pct, 'end': '', 'color': '48,209,88', 'fetched_at': now - age, 'observed_at': now - age,
           'freshness_basis': 'api_acquisition', 'is_fresh': fresh}
    if reset is not None:
        row['resets_at'] = reset
    row.update(extra)
    return row


def tcard(name, five=None, week=None, **extra):
    row = {'name': name, 'five_hour': five or {}, 'seven_day': week or {}, 'fetched_at': now - 10,
           'poll_interval_seconds': 60, 'next_refresh_at': now + 50, 'diagnostics': {}}
    row.update(extra)
    return row


WEEK_RESET = now + 4 * 86400 + 3600
typical = {
    'week': tcard('Claude', window(51, reset=now + 51 * 60 + 30), window(30, reset=WEEK_RESET)),
    'codex': tcard('Codex', window(27, reset=now + 70 * 60 + 30), window(17, reset=WEEK_RESET + 7200)),
    'grok': tcard('Grok', week=window(18, reset=WEEK_RESET + 600)),
}


def variant(**cards):
    return dict(typical, **cards)


def products(rows, bot, age=10, fresh=True):
    return {'rows': [{'product': n, 'percent': p} for n, p in rows], 'bot_percent': bot, 'fetched_at': now - age, 'is_fresh': fresh}


def grok_with(products_card, pct=18, age=10, fresh=True):
    return tcard('Grok', week=window(pct, age=age, fresh=fresh, reset=WEEK_RESET + 600), products=products_card)


strip_cases = {
    'typical': typical,
    'claude five-hour limit': variant(week=tcard('Claude', window(100, reset=now + 71 * 60 + 30), window(84, reset=WEEK_RESET))),
    'claude weekly limit': variant(week=tcard('Claude', window(64, reset=now + 51 * 60 + 30), window(100, reset=WEEK_RESET))),
    'codex weekly stale 12 min': variant(codex=tcard('Codex', window(63, reset=now + 125 * 60 + 30), window(47, age=720, fresh=False, reset=WEEK_RESET))),
    'starting up': variant(week=dict(tcard('Claude'), loading=True), codex=tcard('Codex'), grok=tcard('Grok', week=window(18, reset=now - 60))),
    'grok exact decimal': variant(grok=tcard('Grok', week=window(72.5, reset=WEEK_RESET))),
    'worst case: limits, Codex hours stale, Grok full': variant(
        week=tcard('Claude', window(100, reset=now + 299 * 60 + 30), window(100, reset=now + 6 * 86400 + 3 * 3600)),
        codex=tcard('Codex', window(63, age=82800, fresh=False, reset=now + 3600), window(47, age=79200, fresh=False, reset=WEEK_RESET)),
        grok=tcard('Grok', week=window(100, reset=WEEK_RESET))),
    'worst case: all three stale': variant(
        week=tcard('Claude', window(100, age=2280, fresh=False, reset=now + 3600), window(100, age=7200, fresh=False, reset=WEEK_RESET)),
        codex=tcard('Codex', window(63, age=2280, fresh=False, reset=now + 3600), window(47, age=82800, fresh=False, reset=WEEK_RESET)),
        grok=tcard('Grok', week=window(72.5, age=1500, fresh=False, reset=WEEK_RESET))),
}
page_cases = {
    'codex page': ('codex', typical),
    'grok page with Grok Bot': ('grok', variant(grok=grok_with(products([('GrokBot', 1.0), ('GrokBuild', 3.0)], 1.0)))),
    'grok page without a Grok Bot row': ('grok', variant(grok=grok_with(products([('GrokBuild', 3.0)], 0.0)))),
    'grok page with no products': ('grok', variant(grok=grok_with(products([], 0.0)))),
    'grok page stale': ('grok', variant(grok=grok_with(products([('GrokBot', 1.0), ('GrokBuild', 3.0)], 1.0, age=1500, fresh=False), age=1500, fresh=False))),
    'grok page unavailable': ('grok', variant(grok=grok_with(None))),
    'grok page malformed products': ('grok', variant(grok=grok_with({'rows': [], 'bot_percent': '1', 'fetched_at': now, 'is_fresh': True}))),
    'grok page hides 0% products': ('grok', variant(grok=grok_with(products([('GrokBot', 2.0), ('GrokBuild', 0.0), ('GrokImagine', 4.0)], 2.0)))),
}
model_input = [{'case': n, 'now': now, 'width': 621, 'cards': c} for n, c in strip_cases.items()]
model_input += [{'case': n, 'now': now, 'width': 621, 'cards': c, 'page': key} for n, (key, c) in page_cases.items()]
r, models = run('strip-model', {'cases': model_input}, 'strip-model')
models = {row['case']: row for row in models or []}
check('strip model: one result per case', len(models) == len(model_input), r.stderr or sorted(models))


def tiles(name):
    return {t['key']: t for t in models.get(name, {}).get('tiles', [])}


def joined(parts):
    return ''.join(p for p in parts if p != '[segments]').strip()


t = tiles('typical')
check('tiles: fixed widths 243.5/243.5/122 with 6-point gaps at 621 pt',
      [(t[k]['x'], t[k]['width']) for k in ('claude', 'codex', 'grok')] == [(0, 243.5), (249.5, 243.5), (499, 122)] if t else False, t)
check('tiles: typical day fits at level 0 with names, 5H segments, countdown and 7D',
      t != {} and all(x['level'] == 0 and x['name_shown'] and x['fits'] for x in t.values())
      and t['claude']['left'] == ['[segments]', ' ', '51%', ' 51m'] and t['claude']['right'] == ['7D ', '30%']
      and t['codex']['left'] == ['[segments]', ' ', '27%', ' 1h 10m'] and t['grok']['right'] == ['7D ', '18%']
      and t['grok']['left'] == [] and abs(t['claude']['fill'] - 0.30) < 1e-9
      and abs(t['claude']['notch'] - (1 - (WEEK_RESET - now) / (7 * 86400))) < 1e-6, t)
t = tiles('claude five-hour limit')
check('tiles: a five-hour limit shows Limit and its countdown', t != {} and t['claude']['left'] == ['Limit', ' 1h 11m'] and t['claude']['fits'], t.get('claude'))
t = tiles('claude weekly limit')
day = time.strftime('%a', time.localtime(WEEK_RESET))
check('tiles: a weekly limit shows Limit and its reset day (fit level 1)',
      t != {} and t['claude']['right'] == ['Limit', ' ' + day] and t['claude']['level'] == 1 and t['claude']['fits'], t.get('claude'))
t = tiles('codex weekly stale 12 min')
check('tiles: a stale weekly reading dims and shows its amber age',
      t != {} and t['codex']['stale'] and t['codex']['right'][-1].replace(NNBSP, '').strip() == '↻12m'
      and t['codex']['right_tones'][-1] == 'amber' and 'usage~' in t['codex']['right_tones'] and t['codex']['fits'], t.get('codex'))
t = tiles('starting up')
check('tiles: Loading (dim), retry (amber) and Grok after its reset (7D —, no fill)',
      t != {} and t['claude']['empty'] == 'Loading' and t['codex']['empty'] == '↻'
      and t['grok']['right'] == ['7D ', '—'] and t['grok']['fill'] is None and t['grok']['notch'] is None, t)
t = tiles('grok exact decimal')
check('tiles: Grok keeps its exact decimal', t != {} and t['grok']['right'] == ['72.5%'] and t['grok']['level'] == 1 and t['grok']['name_shown'], t.get('grok'))
t = tiles('worst case: limits, Codex hours stale, Grok full')
check('tiles: worst case fits by level 4 with every name shown',
      t != {} and all(x['fits'] and x['name_shown'] and x['level'] <= 4 for x in t.values()), t)
t = tiles('worst case: all three stale')
check('tiles: all-stale worst case fits; Claude and Codex keep their names',
      t != {} and all(x['fits'] and x['level'] <= 4 for x in t.values())
      and t['claude']['name_shown'] and t['codex']['name_shown'] and t['grok']['name_shown'] == GROK_STALE_KEEPS_NAME
      and joined(t['grok']['right']).startswith('72.5%') and '↻' in joined(t['grok']['right']), t)


def page(name):
    return models.get(name, {}).get('page', {})


p = page('codex page')
check('Codex page shows both resets as clock times',
      p != {} and any(re.fullmatch(r'resets \d{1,2}:\d{2}(am|pm)', x) for x in p['texts']) and '(1h 10m)' in p['texts']
      and re.fullmatch(r'resets \w{3} \w{3} \d{1,2}, \d{1,2}:\d{2}(am|pm)', p['texts'][-1]) is not None
      and p['bar'] == 17 and p['bar_width'] > 60, p)
p = page('grok page with Grok Bot')
check('Grok page: fresh Grok Bot share inside the fill and other products after it',
      p != {} and 'Grok Bot 1%' in p['texts'] and '  ·  Build 3%' in p['texts'] and p['bot'] == 1.0 and p['bar'] == 18
      and p['texts'][-1].startswith('resets '), p)
p = page('grok page without a Grok Bot row')
check('Grok page: a fresh response without a Grok Bot row means 0%',
      p != {} and 'Grok Bot 0%' in p['texts'] and '  ·  Build 3%' in p['texts'] and p['bot'] == 0, p)
p = page('grok page with no products')
check('Grok page: an empty product list shows Grok Bot 0% and nothing else',
      p != {} and 'Grok Bot 0%' in p['texts'] and not any('·' in x for x in p['texts']), p)
p = page('grok page stale')
check('Grok page: a stale share stays, dimmed, with its age',
      p != {} and 'Grok Bot 1%' in p['texts'] and any(x.replace(NNBSP, ' ').strip() == '↻ 25m' for x in p['after'])
      and 'bot~' in p['after_tones'] and p['bar_dim'], p)
p = page('grok page unavailable')
check('Grok page: no product data shows "Bot share unavailable"',
      p != {} and 'Bot share unavailable' in p['texts'] and p['bot'] is None and not any('Grok Bot' in x for x in p['texts']), p)
p = page('grok page malformed products')
check('Grok page: malformed product data reads as unavailable', p != {} and 'Bot share unavailable' in p['texts'], p)
p = page('grok page hides 0% products')
check('Grok page: products at 0% are hidden, names lose only their Grok prefix',
      p != {} and '  ·  Imagine 4%' in p['texts'] and not any('Build' in x for x in p['texts']), p)


def launch(tag, plan, until, *, timeout=20, extra_env=None, prepare=None):
    """Runs the verification app on a fixture until `until(events)` holds; returns (fixture, state, events)."""
    fixture = Fixture(guard(APP.parent / "reader/statusline.sh"), OUT, tag)
    state = fixture.root / "state"
    state.mkdir()
    activity = fixture.root / "activity.json"
    activity.write_text(json.dumps(plan))
    if prepare:
        prepare(fixture)
    env = os.environ | {"USAGE_TEST_STATE": str(state), "USAGE_TEST_ACTIVITY": str(activity),
                        "USAGE_TEST_CONFIG": str(fixture.config), "USAGE_TEST_READER": str(fixture.script)} | (extra_env or {})
    events = []
    try:
        with subprocess.Popen([str(EXE)], env=env, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE) as app:
            try:
                deadline = time.monotonic() + timeout
                while time.monotonic() < deadline and app.poll() is None:
                    events = read_events(state / "events.jsonl")
                    if until(events, fixture):
                        break
                    time.sleep(0.05)
                time.sleep(0.2)
                events = read_events(state / "events.jsonl")
            finally:
                if app.poll() is None:
                    app.terminate()
                app.communicate(timeout=5)
    finally:
        fixture.close()
    return fixture, state, events


# Tile taps and pages in the running app.
def seed_tiles(fixture):
    fixture.rows.update(claude=(51, 30), codex=(27, 17), grok=(None, 18))


_, state, events = launch("tiles-pages", [
    {"after": 0.01, "providers": ["claude", "codex", "grok"]},
    {"after": 2.0, "snapshot": "tiles-overview"},
    {"after": 2.2, "tapAt": 100},
    {"after": 4.0, "tapAt": 360},
    {"after": 4.7, "snapshot": "page-codex"},
    {"after": 10.6, "tapAt": 560},
    {"after": 11.3, "snapshot": "page-grok"},
    {"after": 11.6, "tapAt": 300},
    {"after": 12.3, "snapshot": "after-page"},
], lambda rows, _: any(r["event"] == "snapshot" and r["detail"] == "after-page" for r in rows), prepare=seed_tiles)


def index(rows, event, provider=None, detail=None, start=0):
    return next((i for i, r in enumerate(rows) if i >= start and r["event"] == event
                 and (provider is None or r["provider"] == provider) and (detail is None or r["detail"] == detail)), None)


tap = index(events, "tap")
codex_open = index(events, "page-open", "codex")
codex_close = index(events, "page-close", "codex")
grok_open = index(events, "page-open", "grok")
grok_close = index(events, "page-close", "grok")
ok = None not in (tap, codex_open, codex_close, grok_open, grok_close)
claude_tap = events[tap:codex_open] if ok else []
check("Claude tile tap refreshes all three providers and settles once",
      ok and {r["provider"] for r in claude_tap if r["event"] == "refresh-start" and r["detail"] == "manual"} == {"claude", "codex", "grok"}
      and sum(r["event"] == "tap-feedback" for r in claude_tap) == 1 and sum(r["event"] == "tap" for r in events) == 1,
      [(r["event"], r["provider"], r["detail"]) for r in claude_tap])
codex_page = events[codex_open:codex_close] if ok else []
check("Codex tile tap opens its page and refreshes only Codex",
      ok and events[codex_open]["detail"] == "tap"
      and {r["provider"] for r in codex_page if r["event"] == "refresh-start"} == {"codex"}
      and all(r["detail"] == "manual" for r in codex_page if r["event"] == "refresh-start"),
      [(r["event"], r["provider"], r["detail"]) for r in codex_page])
check("Codex page returns after 6 s on its own",
      ok and events[codex_close]["detail"] == "timeout" and 5.5 <= events[codex_close]["time"] - events[codex_open]["time"] <= 6.5,
      events[codex_close] if ok else events)
check("a tap on the open Grok page returns at once",
      ok and events[grok_close]["detail"] == "tap" and events[grok_close]["time"] - events[grok_open]["time"] < 2,
      events[grok_close] if ok else events)
check("tile and page snapshots render", all((state / f"{n}.png").is_file() for n in ("tiles-overview", "page-codex", "page-grok", "after-page")),
      sorted(x.name for x in state.glob("*.png")))
check("every logged cache re-read carries its skipped count",
      all(re.fullmatch(r"skipped=\d+", r["detail"]) for r in events if r["event"] == "cache-observed"),
      [r["detail"] for r in events if r["event"] == "cache-observed"])


# A tap while the reader's manual floor holds settles fresh when the readings are still fresh.
def recovering_claude(old_window):
    def prepare(fixture):
        fixture.rows.update(claude=(40, 20), codex=(12, 40), grok=(None, 10))
        # One success, then a failed manual request: Claude recovers with a 60 s manual floor.
        fixture.sequence["claude"] = [{}, {"status": 503, "retry": None}]
        fixture.command("claude")
        fixture.command("claude", "manual")
        fixture.command("codex", "manual")
        fixture.command("grok", "manual")
        if old_window:
            # The retained reading is older than the poll interval; the floor still holds.
            path = fixture.cache / "statusline-claude-weekly.json"
            data = json.loads(path.read_text())
            for key in ("fetched_at", "five_hour_fetched_at", "seven_day_fetched_at"):
                data[key] = time.time() - 120
            path.write_text(json.dumps(data))
    fixture, _, events = launch("recovering-claude-" + ("old" if old_window else "fresh"), [
        {"after": 0.01, "providers": []},
        {"after": 1.2, "tap": True},
    ], lambda rows, _: any(r["event"] == "tap-feedback" for r in rows), prepare=prepare)
    feedback = [r["detail"] for r in events if r["event"] == "tap-feedback"]
    deferred = [r["detail"] for r in events if r["event"] == "refresh-deferred" and r["provider"] == "claude"]
    floor = deferred != [] and deferred[0].startswith("manual_floor ") and fixture.count["claude"] == 2
    if old_window:
        check("recovering Claude tapped with a reading older than its poll interval stays amber",
              floor and len(feedback) == 1 and feedback[0].startswith("stale ") and "claude=manual_floor" in feedback[0],
              {"feedback": feedback, "deferred": deferred, "requests": fixture.count["claude"]})
    else:
        check("recovering Claude tapped within the manual floor with fresh readings settles fresh",
              floor and feedback == ["fresh"], {"feedback": feedback, "deferred": deferred, "requests": fixture.count["claude"]})


recovering_claude(False)
recovering_claude(True)


# App log: cache re-reads are logged only when what is shown changed; the file rotates by size.
def change_only(fixture):
    fixture.command("all")


steps = []


def drive_log(rows, fixture):
    if not any(r["event"] == "cache-render" for r in rows):
        return False
    for codex in [(12, 55), (12, 55), (12, 70)]:
        fixture.rows["codex"] = codex
        fixture.advance("codex", age=0)
        fixture.command("codex", "manual")
        time.sleep(1.0)
        steps.append(len([r for r in read_events(fixture.root / "state/events.jsonl") if r["event"] == "cache-observed"]))
    return True


_, state, events = launch("app-log", [{"after": 0.01, "providers": []}], drive_log, prepare=change_only)
observed = [r["detail"] for r in events if r["event"] == "cache-observed"]
check("cache re-reads are logged only when the strip changed, with the quiet ones counted",
      steps == [1, 1, 2] and len(observed) == 2 and all(re.fullmatch(r"skipped=\d+", d) for d in observed)
      and int(observed[1].split("=")[1]) >= 1, {"steps": steps, "observed": observed})


_, state, _ = launch("app-log-rotation", [{"after": 0.01, "providers": []}] + [{"after": 0.5 + i / 10, "health": True} for i in range(6)],
                     lambda rows, f: (f.root / "state/events.jsonl.1").is_file() and len(rows) >= 1, timeout=8,
                     extra_env={"USAGE_TEST_LOG_MAX_BYTES": "600"})
current, older = state / "events.jsonl", state / "events.jsonl.1"
lines = (current.read_text().splitlines() if current.is_file() else []) + (older.read_text().splitlines() if older.is_file() else [])
check("the app log appends JSON lines and rotates to one older file by size",
      older.is_file() and not (state / "events.jsonl.1.1").exists() and lines != []
      and all(isinstance(json.loads(x), dict) for x in lines) and (not current.is_file() or current.stat().st_size <= 600 or len(current.read_text().splitlines()) == 1),
      {"files": sorted(x.name for x in state.iterdir()), "size": current.stat().st_size if current.is_file() else None})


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
