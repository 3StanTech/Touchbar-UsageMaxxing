#!/usr/bin/env python3
"""Reader contracts: polling boundaries, invalid input, freshness, native/API races,
test isolation and terminal sign-in renewal, through the real CLI and loopback HTTP.

Run: USAGE_TEST_ROOT=<dir> python3 test_reader_contracts.py --script <reader under root> --out <dir under root>
"""
import argparse,json,os,subprocess,sys,threading,time,hashlib,runpy
from pathlib import Path
HERE=Path(__file__).resolve().parent
sys.path.insert(0,str(HERE))
from fixture_usage import Fixture,guard,iso
parser=argparse.ArgumentParser();parser.add_argument('--script',required=True);parser.add_argument('--out',required=True);a=parser.parse_args();out=guard(a.out);out.mkdir(parents=True,exist_ok=True);script=guard(a.script);checks=[]
def passed(name):checks.append({'case':name,'result':'pass'})
def contracts():
 p=subprocess.run([sys.executable,str(HERE/'contracts_core.py'),str(script),str(out/'historical-contract-results.json')],capture_output=True,text=True,timeout=120)
 assert p.returncode==0,p.stdout+p.stderr
 old=json.loads((out/'historical-contract-results.json').read_text());checks.extend(old['checks'])
 f=Fixture(script,out,'boundary-fixture')
 try:
  for provider,key in [('claude','week'),('codex','codex')]:
   for five,week,interval in [(87.99,96.99,60),(88,96.99,30),(89.99,96.99,30),(90,96.99,30),(0,97,30),(0,97.99,30),(0,98,30)]:
    f.reset();f.rows[provider]=(five,week);x=f.command(provider)[key]
    assert x['poll_interval_seconds']==interval,(provider,five,week,x)
    assert all(x[w]['is_fresh'] for w in ['five_hour','seven_day'])
    n=len(f.requests)
    for reason in ['automatic','wake','provider-start']:
     y=f.command(provider,reason,payload={'trigger':'refresh_interval'})[key];assert len(f.requests)==n
    passed(f'{provider} boundaries {five}/{week}; caller budgets')
  for provider,key in [('claude','week'),('codex','codex')]:
   for invalid in [float('nan'),float('inf'),-1,101,True,None]:
    f.reset();f.rows[provider]=(invalid,invalid);x=f.command(provider)[key]
    assert x['five_hour']['pct'] is None and not x['five_hour']['is_fresh'] and not x['seven_day']['is_fresh'],(provider,invalid,x)
    passed(f'{provider} rejects invalid API percentages {invalid}')
  f.reset();f.rows['codex']=(float('nan'),float('nan'));x=f.command('codex')['codex'];assert x['error']=='usage_unavailable' and x['five_hour']['pct'] is None;passed('nonfinite Codex API percentages cannot become fresh limits')
  f.reset();f.rows['codex']=(12,40);f.ends['codex']=(10**20,10**20);x=f.command('codex')['codex'];assert not x['five_hour']['is_fresh'] and x['five_hour']['resets_at'] is None;passed('overflow Codex API reset is unknown, never a crash')
  f.ends['codex']=(int(time.time()+3600),int(time.time()+86400))
  f.reset();f.rows.update(claude=(88,45),codex=(12,40));x=f.command();assert x['week']['poll_interval_seconds']==30 and x['codex']['poll_interval_seconds']==60;passed('provider independence')
  f.partial='seven_day';f.advance();x=f.command('claude')['week'];assert x['poll_interval_seconds']==30 and not x['seven_day']['is_fresh'];passed('partial high retains mode and independent old window age')
  f.rows['claude']=(20,45);f.advance();x=f.command('claude')['week'];assert x['poll_interval_seconds']==30;passed('partial low cannot silently decelerate')
  f.partial=None;f.advance();x=f.command('claude')['week'];assert x['poll_interval_seconds']==60;passed('complete low acquisition decelerates')
  before=x['five_hour']['fetched_at'];f.advance();x=f.command('claude')['week'];assert x['five_hour']['fetched_at']>before and x['five_hour']['is_fresh'];passed('same-value fresh API acquisition advances age')
  f.reset();f.cfg['claude_credentials']=[];f.config.write_text(json.dumps(f.cfg))
  native={'rate_limits':{'five_hour':{'used_percentage':90,'resets_at':time.time()+3600}}}
  x=f.command('claude',payload=native)['week'];stamp=x['five_hour']['fetched_at'];observed=x['five_hour']['observed_at'];x=f.command('claude',payload=native)['week']
  assert stamp is None and x['five_hour']['fetched_at'] is None and x['five_hour']['observed_at']>=observed and not x['five_hour']['is_fresh'];passed('native replay has receipt but no invented measurement freshness')
  f.cfg['claude_credentials']=[{'accessToken':'synthetic-primary'}];f.config.write_text(json.dumps(f.cfg));f.reset();x=f.command('claude')['week'];cp=f.cache/'statusline-claude-weekly.json'
  for field,invalid in [('five_hour_freshness_basis',[]),('five_hour_reading_source',[]),('five_hour_fetched_at',float('inf'))]:
   saved=cp.read_text()
   cp.write_text(json.dumps({**json.loads(saved),field:invalid}))
   card=f.command('claude',only=True)['week']
   assert not card['five_hour']['is_fresh'] and card['seven_day']['is_fresh']
   cp.write_text(saved)
  for field,invalid in [('five_hour_percent',True),('five_hour_end',iso(time.time()+8*86400))]:
   cp.write_text(json.dumps({**json.loads(saved),field:invalid}))
   card=f.command('claude',only=True)['week']
   assert card['five_hour']['pct'] is None and card['seven_day']['is_fresh']
   cp.write_text(saved)
  passed('malformed window fields leave the peer readable in strict JSON')
  for invalid in [time.time()+300,'malformed',None,float('inf')]:
   d=json.loads(cp.read_text());d['five_hour_fetched_at']=invalid;cp.write_text(json.dumps(d));x=f.command('claude',only=True)['week'];assert not x['five_hour']['is_fresh'];passed(f'future/malformed timestamp {str(invalid)} suppressed')
  d=json.loads(cp.read_text());d['five_hour_end']='malformed';cp.write_text(json.dumps(d));assert not f.command('claude',only=True)['week']['five_hour']['is_fresh'];passed('malformed reset suppresses freshness')
  f.reset();f.rows['claude']=(20,45);f.command('claude');cp=f.cache/'statusline-claude-weekly.json';d=json.loads(cp.read_text());d['seven_day_fetched_at']=time.time()-100;d['period_end']=__import__('datetime').datetime.fromtimestamp(time.time()-10,__import__('datetime').timezone.utc).isoformat();cp.write_text(json.dumps(d));f.partial='seven_day';f.advance();f.command('claude');n=len(f.requests)
  for reason in ['automatic','wake','provider-start']:f.command('claude',reason)
  assert len(f.requests)==n;passed('expired missing window probes once, then obeys budget')
  f.reset();f.hold['claude']=threading.Event()
  args=[str(script),'--format','slots','--provider','claude','--test-config',str(f.config)]
  slow=subprocess.Popen(args,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE);f.wait_requests('claude',1)
  f.command('claude',payload=native);during=time.time()-f.requests[-1]['start'];f.hold['claude'].set();slow.communicate(timeout=10)
  # Proof the native update landed while the reader (2.5 s request timeout) was still waiting.
  assert during<2.0,during;x=f.command('claude',only=True)['week']
  assert x['five_hour']['pct']==90 and not x['five_hour']['is_fresh'] and x['seven_day']['is_fresh'];passed('native/API race keeps preferred five-hour report and useful weekly API result')
  f.reset();home=f.root/'live-home';f.cfg['cache_dir']=str(home/'Library/Application Support/UsageTouchBar/cache');f.config.write_text(json.dumps(f.cfg))
  p=subprocess.run(f.args('all','automatic'),input='{}',capture_output=True,text=True,timeout=30,env=os.environ|{'HOME':str(home)})
  assert p.returncode and 'Test cache must be isolated and absolute' in p.stderr,p.stderr
  assert not (home/'Library').exists()
  passed('test refuses live cache')
  f.cfg['cache_dir']=str(f.cache);f.cfg['claude_url']='https://api.anthropic.com/api/oauth/usage';f.config.write_text(json.dumps(f.cfg))
  try:f.command();raise AssertionError('real endpoint accepted')
  except AssertionError as e:assert 'loopback' in str(e)
  passed('test refuses real endpoints')
 finally:f.close()
 renewal_contracts()
 grok_contracts()
 grok_products_contracts()
 os_read_contracts()
 terminal_write_contracts()
 report={'result':'pass','script_sha256':hashlib.sha256(script.read_bytes()).hexdigest(),'checks':checks,'scope':'real CLI/HTTP contracts; synthetic recovery only'};(out/'reader-contract-results.json').write_text(json.dumps(report,indent=2));print('Reader contracts passed:',len(checks),flush=True)
def grok_contracts():
    f = Fixture(script, out, "grok-fixture")
    cache = f.cache / "statusline-weekly.json"
    metadata = cache.with_name(cache.name + ".refresh.json")
    tui_args = [str(f.script), "--format", "tui", "--provider", "grok", "--test-config", str(f.config)]
    tui_input = json.dumps({"model": {"id": "grok-4.7"}, "cwd": "/fixture/work"})
    evidence = {}
    try:
        f.hold["grok"] = threading.Event()
        with subprocess.Popen(f.args("grok", "automatic"), stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as first:
            try:
                f.wait_requests("grok", 1)
                busy = f.command("grok", "manual")["grok"]
                assert busy["request"]["deferred_by"] == "fetch_in_progress" and f.count["grok"] == 1
                for provider, key in (("claude", "week"), ("codex", "codex")):
                    assert f.command(provider)[key]["seven_day"]["is_fresh"]
                assert f.command("grok", only=True)["grok"]["seven_day"]["pct"] is None
            finally:
                f.hold["grok"].set()
                stdout, stderr = first.communicate(timeout=10)
        fresh = json.loads(stdout)["grok"]
        assert first.returncode == 0 and fresh["seven_day"]["is_fresh"], stderr
        assert f.command("grok", only=True)["grok"]["fetched_at"] == fresh["fetched_at"]
        assert all(f.count[name] == 1 for name in ("claude", "codex", "grok"))
        passed("Grok slot readers coalesce while peers complete; cache-only preserves acquisition age")
        evidence["fresh"] = fresh

        assert f.subscriptions == 0, f.subscriptions
        for _ in range(2):
            tui = subprocess.run(tui_args, input=tui_input, capture_output=True, text=True, timeout=8)
            assert tui.returncode == 0 and "renew" in tui.stdout, tui.stderr
        assert f.count["grok"] == 1 and f.subscriptions == 1
        assert f.last_subscription_token == "Bearer synthetic-grok"
        passed("actual Grok TUI reuses app-first billing and fetches terminal subscription only once")

        f.advance("grok")
        f.hold["grok"].clear()
        with subprocess.Popen(tui_args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as terminal:
            terminal.stdin.write(tui_input)
            terminal.stdin.close()
            terminal.stdin = None
            try:
                f.wait_requests("grok", 2)
                joined = f.command("grok", "manual")["grok"]
                assert joined["request"]["deferred_by"] == "fetch_in_progress" and f.count["grok"] == 2
            finally:
                f.hold["grok"].set()
                terminal_output, terminal_error = terminal.communicate(timeout=8)
        assert terminal.returncode == 0 and "renew" in terminal_output and f.subscriptions == 1, terminal_error
        passed("real terminal refresh and app slot share one in-flight Grok billing request")

        f.advance("grok")
        original = f.command("grok", only=True)["grok"]["seven_day"]
        f.sequence["grok"] = [{"rows": (None, None)}]
        partial = f.command("grok")["grok"]
        assert partial["seven_day"]["pct"] == original["pct"] and not partial["seven_day"]["is_fresh"]
        assert partial["seven_day"]["fetched_at"] == original["fetched_at"]
        assert partial["diagnostics"]["current_failure"] == "partial_response"
        passed("Grok same-week partial read retains last measured aggregate and its age")
        evidence["retained_partial"] = partial

        f.advance("grok", age=90)
        f.sequence["grok"] = [{"status": 429, "retry": 70}]
        stale = f.command("grok")["grok"]
        assert stale["error"] == "rate_limited" and stale["seven_day"]["pct"] == 1 and not stale["seven_day"]["is_fresh"]
        for reason in ("automatic", "manual", "wake", "provider-start"):
            assert f.command("grok", reason)["grok"]["retry_at"] == stale["retry_at"]
        assert f.count["grok"] == 4
        assert f.command("claude", "manual")["week"]["seven_day"]["is_fresh"]
        assert f.command("codex", "manual")["codex"]["seven_day"]["is_fresh"]
        passed("Grok Retry-After bounds all callers without delaying Claude or Codex")
        evidence["throttled"] = stale

        ended = json.loads(cache.read_text())
        ended.update(period_end=iso(time.time()-1), retry_at=time.time()-1)
        cache.write_text(json.dumps(ended))
        assert f.command("grok", only=True)["grok"]["seven_day"]["pct"] is None
        f.cfg["grok_token"] = "synthetic-grok-next"
        f.config.write_text(json.dumps(f.cfg))
        switched = f.command("grok", only=True)["grok"]
        assert switched["seven_day"]["fetched_at"] is None
        deferred = f.command("grok", "wake")["grok"]
        assert deferred["error"] is None and deferred["diagnostics"].get("current_failure") is None
        assert deferred["request"]["deferred_by"] == "server_retry" and f.count["grok"] == 4
        # Advance the server deadline without clearing the persisted recovery state.
        persisted = json.loads(metadata.read_text())
        persisted["server_retry_at"] = time.time()-1
        metadata.write_text(json.dumps(persisted))
        f.ends["grok"] = (None, int(time.time()+6*86400))
        f.sequence["grok"] = [{"rows": (None, 0)}]
        recovered = f.command("grok", "wake")["grok"]
        assert recovered["seven_day"]["pct"] == 0 and recovered["seven_day"]["is_fresh"]
        passed("Expired week, changed sign-in and retained server backoff recover into the new period")
        evidence.update(account_switched=switched, server_backoff=deferred, recovered=recovered,
                        counts=f.count, subscription_requests=f.subscriptions)
        (out / "grok-recovery.json").write_text(json.dumps(evidence, indent=2) + "\n")

        f.reset()
        f.sequence["grok"] = [{"status": 401}]
        expired = f.command("grok")["grok"]
        assert expired["error"] == "sign_in_expired" and expired["retry_at"] > time.time()
        f.cfg["grok_token"] = "synthetic-grok-replacement"
        f.config.write_text(json.dumps(f.cfg))
        switched = f.command("grok", "manual")["grok"]
        assert switched["seven_day"]["is_fresh"] and switched["error"] is None and f.count["grok"] == 2
        passed("a new Grok sign-in can replace a prior credential's local 401 cooldown")

        f.reset()
        f.sequence["grok"] = [{"rows": (None, 10**400)}]
        slots = f.command()
        assert slots["grok"]["seven_day"]["pct"] is None and not slots["grok"]["seven_day"]["is_fresh"]
        assert all(slots[k]["seven_day"]["is_fresh"] for k in ("week", "codex"))
        passed("overflow in Grok billing leaves both peer cards intact")
        check_grok_malformed_data(f)

        f.reset()
        proxy_env = os.environ | {"http_proxy": f"http://127.0.0.1:{f.server.server_port}", "NO_PROXY": "", "no_proxy": ""}
        proxied = subprocess.run(f.args("grok", "automatic"), input="{}", capture_output=True, text=True, env=proxy_env, timeout=8)
        assert proxied.returncode == 0 and json.loads(proxied.stdout)["grok"]["seven_day"]["is_fresh"], proxied.stderr
        assert f.count["grok"] == 1
        saved_url = f.cfg["grok_url"]
        f.cfg["grok_url"] = saved_url.replace("127.0.0.1", "localhost")
        f.config.write_text(json.dumps(f.cfg))
        refused = subprocess.run(f.args("grok", "automatic"), input="{}", capture_output=True, text=True, timeout=8)
        assert refused.returncode != 0 and f.count["grok"] == 1
        f.cfg["grok_url"] = saved_url
        f.config.write_text(json.dumps(f.cfg))
        passed("guarded Grok reads are direct loopback and reject a non-literal endpoint")
        check_malformed_grok_auth(f)
        check_grok_auth_expiry(f, tui_args, tui_input)
        check_grok_legacy_cache(f, tui_args, tui_input)
        check_grok_replacement_delivery(f)
    finally:
        f.close()


def check_grok_malformed_data(f):
    f.reset()
    f.command()
    cache = f.cache / "statusline-weekly.json"
    metadata = cache.with_name(cache.name + ".refresh.json")
    nested = '{"unused":' + '[' * 2000 + '0' + ']' * 2000 + '}'
    large_integer = '{"unused":' + '9' * 5000 + '}'
    invalid_files = (b'\xff', b'{', b'[]', large_integer.encode(), nested.encode())
    for path in (cache, metadata):
        original = path.read_bytes()
        invalid_sidecars = (b'{"attempts":5,"server_retry_at":0}',
                           b'{"attempts":[{"http_status":429,"retry_after":7,"window_reasons":true}],"server_retry_at":0}')
        for raw in invalid_files + (invalid_sidecars if path == metadata else ()):
            path.write_bytes(raw)
            slots = f.command(only=True)
            assert all(slots[key]["seven_day"]["is_fresh"] for key in ("week", "codex"))
            expected = None if path == cache else 1
            assert slots["grok"]["seven_day"]["pct"] == expected
        path.write_bytes(original)
    assert f.count == {"claude": 1, "codex": 1, "grok": 1}
    passed("malformed Grok cache and refresh metadata cannot suppress peer slots")

    for raw in (nested, large_integer):
        f.reset()
        f.sequence["grok"] = [{"raw": raw}]
        slots = f.command()
        assert all(slots[key]["seven_day"]["is_fresh"] for key in ("week", "codex"))
        assert slots["grok"]["error"] == "malformed_response" and slots["grok"]["seven_day"]["pct"] is None
        assert f.count == {"claude": 1, "codex": 1, "grok": 1}
    passed("Grok billing decoder failures cannot suppress peer slots")


def check_grok_replacement_delivery(f):
    f.reset()
    auth = f.grok_auth_file()
    auth.write_text('{"sign-in":{"key":"synthetic-next-account"}}')
    f.sequence["grok"] = [{"rows": (None, 43)}]
    assert f.command("grok")["grok"]["seven_day"]["pct"] == 43
    reader = runpy.run_path(str(f.script))
    snapshot = reader["grok_weekly_snapshot"]
    namespace = snapshot.__globals__
    namespace["TEST_CONFIG"] = f.cfg

    # Let the old caller enter on a previous sign-in, then publish the cache
    # already acquired by the new sign-in before the old caller delivers.
    saved = (f.cache / "statusline-weekly.json").read_bytes()
    auth.write_text('{"sign-in":{"key":"synthetic-prior-account"}}')

    def old_attempt_completes(name, fetch, *, credential_binding):
        namespace["note_request"](name, True)
        auth.write_text('{"sign-in":{"key":"synthetic-next-account"}}')
        (f.cache / "statusline-weekly.json").write_bytes(saved)
        return None

    namespace["provider_snapshot"] = old_attempt_completes
    row = snapshot(auth.parent)
    assert row["percent"] == 43 and row["sign_in_changed"]
    assert not namespace["REQUESTS"]["grok"]["attempted"]
    passed("older Grok delivery retains current-account cache and drops its old request feedback")

    # The same replacement through the app's slot output: acquisition before the cache stamp and the
    # read-back after it still judge the change against the sign-in the run acquired for.
    import contextlib, io
    auth.write_text('{"sign-in":{"key":"synthetic-prior-account"}}')
    namespace["provider_snapshot"] = old_attempt_completes
    namespace.update(SELECTED_PROVIDER="grok", CACHE_ONLY=False)
    printed = io.StringIO()
    with contextlib.redirect_stdout(printed):
        namespace["render_slots"]({}, auth.parent, "state")
    card = json.loads(printed.getvalue())["grok"]
    assert card["sign_in_changed"] is True and card["seven_day"]["pct"] == 43, card
    assert card["request"]["attempted"] is False, card["request"]
    passed("Grok replacement during acquisition, through the slot output: change kept, old request feedback dropped")

    def old_attempt_signs_out(name, fetch, *, credential_binding):
        namespace["note_request"](name, False, "manual_floor")
        auth.write_text("{}")
        return None

    namespace["provider_snapshot"] = old_attempt_signs_out
    row = snapshot(auth.parent)
    assert row["error"] == "sign_in_required" and not row["sign_in_configured"]
    assert namespace["REQUESTS"]["grok"]["deferred_by"] is None
    passed("Grok sign-out clears a pending deferral from the previous sign-in")


def check_malformed_grok_auth(f):
    f.reset()
    f.command()
    auth = f.grok_auth_file()
    for raw in (bytes([255, 254]), b'{"sign-in":{"key":"\\ud800"}}', b'{"ignored":' + b'9' * 5000 + b'}',
                b'{"nested":' + b'[' * 2000 + b'0' + b']' * 2000 + b'}', b'["synthetic"]',
                b'{"sign-in":{"key":123}}', b'{"sign-in":{"key":"a\\r\\nb"}}'):
        auth.write_bytes(raw)
        slots = f.command(only=True)
        assert slots["grok"]["error"] == "sign_in_required"
        assert slots["grok"]["seven_day"]["pct"] is None
        assert all(slots[k]["seven_day"]["is_fresh"] for k in ("week", "codex"))
    assert f.count == {"claude": 1, "codex": 1, "grok": 1}
    passed("UTF-8, surrogate, integer, nesting and type failures leave cached peer cards intact")
    guarded_home = f.cfg["grok_home"]
    try:
        f.cfg["grok_home"] = os.environ["USAGE_TEST_ROOT"]
        f.config.write_text(json.dumps(f.cfg))
        args = [*f.args("grok", "automatic"), "--cache-only"]
        refused = subprocess.run(args, input="{}", capture_output=True, text=True, timeout=8)
        assert refused.returncode != 0 and "Grok home must be isolated" in refused.stderr
    finally:
        f.cfg["grok_home"] = guarded_home
        f.config.write_text(json.dumps(f.cfg))
    passed("guarded Grok auth refuses a home outside its fixture directory")


def grok_tui(args, payload, reason="automatic"):
    result = subprocess.run([*args, "--refresh-reason", reason], input=payload,
                            capture_output=True, text=True, timeout=8)
    assert result.returncode == 0, result.stderr
    return result.stdout


def check_grok_auth_expiry(f, tui_args, tui_input):
    f.reset()
    auth = f.grok_auth_file()

    def sign_in(token, expires):
        auth.write_text(json.dumps({"sign-in": {"key": token, "expires_at": iso(time.time() + expires)}}))

    sign_in("synthetic-grace", 3600)
    assert f.command("grok")["grok"]["seven_day"]["is_fresh"]
    f.advance("grok")
    sign_in("synthetic-grace", -60)
    f.sequence["grok"] = [{"status": 401}]
    assert "1.0%" in grok_tui(tui_args, tui_input)
    meta = f.cache / "statusline-weekly.json.refresh.json"
    cooldown = meta.read_bytes()
    snapshot = f.cache / "statusline-weekly.json"
    kept = json.loads(snapshot.read_text())["percent"]
    assert kept is not None
    for reason in ("automatic", "manual", "wake"):
        strict = f.command("grok", reason)["grok"]
        assert strict["error"] == "sign_in_required" and strict["sign_in_configured"] is True
        assert strict["seven_day"]["pct"] == kept and not strict["seven_day"]["is_fresh"]
        assert not strict["request"]["attempted"]
        assert "1.0%" in grok_tui(tui_args, tui_input, reason)
        assert meta.read_bytes() == cooldown and f.count["grok"] == 2
    assert [row["auth"] for row in f.requests] == ["Bearer synthetic-grace"] * 2
    passed("the same expired auth-file token keeps its same-week reading (not fresh) and shares the terminal 401 cooldown")

    ended = json.loads(snapshot.read_text())
    saved = snapshot.read_bytes()
    snapshot.write_text(json.dumps({**ended, "period_end": iso(time.time() - 60)}))
    previous = f.command("grok")["grok"]
    assert previous["error"] == "sign_in_required" and previous["seven_day"]["pct"] is None
    assert previous["seven_day"]["fetched_at"] is None and previous["sign_in_changed"] is True
    assert not previous["request"]["attempted"] and f.count["grok"] == 2
    snapshot.write_bytes(saved)
    passed("an expired sign-in does not keep a reading from a previous week")

    sign_in("synthetic-replacement", 3600)
    f.sequence["grok"] = [{"status": 429, "retry": 240}]
    limited = f.command("grok", "manual")["grok"]
    assert limited["error"] == "rate_limited" and f.count["grok"] == 3
    assert "1.0%" not in grok_tui(tui_args, tui_input)
    sign_in("synthetic-after-throttle", 3600)
    app = f.command("grok", "wake")["grok"]
    assert app["error"] is None and app["request"]["deferred_by"] == "server_retry"
    assert app["next_refresh_at"] == limited["next_refresh_at"] and app["seven_day"]["pct"] is None
    assert "1.0%" not in grok_tui(tui_args, tui_input, "manual") and f.count["grok"] == 3
    passed("auth-file replacement bypasses local 401 cooldown while both callers honor shared 429")


def check_grok_legacy_cache(f, tui_args, tui_input):
    auth = f.grok_auth_file()
    auth.write_text(json.dumps({"sign-in": {"key": "synthetic-legacy-replacement"}}))
    cache = f.cache / "statusline-weekly.json"
    meta = f.cache / "statusline-weekly.json.refresh.json"
    for label, age, end in (("fresh", 2, time.time() + 3600), ("expired", 120, time.time() - 60)):
        f.reset()
        legacy = {"percent": 37, "fetched_at": time.time() - age, "period_end": iso(end),
                  "is_trial": False, "renew_at": iso(time.time() + 20 * 86400)}
        cache.write_text(json.dumps(legacy))
        assert f.command("grok", only=True)["grok"]["seven_day"]["pct"] is None
        f.sequence["grok"] = [{"status": 503}]
        if label == "fresh":
            output = grok_tui(tui_args, tui_input)
            assert "37%" in output and "renew" in output and f.count["grok"] == 0
            assert f.command("grok")["grok"]["error"] == "usage_unavailable"
        output = grok_tui(tui_args, tui_input)
        assert "37%" in output and "renew" in output and f.count["grok"] == 1 and f.subscriptions == 0
        assert json.loads(cache.read_text()) == legacy
        assert f.command("grok", only=True)["grok"]["seven_day"]["pct"] is None

        timing = json.loads(meta.read_text())
        timing.update(next_attempt_at=time.time() - 1, retry_at=time.time() - 1)
        meta.write_text(json.dumps(timing))
        assert f.command("grok", "wake")["grok"]["seven_day"]["is_fresh"] and f.count["grok"] == 2
        output = grok_tui(tui_args, tui_input)
        assert "1.0%" in output and "37%" not in output and f.subscriptions == 1
        passed(f"{label} unbound Grok TUI cache survives failed replacement and stays terminal-only until success")


    incomplete_measurements = (
        {},
        {"creditUsagePercent": "unavailable"},
        {"creditUsagePercent": False},
        {"creditUsagePercent": True},
        {"productUsage": [{"usagePercent": False}]},
        {"productUsage": [{"usagePercent": True}]},
    )
    for first in ("app", "tui"):
        for measurement in incomplete_measurements:
            f.reset()
            legacy = {"percent": 37, "fetched_at": time.time() - 120,
                      "period_end": iso(time.time() + 3600), "is_trial": False,
                      "renew_at": iso(time.time() + 20 * 86400)}
            cache.write_text(json.dumps(legacy))
            config = {"currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY",
                                        "end": iso(f.ends["grok"][1])}, **measurement}
            f.sequence["grok"] = [{"raw": json.dumps({"config": config})}]
            if first == "app":
                row = f.command("grok")["grok"]
                assert row["request"]["attempted"] and row["seven_day"]["pct"] is None
            output = grok_tui(tui_args, tui_input)
            assert "37%" in output and "renew" in output and f.count["grok"] == 1
            assert json.loads(cache.read_text()) == legacy
            assert f.command("grok", only=True)["grok"]["seven_day"]["pct"] is None

            timing = json.loads(meta.read_text())
            timing["next_attempt_at"] = time.time() - 1
            meta.write_text(json.dumps(timing))
            f.sequence["grok"] = [{"rows": (None, 0)}]
            measured = f.command("grok", "wake")["grok"]
            assert measured["seven_day"]["is_fresh"] and measured["seven_day"]["pct"] == 0
            output = grok_tui(tui_args, tui_input)
            assert "0.0%" in output and "37%" not in output and f.subscriptions == 1
        passed(f"{first}-first incomplete Grok response retains legacy until an explicit zero")


BOT_AND_BUILD = [{"product": "GrokBot", "usagePercent": 1.0}, {"product": "GrokBuild", "usagePercent": 3.0}]


def grok_products_contracts():
    """The Grok card's pinned `products` contract: rows as reported, Bot share, age and freshness."""
    f = Fixture(script, out, "grok-products-fixture")
    cache = f.cache / "statusline-weekly.json"
    evidence = {}
    try:
        f.reset()
        f.products = BOT_AND_BUILD
        slots = f.command()
        grok = slots["grok"]
        products = grok["products"]
        assert products["rows"] == [{"product": "GrokBot", "percent": 1.0}, {"product": "GrokBuild", "percent": 3.0}], products
        assert products["bot_percent"] == 1.0 and products["is_fresh"] is True
        assert products["fetched_at"] == grok["seven_day"]["fetched_at"] and products["fetched_at"] is not None
        assert "products" not in slots["week"] and "products" not in slots["codex"]
        evidence["fresh_with_bot"] = products
        passed("Grok products: fresh rows in response order with the GrokBot share; Claude and Codex cards unchanged")

        for label, served, rows in (("empty list", [], []),
                                    ("no GrokBot row", [{"product": "GrokBuild", "usagePercent": 3}],
                                     [{"product": "GrokBuild", "percent": 3.0}])):
            f.reset()
            f.products = served
            products = f.command("grok")["grok"]["products"]
            assert products["rows"] == rows and products["bot_percent"] == 0.0 and products["is_fresh"], (label, products)
            evidence["fresh_" + label.replace(" ", "_")] = products
            passed(f"Grok products: {label} is a fresh 0% Bot share")

        f.reset()
        grok = f.command("grok")["grok"]
        assert grok["seven_day"]["is_fresh"] and grok["products"] is None
        passed("Grok products: a reading without productUsage gives null")

        f.reset()
        f.products = ["GrokBot", {"usagePercent": 5}, {"product": "", "usagePercent": 5},
                      {"product": 7, "usagePercent": 5}, {"product": "GrokBuild", "usagePercent": 140},
                      {"product": "GrokBuild", "usagePercent": True}, {"product": "GrokBuild"},
                      {"product": "GrokBot", "usagePercent": 4}]
        products = f.command("grok")["grok"]["products"]
        assert products["rows"] == [{"product": "GrokBot", "percent": 4.0}] and products["bot_percent"] == 4.0, products
        passed("Grok products: malformed rows (non-object, missing or empty name, 140%, boolean, no percent) are dropped")

        f.reset()
        f.products = BOT_AND_BUILD
        fresh = f.command("grok")["grok"]["products"]
        f.advance("grok", age=120)
        stale_card = f.command("grok", only=True)["grok"]
        stale = stale_card["products"]
        assert stale["rows"] == fresh["rows"] and stale["bot_percent"] == 1.0 and stale["is_fresh"] is False
        assert stale["is_fresh"] == stale_card["seven_day"]["is_fresh"]
        assert stale["fetched_at"] == stale_card["seven_day"]["fetched_at"] and time.time() - stale["fetched_at"] >= 120
        evidence["stale"] = stale
        passed("Grok products: a stale reading keeps its rows with is_fresh false and its own age")

        f.sequence["grok"] = [{"rows": (None, None), "products": [{"product": "GrokBot", "usagePercent": 9}]}]
        partial_card = f.command("grok")["grok"]
        partial = partial_card["products"]
        assert partial_card["diagnostics"]["current_failure"] == "partial_response"
        assert partial["rows"] == stale["rows"] and partial["fetched_at"] == stale["fetched_at"] and not partial["is_fresh"]
        passed("Grok products: a partial same-week response keeps the previous rows and their age")

        f.advance("grok")
        f.sequence["grok"] = [{"status": 403}]
        denied = f.command("grok")["grok"]
        assert denied["error"] == "access_denied" and denied["products"] is None
        passed("Grok products: an error that empties the slot gives null")

        f.reset()
        f.products = BOT_AND_BUILD
        f.command("grok")
        ended = json.loads(cache.read_text())
        cache.write_text(json.dumps({**ended, "period_end": iso(time.time() - 60)}))
        assert f.command("grok", only=True)["grok"]["products"] is None
        legacy = dict(ended)
        legacy.pop("product_usage")
        cache.write_text(json.dumps(legacy))
        old = f.command("grok", only=True)["grok"]
        assert old["seven_day"]["pct"] == 1 and old["products"] is None
        passed("Grok products: an ended week and an older cache without product rows give null")

        f.reset()
        auth = f.grok_auth_file()
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-products", "expires_at": iso(time.time() + 3600)}}))
        f.products = BOT_AND_BUILD
        signed_in = f.command("grok")["grok"]["products"]
        assert signed_in["is_fresh"]
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-products", "expires_at": iso(time.time() - 60)}}))
        expired = f.command("grok")["grok"]
        assert expired["error"] == "sign_in_required" and expired["products"]["rows"] == signed_in["rows"]
        assert expired["products"]["is_fresh"] is False and expired["products"]["fetched_at"] == signed_in["fetched_at"]
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-other", "expires_at": iso(time.time() + 3600)}}))
        assert f.command("grok", only=True)["grok"]["products"] is None
        evidence["expired_sign_in"] = expired["products"]
        passed("Grok products: an expired sign-in keeps its same-week rows (not fresh); another sign-in gives null")
    finally:
        f.close()
        (out / "grok-products.json").write_text(json.dumps(evidence, indent=2) + "\n")


def os_read_contracts():
    """Each run reads the Keychain at most once; cache-only reads with unchanged Desktop
    files make no Desktop observation and no Keychain read (test mode counts store reads)."""
    f = Fixture(script, out, "os-reads-fixture")
    reads_file = f.root / "os-reads.json"
    try:
        f.reset()
        f.enable_desktop()
        store, home = f.enable_store(int(time.time() * 1000) + 3600_000)
        blob = json.loads(store.read_text())
        blob["claudeAiOauth"].update(accessToken="valid-access", accountUuid=f.desktop_account,
                                     organizationUuid=f.desktop_org)
        store.write_text(json.dumps(blob))
        f.cfg.update(os_reads_file=str(reads_file),
                     claude_credentials=[{"accessToken": "synthetic-primary", "accountUuid": f.desktop_account,
                                          "organizationUuid": f.desktop_org}])
        f.config.write_text(json.dumps(f.cfg))

        def reads(*args, **kwargs):
            reads_file.unlink(missing_ok=True)
            row = f.command(*args, **kwargs)["week"]
            return row, json.loads(reads_file.read_text())

        fetched, counts = reads("claude")
        assert fetched["request"]["attempted"] and f.requests[-1]["auth"] == "Bearer valid-access"
        assert counts["keychain"] == 1 and counts["ps"] == 0, counts
        for _ in range(2):
            cached, counts = reads("claude", only=True)
            assert counts == {"ps": 0, "ps_env": 0, "keychain": 0, "desktop_observe": 0}, counts
            assert cached["five_hour"]["warning_account"] == fetched["five_hour"]["warning_account"]
        f.desktop_samples([f.desktop_sample(fh=44, sd=46)])
        changed, counts = reads("claude", only=True)
        assert counts["desktop_observe"] == 1 and counts["keychain"] == 0 and changed["five_hour"]["pct"] == 44, counts
        passed("OS reads: a fetch reads the sign-in once; cache-only reads skip Desktop and the Keychain until Desktop changes")

        # A changed terminal sign-in is a change too, even with Desktop's files untouched.
        _, counts = reads("claude", only=True)
        assert counts["desktop_observe"] == 0, counts
        blob["claudeAiOauth"]["accessToken"] = "valid-access-next"
        store.write_text(json.dumps(blob))
        _, counts = reads("claude", only=True)
        assert counts["desktop_observe"] == 1, counts
        passed("OS reads: a sign-in store change makes the next cache-only read observe again")

        reader = runpy.run_path(str(f.script))
        namespace = reader["claude_keychain_blob"].__globals__
        namespace["TEST_CONFIG"] = f.cfg
        first = reader["claude_keychain_blob"]()["claudeAiOauth"]["accessToken"]
        assert reader["claude_keychain_blob"]()["claudeAiOauth"]["accessToken"] == first
        assert namespace["OS_READS"]["keychain"] == 1
        switched = json.loads(store.read_text())
        switched["claudeAiOauth"].update(accessToken="other-account-access",
                                         accountUuid="12345678-0000-4000-8000-000000000098")
        store.write_text(json.dumps(switched))
        assert reader["claude_keychain_blob"]()["claudeAiOauth"]["accessToken"] == "other-account-access"
        assert namespace["OS_READS"]["keychain"] == 2
        store.write_text(json.dumps(blob))
        passed("OS reads: the per-run sign-in memo re-reads when the store changes during a run")

        log = f.cache / "statusline-claude-requests.jsonl"
        f.advance("claude", age=120)
        f.command("claude")
        rows = [json.loads(line) for line in log.read_text().splitlines()]
        attempted = [row for row in rows if row.get("attempted")]
        assert attempted and all(row["os_reads"]["keychain"] <= 1 and row["os_reads"]["ps"] <= 1 for row in attempted), attempted
        passed("OS reads: attempted Claude request-log rows carry the run's probe counts")
        outside = Path(os.environ["USAGE_TEST_ROOT"]).parent / "os-reads-outside.json"
        f.config.write_text(json.dumps(dict(f.cfg, os_reads_file=str(outside))))
        refused = subprocess.run(f.args("claude", "automatic"), input="{}", capture_output=True, text=True, timeout=30)
        assert refused.returncode != 0 and "isolated" in refused.stderr and not outside.exists(), refused.stderr
        f.config.write_text(json.dumps(f.cfg))
        passed("OS reads: a counts file outside the test root is refused and never written")
    finally:
        f.close()


def terminal_write_contracts():
    """A terminal status line rewrites the shared Claude cache only when a value changed."""
    f = Fixture(script, out, "terminal-write-fixture")
    try:
        f.reset()
        f.command("claude")
        path = f.cache / "statusline-claude-weekly.json"
        reset = time.time() + 3600

        def render(percent):
            payload = {"rate_limits": {"five_hour": {"used_percentage": percent, "resets_at": reset}}}
            row = f.command("claude", payload=payload)["week"]
            assert not row["request"]["attempted"], row["request"]
            return os.stat(path)

        first = render(90)
        assert json.loads(path.read_text())["five_hour_percent"] == 90
        time.sleep(0.01)
        second = render(90)
        assert (second.st_ino, second.st_mtime_ns) == (first.st_ino, first.st_mtime_ns)
        third = render(91)
        assert (third.st_ino, third.st_mtime_ns) != (first.st_ino, first.st_mtime_ns)
        assert json.loads(path.read_text())["five_hour_percent"] == 91
        passed("terminal status line leaves an unchanged Claude cache untouched and writes a changed percentage")

        reader = runpy.run_path(str(f.script))
        reader["remember_claude_limits"].__globals__["TEST_CONFIG"] = f.cfg
        desktop_only = {}
        for window, pct, end in (("five_hour", "five_hour_percent", "five_hour_end"), ("seven_day", "percent", "period_end")):
            desktop_only.update({pct: 33, end: iso(reset), window + "_reading_source": "claude_desktop",
                                 window + "_freshness_basis": "desktop_acquisition"})
        path.write_text(json.dumps(desktop_only))
        before = os.stat(path)
        reader["remember_claude_limits"]({"five_hour": {"used_percentage": 90, "resets_at": reset},
                                          "seven_day": {"used_percentage": 91, "resets_at": reset}})
        after = os.stat(path)
        assert (after.st_ino, after.st_mtime_ns) == (before.st_ino, before.st_mtime_ns)
        assert json.loads(path.read_text()) == desktop_only
        passed("terminal status line never rewrites a Desktop-only Claude cache, not even its source label")
    finally:
        f.close()


def renewal_contracts():
 f=Fixture(script,out,'renewal-fixture');past=int(time.time()*1000)-3600_000
 try:
  def expire():
   cp=f.cache/'statusline-claude-weekly.json';d=json.loads(cp.read_text());d['retry_at']=time.time()-1;cp.write_text(json.dumps(d));f.advance()
   # Also age the 60 s manual attempt floor that applies while failing.
   mp=f.cache/'statusline-claude-weekly.json.refresh.json';m=json.loads(mp.read_text());m['last_attempt_started_at']=time.time()-61;[a.update(started_at=a['started_at']-61,completed_at=a.get('completed_at',a['started_at'])-61) for a in m.get('attempts',[])];mp.write_text(json.dumps(m))
  def fresh_slot():
   x=f.command('claude')['week'];return x
  f.reset();store,home=f.enable_store(past);meta=f.cache/'statusline-claude-renewal.json'
  x=fresh_slot();d=json.loads(store.read_text());o=d['claudeAiOauth']
  assert len(f.token_posts)==1 and f.token_posts[0]=={'grant_type':'refresh_token','refresh_token':'stored-refresh','client_id':'9d1c250a-e61b-44d9-88ed-5944d1962f5e','scope':'user:inference user:profile'},f.token_posts
  assert o['accessToken']=='renewed-access-1' and o['refreshToken']=='renewed-refresh-1' and o['expiresAt']>time.time()*1000+28000_000 and o['subscriptionType']=='max' and d['mcpOAuth']=={'keep':'me'}
  assert f.requests[-1]['auth']=='Bearer renewed-access-1' and x['error'] is None and x['five_hour']['is_fresh']
  assert not (home/'.oauth_refresh.lock').exists() and not Path(str(home.resolve())+'.lock').exists()
  passed('expired terminal sign-in renews, preserves other fields, releases locks, then reads usage')
  f.advance();f.command('claude');assert len(f.token_posts)==1;passed('valid renewed sign-in is reused without another renewal')
  f.reset();store,home=f.enable_store(past);(home/'.oauth_refresh.lock').mkdir()
  x=f.command('claude')['week'];assert not f.token_posts and json.loads(store.read_text())['claudeAiOauth']['accessToken']=='expired-access' and x['error']
  assert not meta.exists();passed('fresh Claude Code refresh lock is respected')
  old=time.time()-300;__import__('os').utime(home/'.oauth_refresh.lock',(old,old));expire();x=f.command('claude','manual')['week']
  assert len(f.token_posts)==1 and x['error'] is None and not (home/'.oauth_refresh.lock').exists();passed('abandoned refresh lock is taken over')
  f.reset();store,home=f.enable_store(past);f.token_mode='invalid'
  x=f.command('claude')['week'];assert len(f.token_posts)==1 and x['error'] and json.loads(store.read_text())['claudeAiOauth']['refreshToken']=='stored-refresh'
  expire();f.command('claude','manual');assert len(f.token_posts)==1;passed('rejected refresh token is not retried')
  f.token_mode='ok';d=json.loads(store.read_text());d['claudeAiOauth']['expiresAt']=past+1;store.write_text(json.dumps(d));expire();x=f.command('claude','manual')['week']
  assert len(f.token_posts)==2 and x['error'] is None;passed('new sign-in after rejection renews again')
  f.reset();store,home=f.enable_store(past);f.token_mode='rate';f.command('claude');expire();f.command('claude','manual')
  assert len(f.token_posts)==1 and json.loads(meta.read_text())['next_attempt_at']>time.time()+500;passed('token endpoint 429 cools down')
  f.token_mode='ok';f.reset();store,home=f.enable_store(int(time.time()*1000)+3600_000);d=json.loads(store.read_text());d['claudeAiOauth']['accessToken']='valid-access';store.write_text(json.dumps(d))
  x=f.command('claude')['week'];assert not f.token_posts and f.requests[-1]['auth']=='Bearer valid-access';passed('unexpired sign-in is never renewed')
  for bad in [{'claude_token_url':'https://platform.claude.com/v1/oauth/token'},{'claude_store_file':'/tmp/claude-store.json'}]:
   cfg=dict(f.cfg,**bad);f.config.write_text(json.dumps(cfg))
   try:f.command('claude');raise AssertionError('unsafe renewal config accepted')
   except AssertionError as e:assert 'loopback' in str(e) or 'isolated' in str(e),e
  passed('test refuses real token endpoint and live sign-in store')
 finally:f.close()
try:
 contracts()
except Exception as e:
 print('FAIL:',repr(e),flush=True);sys.exit(1)
