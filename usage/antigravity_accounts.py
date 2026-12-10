#!/usr/bin/env python3
"""Antigravity accounts on this Mac and one block per account: `state["antigravity"]["accounts"]`.

Accounts are discovered (read-only) from:
  * Claude Switcher's saved Antigravity accounts in `~/Library/Application Support/ClaudeSwitcher/accounts.json`;
  * the live system Antigravity Keychain entry (`service="gemini"`, `account="antigravity"`).

Each account is identified by `email-hash:<12 hex of sha256(lowercase email)>` (no raw e-mails or tokens
ever appear in state.json, ledger files, kv or logs).

Ownership & quota attribution (zero network calls — never hits Google internal v1internal APIs):
  * Durable switch ledger: `DATA/antigravity-switches.jsonl` (`{"ts", "from", "to", "source"}`), written both
    by Claude Switcher on switch and observed by the collector whenever the live Keychain account changes.
    The initial owner before the first recorded switch is pinned once in `usage.db` kv
    (`antigravity_initial_owner`) or derived from `switches[0]["from"]`, so switching A -> B never moves A's
    past history into B.
  * Quota samples: CodexBar tags every live reading with its own `"account"` key and `quota_provider.use_account`
    parks previous accounts' samples under `samples(acc="antigravity:<cb_hash>")`. We map each CodexBar account
    hash to our `email-hash:<12>` in `usage.db` kv (`antigravity_cb_map`) and read each account's own active
    and parked sample rows (plus matching lines in `antigravity-quota.jsonl`), so parked accounts keep their
    full history, rates, and last reading with its age.

  python3 usage/antigravity_accounts.py           list discovered accounts (no tokens)
  python3 usage/antigravity_accounts.py --check   run synthetic A -> B -> A attribution & parking self-test
"""
import base64
import bisect
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import core  # noqa: E402
import quota_provider as qp  # noqa: E402
from timeline import account_input, event_spend  # noqa: E402

SWITCHER_ACCOUNTS = os.path.join(core.HOME, "Library", "Application Support", "ClaudeSwitcher", "accounts.json")
SWITCH_LEDGER = os.path.join(core.DATA, "antigravity-switches.jsonl")
# Optional legacy initial-capture log (read-only fallback ONLY for accounts with zero CodexBar samples yet)
LEGACY_QUOTA_LOG = os.path.join(core.DATA, "antigravity-accounts-quota.jsonl")
GO_KEYRING_PREFIX = "go-keyring-base64:"

KV_INITIAL_OWNER = "antigravity_initial_owner"
KV_LAST_OWNER = "antigravity_last_owner"
KV_CB_MAP = "antigravity_cb_map"


def norm(s):
    return s.strip().lower() if isinstance(s, str) and s.strip() else None


def email_uuid(email):
    e = norm(email)
    return "email-hash:" + hashlib.sha256(e.encode("utf-8")).hexdigest()[:12] if e else None


def cb_account_hash(email):
    """Deterministic 12-char hash matching quota_provider.account_hash(CodexBar's antigravity:email:<e> key)."""
    e = norm(email)
    if not e:
        return None
    cb_key = hashlib.sha256(f"antigravity:email:{e}".encode("utf-8")).hexdigest()
    return qp.account_hash(cb_key)


def default_short(email):
    e = norm(email) or ""
    local = e.split("@", 1)[0]
    return local or "Antigravity"


def canonical_plan(raw):
    if not isinstance(raw, str) or not raw.strip():
        return None
    low = raw.strip().lower()
    if "ultra-lite" in low or "ultra_lite" in low or "ultra 5x" in low:
        return "Google AI Ultra 5x"
    if "g1-ultra-tier" in low or "ultra 20x" in low:
        return "Google AI Ultra 20x"
    if "ultra" in low:
        return "Google AI Ultra"
    if "pro" in low:
        return "Google AI Pro"
    if "plus" in low:
        return "Google AI Plus"
    if "free" in low:
        return "Google AI Free"
    return raw.strip()


def _decode_go_keyring(raw):
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s:
        return None
    if s.startswith(GO_KEYRING_PREFIX):
        try:
            s = base64.b64decode(s[len(GO_KEYRING_PREFIX):]).decode("utf-8")
        except Exception:
            return None
    try:
        obj = json.loads(s)
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


def _jwt_email(token):
    if not isinstance(token, str):
        return None
    parts = token.split(".")
    if len(parts) < 2:
        return None
    try:
        p = parts[1] + "=" * (-len(parts[1]) % 4)
        obj = json.loads(base64.urlsafe_b64decode(p))
        return norm(obj.get("email")) if isinstance(obj, dict) else None
    except Exception:
        return None


def _payload_email(obj):
    if not isinstance(obj, dict):
        return None
    return norm(obj.get("id_token_email")) or norm(obj.get("email")) or _jwt_email(obj.get("id_token"))


def _read_keychain(service, account=None):
    cmd = ["/usr/bin/security", "find-generic-password", "-s", service]
    if account:
        cmd.extend(["-a", account])
    cmd.append("-w")
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
    except Exception:
        pass
    return None


def live_email():
    raw = _read_keychain("gemini", "antigravity")
    return _payload_email(_decode_go_keyring(raw)) if raw else None


def _names_map(names_path=core.NAMES_FILE):
    d = qp.load_json(names_path)
    if not isinstance(d, dict):
        return {}, []
    order = [k.strip().lower() for k in d.keys() if isinstance(k, str) and k.strip()]
    out = {k.strip().lower(): v.strip() for k, v in d.items()
           if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip()}
    return out, order


def discover(accounts_file=SWITCHER_ACCOUNTS, names_path=core.NAMES_FILE, live=None):
    """Discover Antigravity accounts on this Mac (saved in Claude Switcher + live Keychain)."""
    live_em = norm(live) if live is not None else live_email()
    names, order = _names_map(names_path)
    raw_list = []
    data = qp.load_json(accounts_file)
    if isinstance(data, dict) and isinstance(data.get("antigravityAccounts"), list):
        for r in data["antigravityAccounts"]:
            if not isinstance(r, dict):
                continue
            em = norm(r.get("email"))
            uid = r.get("uuid") if isinstance(r.get("uuid"), str) and r.get("uuid").startswith("email-hash:") else email_uuid(em)
            if not uid:
                continue
            custom = names.get(uid) or (names.get(em) if em else None)
            saved_name = (r.get("name") or "").strip()
            if "@" in saved_name:
                saved_name = default_short(saved_name)
            disp = custom or saved_name or (default_short(em) if em else uid)
            is_active = bool(live_em and ((em and em == live_em) or email_uuid(live_em) == uid))
            raw_list.append({
                "uuid": uid,
                "savedId": r.get("id"),
                "name": disp,
                "short": disp,
                "planName": canonical_plan(r.get("planName")),
                "cbHash": cb_account_hash(em),
                "active": is_active,
                "sources": ["saved", *(["live"] if is_active else [])],
            })
    if live_em:
        live_uid = email_uuid(live_em)
        if not any(a["uuid"] == live_uid for a in raw_list):
            disp = names.get(live_uid) or names.get(live_em) or default_short(live_em)
            raw_list.append({
                "uuid": live_uid,
                "savedId": None,
                "name": disp,
                "short": disp,
                "planName": None,
                "cbHash": cb_account_hash(live_em),
                "active": True,
                "sources": ["live"],
            })

    def rank(a):
        if a["uuid"] in order:
            return (0, order.index(a["uuid"]))
        return (1, 0 if a["active"] else 1)

    raw_list.sort(key=lambda a: (rank(a), a["name"].lower()))
    return raw_list


# -------------------------------------------------------------------- durable ledger ----

def read_ledger(ledger_path=SWITCH_LEDGER):
    """Sorted list of {"ts": int, "from": uid_or_None, "to": uid} from the append-only switch ledger."""
    out = []
    if not os.path.exists(ledger_path):
        return out
    try:
        with open(ledger_path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except Exception:
                    continue
                ts = rec.get("ts")
                to_uid = rec.get("to")
                from_uid = rec.get("from")
                if not isinstance(ts, (int, float)) or isinstance(ts, bool):
                    continue
                if not isinstance(to_uid, str) or not to_uid:
                    continue
                out.append({
                    "ts": int(ts),
                    "from": from_uid if isinstance(from_uid, str) and from_uid else None,
                    "to": to_uid,
                    "source": rec.get("source") or "unknown",
                })
    except OSError:
        pass
    out.sort(key=lambda r: r["ts"])
    return out


def append_ledger(ts, from_uid, to_uid, source="observed", ledger_path=SWITCH_LEDGER):
    rec = {"ts": int(ts), "from": from_uid, "to": to_uid, "source": source}
    os.makedirs(os.path.dirname(os.path.abspath(ledger_path)), exist_ok=True)
    with open(ledger_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, separators=(",", ":")) + "\n")


def record_live_state(con, live_uid, now, *, accounts=None, ledger_path=SWITCH_LEDGER, readonly=False):
    """Persist initial owner, observe out-of-band switches, and bind CodexBar's account hash to live_uid.

    Returns (initial_owner, switches, cb_map). When readonly=True, never mutates con or disk.
    """
    switches = read_ledger(ledger_path)
    initial = core.kv_get(con, KV_INITIAL_OWNER)
    last = core.kv_get(con, KV_LAST_OWNER)
    cb_map = core.kv_get(con, KV_CB_MAP)
    cb_map = dict(cb_map) if isinstance(cb_map, dict) else {}
    dirty = False

    # Deterministic CodexBar hash -> email-hash bindings from discovered accounts (zero switch race).
    deterministic_uids = set()
    for a in accounts or ():
        h = a.get("cbHash")
        uid = a.get("uuid")
        if isinstance(h, str) and h and isinstance(uid, str) and uid:
            deterministic_uids.add(uid)
            if cb_map.get(h) != uid:
                cb_map[h] = uid
                if not readonly:
                    core.kv_set(con, KV_CB_MAP, cb_map)
                    dirty = True

    # Pin initial owner permanently: prefer earliest switch's `from`, else first-seen live account.
    if not initial:
        first_from = next((s["from"] for s in switches if s.get("from")), None)
        initial = first_from or live_uid
        if initial and not readonly:
            core.kv_set(con, KV_INITIAL_OWNER, initial)
            dirty = True

    if live_uid:
        if not last:
            last = switches[-1]["to"] if switches else live_uid
            if not readonly:
                core.kv_set(con, KV_LAST_OWNER, live_uid)
                dirty = True
        if last != live_uid:
            # Record an observed switch only if the ledger does not already end on live_uid.
            already_recorded = bool(switches and switches[-1]["to"] == live_uid)
            if not already_recorded and not readonly:
                append_ledger(now, last, live_uid, source="observed", ledger_path=ledger_path)
                switches.append({"ts": int(now), "from": last, "to": live_uid, "source": "observed"})
            if not readonly:
                core.kv_set(con, KV_LAST_OWNER, live_uid)
                dirty = True

        # Heuristic fallback ONLY when live_uid has no deterministic cbHash (e.g. token-account keys or
        # synthetic tests without emails), and only when Keychain did not just switch in the last 30 s.
        if live_uid not in deterministic_uids:
            cur_cb = core.kv_get(con, "antigravity_account")
            just_switched = bool(switches and 0 <= now - switches[-1]["ts"] < 30)
            if isinstance(cur_cb, str) and cur_cb and not just_switched:
                if cur_cb not in cb_map:
                    cb_map[cur_cb] = live_uid
                    if not readonly:
                        core.kv_set(con, KV_CB_MAP, cb_map)
                        dirty = True

    if dirty and not readonly:
        try:
            con.commit()
        except Exception:
            pass

    return initial, switches, cb_map


# -------------------------------------------------------------------- attribution ----

def assign_calls(events, accounts, initial_owner, switches):
    """Map each Antigravity event to its account uuid using the durable ledger.

    Events before switches[0].ts ALWAYS belong to `initial_owner` (never to the currently active account),
    so switching A -> B never moves A's past history into B.
    """
    if not accounts:
        return {}, list(events)
    known = {a["uuid"] for a in accounts}
    by_uid = {a["uuid"]: [] for a in accounts}
    unattributed = []

    if not switches:
        owner = initial_owner if initial_owner in known else None
        if owner:
            by_uid[owner] = list(events)
        else:
            unattributed = list(events)
        return by_uid, unattributed

    sw_ts = [s["ts"] for s in switches]
    pre_owner = switches[0].get("from") or initial_owner
    for ev in events:
        ts = ev.get("ts") or 0
        i = bisect.bisect_right(sw_ts, ts) - 1
        owner = switches[i]["to"] if i >= 0 else pre_owner
        if owner in known:
            by_uid[owner].append(ev)
        else:
            unattributed.append(ev)
    return by_uid, unattributed


def _collect_account_samples(con, uid, *, cur_cb, cb_map, extra_hash=None, initial_owner, switches, live_path, legacy_log, cutoff):
    """Collect (samples_rows, plan_from_db) strictly owned by `uid`, reading both active and parked CodexBar buckets."""
    # Which CodexBar 12-char hashes belong to `uid`?
    owned_hashes = {h for h, u in cb_map.items() if u == uid}
    if isinstance(extra_hash, str) and extra_hash:
        owned_hashes.add(extra_hash)
    # Before any CodexBar mapping exists, the initial owner owns the unmapped active bucket if no switch occurred yet.
    owns_active_bucket = (cur_cb in owned_hashes) if cur_cb else (not switches and uid == initial_owner)
    if cur_cb and cur_cb not in cb_map and not switches and uid == initial_owner:
        owns_active_bucket = True

    raw_rows = []
    plan_from_db = None

    def add_db_bucket(acc_key):
        bucket_rows = con.execute(
            "SELECT acc, win, ts, pct, resets_at, source FROM samples WHERE acc=? AND ts>=? ORDER BY ts",
            (acc_key, cutoff),
        ).fetchall()
        for r in bucket_rows:
            raw_rows.append((uid, r[1], int(r[2]), float(r[3]), r[4], r[5]))

    if owns_active_bucket:
        add_db_bucket("antigravity")
        p = core.kv_get(con, "antigravity_plan_seen")
        if isinstance(p, str) and p.strip():
            plan_from_db = p.strip()

    for h in sorted(owned_hashes):
        add_db_bucket(f"antigravity:{h}")
        if not plan_from_db:
            p = core.kv_get(con, f"antigravity_plan_seen@{h}")
            if isinstance(p, str) and p.strip():
                plan_from_db = p.strip()

    # Also read matching lines directly from live_path (antigravity-quota.jsonl) by `"account"` hash,
    # in case quota_provider has not promoted a newly-switched account's lines yet.
    if live_path and os.path.exists(live_path) and owned_hashes:
        try:
            with open(live_path, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if not line.strip():
                        continue
                    acc_raw = qp.live_account(line)
                    if not acc_raw or qp.account_hash(acc_raw) not in owned_hashes:
                        continue
                    for win, ts, pct, ra in qp.parse_live(line):
                        if ts < cutoff:
                            continue
                        raw_rows.append((uid, win, int(ts), float(pct), ra, "live"))
        except OSError:
            pass

    # Merge codexbar vs live per clock hour across DB + live file (same rule as quota_provider.merged_samples).
    live_hours = {(r[1], r[2] // 3600) for r in raw_rows if r[5] == "live"}
    rows = []
    seen = set()
    # Prefer live rows over codexbar rows if both share the exact same (win, ts)
    raw_rows.sort(key=lambda r: (r[2], 0 if r[5] == "live" else 1))
    for r in raw_rows:
        if r[5] == "codexbar" and (r[1], r[2] // 3600) in live_hours:
            continue
        key = (r[1], r[2])
        if key not in seen:
            seen.add(key)
            rows.append(r)

    # Fallback: if an account has ZERO CodexBar samples yet (e.g., brand-new saved token never activated yet),
    # read any initial capture from LEGACY_QUOTA_LOG so its card shows its last known reading without mixing sources.
    if not rows and legacy_log and os.path.exists(legacy_log):
        try:
            with open(legacy_log, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        rec = json.loads(line)
                    except Exception:
                        continue
                    if rec.get("uuid") != uid:
                        continue
                    ts = rec.get("ts")
                    wins = rec.get("windows")
                    if not isinstance(ts, (int, float)) or ts < cutoff or not isinstance(wins, dict):
                        continue
                    for w in ("5h", "7d"):
                        d = wins.get(w)
                        if not isinstance(d, dict):
                            continue
                        pct = d.get("pct")
                        if isinstance(pct, bool) or not isinstance(pct, (int, float)) or not (0 <= pct <= 100):
                            continue
                        ra = d.get("resetsAt")
                        ra = int(ra) if isinstance(ra, (int, float)) and not isinstance(ra, bool) else None
                        key = (w, int(ts))
                        if key not in seen:
                            seen.add(key)
                            rows.append((uid, w, int(ts), float(pct), ra, "live"))
        except OSError:
            pass

    rows.sort(key=lambda r: r[2])
    return rows, plan_from_db


def blocks(con, now, events, stats, complete, *, accounts_list=None,
           ledger_path=SWITCH_LEDGER, live_path=None, legacy_log=LEGACY_QUOTA_LOG,
           readonly=False):
    """Build per-account Antigravity blocks (UsageProviderBlock shape) + timeline inputs.

    Returns (blocks_list, unattributed_dict_or_none, timeline_accounts_list, unattributed_events).
    """
    import antigravity as ag

    accounts = accounts_list if accounts_list is not None else discover()
    if not accounts:
        return [], None, [], []

    live_uid = next((a["uuid"] for a in accounts if a.get("active")), None)
    initial_owner, switches, cb_map = record_live_state(
        con, live_uid, now, accounts=accounts, ledger_path=ledger_path, readonly=readonly
    )
    cur_cb = core.kv_get(con, "antigravity_account")
    calls_by_uid, unattr_events = assign_calls(events, accounts, initial_owner, switches)

    today0 = time.mktime(time.localtime(now)[:3] + (0, 0, 0, 0, 0, -1))
    cutoff = now - 180 * 86400
    eff_live_path = ag.LIVE if live_path is None else live_path

    out_blocks = []
    timeline_accounts = []

    for a in accounts:
        uid = a["uuid"]
        try:
            mem = sqlite3.connect(":memory:")
            mem.executescript(core.SCHEMA)
            acc_samples, plan_from_db = _collect_account_samples(
                con, uid, cur_cb=cur_cb, cb_map=cb_map, extra_hash=a.get("cbHash"),
                initial_owner=initial_owner, switches=switches,
                live_path=eff_live_path, legacy_log=legacy_log, cutoff=cutoff,
            )
            if acc_samples:
                mem.executemany(
                    "INSERT INTO samples(acc,win,ts,pct,resets_at,source) VALUES(?,?,?,?,?,?)",
                    acc_samples,
                )

            plan_seen = canonical_plan(a.get("planName")) or canonical_plan(plan_from_db)
            # Only fall back to legacy single-account antigravity-plan.json for the initial account if no plan is set
            plan_file_override = (
                ag.PLAN_FILE if (uid == initial_owner and not plan_seen)
                else os.path.join(core.DATA, f".no-plan-{uid}")
            )
            acc_provider = qp.Provider(
                acc=uid,
                name=a["name"],
                history="",
                live="",
                plan_file=plan_file_override,
                plan_prices=ag.PLAN_PRICES,
                spend_word="Gemini",
                elsewhere="phone, chat app",
                weekly_text=ag.P.weekly_text,
                labels=ag.model_labels,
            )
            if plan_seen:
                core.kv_set(mem, acc_provider.plan_seen_key, plan_seen)

            acc_events = calls_by_uid.get(uid, [])
            acc_models = ag.models_30d(acc_events, now)
            intervals = []
            info = qp.build_common(
                acc_provider, mem, now, acc_events, acc_models,
                plan_seen=plan_seen,
                complete=complete,
                encrypted_mtimes=(stats.get("encryptedMtimes") or ()) if uid == initial_owner else (),
                weekly_intervals=intervals,
            )
            info["uuid"] = uid
            info["name"] = a["name"]
            info["short"] = a["short"]
            info["active"] = bool(a.get("active"))
            info["managed"] = bool(a.get("savedId"))
            if plan_seen and not info.get("planName"):
                info["planName"] = plan_seen
                info["planPriceUsd"] = ag.plan_price(plan_seen)
            info["cache"] = {
                "today": ag.cache_stats(acc_events, today0),
                "7d": ag.cache_stats(acc_events, now - 7 * 86400),
                "30d": ag.cache_stats(acc_events, now - 30 * 86400),
            }
            out_blocks.append(info)
            timeline_accounts.append(account_input("antigravity", info, intervals, event_spend(acc_events), now))
        except Exception as e:
            out_blocks.append({
                "uuid": uid,
                "name": a["name"],
                "short": a["short"],
                "active": bool(a.get("active")),
                "beta": True,
                "error": qp.error_code("antigravity", e),
            })

    unattr_block = None
    if unattr_events:
        usd7 = round(sum(e["usd"] for e in unattr_events if e["ts"] >= now - 7 * 86400), 2)
        usd30 = round(sum(e["usd"] for e in unattr_events if e["ts"] >= now - 30 * 86400), 2)
        usd180 = round(sum(e["usd"] for e in unattr_events if e["ts"] >= now - 180 * 86400), 2)
        tok180 = sum(e["input"] + e["cacheRead"] + e["cacheWrite"] + e["output"] for e in unattr_events if e["ts"] >= now - 180 * 86400)
        last_at = max((e["ts"] for e in unattr_events), default=None)
        unattr_block = {"usd7d": usd7, "usd30d": usd30, "usd180d": usd180, "tokens180d": tok180, "lastAt": last_at}

    return out_blocks, unattr_block, timeline_accounts, unattr_events


# -------------------------------------------------------------------- self-check ----

def check():
    """Synthetic A -> B -> A test verifying durable ownership, parked samples and zero cross-contamination."""
    import antigravity as ag

    ok = True

    def say(cond, what):
        nonlocal ok
        ok &= bool(cond)
        print(("ok    " if cond else "FAIL  ") + what)

    uid_a = email_uuid("alpha@example.com")
    uid_b = email_uuid("beta@example.com")
    now = 1796200000
    t_a1 = now - 7200
    t_sw = now - 3600
    t_b1 = now - 1800

    def ev(ts, usd):
        return {
            "ts": ts, "model": "gemini-4-neon", "priceAs": "gemini-4-neon", "effort": "high",
            "input": 1000, "cacheRead": 9000, "cacheWrite": 0, "output": 500, "thinking": 100,
            "timeSource": "row", "usd": usd, "priced": True,
            "day": time.strftime("%Y-%m-%d", time.localtime(ts)),
        }

    with tempfile.TemporaryDirectory(prefix="ag-acc-check-") as tmp:
        con = sqlite3.connect(":memory:")
        con.executescript(core.SCHEMA)
        ledger = os.path.join(tmp, "switches.jsonl")
        live_jsonl = os.path.join(tmp, "live.jsonl")

        # Phase 1: Account A active, CodexBar reports A's samples under cb_key_a
        cb_a = "cb-hash-alpha-full"
        cb_b = "cb-hash-beta-full"
        qp.use_account(ag.P, con, cb_a)
        con.executemany(
            "INSERT INTO samples(acc,win,ts,pct,resets_at,source) VALUES(?,?,?,?,?,?)",
            [("antigravity", "5h", t_a1, 12.0, t_a1 + 18000, "live"),
             ("antigravity", "7d", t_a1, 25.0, t_a1 + 604800, "live")],
        )
        accts_a_active = [
            {"uuid": uid_a, "savedId": "1", "name": "Alpha", "short": "Alpha", "planName": "Google AI Ultra 5x", "active": True, "sources": ["saved", "live"]},
            {"uuid": uid_b, "savedId": "2", "name": "Beta", "short": "Beta", "planName": "Google AI Ultra 20x", "active": False, "sources": ["saved"]},
        ]
        b1, _, _, _ = blocks(con, t_a1 + 60, [ev(t_a1, 50.0)], {}, True,
                             accounts_list=accts_a_active, ledger_path=ledger, live_path=live_jsonl, legacy_log="")
        by1 = {b["uuid"]: b for b in b1}
        say(by1[uid_a]["usd30d"] == 50.0 and by1[uid_b]["usd30d"] == 0, "before switch: A has $50, B has $0")
        say(by1[uid_a]["windows"]["7d"]["pct"] == 25.0, "before switch: A has 7d=25%")

        # Phase 2: Switch A -> B! Switcher logs ledger entry; CodexBar switches to cb_b (parking A's samples!)
        append_ledger(t_sw, uid_a, uid_b, source="switcher", ledger_path=ledger)
        qp.use_account(ag.P, con, cb_b)
        con.executemany(
            "INSERT INTO samples(acc,win,ts,pct,resets_at,source) VALUES(?,?,?,?,?,?)",
            [("antigravity", "5h", t_b1, 3.0, t_b1 + 18000, "live"),
             ("antigravity", "7d", t_b1, 4.0, t_b1 + 604800, "live")],
        )
        accts_b_active = [
            {"uuid": uid_a, "savedId": "1", "name": "Alpha", "short": "Alpha", "planName": "Google AI Ultra 5x", "active": False, "sources": ["saved"]},
            {"uuid": uid_b, "savedId": "2", "name": "Beta", "short": "Beta", "planName": "Google AI Ultra 20x", "active": True, "sources": ["saved", "live"]},
        ]
        b2, _, tl2, _ = blocks(con, now, [ev(t_a1, 50.0), ev(t_b1, 15.0)], {}, True,
                               accounts_list=accts_b_active, ledger_path=ledger, live_path=live_jsonl, legacy_log="")
        by2 = {b["uuid"]: b for b in b2}
        say(by2[uid_a]["usd30d"] == 50.0 and by2[uid_b]["usd30d"] == 15.0,
            f"after A->B switch: A keeps $50 (got {by2[uid_a]['usd30d']}), B gets only $15 (got {by2[uid_b]['usd30d']})")
        say(by2[uid_a]["windows"].get("7d", {}).get("pct") == 25.0,
            f"after A->B switch: parked A keeps its 7d=25% reading (got {by2[uid_a]['windows'].get('7d')})")
        say(by2[uid_b]["windows"].get("7d", {}).get("pct") == 4.0,
            f"after A->B switch: active B gets its own 7d=4% reading (got {by2[uid_b]['windows'].get('7d')})")
        say(len(tl2) == 2 and "@" not in json.dumps(b2), "timeline has 2 accounts and zero raw emails")

        # Phase 3: Switch back B -> A
        append_ledger(now + 60, uid_b, uid_a, source="switcher", ledger_path=ledger)
        qp.use_account(ag.P, con, cb_a)
        b3, _, _, _ = blocks(con, now + 120, [ev(t_a1, 50.0), ev(t_b1, 15.0), ev(now + 90, 20.0)], {}, True,
                             accounts_list=accts_a_active, ledger_path=ledger, live_path=live_jsonl, legacy_log="")
        by3 = {b["uuid"]: b for b in b3}
        say(by3[uid_a]["usd30d"] == 70.0 and by3[uid_b]["usd30d"] == 15.0,
            f"after B->A switch: A=$70 (got {by3[uid_a]['usd30d']}), B keeps $15 (got {by3[uid_b]['usd30d']})")
        say(by3[uid_b]["windows"].get("7d", {}).get("pct") == 4.0,
            "after B->A switch: parked B keeps its 7d=4% reading")

        # Phase 4: Deterministic cbHash binds a newly switched account IMMEDIATELY (<30s), even before
        # CodexBar's history/antigravity.json rotates `preferredAccountKey`.
        con2 = sqlite3.connect(":memory:")
        con2.executescript(core.SCHEMA)
        ledger2 = os.path.join(tmp, "switches2.jsonl")
        live2 = os.path.join(tmp, "live2.jsonl")
        cb_key_a2 = hashlib.sha256(b"antigravity:email:alpha@example.com").hexdigest()
        cb_key_b2 = hashlib.sha256(b"antigravity:email:beta@example.com").hexdigest()
        qp.use_account(ag.P, con2, cb_key_a2)
        con2.executemany(
            "INSERT INTO samples(acc,win,ts,pct,resets_at,source) VALUES(?,?,?,?,?,?)",
            [("antigravity", "5h", t_a1, 35.86, t_a1 + 18000, "live"),
             ("antigravity", "7d", t_a1, 31.75, t_a1 + 500000, "live")],
        )
        accts_det_a = [
            {"uuid": uid_a, "savedId": "1", "name": "Alpha", "short": "Alpha", "planName": "Google AI Ultra 5x",
             "cbHash": cb_account_hash("alpha@example.com"), "active": True, "sources": ["saved", "live"]},
            {"uuid": uid_b, "savedId": "2", "name": "Beta", "short": "Beta", "planName": "Google AI Ultra 20x",
             "cbHash": cb_account_hash("beta@example.com"), "active": False, "sources": ["saved"]},
        ]
        blocks(con2, t_a1 + 10, [], {}, True,
               accounts_list=accts_det_a, ledger_path=ledger2, live_path=live2, legacy_log="")
        append_ledger(now - 10, uid_a, uid_b, source="switcher", ledger_path=ledger2)
        with open(live2, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({"ts": now - 2, "source": "codexbar-live",
                                 "windows": {"5h": {"pct": 0.0, "resetsAt": now + 18000},
                                             "7d": {"pct": 0.0, "resetsAt": now + 604800}},
                                 "account": cb_key_b2}) + "\n")
        accts_det_b = [
            {**accts_det_a[0], "active": False, "sources": ["saved"]},
            {**accts_det_a[1], "active": True, "sources": ["saved", "live"]},
        ]
        b4, _, _, _ = blocks(con2, now, [], {}, True,
                             accounts_list=accts_det_b, ledger_path=ledger2, live_path=live2, legacy_log="")
        by4 = {b["uuid"]: b for b in b4}
        say(by4[uid_a]["windows"].get("5h", {}).get("pct") == 35.86 and by4[uid_a]["windows"].get("7d", {}).get("pct") == 31.75,
            "deterministic switch: parked A keeps 35.86% / 31.75%")
        say(by4[uid_b]["windows"].get("5h", {}).get("pct") == 0.0 and by4[uid_b]["windows"].get("7d", {}).get("pct") == 0.0,
            "deterministic switch: active B gets immediate live reading within 10s without waiting for history rotation")

    print("ALL OK" if ok else "SOME CHECKS FAILED")
    return ok


if __name__ == "__main__":
    if "--check" in sys.argv:
        sys.exit(0 if check() else 1)
    accts = discover()
    print(f"Discovered {len(accts)} Antigravity account(s):")
    for a in accts:
        print(" ", "*" if a["active"] else " ", a["name"], a["uuid"], f"plan={a['planName']}", f"sources={a['sources']}")
