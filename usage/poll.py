#!/usr/bin/env python3
"""Polls the limits of all Claude Switcher accounts, following the VPN rule.

The rule: an account marked VPN-only in the switcher (VPN Happ enabled) is queried only while
the VPN is up, otherwise it would show up from the home IP. All other accounts are queried only
without the VPN. When a query is not allowed, the last known value stays, with the time it was
measured.

Two refresh modes (state.json `accounts[].refresh`):
  background  accounts that do not need the VPN. Every scheduled pass checks them:
              the active one is queried every 5 minutes, the others every 30 minutes, plus on demand
              when the CodexBar menu opens (with 45s min_gap protection). They cannot be queried
              while the VPN is up (status vpn_mismatch): the query would reach claude.ai from the
              VPN's address. The first pass after the VPN goes down queries them again.
  manual      the VPN-only account. Queried only while it is the active account in Claude and the VPN
              is up, that is, only while the owner is working in it (then every 5 minutes in the
              background, and on menu opening). Otherwise it is not queried at all, not even on
              demand, and keeps its last reading. The owner decided this: no background query may
              reach that account.
After the server refuses (429) the pause grows up to an hour. The login is never refreshed or changed:
if the server rejected the saved login, the account is marked and not queried again until the profile is
re-saved. Nothing here switches the account or starts or stops the VPN.

History: every answer becomes rows of the `samples` table (one row per window, source "poll"), which is
the whole reading history; `polls` logs every attempt. The full server answer (`polls.raw`, ~3 KB) is
kept for RAW_KEEP_DAYS and then dropped; the numbers stay in `samples`.
"""
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import core  # noqa: E402

HELPER = f"{core.DATA}/bin/claude-limits-helper"
ACTIVE_EVERY = 5 * 60
OTHER_EVERY = 30 * 60
RAW_KEEP_DAYS = 14
# claude.ai response field -> window name in the database
WINDOWS = {
    "five_hour": "5h", "seven_day": "7d", "seven_day_opus": "7d_opus", "seven_day_sonnet": "7d_sonnet",
}


def helper(*args, timeout=60):
    try:
        p = subprocess.run([HELPER, *args], capture_output=True, text=True, timeout=timeout)
        return json.loads(p.stdout.strip().splitlines()[-1])
    except subprocess.TimeoutExpired:
        return {"ok": False, "status": "timeout"}
    except Exception as e:
        return {"ok": False, "status": "helper_failed", "detail": str(e)[:200]}


def vpn_state():
    """'on' (the expected VPN), 'off' (direct connection), 'foreign' (some other VPN) or 'unknown'.
    Limits are queried only in the first two states, and only for the accounts that belong to that state.
    Any helper error/timeout returns 'unknown' (never 'off')."""
    r = helper("vpn")
    if not r.get("ok"):
        return "unknown"
    state = r.get("state")
    if state in ("on", "off", "foreign", "unknown"):
        return state
    if isinstance(r.get("vpn"), bool):
        return "on" if r["vpn"] else "off"
    return "unknown"


def live_claude_uuid():
    """The account UUID currently written in Claude Desktop's config.json, or None."""
    try:
        cfg = json.load(open(f"{core.CLAUDE_DIR}/config.json"))
        v = cfg.get("lastKnownAccountUuid")
        return v if isinstance(v, str) and v else None
    except Exception:
        return None


def cookies_path(acc):
    """Use live Claude/Cookies only when config.json confirms it currently belongs to `acc['uuid']`;
    otherwise use the account's own saved profile copy."""
    live = f"{core.CLAUDE_DIR}/Cookies"
    saved = f"{core.SWITCHER_DIR}/profiles/{acc['id']}/Cookies"
    if acc["active"] and os.path.exists(live) and live_claude_uuid() == acc["uuid"]:
        return live, "live"
    return saved, "profile"


CEDAR_EMBER_KEYS = ("eligible", "ineligible_reason", "at_limit", "exhausted", "weekly_resets_at",
                    "cooldown_until", "paused_held")
CEDAR_EMBER_GRANT_KEYS = ("type", "label", "clears", "gives_back_weekly", "resets_left", "resets_total",
                          "starts_at", "ends_at", "paused", "usable_now", "use_requires_limit",
                          "unavailable_reason")


def sanitize_usage(usage):
    """Defense in depth: strip grant redemption handles from `cedar_ember` before anything hits SQLite."""
    if not isinstance(usage, dict) or not isinstance(usage.get("cedar_ember"), dict):
        return usage
    ce = usage["cedar_ember"]
    clean = {k: ce[k] for k in CEDAR_EMBER_KEYS if k in ce}
    if isinstance(ce.get("grants"), list):
        clean["grants"] = [{k: g[k] for k in CEDAR_EMBER_GRANT_KEYS if k in g}
                           for g in ce["grants"] if isinstance(g, dict)]
    out = dict(usage)
    out["cedar_ember"] = clean
    return out


def window_rows(usage):
    """Server response -> [(window, percentage, reset time)]. Unknown windows are stored under their own name."""
    usage = usage or {}
    rows = {}

    def reset(v):
        try:
            return (core.parse_iso(v["resets_at"]) + 30) // 60 * 60 if v.get("resets_at") else None
        except Exception:
            return None

    for k, v in usage.items():
        if k in WINDOWS and isinstance(v, dict) and v.get("utilization") is not None:
            rows[WINDOWS[k]] = (float(v["utilization"]), reset(v))
    # new format: a list of limits, which also holds the separate weekly per-model limit (Fable)
    for lim in usage.get("limits") or []:
        if not isinstance(lim, dict) or lim.get("percent") is None:
            continue
        kind = lim.get("kind")
        if kind == "session":
            win = "5h"
        elif kind == "weekly_all":
            win = "7d"
        elif kind == "weekly_scoped":
            name = (((lim.get("scope") or {}).get("model") or {}).get("display_name") or "scoped").lower()
            win = "fable" if name == "fable" else f"scoped:{name}"
        else:
            win = f"limit:{kind}"
        rows.setdefault(win, (float(lim["percent"]), reset(lim)))
    # breakdown of the weekly limit by source, as the server itself computes it (in limit percent)
    week_reset = rows.get("7d", (None, None))[1]
    for r in ((usage.get("seven_day_breakdown") or {}).get("rows") or []):
        if isinstance(r, dict) and r.get("key") and r.get("percent_of_limit") is not None:
            rows[f"7d:{r['key']}"] = (float(r["percent_of_limit"]), week_reset)
    return [(w, p, ra) for w, (p, ra) in rows.items()]


def due(con, acc, now):
    last = con.execute("SELECT ts,status FROM polls WHERE acc=? ORDER BY ts DESC LIMIT 8", (acc["uuid"],)).fetchall()
    if not last:
        return True
    ts, status = last[0]
    if status == "auth_rejected":
        # wait until the switcher re-saves the profile (the login refreshes by itself on the next sign-in)
        prof = f"{core.SWITCHER_DIR}/profiles/{acc['id']}/Cookies"
        fresh = os.path.exists(prof) and os.path.getmtime(prof) > ts
        return fresh or (acc["active"] and now - ts > 3600)
    if status in ("rate_limited", "http_error", "timeout"):
        fails = 0
        for _, s in last:
            if s in ("rate_limited", "http_error", "timeout"):
                fails += 1
            else:
                break
        return now - ts >= min(3600, 300 * 2 ** (fails - 1))
    if status in ("vpn_mismatch", "keychain_denied"):
        return now - ts >= 60
    return now - ts >= (ACTIVE_EVERY if acc["active"] else OTHER_EVERY) - 20


def last_poll(con, acc):
    return con.execute("SELECT ts,status FROM polls WHERE acc=? ORDER BY ts DESC LIMIT 1", (acc["uuid"],)).fetchone()


def refresh_mode(acc):
    """("background", target seconds between readings) or ("manual", None): see the module description."""
    if acc["useHapp"]:
        return "manual", None
    return "background", ACTIVE_EVERY if acc["active"] else OTHER_EVERY


def compact(con, now):
    """Once a day, for data older than RAW_KEEP_DAYS: drop the full server answers (the numbers are in
    `samples`), and thin the server's weekly breakdown rows (`7d:claude_code` etc., read only for the
    current reading) to the readings where the value changed. The 5h / 7d / fable rows are never thinned:
    rates, forecasts, weekly peaks and series read every one of them.

    Thinning works inside one breakdown key of one weekly window (acc, win, resets_at): a row equal to both
    its neighbours there adds nothing to the step line and goes. The first and the last reading of every
    value in every week stay, so a week whose value never moved keeps two rows, the newest row of a key is
    never touched, and the step line is exactly what it was. A thinned row no longer sits at the time of the
    7d row of the same answer: read old breakdown rows as a step line (the value at t is the last row of that
    week at or before t), never by equal time. Running it twice changes nothing more.
    Returns None when it ran less than a day ago, else {"raw": answers dropped, "thinned": rows deleted}."""
    last = core.kv_get(con, "polls_compacted_at") or 0
    if now - last < 86400:
        return None
    cut = now - RAW_KEEP_DAYS * 86400
    raw = con.execute("UPDATE polls SET raw=NULL WHERE raw IS NOT NULL AND ts<?", (cut,)).rowcount
    # neighbours are looked up over all rows, old and new; only rows older than `cut` may go
    thin = con.execute("""
        DELETE FROM samples WHERE rowid IN (
          SELECT rowid FROM (
            SELECT rowid, ts, pct, lag(pct) OVER w AS prev, lead(pct) OVER w AS next FROM samples
            WHERE source='poll' AND win LIKE '7d:%'
            WINDOW w AS (PARTITION BY acc, win, resets_at ORDER BY ts))
          WHERE ts<? AND prev=pct AND next=pct)""", (cut,)).rowcount
    core.kv_set(con, "polls_compacted_at", now)
    con.commit()
    return {"raw": raw, "thinned": thin}


def poll(con, force=False, min_gap=0, force_active=False, active_only=False, expected_active_uuid=None,
         reset_account=None):
    """Polls the accounts. force: do not wait for the schedule; min_gap: but no more often than once per this many seconds
    (refresh on opening the CodexBar menu: without it every menu opening would hit the server).
    force_active: ignore min_gap for the currently active account (used right after an account switch so the newly
    selected account always gets a fresh reading immediately, while still obeying the VPN rule and auth_rejected).
    active_only: in --switch fast path, query only the active account immediately without waiting on background ones.
    expected_active_uuid: abort cleanly as 'superseded' if the user already switched to another account.
    reset_account: one explicit post-reset read, even for an inactive manual account, with the normal VPN guard."""
    now = int(time.time())
    if not os.path.exists(HELPER):
        return [{"acc": "-", "status": "no_helper"}]
    accs = core.accounts()
    active_now = next((a["uuid"] for a in accs if a["active"]), None)
    if expected_active_uuid and active_now != expected_active_uuid:
        return [{"acc": "-", "status": "superseded"}]
    if reset_account is not None:
        accs = [a for a in accs if a["uuid"] == reset_account]
        if len(accs) != 1:
            return [{"acc": "-", "status": "superseded"}]
    state = vpn_state()
    up = state == "on"
    core.kv_set(con, "vpn_up", {"ts": now, "up": up, "state": state})
    con.commit()
    res, todo = [], []
    try:
        done = compact(con, now)
        if done:
            res.append({"acc": "compact", "status": f"raw={done['raw']},thinned={done['thinned']}"})
    except Exception as e:
        # housekeeping must never stop the queries; it is tried again on the next pass
        con.rollback()
        res.append({"acc": "compact", "status": f"error {type(e).__name__}: {str(e)[:120]}"})
    for acc in accs:
        if reset_account is None and refresh_mode(acc)[0] == "manual" and not acc["active"]:
            # the VPN-only account is never queried in the background: only while the owner works in it
            res.append({"acc": acc["short"], "status": "manual_idle"})
            continue
        # Check VPN state BEFORE min_gap/due so a background account immediately transitions to vpn_mismatch
        # when VPN turns on.
        if state != ("on" if acc["useHapp"] else "off"):
            # querying is not allowed: write a mark at most once per 15 minutes so the log does not bloat
            last = last_poll(con, acc)
            if not last or last[1] != "vpn_mismatch" or now - last[0] > 900:
                con.execute("INSERT INTO polls(ts,acc,status,vpn,via) VALUES(?,?,?,?,?)",
                            (now, acc["uuid"], "vpn_mismatch", int(up), "-"))
            res.append({"acc": acc["short"], "status": "vpn_mismatch"})
            continue
        if active_only and not acc["active"]:
            continue
        if force:
            last = last_poll(con, acc)
            gap = 0 if (force_active and acc["active"]) else min_gap
            if last and gap and last[1] == "ok" and now - last[0] < gap:
                continue
            # a rejected login is not queried even on demand: wait until the profile is re-saved
            if last and min_gap and last[1] == "auth_rejected" and not due(con, acc, now):
                continue
        elif not due(con, acc, now):
            continue
        todo.append(acc)

    known = {acc["uuid"]: core.kv_get(con, f"last_ok:{acc['uuid']}") or {} for acc in todo}

    def ask(acc):
        path, via = cookies_path(acc)
        args = ["usage", "--cookies", path, "--vpn", "on" if acc["useHapp"] else "off"]
        # the plan rarely changes: one extra request per day is enough
        prev = known[acc["uuid"]]
        if not prev.get("plan") or now - (prev.get("planTs") or 0) > 86400:
            args.append("--plan")
        return acc, via, helper(*args)

    # queries for different accounts run in parallel: a refresh on menu opening takes seconds
    if len(todo) > 1:
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=len(todo)) as pool:
            answers = list(pool.map(ask, todo))
    else:
        answers = [ask(acc) for acc in todo]
    for acc, via, r in answers:
        # If Desktop switched accounts mid-request while using live Cookies, drop instead of misattributing.
        if via == "live" and live_claude_uuid() != acc["uuid"]:
            res.append({"acc": acc["short"], "status": "superseded"})
            continue
        status = r.get("status", "helper_failed")
        raw = None
        if r.get("ok"):
            usage = sanitize_usage(r.get("usage"))
            raw = json.dumps({"usage": usage, "plan": r.get("plan"), "org": r.get("org")}, ensure_ascii=False)
            for win, pct, ra in window_rows(usage):
                con.execute("INSERT OR REPLACE INTO samples(acc,win,ts,pct,resets_at,source) VALUES(?,?,?,?,?,?)",
                            (acc["uuid"], win, now, pct, ra, "poll"))
            prev = known[acc["uuid"]]
            core.kv_set(con, f"last_ok:{acc['uuid']}", {
                "ts": now, "usage": usage, "org": r.get("org"),
                "plan": r.get("plan") or prev.get("plan"),
                "planTs": now if r.get("plan") else prev.get("planTs")})
        con.execute("INSERT INTO polls(ts,acc,status,vpn,via,raw) VALUES(?,?,?,?,?,?)",
                    (now, acc["uuid"], status, int(up), via, raw))
        res.append({"acc": acc["short"], "status": status, "via": via,
                    **({"windows": window_rows(usage)} if r.get("ok") else {"detail": r.get("detail", "")})})
        con.commit()
    con.commit()
    return res


def check():
    """Self-check on made-up data in memory: who may be queried, and the daily compaction. The helper is
    replaced by a stub, so nothing is queried and neither usage.db nor the VPN is touched."""
    import sqlite3
    ok = True

    def say(cond, what):
        nonlocal ok
        ok &= bool(cond)
        print(("ok    " if cond else "FAIL  ") + what)

    # --- the VPN rule and the manual account, on every path (scheduled, --force, --refresh)
    mod = sys.modules[__name__]
    saved = (mod.helper, mod.cookies_path, mod.HELPER, core.accounts)
    accs = [{"uuid": "u-a", "id": "a", "short": "a", "useHapp": False, "active": False},
            {"uuid": "u-b", "id": "b", "short": "b", "useHapp": False, "active": True},
            {"uuid": "u-v", "id": "v", "short": "v", "useHapp": True, "active": False}]
    calls, vpn = [], ["off"]

    def stub(*args, timeout=60):
        if args[0] == "vpn":
            return {"ok": True, "state": vpn[0]}
        calls.append((args[args.index("--cookies") + 1], args[args.index("--vpn") + 1]))
        return {"ok": False, "status": "http_error"}

    mod.helper, mod.cookies_path, mod.HELPER = stub, (lambda acc: (acc["id"], "stub")), __file__
    core.accounts = lambda: [dict(a) for a in accs]
    try:
        for active in ("b", "v"):
            for a in accs:
                a["active"] = a["id"] == active
            for state in ("on", "off", "foreign", "unknown"):
                for force, gap in ((False, 0), (True, 0), (True, 45)):
                    con = sqlite3.connect(":memory:")
                    con.executescript(core.SCHEMA)
                    vpn[0], calls[:] = state, []
                    poll(con, force=force, min_gap=gap)
                    asked = sorted(calls)
                    want = sorted((a["id"], "on" if a["useHapp"] else "off") for a in accs
                                  if state == ("on" if a["useHapp"] else "off") and (not a["useHapp"] or a["active"]))
                    say(asked == want, f"active {active}, VPN {state}, force {force}, gap {gap}: asked {asked}")
        # --- force_active: skips min_gap for the active account, keeps min_gap for others and keeps auth_rejected blocked
        for a in accs:
            a["active"] = a["id"] == "b"
        vpn[0] = "off"
        now_t = int(time.time())
        con = sqlite3.connect(":memory:")
        con.executescript(core.SCHEMA)
        con.executemany("INSERT INTO polls(ts,acc,status) VALUES(?,?,?)", [
            (now_t - 10, "u-a", "ok"),
            (now_t - 10, "u-b", "ok"),
        ])
        calls[:] = []
        poll(con, force=True, min_gap=45, force_active=False)
        say(calls == [], f"refresh within min_gap skips both ok accounts: {calls}")
        calls[:] = []
        poll(con, force=True, min_gap=45, force_active=True)
        say(calls == [("b", "off")], f"force_active polls active account within min_gap, skips other: {calls}")
        # auth_rejected stays blocked even with force_active
        con = sqlite3.connect(":memory:")
        con.executescript(core.SCHEMA)
        con.executemany("INSERT INTO polls(ts,acc,status) VALUES(?,?,?)", [
            (now_t - 10, "u-a", "ok"),
            (now_t - 10, "u-b", "auth_rejected"),
        ])
        calls[:] = []
        poll(con, force=True, min_gap=45, force_active=True)
        say(calls == [], f"force_active still respects auth_rejected: {calls}")
        # VPN rule still holds with force_active
        vpn[0] = "on"
        con = sqlite3.connect(":memory:")
        con.executescript(core.SCHEMA)
        con.execute("INSERT INTO polls(ts,acc,status) VALUES(?,?,?)", (now_t - 10, "u-b", "ok"))
        calls[:] = []
        poll(con, force=True, min_gap=45, force_active=True)
        say(calls == [], f"force_active still enforces VPN rule: {calls}")
        # expected_active_uuid mismatch aborts cleanly as superseded
        vpn[0] = "off"
        calls[:] = []
        sup = poll(con, force=True, min_gap=45, force_active=True, active_only=True, expected_active_uuid="u-v")
        say(calls == [] and sup == [{"acc": "-", "status": "superseded"}],
            f"expected_active_uuid mismatch returns superseded: {sup}")
        # A manual reset can refresh exactly one inactive VPN account, on its own VPN state.
        vpn[0], calls[:] = "on", []
        poll(con, force=True, reset_account="u-v")
        say(calls == [("v", "on")], "post-reset refresh queries only the requested inactive account")
        vpn[0], calls[:] = "off", []
        poll(con, force=True, reset_account="u-v")
        say(calls == [], "post-reset refresh still enforces the VPN rule")
        other = poll(con, force=True, reset_account="no-such-account")
        say(other == [{"acc": "-", "status": "superseded"}], "unknown post-reset target does not poll another account")
        # helper timeout/error returns 'unknown' (never 'off')
        mod.helper = lambda *a, timeout=60: {"ok": False, "status": "timeout"}
        say(vpn_state() == "unknown", "vpn_state returns 'unknown' on helper timeout")
        mod.helper = stub
    finally:
        mod.helper, mod.cookies_path, mod.HELPER, core.accounts = saved

    # --- compaction: two old weeks and a recent one of one breakdown key, plus 7d rows that must all stay
    con = sqlite3.connect(":memory:")
    con.executescript(core.SCHEMA)
    D, now = 86400, 1796000000
    weeks = {now - 37 * D: [0, 0, 0], now - 30 * D: [0, 0, 0, 0, 0, 0], now - 23 * D: [0, 0, 0, 2, 2, 2, 3],
             now - 2 * D: [3, 3, 3, 3]}
    rows = []
    for ra, vals in weeks.items():
        for j, v in enumerate(vals):
            ts = ra - 6 * D + j * 3600
            rows += [("u", "7d:chat", ts, float(v), ra, "poll"), ("u", "7d", ts, float(v), ra, "poll"),
                     ("u", "7d:chat", ts, float(v), ra, "codexbar")]
    con.executemany("INSERT INTO samples(acc,win,ts,pct,resets_at,source) VALUES(?,?,?,?,?,?)", rows)
    con.executemany("INSERT INTO polls(ts,acc,status,raw) VALUES(?,?,?,?)",
                    [(now - 20 * D, "u", "ok", "{}"), (now - D, "u", "ok", "{}")])
    before = {(w, ts, src): p for w, ts, p, src in con.execute("SELECT win,ts,pct,source FROM samples")}
    res = compact(con, now)
    after = con.execute("SELECT win,ts,pct,resets_at,source FROM samples ORDER BY ts").fetchall()
    kept = [(ts, p, ra) for w, ts, p, ra, src in after if w == "7d:chat" and src == "poll"]
    # the inner 0 of the first week, 4 of the six zeros of the second, the inner 0 and 2 of the third.
    # Partitioned by key only (as first written) it took 11 and left no row at all of the second week:
    # the zeros of the weeks around it made every one of its rows an "equal neighbour".
    say(res == {"raw": 1, "thinned": 7}, f"7 breakdown rows thinned, one old answer dropped ({res})")
    say(sum(w == "7d" for w, *_ in after) == 20 and sum(s == "codexbar" for *_, s in after) == 20,
        "7d rows and other sources untouched")
    say({ra for *_, ra in kept} == set(weeks), "every week keeps rows of its own, even one whose value never moved")
    say(sum(ra == now - 2 * D for *_, ra in kept) == 4, "recent rows are never thinned")

    def week_of(ts):
        return next(r for r in weeks if r - 6 * D <= ts < r)
    step = all(next(p for t, p, r in reversed(kept) if r == week_of(ts) and t <= ts) == v
               for (w, ts, src), v in before.items() if w == "7d:chat" and src == "poll")
    say(step, "the step line of each week is unchanged at every old reading")
    core.kv_set(con, "polls_compacted_at", 0)
    say(compact(con, now) == {"raw": 0, "thinned": 0}, "a second run changes nothing")
    say(compact(con, now) is None, "at most once a day")

    # --- cedar_ember sanitization: redemption handles never leave poll.py
    san = sanitize_usage({
        "seven_day": {"utilization": 50},
        "cedar_ember": {
            "eligible": True,
            "next_grant_id": "grant_secret_next",
            "grants": [
                {"id": "grant_secret_1", "resets_left": 1, "resets_total": 1,
                 "paused": False, "gives_back_weekly": True, "clears": ["seven_day_overage_included"]},
            ],
        },
    })
    san_json = json.dumps(san)
    say("grant_secret" not in san_json and "next_grant_id" not in san_json
        and san["cedar_ember"]["grants"][0]["resets_left"] == 1
        and san["cedar_ember"]["grants"][0]["gives_back_weekly"] is True,
        "sanitize_usage strips grant IDs and keeps display-safe cedar_ember fields")
    print("ALL OK" if ok else "SOME CHECKS FAILED")
    return ok


if __name__ == "__main__":
    if "--check" in sys.argv:
        sys.exit(0 if check() else 1)
    print(json.dumps(poll(core.db(), force="--force" in sys.argv), ensure_ascii=False, indent=1))
