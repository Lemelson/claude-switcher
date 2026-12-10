#!/usr/bin/env python3
"""One tracking pass: read new log lines -> query limits -> recompute -> write the summary.

Run by a LaunchAgent every 2 minutes. A lock prevents parallel runs.

  tick.py            regular scheduled pass
  tick.py --force    query the limits of all accounts right now
  tick.py --force --account <uuid>   refresh one Claude account after a manual reset
  tick.py --refresh  the same, but no more than once per 45 seconds per account: this is how CodexBar
                     refreshes limits when its menu opens. The VPN rule applies as always.
  tick.py --switch   triggered right after Claude Switcher changes accounts: waits for any running pass,
                     always queries the newly active account immediately (ignoring the 45-second gap),
                     and still obeys the VPN rule and auth_rejected.
  tick.py --switch --provider codex
                     right after a Codex account switch: no Claude polling or log scan. Imports the Codex
                     readings and rebuilds `codex`, `spend24h` and Codex's overview inputs, keeping the rest of state.json
                     as the last pass wrote it (a full pass when there is no state.json yet).
"""
import fcntl
import json
import os
import sys
import time
import traceback

REFRESH_LOCK_WAIT = 5
REFRESH_BUSY = 75

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import calib  # noqa: E402
import core  # noqa: E402
try:
    import history_import  # noqa: E402  (private one-off import; not part of the repository)
except ImportError:
    history_import = None
import poll  # noqa: E402
import scan  # noqa: E402
import timeline  # noqa: E402
try:
    import antigravity  # noqa: E402  (Gemini through Antigravity: the state["antigravity"] block, beta)
    ANTIGRAVITY_ABSENT = None
except Exception:
    antigravity = None
    ANTIGRAVITY_ABSENT = "error: " + traceback.format_exc(limit=1).strip().splitlines()[-1]
try:
    import codex  # noqa: E402  (Codex on the ChatGPT plan: the state["codex"] block, beta)
    CODEX_ABSENT = None
except Exception:
    codex = None
    CODEX_ABSENT = "error: " + traceback.format_exc(limit=1).strip().splitlines()[-1]


def _arg_value(flag):
    try:
        i = sys.argv.index(flag)
        return sys.argv[i + 1] if i + 1 < len(sys.argv) else None
    except ValueError:
        return None


def _num(x):
    """A number from the summary, or 0 for anything else (None, an error string, a bool)."""
    return x if isinstance(x, (int, float)) and not isinstance(x, bool) and x == x else 0


def spend24h(st):
    """The top-level `spend24h` of state.json: API dollars and tokens of the last 24 hours (rolling) across
    every subscription on this Mac. Never raises: a missing or failed provider adds 0 and is marked."""
    try:
        accounts = [a for a in st.get("accounts") or [] if isinstance(a, dict)]
        good = [a for a in accounts if not a.get("error")]
        whole = st.get("claude24h") or {}
        claude = {"usd": 0.0, "tokens": 0, "accounts": [
            {"uuid": a.get("uuid"), "name": a.get("name"), "short": a.get("short"),
             "usd": round(_num(a.get("usd24h")), 2), "tokens": int(_num(a.get("tokens24h")))} for a in good]}
        if "usd" in whole:
            # every row of usage.db: also unattributed calls and accounts whose figures failed this time
            claude["usd"], claude["tokens"] = round(_num(whole["usd"]), 2), int(_num(whole.get("tokens")))
        else:
            claude["usd"] = round(sum(x["usd"] for x in claude["accounts"]), 2)
            claude["tokens"] = sum(x["tokens"] for x in claude["accounts"])
            if whole.get("error"):
                claude["error"] = whole["error"]
        if len(good) < len(accounts):
            claude["failedAccounts"] = len(accounts) - len(good)
        by = {"claude": claude}
        for key in ("codex", "antigravity"):
            b = st.get(key)
            if not isinstance(b, dict):
                continue
            if b.get("error") or "usd24h" not in b:
                by[key] = {"usd": 0.0, "tokens": 0, "error": b.get("error") or "no usd24h"}
            else:
                by[key] = {"usd": round(_num(b.get("usd24h")), 2), "tokens": int(_num(b.get("tokens24h")))}
        partial = bool(claude.get("error") or claude.get("failedAccounts") or any(v.get("error") for v in by.values()))
        res = {"usd": round(sum(v["usd"] for v in by.values()), 2),
               "tokens": int(sum(v["tokens"] for v in by.values())),
               "asOf": int(_num(st.get("generatedAt"))),
               "byProvider": by}
        if partial:
            res["partial"] = True
        return res
    except Exception:
        return {"error": "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]}


def main():
    os.makedirs(core.DATA, exist_ok=True)
    refresh = "--refresh" in sys.argv
    switch = "--switch" in sys.argv
    expected_uuid = _arg_value("--account")
    provider = _arg_value("--provider")
    if provider not in (None, "claude", "codex", "antigravity"):
        sys.exit(f"tick.py: unknown --provider {provider!r} (claude, codex or antigravity)")
    only_provider = provider if (switch and provider in ("codex", "antigravity")) else None
    reset_account = expected_uuid if "--force" in sys.argv and not (refresh or switch) else None
    with open(f"{core.DATA}/tick.lock", "w") as lock:
        run_locked(lock, refresh, switch, expected_uuid, only_provider, reset_account=reset_account)


def run_locked(lock, refresh, switch, expected_uuid, only_provider, reset_account=None):
    # Preserve backward compatibility if a caller passes bool codex_only
    if only_provider is True:
        only_provider = "codex"
    elif only_provider is False:
        only_provider = None
    mode = (f"switch-{only_provider}" if only_provider else "switch") if switch else ("refresh" if refresh else None)
    # An account switch must get its own pass. Opening the menu can use the next published
    # summary if an existing pass still owns the lock after a short wait.
    deadline = time.monotonic() + (45 if switch or reset_account else (REFRESH_LOCK_WAIT if refresh else 0))
    while True:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                with open(f"{core.DATA}/tick.log", "a") as fh:
                    fh.write(json.dumps({"ts": core.local(int(time.time()), "%Y-%m-%d %H:%M:%S"),
                                         "skipped": "locked", **({"mode": mode} if mode else {})}) + "\n")
                if switch:
                    sys.exit(3)
                if refresh or reset_account:
                    sys.exit(REFRESH_BUSY)
                return
            time.sleep(0.2)
    con = core.db()
    t0, start = time.time(), time.perf_counter()
    force = switch or refresh or "--force" in sys.argv
    log = {"ts": core.local(int(t0), "%Y-%m-%d %H:%M:%S")}
    if mode:
        log["mode"] = mode
    if expected_uuid:
        log["account"] = expected_uuid

    timings = log["stepMs"] = {}
    imported_through = {}

    def measure(name, fn, *args, **kwargs):
        started = time.perf_counter()
        try:
            return fn(*args, **kwargs)
        finally:
            timings[name] = timings.get(name, 0) + round((time.perf_counter() - started) * 1000)

    def import_quota(provider, module, absent):
        if not module:
            return absent
        through = time.time()
        result = module.import_quota(con)
        imported_through[provider] = through
        return result

    def attribute_claude():
        scanned = log.get("scan")
        oldest = scanned.get("oldestEntry", t0) if isinstance(scanned, dict) else t0
        # A newly discovered historical log also needs an account before it enters Overview.
        return scan.attribute(con, since=max(t0 - timeline.CONTEXT, min(oldest, t0 - 3 * 86400)))

    def write_state(st, updated):
        through = dict(st.get("quotaImportedThrough") or {})
        for provider in updated:
            through.pop(provider, None)
            if provider in imported_through and not (st.get(provider) or {}).get("error"):
                through[provider] = imported_through[provider]
        st["quotaImportedThrough"] = through
        tmp = f"{core.DATA}/state.json.tmp"
        with open(tmp, "w") as fh:
            fh.write(json.dumps(st, ensure_ascii=False, separators=(",", ":")))
        os.replace(tmp, f"{core.DATA}/state.json")

    def publish_state():
        st = measure("calib", calib.analyse, con)
        inputs = {}
        if antigravity:
            # never raises: a failure becomes {"error": ...} inside the block and the Claude part is written as always
            st["antigravity"], log["antigravity"] = antigravity.block(con, st["generatedAt"], timeline_inputs=inputs)
        if codex:
            # never raises either: same rule as the Antigravity block
            st["codex"], log["codex"] = codex.block(con, st["generatedAt"], timeline_inputs=inputs)
        # after both blocks: the menu bar's one number, every subscription on this Mac
        st["spend24h"] = spend24h(st)
        scan_log = log.get("scan")
        complete = (isinstance(scan_log, dict) and isinstance(log.get("attributed"), int)
                    and not scan_log.get("unreadableFiles"))
        measure("timeline", timeline.publish, con, st, st["generatedAt"], inputs, claude_complete=complete)
        measure("state", write_state, st, ("codex", "antigravity"))
        return st

    def publish_provider_only(target_provider):
        """Refresh one provider (codex or antigravity) and the two combined views without touching Claude."""
        mod = codex if target_provider == "codex" else antigravity
        old = None
        try:
            with open(f"{core.DATA}/state.json") as fh:
                old = json.load(fh)
        except (OSError, ValueError):
            pass
        if not isinstance(old, dict) or not mod:
            return publish_state()
        st = old
        now = int(time.time())
        inputs = {}
        st[target_provider], log[target_provider] = mod.block(con, now, timeline_inputs=inputs)
        st["spend24h"] = spend24h(st)
        measure("timeline", timeline.publish, con, st, now, inputs, only_provider=target_provider)
        coverage = st["overviewTimeline"].get("providers", {})
        if any(coverage.get(p, {}).get("builtAt") != now or coverage[p]["partial"] for p in timeline.PROVIDERS):
            st["spend24h"]["partial"] = True
        measure("state", write_state, st, (target_provider,))
        return st

    st = None
    if only_provider == "codex":
        try:
            log["codexQuota"] = measure("codexQuota", import_quota, "codex", codex, CODEX_ABSENT)
        except Exception:
            log["codexQuota"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
        try:
            st = publish_provider_only("codex")
        except Exception:
            log["calib"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
        steps = ()
    elif only_provider == "antigravity":
        try:
            log["antigravityQuota"] = measure("antigravityQuota", import_quota, "antigravity", antigravity, ANTIGRAVITY_ABSENT)
        except Exception:
            log["antigravityQuota"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
        try:
            st = publish_provider_only("antigravity")
        except Exception:
            log["calib"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
        steps = ()
    elif switch:
        # Fast path on account switch: poll the newly active account FIRST and publish state.json immediately
        # so CodexBar updates in seconds, then run log scanning / report afterward.
        try:
            log["poll"] = [f"{r['acc']}:{r['status']}" for r in measure("poll", poll.poll,
                con, force=True, min_gap=45, force_active=True, active_only=True,
                expected_active_uuid=expected_uuid)]
        except Exception:
            log["poll"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
        try:
            st = publish_state()
        except Exception:
            log["calib"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
        steps = (
            ("scan", lambda: scan.scan(con)),
            ("attributed", attribute_claude),
            ("history", lambda: history_import.run(con) if history_import else "absent"),
            ("antigravityQuota", lambda: import_quota("antigravity", antigravity, ANTIGRAVITY_ABSENT)),
            ("codexQuota", lambda: import_quota("codex", codex, CODEX_ABSENT)),
        )
    else:
        steps = (
            ("scan", lambda: scan.scan(con)),
            ("attributed", attribute_claude),
            ("history", lambda: history_import.run(con) if history_import else "absent"),
            ("poll", lambda: [f"{r['acc']}:{r['status']}" for r in poll.poll(
                con, force=force, min_gap=45 if refresh else 0, force_active=False,
                reset_account=reset_account)]),
            ("antigravityQuota", lambda: import_quota("antigravity", antigravity, ANTIGRAVITY_ABSENT)),
            ("codexQuota", lambda: import_quota("codex", codex, CODEX_ABSENT)),
        )
    for name, fn in steps:
        try:
            log[name] = measure(name, fn)
        except Exception:
            log[name] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
    if not only_provider:
        try:
            st = publish_state()
        except Exception:
            log["calib"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
    if st is not None:
        try:
            import report
            measure("report", report.write, st)
        except Exception:
            log["report"] = "error: " + traceback.format_exc(limit=2).strip().splitlines()[-1]
    log["sec"] = round(time.perf_counter() - start, 1)
    core.kv_set(con, "last_tick", log)
    con.commit()
    with open(f"{core.DATA}/tick.log", "a") as fh:
        fh.write(json.dumps(log, ensure_ascii=False) + "\n")
    con.close()
    if "calib" in log:
        sys.exit(2)


if __name__ == "__main__":
    main()
