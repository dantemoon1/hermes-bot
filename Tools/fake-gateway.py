#!/usr/bin/env python3
"""A pretend Hermes gateway with made-up bots and chats, for running the app without a real one.

    python3 Tools/fake-gateway.py            # listens on 127.0.0.1:9119, token "demo"
    python3 Tools/fake-gateway.py 9120 queue # another port; a message to a busy bot waits its turn
    python3 Tools/fake-gateway.py 9120 steers # the answer under way takes such a message in, as one turn
    HERMIE_WALLET=1 python3 Tools/fake-gateway.py 9120 authority # requires cryptography, fictional data only
                                                 # "Add a card", "Add an address", "Order the book"
    python3 Tools/fake-gateway.py 9120 authority # chats go through the session authority
    python3 Tools/fake-gateway.py 9120 no-rewind # no undo and no reactions, as an older gateway
    python3 Tools/fake-gateway.py 9219 cards     # native reply examples in Hermie, optional example number 1-17
    python3 Tools/fake-gateway.py 9199 devices   # fictional phone sources, -HermieConnectionsFixture YES
    python3 Tools/fake-gateway.py 9120 starters  # just the main bot, with Space creation
    python3 Tools/fake-gateway.py 9120 unsaved   # a description or soul is answered as not saved
    python3 Tools/fake-gateway.py 9149 long      # the main bot's chat holds 500 mixed messages, and
                                                 # "long" in a message gets a long reply streamed fast
    python3 Tools/fake-gateway.py 9149 long card # the same, with an email card far up the chat (row 82)
    python3 Tools/fake-gateway.py 9149 notice    # the main bot's chat ends with Hermes's notice of a  
                                                 # background job, stored as the person's message
    python3 Tools/fake-gateway.py 9149 groups    # with group chats: two to start with ("groups-empty": none;
                                                 # "groups-no-driver": they can be read but not spoken in;
                                                 # "groups-pages": their log comes one entry a page;
                                                 # "groups-unheard": nothing says when a group moves;
                                                 # "groups-more": a third group with a lead, files and a pause)
    python3 Tools/fake-gateway.py 9149 no-revisions # an older gateway: no revisions of an app's notes and no id
                                                 # of its own ("groups-no-revisions": with group chats too;
                                                 # "groups-not-kept", "groups-no-edits": it keeps no notes)
    python3 Tools/fake-gateway.py 9197 teamwork # Goals, handoffs and a shared Space
    python3 Tools/fake-gateway.py 9188 spaces   # saved interactive panels, unread results and editable routines
    python3 Tools/fake-gateway.py 9149 botmessage # the main bot's chat holds messages from other bots near its
                                                 # end, stored as the person's (message_agent)
    python3 Tools/fake-gateway.py 9174 push      # says it has the notifications plugin already ("push-hot": taken up
                                                 # with no restart once installed; "push-none": takes no plugins;
                                                 # "push-refused": will not install it; "push-lost": never comes
                                                 # back from its restart; "push-stuck": the restart fails with
                                                 # all else still answering; "push-foreground": one that never
                                                 # says it is over; "push-no-relay": has the plugin, with no
                                                 # relay to send to; "push-bare": the same, once installed;
                                                 # "push-old", "push-old-hot", "push-old-refused",
                                                 # "push-old-lost", "push-old-unproven",
                                                 # "push-old-unloaded", "push-old-dropped", "push-old-live",
                                                 # "push-old-installed", "push-old-unchanged", "push-ancient",
                                                 # "push-ancient-hot", "push-ancient-mute", "push-ancient-nohub", "push-newer", "push-newer-off", "push-newer-later",
                                                 # "push-newer-hidden", "push-unversioned": see PUSH_FIRST;
                                                 # in any other mode it is put there by the app and Hermes is
                                                 # gone for two seconds as it restarts)
    python3 Tools/fake-gateway.py 9181 groups-work  # "forecast" in a chat, "together" in a group for long progress
    python3 Tools/fake-gateway.py 9195 browser-live # live browser watch & takeover fixture (session authority)
    (in any mode, a message saying "ask me approve", "ask me clarify secret", … gets questions: see REQUESTS)
    HERMES_URL=127.0.0.1:9119 HERMES_TOKEN=demo swift run HermesBot

It answers only what the app asks for: the bot list, making, renaming and deleting a bot, its
description and soul, how full its open chat is, its
routines, its model and reasoning level (Orbit Max asks to be agreed to; the Reading List's
reasoning is fixed by an administrator; mode "no-models" offers neither, and "unscoped" reads and
writes reasoning for the main bot whichever is named, as Hermes before 0.21.6), starting its chat, opening
a chat, sending and stopping over the socket, slash commands (made-up readouts, /undo and /retry
rewinding the chat, /btw answered on the side, /yolo; mode "no-commands" lists none, "commands-fail" fails to), and stored
chat messages over HTTP. A message gets a canned reply, typed out slowly
enough to watch; a message containing "slow" takes long enough to stop, and one containing
"quick" skips the pauses. "late" makes it slow to say it has the message, and "dawdle" slow to
begin on one that waited its turn. "then a page" has a
page in the chat talk to the bot after the answer (a hidden turn). Undo, Retry's cut and
reactions are kept as the real gateway keeps them. A message sent while
a bot is answering turns the answer to it, as the real gateway does by default, and every app with
the chat open sees every answer. Nothing here is real
data; keep it that way, since screenshots of it get shared.
"""
import base64, hashlib, json, os, re, socketserver, struct, sys, threading, time, uuid
from pathlib import Path
from urllib.parse import urlparse, parse_qs, unquote

TOKEN = "demo"
NOW = time.time()
STALE_RESUME = set()  # chats whose next opening hands back an approval already answered, after its turn's end
STILL_ASKED = set()   # chats whose every opening holds that approval: it is still asked
RESUMES = {}          # chat id -> how many times it was opened
FAIL_RESUMES = {}     # chat id -> openings still to refuse after the late one; the first says another turn ended
OPEN = {}       # chat id -> the sockets that have it open; a bot's answer goes to all of them
BUSY = {}       # chat id -> a lock held while the bot answers, so a second message waits its turn
STOPS = {}      # chat id -> set to stop the answer under way
INTERRUPTS = 0  # how many times a bot was told to stop, for tests to read from /api/status
TAKEN = {}      # chat id -> messages taken and not yet finished with
DROPS = {}      # chat id -> goes up with each stop; a message that was waiting then is dropped
REDIRECT_TO = 0
VERSION = "0.23.4"  # as /api/status says it; mode "old-hermes" says one from before 0.21.6
BUSY_MODE = "interrupt"  # or "queue": what a message sent to a busy bot does, as display.busy_input_mode
TURNING = threading.Lock()  # held to change TURNED, which a stop and an answer both do
TURNED = {}     # chat id -> messages sent mid-answer that the answer under way should turn to
REDRAWN = 0     # how many times the script beside the water chart was written again
LATE = {}       # chat id -> pictures whose upload lost its connection, queued after the next count there
ROW_IDS = iter(range(1000, 1 << 30))  # a new row's id; as in the real store, one taken back is never reused
REWOUND = set()  # chats cut since their last message; "refuse a retry" is refused once asked again after a cut
REVISION = {}   # "authority" mode: chat id -> its revision, which moves whenever its transcript does
REFRESHES = []  # "bot chat" for each chat told to build its instructions afresh, for tests to read from /api/status
USAGE = {}      # chat id -> [model calls, tokens] since the chat was opened here
ORDER = []      # "refresh" and "submit" as each happens, for tests to read from /api/status
PROVIDER_CONNECTED = False  # providerless modes answer as connected once one is connected
OAUTH_SESSIONS = {}  # session id -> its flow, provider, polls and final state
OAUTH_ENDED = []     # sessions cancelled, for tests
MODEL_OPTIONS_READS = 0
PROFILES_CONFIGURED = 0
REFUSE_META = 0      # saves of our notes still to be refused, set by /api/refuse-next-meta
NOTES = threading.Lock()  # held to read or change any bot's ui_meta and its revisions
REVISIONS = {}       # bot -> app's key -> how many times it was written (_ui_meta_revisions)
OVERTAKE = {}        # bot -> saves of its notes that another device gets in just ahead of, set by /api/overtake
HIDDEN_GROUPS = set()  # rooms left out of groups.list, as ones another sign-in owns are; set by /api/hide-group, and put back with show=1
REFUSE_ENDED = 0     # asks which rooms have ended still to be failed, set by /api/refuse-ended
HIDDEN_BOTS = set()  # profiles left out of profiles.list, as ones it cannot read just now; set by /api/hide-bot
OVERTAKEN = 0        # saves refused for their revision, for tests to read from /api/status
INSTALL_ID = uuid.uuid4().hex  # hermes_cli/install_identity.py: one for each install, kept; here, for each run
SAVED_KEY_PROVIDERS = []  # slugs model.save_key was called with, never the keys
SETTINGS_WRITE_RELEASE = threading.Event()
MODEL_OPTIONS_HOLD_ENABLED = threading.Event()
MODEL_OPTIONS_RELEASE = threading.Event()


BROWSER_WATCH_LOCK = threading.Lock()
BROWSER_WATCH_STATE = {
    "viewer": None,
    "controlling": False,
    "epoch": 0,
    "seq": 1,
    "origin": "https://northstar.example",
    "title": "Northstar Flights",
    "private": False,
}
# Minimal valid baseline 1x1 JPEG (renders cleanly in UIImage/NSImage with zero external deps).
_SAMPLE_BROWSER_JPEG_B64 = (
    "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////"
    "wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="
)


def _default_browser_config():
    return {
        "browser": {
            "inactivity_timeout": 120,
            "command_timeout": 30,
            "headed": False,
            "use_real_profile": False,
            "user_data_dir": "",
            "engine": "auto",
            "cdp_url": "",
            "cloud_provider": "",
        },
        "bot_desktop": {
            "geometry": "1440x900",
            "auto_start": False,
            "placement": "auto",
        },
    }


BROWSER_SETTINGS = {
    "configs": {
        "default": _default_browser_config(),
        "garden": _default_browser_config(),
        "books": _default_browser_config(),
        "trips": _default_browser_config(),
    },
    "desktop": {
        "profile": "default",
        "supported": False,
        "installed": False,
        "missing": [],
        "running": False,
        "display": None,
        "geometry": "1440x900",
        "install_command": None,
        "browser": "/opt/hermes/tools/chromium/chrome",
        "blocker": None,
        "placement": "gateway",
        "memory_available_mb": 6400,
        "memory_limit_mb": 8192,
    },
    "real_browser_profile": True,
    "real_browser_profile_blocker": None,
    "can_update_hermes": True,
    "config_unset": ["personalities"],
    "config_file_tooling": True,
}


def seed_browser_settings():
    d = BROWSER_SETTINGS["desktop"]
    if BUSY_MODE in ("browser-linux-ready", "browser-paired-mac"):
        BROWSER_SETTINGS["real_browser_profile"] = False
        BROWSER_SETTINGS["real_browser_profile_blocker"] = "no_default_browser"
        if BUSY_MODE == "browser-paired-mac":
            d.update(supported=True, installed=True, running=True, display=":20", install_command=None)
            BROWSER_SETTINGS["configs"]["default"]["browser"]["headed"] = True
            BROWSER_SETTINGS["configs"]["default"]["bot_desktop"]["auto_start"] = True
        else:
            d.update(supported=True, installed=True, running=False, display=None, install_command=None)
    elif BUSY_MODE in ("browser-linux-install", "browser-linux-install-fail", "browser-linux-install-drop"):
        BROWSER_SETTINGS["real_browser_profile"] = False
        BROWSER_SETTINGS["real_browser_profile_blocker"] = "no_default_browser"
        BROWSER_SETTINGS["can_update_hermes"] = True
        d.update(
            supported=True,
            installed=False,
            missing=["Xvnc", "xfwm4"],
            running=False,
            display=None,
            install_command="sudo apt-get install -y --no-install-recommends tigervnc-standalone-server xfce4-panel xfwm4",
        )
    elif BUSY_MODE in ("browser-docker", "browser-docker-nosudo"):
        BROWSER_SETTINGS["real_browser_profile"] = False
        BROWSER_SETTINGS["real_browser_profile_blocker"] = "no_default_browser"
        BROWSER_SETTINGS["can_update_hermes"] = False
        d.update(
            supported=True,
            installed=False,
            missing=["Xvnc", "xfwm4"],
            running=False,
            display=None,
            install_command="sudo apt-get install -y --no-install-recommends tigervnc-standalone-server xfce4-panel xfwm4",
        )
    elif BUSY_MODE == "browser-sandbox-missing":
        # Upstream reports installed=True for terminal sandboxes even when the image lacks Xvnc.
        BROWSER_SETTINGS["real_browser_profile"] = False
        BROWSER_SETTINGS["real_browser_profile_blocker"] = "no_default_browser"
        d.update(
            supported=True,
            installed=True,
            missing=["Xvnc"],
            running=False,
            display=None,
            placement="terminal:docker",
            blocker="This sandbox image lacks the desktop stack. Use nousresearch/hermes-sandbox:desktop.",
        )
    elif BUSY_MODE == "browser-mac":
        BROWSER_SETTINGS["real_browser_profile"] = True
        BROWSER_SETTINGS["real_browser_profile_blocker"] = None
        d.update(supported=False, installed=False, running=False)
    elif BUSY_MODE == "browser-mac-safari":
        BROWSER_SETTINGS["real_browser_profile"] = False
        BROWSER_SETTINGS["real_browser_profile_blocker"] = "no_default_browser"
        d.update(supported=False, installed=False, running=False)


def browser_status_fields():
    fields = {
        "can_update_hermes": BROWSER_SETTINGS["can_update_hermes"],
        "config_unset": BROWSER_SETTINGS["config_unset"],
        "config_file_tooling": BROWSER_SETTINGS["config_file_tooling"],
        "real_browser_profile": BROWSER_SETTINGS["real_browser_profile"],
        "profiles": sorted(BROWSER_SETTINGS["configs"].keys()),
    }
    if BROWSER_SETTINGS["real_browser_profile_blocker"]:
        fields["real_browser_profile_blocker"] = BROWSER_SETTINGS["real_browser_profile_blocker"]
    return fields


_MAC_BROWSER_HUB_LOCK = threading.Lock()
_MAC_BROWSER_HUB = None


def _get_mac_browser_hub():
    global _MAC_BROWSER_HUB
    with _MAC_BROWSER_HUB_LOCK:
        if _MAC_BROWSER_HUB is None:
            import tempfile as _tf
            repo_root = Path(__file__).resolve().parent.parent
            if str(repo_root) not in sys.path:
                sys.path.insert(0, str(repo_root))
            from Device.plugin import mac_browser as mb
            tmp_dir = Path(_tf.mkdtemp(prefix="hermie-fake-gw-mac-browser-"))
            _MAC_BROWSER_HUB = mb.MacBrowserHub(tmp_dir)
        return _MAC_BROWSER_HUB


def mac_browser_fixture_rpc(params):
    hub = _get_mac_browser_hub()
    from Device.plugin import mac_browser as mb
    action = params.get("action")
    result = mb.handle_mac_browser_rpc(hub, params)
    # For UI screenshots when no live Mac relay has connected yet, present a realistic awake
    # paired Mac so Settings → Browser shows the full Paired Mac row & active subtitle.
    if action in ("status", "set_enabled") and result.get("ok") and not result.get("macs"):
        enabled = bool(result.get("enabled"))
        result["macs"] = [{
            "id": "fixture-macbook-1",
            "name": "Alex’s MacBook Air",
            "mode": "dedicated",
            "browser_name": "Google Chrome",
            "running": enabled,
            "available": True,
            "last_error": "",
        }]
        result["active"] = enabled
        result["active_mac"] = "Alex’s MacBook Air" if enabled else None
        result["active_mode"] = "dedicated" if enabled else None
        result["active_running"] = enabled
    return result


def mac_browser_e2e_probe(body):
    """Run a real CDP round-trip through `MacBrowserHub`'s loopback tunnel into the connected Swift Mac relay."""
    try:
        return _mac_browser_e2e_probe_inner(body)
    except Exception as exc:
        import traceback
        return 500, {"ok": False, "error": repr(exc), "trace": traceback.format_exc()}


def _mac_browser_e2e_probe_inner(body):
    hub = _get_mac_browser_hub()
    from Device.plugin import mac_browser as mb
    from Device.tests.test_mac_browser import _TestWSClient
    data = body if isinstance(body, dict) else (json.loads(body.decode("utf-8")) if body else {})
    profile_key = str(data.get("profile_key") or "e2e_bot")
    route = hub.ensure_ready_tunnel(profile_key=profile_key, timeout=20.0)
    if route is None:
        return 503, {"ok": False, "error": "no_ready_route", "status": hub.status()}
    client = _TestWSClient(route.url)
    try:
        client.send_text(json.dumps({"id": 1, "method": "Browser.getVersion", "params": {}}))
        ver = None
        for _ in range(10):
            msg = json.loads(client.recv_text())
            if msg.get("id") == 1:
                ver = msg.get("result", {})
                break
        client.send_text(json.dumps({"id": 2, "method": "Target.createTarget", "params": {"url": "file:///etc/hosts"}}))
        blocked = None
        for _ in range(10):
            msg = json.loads(client.recv_text())
            if msg.get("id") == 2:
                blocked = msg
                break
        client.send_text(json.dumps({"id": 3, "method": "Target.createTarget", "params": {"url": "about:blank"}}))
        created = None
        for _ in range(10):
            msg = json.loads(client.recv_text())
            if msg.get("id") == 3:
                created = msg
                break
        return 200, {
            "ok": True,
            "route_url": route.url,
            "slot_instance_id": route.slot_instance_id,
            "user_agent": (ver or {}).get("userAgent", ""),
            "blocked_file_error": (blocked or {}).get("error", {}).get("message", ""),
            "created_target_id": (created or {}).get("result", {}).get("targetId", ""),
            "confirmed_dead_before_stop": mb.is_confirmed_dead_tunnel_url(route.url),
        }
    finally:
        client.close()


def mac_browser_e2e_status(body):
    hub = _get_mac_browser_hub()
    from Device.plugin import mac_browser as mb
    data = body if isinstance(body, dict) else (json.loads(body.decode("utf-8")) if body else {})
    url = str(data.get("route_url") or "")
    return 200, {
        "ok": True,
        "status": hub.status(),
        "is_active": mb.is_active_tunnel_url(url) if url else False,
        "is_confirmed_dead": mb.is_confirmed_dead_tunnel_url(url) if url else False,
    }


def browser_watch_rpc(params):
    action = params.get("action")
    viewer = str(params.get("viewer") or "")
    profile = str(params.get("profile") or "")
    session_id = str(params.get("session_id") or "").removeprefix("live-")
    if not viewer or profile != "default":
        return {"ok": False, "error": "invalid"}
    # Scope to the main bot's conversation so unrelated chats stay idle, matching real browser_view.py.
    if session_id != "chat-main":
        if action in ("status", "frame"):
            out = {"ok": True, "state": "idle", "origin": "", "title": "", "can_take_control": False,
                   "controlling": False, "epoch": 0, "width": 0, "height": 0}
            if action == "frame":
                out.update(frame_id=None, jpeg_b64=None, captured_at=None)
            return out
        return {"ok": False, "error": "idle", "state": "idle"}
    with BROWSER_WATCH_LOCK:
        st = BROWSER_WATCH_STATE
        other_controls = st["controlling"] and st["viewer"] is not None and st["viewer"] != viewer
        if action == "status":
            if other_controls:
                state = "busy"
            elif st["private"]:
                state = "private"
            elif st["controlling"] and st["viewer"] == viewer:
                state = "taking"
            else:
                state = "watching"
            return {
                "ok": True, "state": state, "origin": st["origin"], "title": st["title"],
                "can_take_control": not st["private"],
                "controlling": st["controlling"] and st["viewer"] == viewer,
                "epoch": st["epoch"], "width": 1000, "height": 750,
            }
        if action == "frame":
            if other_controls:
                return {"ok": False, "error": "busy", "state": "busy", "controlling": False}
            if st["private"]:
                return {
                    "ok": True, "state": "private", "origin": st["origin"], "title": st["title"],
                    "can_take_control": False, "controlling": False, "epoch": st["epoch"],
                    "frame_id": None, "jpeg_b64": None, "width": 1000, "height": 750,
                }
            fid = f"f-{st['seq']}"
            changed = params.get("last") != fid
            if not changed:
                wait_s = min(float(params.get("wait_ms", 1000)) / 1000.0, 0.5)
                BROWSER_WATCH_LOCK.release()
                try:
                    time.sleep(max(0.05, wait_s))
                finally:
                    BROWSER_WATCH_LOCK.acquire()
                fid = f"f-{st['seq']}"
                changed = params.get("last") != fid
            return {
                "ok": True, "state": "taking" if (st["controlling"] and st["viewer"] == viewer) else "watching",
                "origin": st["origin"], "title": st["title"],
                "can_take_control": True, "controlling": st["controlling"] and st["viewer"] == viewer,
                "epoch": st["epoch"], "frame_id": fid,
                "jpeg_b64": _SAMPLE_BROWSER_JPEG_B64 if changed else None,
                "width": 1000, "height": 750, "captured_at": time.time(),
            }
        if action == "take":
            if st["private"]:
                return {"ok": False, "error": "private", "state": "private"}
            if other_controls and not params.get("force"):
                return {"ok": False, "error": "busy", "state": "busy"}
            st["viewer"] = viewer
            st["controlling"] = True
            st["epoch"] += 1
            st["seq"] += 1
            return {
                "ok": True, "state": "taking", "can_take_control": True, "controlling": True, "epoch": st["epoch"],
                "origin": st["origin"], "title": st["title"], "width": 1000, "height": 750,
            }
        if action in ("input", "back", "reload"):
            if not st["controlling"] or st["viewer"] != viewer:
                return {"ok": False, "error": "not_controlling"}
            if int(params.get("epoch", -1)) != st["epoch"]:
                return {"ok": False, "error": "stale_epoch"}
            st["seq"] += 1
            return {
                "ok": True, "state": "taking", "can_take_control": True, "controlling": True, "epoch": st["epoch"],
                "origin": st["origin"], "title": st["title"], "width": 1000, "height": 750,
            }
        if action == "hand_back":
            if not st["controlling"] or st["viewer"] != viewer:
                return {"ok": False, "error": "not_controlling"}
            if int(params.get("epoch", -1)) != st["epoch"]:
                return {"ok": False, "error": "stale_epoch"}
            st["controlling"] = False
            st["epoch"] += 1
            st["seq"] += 1
            return {
                "ok": True, "state": "watching", "can_take_control": True, "controlling": False, "epoch": st["epoch"],
                "origin": st["origin"], "title": st["title"], "width": 1000, "height": 750,
                "handed_back_at": time.time(), "card_live": False,
            }
        return {"ok": False, "error": "invalid"}


def unconfigured_provider_rows():
    """Providers Hermes can be given a key for, listed only when asked for unconfigured ones."""
    return [
        {"slug": "openrouter", "name": "OpenRouter", "authenticated": False, "auth_type": "api_key", "key_env": "OPENROUTER_API_KEY", "models": [], "docs_url": "https://openrouter.example/keys"},
        {"slug": "anthropic", "name": "Anthropic", "authenticated": False, "auth_type": "api_key", "key_env": "ANTHROPIC_API_KEY", "models": []},
        {"slug": "openai", "name": "OpenAI API", "authenticated": False, "auth_type": "api_key", "key_env": "OPENAI_API_KEY", "models": []},
        # Not an api-key sign-in: the app's list must pass over it.
        {"slug": "vertex", "name": "Vertex", "authenticated": False, "auth_type": "vertex", "key_env": "", "models": []},
    ]


def oauth_provider_row(provider):
    """The provider as model.options lists it once its browser sign-in has finished."""
    if provider == "nous":
        return {"slug": "nous", "name": "Nous Portal", "authenticated": True, "models": ["nous-hermes", "nous-small"], "featured_models": ["nous-hermes"]}
    return {"slug": "anthropic", "name": "Claude", "authenticated": True, "aliases": [provider], "models": ["claude-sonnet", "claude-haiku"], "featured_models": ["claude-sonnet"]}


def key_provider_row(slug):
    names = {"openrouter": "OpenRouter", "anthropic": "Anthropic", "openai": "OpenAI API", "northwind": "Northwind"}
    if slug == "northwind":
        models = ["orbit-max"] if "costly-key" in BUSY_MODE else ["orbit-pro", "orbit-mini"]
        return {"slug": slug, "name": names[slug], "authenticated": True,
                "models": models, "featured_models": [models[0]]}
    return {"slug": slug, "name": names.get(slug, slug), "authenticated": True,
            "models": [slug + "-chat", slug + "-fast"], "featured_models": [slug + "-chat"]}



COFFEE_HINTS = {
    "I prefer independent coffee shops": "FEWER_CHAINS",
    "I like coffee roasters": "ROASTER",
    "My favorite coffee shop is Starbucks": "FAVORITE Starbucks",
    "I like coffee": "NONE",
    "Forget my coffee preferences": "NONE",
}


def user_row(rows, text, hidden=False):
    """The person's message as it is stored: hidden when it was sent with display_kind
    "hidden" (as a page in a chat sends one) and waited or ran on its own. Like the real
    gateway, one steered into an answer under way is stored without it."""
    row = {"id": next(ROW_IDS), "role": "user", "content": text, "timestamp": time.time()}
    if hidden:
        row["display_kind"] = "hidden"
    return row


DEVICE_POLICY = {"version": 1, "provider": "northwind", "revision": "a" * 64}
DEVICE_AUDIENCE = {"version": 1, "server": "sample", "account": "alex", "provider": "northwind", "revision": 1}


def chat(*rows):
    out, stamp = [], NOW - 3 * 86400
    for index, (role, gap, content, tools) in enumerate(rows):
        stamp += gap
        # A message no one sees, as a page in the chat sends one.
        hidden = role == "hidden"
        row = {"id": index + 1, "role": "user" if hidden else role, "content": content, "timestamp": stamp}
        if hidden:
            row["display_kind"] = "hidden"
        if tools:
            row["tool_calls"] = [{"function": {"name": name, "arguments": "{}"}} for name in tools]
        out.append(row)
    return out


CHATS = {
    "chat-main": chat(
        ("user", 0, "morning. anything I should know about today?", None),
        ("assistant", 4, "", ["calendar", "weather"]),
        ("tool", 1, "…", None),
        ("assistant", 3, "Two things. Your **dentist** is at 3:30 PM, and it will rain from about 2, so leave ten minutes early.\n\nNothing else is on the calendar.", None),
        ("user", 86400, "can you move the bakery order to friday", None),
        ("assistant", 5, "", ["web_search", "browser", "email", "calendar", "notes"]),
        ("assistant", 9, "Done. The order is now for **Friday at 9 AM**. I replied on the same thread, so the confirmation is in your inbox under `Bakery order #2041`.", None),
        ("user", 86400 * 2 - 600, "thanks", None),
        ("assistant", 3, "Anytime.", None),
    ),
    "chat-trips": chat(
        ("user", 0, "plan lisbon for me, three days", None),
        ("assistant", 8, "## Lisbon, three days\n\nHere is a first pass. Tell me what to change.\n\n### Day one\n1. Arrive and drop bags at the **Alfama** flat\n2. Walk up to the castle\n   - go before 10, it gets busy\n   - tickets are cheaper online\n3. Dinner near the river\n\n### Worth knowing\n- Trams take cards, buses mostly do not\n- Sunday museums are free\n\n> The flat's host says the lift is out until Friday.\n\nTo see the booking again, run:\n\n```sh\ntrip show lisbon --nights 3\ntrip export lisbon --format ics > lisbon.ics\n```\n\n| Day | Plan | Cost |\n|---|---|---|\n| Fri | Castle, then a long walk along the river to Belem and lunch at the market | 15 |\n| Sat | Sintra | 32 |\n\n---\n\nWant me to book the Sintra train?", None),
    ),
    "chat-garden": chat(
        ("user", 0, "show me the bed layout", None),
        ("assistant", 6, "Here is the layout I drew.\n\nMEDIA:/demo/beds.png\n\nAnd the planting calendar to print: MEDIA:/demo/planting calendar.pdf.\n\nThe new drip line running: MEDIA:/demo/watering.mp4\n\nThe old sketch is gone: MEDIA:/demo/missing.png", None),
        ("user", 600, "how did each bed do last year?", None),
        ("assistant", 5, "Here is the water each bed took, week by week:\n\n::preview{file=\"/demo/charts/water.html\"}\n\nAnd what each bed gave.\n\n::preview{file=\"/demo/yield.html\"}\n\nBed C had the tomatoes.", None),
        ("hidden", 40, "Sort the beds by yield", None),
        ("assistant", 6, "", ["write_file"]),
        ("user", 3000, "when should I plant the tomatoes?", None),
        ("assistant", 6, "After your last frost, which for you is usually the second week of May. Start them indoors now.", None),
    ),
}


# The bot reacted to "thanks", as a bot given Hermes's reaction tool can.
CHATS["chat-main"][7]["display_metadata"] = {"reactions": [{"emoji": "👍", "author": "agent", "at": NOW}]}


# "long" mode: a chat of 500 messages, as a bot used daily for months has, to measure the app on.
LONG_TOPICS = ("the garden beds", "the Lisbon trip", "the bakery order", "the reading list", "the budget",
               "the kitchen shelves", "the bike repair", "the weekly shop", "the photo backup", "the move")


def long_reply(n, topic):
    """A made-up reply of a few kinds in turn: paragraphs, a list, code, a table, a page."""
    para = ("Here is where %s stands. The first part is done and the rest waits on one answer from you; "
            "nothing is urgent, but the sooner it is settled the less there is to redo later. ") % topic
    kind = n % 6
    if kind == 0:
        return (para * 3) + "\n\n" + ("I also looked at what changed since last week. " * 6) + "\n\nWant me to carry on?"
    if kind == 1:
        items = "\n".join("%d. Step %d for %s, with a **note** about timing and `a detail`" % (i, i, topic) for i in range(1, 7))
        return "## Plan for %s\n\n%s\n\n- one more thing\n  - nested under it\n  - and another\n\n%s" % (topic, items, para)
    if kind == 2:
        code = "\n".join("item_%d = plan(%r, step=%d)  # keeps the order" % (i, topic, i) for i in range(12))
        return "This should do it:\n\n```python\n%s\n```\n\n%s" % (code, para)
    if kind == 3:
        rows = "\n".join("| %s %d | %d | %s |" % (topic.split()[-1], i, i * 7, "ok" if i % 2 else "later") for i in range(1, 6))
        return "### Where things are\n\n| What | Cost | When |\n|---|---|---|\n%s\n\n> Prices are from last Tuesday.\n\n%s" % (rows, para)
    if kind == 4 and n % 60 == 4:
        return "Here is the chart again.\n\n::preview{file=\"/demo/yield.html\"}\n\n" + para
    return para + "\n\n" + "That is all for now."


def long_chat(count=500):
    rows, stamp = [], NOW - count * 1800
    for n in range(count // 2):
        topic = LONG_TOPICS[n % len(LONG_TOPICS)]
        stamp += 1700
        rows.append(("user", 0, "can you look at %s again (%d)" % (topic, n), None))
        rows.append(("assistant", 60, long_reply(n, topic), ["notes", "calendar"] if n % 5 == 0 else None))
    out, at = [], NOW - count * 1800
    for index, (role, gap, content, tools) in enumerate(rows):
        at += 1800 if role == "user" else gap
        row = {"id": index + 1, "role": role, "content": content, "timestamp": at}
        if tools:
            row["tool_calls"] = [{"function": {"name": name, "arguments": "{}"}} for name in tools]
        out.append(row)
    return out


LONG_CARD = ("Here is the note for the garden beds.\n\n::email{id=deep}\n| To | Subject | Message |\n|---|---|---|\n"
             "| sam@field.example | Garden beds | The beds are ready for planting. |")
LONG_REPLY = "\n\n".join(long_reply(n, LONG_TOPICS[n % len(LONG_TOPICS)]) for n in range(1, 25) if n % 6 != 4)


def is_persons(row):
    """A turn of the person's, as the gateway's own undo counts them: not a hidden turn."""
    return row["role"] == "user" and row.get("display_kind") in (None, "", "steer")


def cut(chat_id, row_id, empty_ok, deep_ok):
    """Takes the chat back to before the person's row `row_id`, as the gateway's rewind does.
    Returns an error to send, or None when it was done."""
    rows = CHATS[chat_id]
    at = next((i for i, row in enumerate(rows) if row["id"] == row_id and is_persons(row)), None)
    if at is None:
        return {"code": 4018, "message": "target turn not found"}
    if at == 0 and not empty_ok:
        return {"code": 4028, "message": "truncation would erase the entire session transcript"}
    # Enforced here, as the gateway's next release will: one turn only, unless asked.
    if sum(1 for row in rows[at:] if is_persons(row)) > 1 and not deep_ok:
        return {"code": 4033, "message": "truncation would archive later user turns"}
    del rows[at:]
    REWOUND.add(chat_id)
    REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
    changed(chat_id)
    return None


# Group chats (Hermes's hosted rooms), in the "groups" modes only: any other mode answers the
# group calls as a gateway without them does. A message in a group is answered by each of its
# bots in turn, or by those it names with an @; "ask me approve" has the first ask leave to run
# a command (with "lingers", one still listed a while after it was answered), "fail" has the
# first one's turn fail, and "slow" makes each take five seconds.
GROUPS = {}       # room id -> room
GROUP_LOGS = {}   # room id -> its events, oldest first
GROUP_WORK = {}   # room id -> {"working", "member_activity", "pending_actions", "run"}
GROUP_SAID = []   # what was asked of the group calls, for tests
GROUPS_LOCK = threading.RLock()
GROUP_SENDS = {}  # the app's own id of a message -> how often groups.send was asked with it, for tests to read from /api/status
GROUP_CONTEXT = {}  # room id -> its settings: purpose, notes, routing, lead_member_id
GROUP_FILES = {}    # attachment id -> {"meta": what a message names it by, "data": its bytes, "event_id": the message it went with}
GROUP_UPLOADS = {}  # the app's own id of an upload -> its attachment id, so one asked again is kept once
GROUP_REPLIES = {
    "default": "I can keep the list. Tell me when something changes.",
    "garden": "The beds need water on Thursday, whatever else is planned.",
    "trips": "@garden noted. I'll plan the drive for Friday morning, after the watering.",
    "books": "I'd bring the short one. It's a three-hour drive.",
}


def group_member(profile, title):
    handle = "hermes" if profile == "default" else profile
    return {"member_id": profile, "profile": profile, "handle": handle, "display_name": title, "target": {"kind": "local", "profile": profile}}


def group_event(room_id, kind, actor, payload, event_id=None):
    with GROUPS_LOCK:
        log, room = GROUP_LOGS.setdefault(room_id, []), GROUPS[room_id]
        event = {"room_id": room_id, "seq": len(log) + 1, "event_id": event_id or uuid.uuid4().hex, "kind": kind,
                 "actor": actor, "authority_epoch": 1, "payload": payload, "created_at": time.time()}
        log.append(event)
        room.update(latest_seq=event["seq"], updated_at=event["created_at"], revision=room["revision"] + 1)
    return event


def pretend_png(red, green, blue, side=96):
    """A small plain picture of one colour."""
    import struct
    import zlib

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    row = b"\x00" + bytes((red, green, blue)) * side
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(row * side)) + chunk(b"IEND", b"")


def group_file(name, mime, data, event_id=None):
    """Keeps a file for a group and gives what a message names it by."""
    kind = "image" if mime.startswith("image/") else "pdf" if mime == "application/pdf" else "file"
    meta = {"attachment_id": "att_" + uuid.uuid4().hex, "kind": kind, "name": name, "mime": mime, "size": len(data)}
    GROUP_FILES[meta["attachment_id"]] = {"meta": meta, "data": data, "event_id": event_id}
    return meta


def group_context(room_id):
    return GROUP_CONTEXT.get(room_id) or {"purpose": "", "notes": "", "routing": "everyone", "lead_member_id": ""}


def tell_all_groups_changed(room_id):
    if BUSY_MODE == "groups-unheard":
        return
    frame = {"jsonrpc": "2.0", "method": "event", "params": {"type": "groups.changed", "session_id": "", "payload": {"room_ids": [room_id]}}}
    for socket in list(SOCKETS):
        try:
            socket.send(frame)
        except OSError:
            SOCKETS.discard(socket)


def make_group(room_id, name, members):
    now = time.time()
    with GROUPS_LOCK:
        GROUPS[room_id] = {"room_id": room_id, "name": name, "members": members, "authority_gateway_id": "pretend-gateway",
                           "authority_epoch": 1, "revision": 1, "created_at": now, "updated_at": now, "latest_seq": 0}
        GROUP_LOGS[room_id] = []
        GROUP_WORK[room_id] = {"working": False, "member_activity": [], "pending_actions": [], "run": 0}
    return GROUPS[room_id]


def group_status(room_id):
    work = GROUP_WORK.get(room_id) or {}
    return {"running": True, "working": bool(work.get("working")), "blocked": bool(work.get("pending_actions")), "counts": {},
            "pending_actions": list(work.get("pending_actions", [])), "member_activity": list(work.get("member_activity", [])),
            "last_error": None, "max_rounds": 3, "max_continues": 5, "routing_modes": ["everyone", "lead", "auto"], "peer_routes": []}


def run_group(room_id, user_event):
    """The group's bots answer what was said, one after another."""
    room, work, text = GROUPS[room_id], GROUP_WORK[room_id], user_event["payload"]["text"]
    named = [m for m in room["members"] if re.search(r"(?<![\w@])@" + re.escape(m["handle"]) + r"\b", text)]
    members = named or list(room["members"])
    context = group_context(room_id)
    if not named and context["routing"] != "everyone" and "thread_id" in user_event["payload"] and not user_event.get("continued"):
        # A message that names no one in a group with a lead, or where Hermes picks: one bot
        # is given it, and a line in the log says who.
        lead = next((m for m in room["members"] if m["member_id"] == context["lead_member_id"]), None)
        given = next((m for m in room["members"] if m is not lead), room["members"][0])
        members = [given]
        coordinates = {"discussion_event_id": user_event["event_id"], "thread_id": user_event["payload"]["thread_id"]}
        if context["routing"] == "lead" and lead:
            group_event(room_id, "room.assignment", {"kind": "gateway", "id": "pretend-gateway"},
                        {**coordinates, "task_id": "route-" + str(user_event["seq"]), "lead_member_id": lead["member_id"], "member_ids": [given["member_id"]], "fallback": False})
        else:
            group_event(room_id, "room.routed", {"kind": "gateway", "id": "pretend-gateway"}, {**coordinates, "member_ids": [given["member_id"]], "everyone": False, "fallback": False})
    with GROUPS_LOCK:
        work["run"] += 1
        run = work["run"]
        work.update(working=True, pending_actions=[],
                    member_activity=[{"member_id": m["member_id"], "status": "queued", "thread_id": user_event["payload"]["thread_id"], "round_index": 0} for m in members])
    tell_all_groups_changed(room_id)
    gateway = {"kind": "gateway", "id": "pretend-gateway"}

    def stopped():
        return work["run"] != run or room.get("disbanded_at")

    def wait(seconds):
        until = time.time() + seconds
        while time.time() < until:
            if stopped():
                return False
            time.sleep(0.05)
        return not stopped()

    for index, member in enumerate(members):
        task = f"task-{user_event['seq']}-{member['member_id']}"
        coordinates = {"member_id": member["member_id"], "member_index": index, "round_index": 0, "thread_id": user_event["payload"]["thread_id"],
                       "task_id": task, "turn_id": task + "-turn", "discussion_event_id": user_event["event_id"]}
        with GROUPS_LOCK:
            if stopped():
                return
            for row in work["member_activity"]:
                if row["member_id"] == member["member_id"]:
                    row.update(status="running", started_at=time.time(), tool="terminal" if "ask me approve" in text else None)
        tell_all_groups_changed(room_id)
        if index == 0 and BUSY_MODE == "groups-work" and "together" in text.lower():
            with GROUPS_LOCK:
                for row, tool in zip(work["member_activity"], ["calendar", "weather"]):
                    row.update(status="running", tool=tool)
            tell_all_groups_changed(room_id)
            if not wait(25):
                return
        save_plan = BUSY_MODE == "groups-work" and "save the plan" in text.lower()
        if index == 0 and ("ask me approve" in text or save_plan):
            request = "approval-" + uuid.uuid4().hex[:8]
            with GROUPS_LOCK:
                work["pending_actions"] = [{"kind": "approval", "member_id": member["member_id"], "task_id": task, "execution_generation": 1,
                                            "request_id": request, "approval": (
                                                # A plugin's tool asks under a label that names no command: its description is what is asked.
                                                {"command": "<write_file> (…)", "description": "Write notes/plan.md in the garden folder", "request_id": request} if "label" in text or save_plan
                                                # Nothing to read: it can only be denied.
                                                else {"command": "", "description": "do something", "request_id": request} if "blind" in text
                                                else {"command": "rm -rf ~/garden/old-plans", "description": "delete the old plans", "request_id": request})}]
                # Hermes names the choices of every request; "deny only" offers no leave.
                if "lingers" in text:
                    work["pending_actions"][0]["approval"]["lingers"] = True
                work["pending_actions"][0]["approval"]["choices"] = ["deny"] if "deny only" in text else ["once", "deny"]
            tell_all_groups_changed(room_id)
            while work["pending_actions"]:
                if not wait(0.1):
                    return
            denied = work.pop("denied", False)
        else:
            denied = False
        if not wait(5 if "slow" in text else 0.5):
            return
        if index == 0 and ("fail" in text or denied):
            group_event(room_id, "turn.failed", gateway, {**coordinates, "seen_through_seq": user_event["seq"],
                        "error": "The command was not allowed." if denied else "The model did not answer."})
        else:
            words = {**coordinates, "text": GROUP_REPLIES.get(member["profile"], "Noted.")}
            said_id = uuid.uuid4().hex
            if index == 0 and "send a picture" in text:
                # The first bot hands over a picture and a file with what it says.
                words["attachments"] = [group_file("bed-layout.png", "image/png", pretend_png(92, 184, 122), said_id),
                                        group_file("watering-plan.pdf", "application/pdf", b"%PDF-1.4 pretend", said_id)]
            said = group_event(room_id, "message.member", {"kind": "member", "id": member["member_id"], "profile": member["profile"]}, words, said_id)
            group_event(room_id, "turn.settled", gateway, {**coordinates, "seen_through_seq": user_event["seq"], "passed": False, "message_event_id": said["event_id"]})
        with GROUPS_LOCK:
            work["member_activity"] = [row for row in work["member_activity"] if row["member_id"] != member["member_id"]]
        tell_all_groups_changed(room_id)
    with GROUPS_LOCK:
        if stopped():
            return
        work.update(working=False, member_activity=[])
    if "pause" in text:
        # The bots reached the cap on talking among themselves: it is the person's to continue.
        group_event(room_id, "room.activity", gateway, {"status": "bounded", "reason_code": "max_messages", "thread_id": user_event["payload"]["thread_id"],
                                                        "discussion_event_id": user_event["event_id"]})
    tell_all_groups_changed(room_id)


def linger_over(room_id, work, waiting):
    with GROUPS_LOCK:
        work["pending_actions"] = [a for a in work["pending_actions"] if a is not waiting]
    tell_all_groups_changed(room_id)


def seed_more_groups():
    """A group with everything a group's chat can hold: a lead, a routed message, files both
    ways and a discussion paused at its cap. For screenshots, in the "groups-more" mode."""
    members = [group_member("default", "Hermes"), group_member("garden", "Garden"), group_member("trips", "Trips")]
    make_group("room-yard", "Yard work", members)
    GROUP_CONTEXT["room-yard"] = {"purpose": "Keep the yard going through summer.", "notes": "Water before nine.", "routing": "lead", "lead_member_id": "garden"}
    user, gateway = {"kind": "user", "id": "desktop"}, {"kind": "gateway", "id": "pretend-gateway"}
    photo = group_file("yard.png", "image/png", pretend_png(98, 142, 86), "user:y1")
    checklist = group_file("weekend-checklist.pdf", "application/pdf", b"%PDF-1.4 pretend " * 400, "user:y1")
    asked = group_event("room-yard", "message.user", user, {"text": "Here is the yard and the checklist. Which beds need the drip line? Ask @trips about Friday.",
                                                            "thread_id": "y1", "attachments": [photo, checklist]}, "user:y1")
    coordinates = {"thread_id": "y1", "discussion_event_id": asked["event_id"]}
    group_event("room-yard", "room.assignment", gateway, {**coordinates, "task_id": "route-y1", "lead_member_id": "garden", "member_ids": ["trips"], "fallback": False})
    plan = group_file("watering-plan.pdf", "application/pdf", b"%PDF-1.4 pretend " * 900, "yard-garden")
    clip = group_file("drip-line.mp4", "video/mp4", PRETEND_VIDEO, "yard-garden")
    layout = group_file("bed-layout.png", "image/png", pretend_png(92, 184, 122), "yard-garden")
    for profile, event_id, text, files in (
            ("trips", "yard-trips", "We leave Friday at 8, so anything on a timer has to be set Thursday night.", []),
            ("garden", "yard-garden", "@trips noted. Bed C gets the morning drip timer; the plan is in the PDF.", [layout, plan, clip])):
        payload = {"member_id": profile, "member_index": 0, "round_index": 0, "task_id": "seed-" + event_id, "turn_id": "seed-" + event_id, **coordinates, "text": text}
        if files:
            payload["attachments"] = files
        group_event("room-yard", "message.member", {"kind": "member", "id": profile, "profile": profile}, payload, event_id)
    group_event("room-yard", "room.activity", gateway, {"status": "bounded", "reason_code": "max_messages", **coordinates})


def seed_groups():
    weekend = make_group("room-weekend", "Weekend plans", [group_member("default", "Hermes"), group_member("garden", "Garden"), group_member("trips", "Trips")])
    user = {"kind": "user", "id": "desktop"}
    asked = group_event("room-weekend", "message.user", user, {"text": "We're away Friday to Sunday. What has to happen before we go?", "thread_id": "t1"}, "user:t1")
    for profile in ("garden", "trips", "default"):
        group_event("room-weekend", "message.member", {"kind": "member", "id": profile, "profile": profile},
                    {"member_id": profile, "member_index": 0, "round_index": 0, "thread_id": "t1", "task_id": "seed-" + profile, "turn_id": "seed-" + profile,
                     "discussion_event_id": asked["event_id"], "text": GROUP_REPLIES[profile]})
    make_group("room-reading", "Book club", [group_member("books", "Reading List"), group_member("default", "Hermes")])
    if BUSY_MODE == "groups-more":
        seed_more_groups()
    for room_id in GROUPS:
        for offset, event in enumerate(GROUP_LOGS[room_id]):
            event["created_at"] = time.time() - 3600 + offset * 40


def group_call(self, frame, method, params):
    """One of the group calls, answered as Hermes's session authority answers them."""
    global REFUSE_ENDED
    def refuse(code, message):
        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": code, "message": message}})
    GROUP_SAID.append({"method": method, **{key: params.get(key) for key in ("room_id", "event_id", "name", "choice") if key in params}})
    if "profile" in params:
        return refuse(4001, "invalid_params")
    if method == "groups.capabilities":
        return self.result(frame, {"protocol_version": 2, "driver": BUSY_MODE != "groups-no-driver", "persistent_process": True, "authority_gateway_id": "pretend-gateway",
                                   "room_link": {"enabled": False, "reason": "endpoint_required"},
                                   "features": ["room_identity", "monotonic_log", "replayable_disband"],
                                   "methods": ["groups.capabilities", "groups.list", "groups.state", "groups.log", "groups.create", "groups.rename",
                                               "groups.context", "groups.disband", "groups.send", "groups.stop", "groups.approve",
                                               "groups.continue", "groups.attachment.upload", "groups.attachment.download"],
                                   "max_log_limit": 500, "seatable_profiles": sorted(row["name"] for row in BOTS)})
    if method == "groups.list":
        if params.get("include_disbanded") is True and REFUSE_ENDED > 0:
            REFUSE_ENDED -= 1
            return refuse(5000, "the rooms could not be read")
        rooms = [dict(room) for room in GROUPS.values() if room["room_id"] not in HIDDEN_GROUPS
                 and (params.get("include_disbanded") is True or not room.get("disbanded_at"))]
        return self.result(frame, {"rooms": rooms, "next_offset": None})
    if method == "groups.create":
        members, name = params.get("members") or [], (params.get("name") or "").strip()
        known = {row["name"] for row in BOTS}
        if params.get("room_id") in GROUPS:
            return self.result(frame, {"room": {**GROUPS[params["room_id"]], "idempotent": True}})
        if not name or not 2 <= len(members) <= 6 or any(m.get("profile") not in known for m in members) or len({m.get("profile") for m in members}) != len(members):
            return refuse(4001, "invalid_params")
        room = make_group(params["room_id"], name, members)
        tell_all_groups_changed(room["room_id"])
        return self.result(frame, {"room": dict(room)})
    room = GROUPS.get(params.get("room_id"))
    if room is None or room.get("disbanded_at"):
        return refuse(4114, "room not found")
    room_id = room["room_id"]
    if method == "groups.state":
        state = {"room": dict(room), "driver_status": group_status(room_id), "change_events": True, "context": group_context(room_id)}
        if BUSY_MODE == "groups-unheard":
            del state["change_events"]   # reached through a gateway that only passes groups on: no word when one moves
        return self.result(frame, state)
    if method == "groups.log":
        since, limit = int(params.get("since_seq") or 0), int(params.get("limit") or 100)
        if BUSY_MODE == "groups-pages":
            limit = 1   # as the real gateway's size budget cuts a page short of what was asked
        rest = [event for event in GROUP_LOGS[room_id] if event["seq"] > since]
        page = rest[:limit]
        return self.result(frame, {"events": page, "cursor": page[-1]["seq"] if page else since, "latest_seq": room["latest_seq"],
                                   "has_more": len(rest) > len(page), "authority": {"gateway_id": "pretend-gateway", "epoch": 1}})
    if method == "groups.send":
        GROUP_SENDS[str(params.get("event_id"))] = GROUP_SENDS.get(str(params.get("event_id")), 0) + 1
        if BUSY_MODE == "groups-no-driver":
            return self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "runtime_coordination_required",
                                                                              "data": {"reason": "runtime_coordination_required", "admitted": False}}})
        if "not taken" in str((params.get("payload") or {}).get("text")):
            # Refused outright, and the gateway says nothing of it was taken in.
            return self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "invalid_params",
                                                                              "data": {"reason": "invalid_params", "admitted": False}}})
        event_id = "user:" + hashlib.sha256(str(params.get("event_id")).encode()).hexdigest()
        again = next((event for event in GROUP_LOGS[room_id] if event["event_id"] == event_id), None)
        if again:
            return self.result(frame, {"event": {**again, "idempotent": True}, "client_event_id": params.get("event_id"), "accepted": True, "driver_started": True})
        payload = params.get("payload") or {}
        files = payload.get("attachments") or []
        if (set(payload) - {"text", "thread_id", "attachments"} or not payload.get("thread_id") or not (str(payload.get("text") or "").strip() or files)
                or len(files) > 8 or any(set(f) - {"attachment_id", "kind", "name", "size", "mime"} or f.get("attachment_id") not in GROUP_FILES for f in files)):
            return refuse(4001, "invalid_params")
        said = {"text": str(payload.get("text") or "").strip(), "thread_id": payload["thread_id"]}
        if files:
            said["attachments"] = [GROUP_FILES[f["attachment_id"]]["meta"] for f in files]
            for f in files:
                GROUP_FILES[f["attachment_id"]]["event_id"] = event_id
        event = group_event(room_id, "message.user", {"kind": "user", "id": "desktop"}, said, event_id)
        tell_all_groups_changed(room_id)
        threading.Thread(target=run_group, args=(room_id, event), daemon=True).start()
        if "forward lost" in payload["text"]:
            # As a gateway passing the message on to the group's owner answers when the owner's
            # answer is lost: an error that does not say whether it was taken in. It was.
            return self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5000, "message": "The Hermes gateway did not answer. Try again."}})
        if "lost receipt" in payload["text"]:
            # Said, and the connection goes before the answer does: the app cannot tell.
            try:
                self.connection.shutdown(2)
            except OSError:
                pass
            return
        return self.result(frame, {"event": event, "client_event_id": params.get("event_id"), "accepted": True, "driver_started": True})
    if method == "groups.context":
        # Who answers, with the purpose and notes: all of it at once, as Hermes takes it.
        routing, lead = params.get("routing", group_context(room_id)["routing"]), params.get("lead_member_id", group_context(room_id)["lead_member_id"])
        if (not isinstance(params.get("purpose"), str) or not isinstance(params.get("notes"), str) or routing not in ("everyone", "lead", "auto")
                or (routing == "lead" and lead not in [m["member_id"] for m in room["members"]])):
            return refuse(4001, "invalid_params")
        GROUP_CONTEXT[room_id] = {"purpose": params["purpose"], "notes": params["notes"], "routing": routing, "lead_member_id": lead if routing == "lead" else ""}
        event = group_event(room_id, "room.context_set", {"kind": "system", "id": "room-control"}, dict(GROUP_CONTEXT[room_id]), params.get("event_id"))
        tell_all_groups_changed(room_id)
        return self.result(frame, event)
    if method == "groups.continue":
        source = next((e for e in GROUP_LOGS[room_id] if e["event_id"] == params.get("discussion_event_id") and e["kind"] == "message.user"), None)
        paused = [e for e in GROUP_LOGS[room_id] if e["kind"] in ("room.activity", "room.continued") and e["payload"].get("discussion_event_id") == params.get("discussion_event_id")]
        if source is None or not paused or paused[-1]["kind"] != "room.activity":
            return refuse(4001, "This discussion is not paused.")
        event = group_event(room_id, "room.continued", {"kind": "gateway", "id": "pretend-gateway"},
                            {"discussion_event_id": source["event_id"], "thread_id": source["payload"]["thread_id"], "grant": 1})
        tell_all_groups_changed(room_id)
        # The bots go on, without stopping at the cap again.
        again = {**source, "continued": True, "payload": {**source["payload"], "text": source["payload"]["text"].replace("pause", "")}}
        threading.Thread(target=run_group, args=(room_id, again), daemon=True).start()
        return self.result(frame, {"continued": True, "event": event})
    if method == "groups.attachment.upload":
        import base64
        try:
            data = base64.b64decode(params.get("data_base64") or "", validate=True)
        except ValueError:
            return refuse(4001, "invalid_params")
        if not data or len(data) > 15_000_000 or not params.get("upload_id") or not params.get("name") or "refuse me" in str(params.get("name")):
            return refuse(4001, "invalid_params")
        if params["upload_id"] not in GROUP_UPLOADS:
            GROUP_UPLOADS[params["upload_id"]] = group_file(params["name"], params.get("mime") or "application/octet-stream", data)["attachment_id"]
        return self.result(frame, {**GROUP_FILES[GROUP_UPLOADS[params["upload_id"]]]["meta"], "upload_id": params["upload_id"]})
    if method == "groups.attachment.download":
        import base64
        kept = GROUP_FILES.get(params.get("attachment_id"))
        if kept is None or kept["event_id"] != params.get("event_id"):
            return refuse(4001, "permission_denied")
        return self.result(frame, {**kept["meta"], "data_base64": base64.b64encode(kept["data"]).decode()})
    if method == "groups.rename":
        name = (params.get("name") or "").strip()
        if not name or not params.get("event_id"):
            return refuse(4001, "invalid_params")
        room["name"] = name
        group_event(room_id, "room.renamed", {"kind": "user", "id": "desktop"}, {"name": name}, params["event_id"])
        tell_all_groups_changed(room_id)
        return self.result(frame, {"room": dict(room)})
    if method == "groups.disband":
        with GROUPS_LOCK:
            room["disbanded_at"] = time.time()
            GROUP_WORK[room_id].update(working=False, member_activity=[], pending_actions=[], run=GROUP_WORK[room_id]["run"] + 1)
        tell_all_groups_changed(room_id)
        return self.result(frame, {"tombstone": {"room_id": room_id, "disbanded_at": room["disbanded_at"], "idempotent": False}})
    if method == "groups.stop":
        with GROUPS_LOCK:
            work = GROUP_WORK[room_id]
            cancelled = len(work["member_activity"])
            work.update(working=False, member_activity=[], pending_actions=[], run=work["run"] + 1)
        if cancelled:
            group_event(room_id, "room.stop_requested", {"kind": "user", "id": "desktop"}, {"cancel_id": params.get("cancel_id") or ""})
        tell_all_groups_changed(room_id)
        return self.result(frame, {"cancelled": cancelled})
    if method == "groups.approve":
        work = GROUP_WORK[room_id]
        waiting = next((a for a in work["pending_actions"] if a["request_id"] == params.get("request_id") and a["member_id"] == params.get("member_id")), None)
        if waiting is None or params.get("choice") not in ("once", "deny"):
            return refuse(4001, "room approval is no longer pending")
        with GROUPS_LOCK:
            work["denied"] = params["choice"] == "deny"
            if waiting["approval"].get("lingers"):
                # Answered, and listed still until Hermes next looks at what its bots wait for.
                threading.Timer(1.5, linger_over, (room_id, work, waiting)).start()
            else:
                work["pending_actions"] = []
        tell_all_groups_changed(room_id)
        return self.result(frame, {"approved": True, "result": {}})
    return refuse(-32601, "unknown method")


def changed(chat_id):
    """The roster's view of a chat follows what it now holds."""
    rows = CHATS[chat_id]
    last = rows[-1] if rows else None
    for row in BOTS:
        if (row.get("canonical_session") or {}).get("id") == chat_id:
            row["canonical_session"].update(preview=(last["content"] if last else "")[:80], last_active=time.time(), message_count=len(rows))
    if chat_id in REGULAR_SESSIONS:
        REGULAR_SESSIONS[chat_id].update(preview=first_user_preview(rows), last_active=time.time(), message_count=len(rows))


def first_user_preview(rows):
    """A listed chat's preview as real Hermes gives it: the person's first message, not the last row."""
    for row in rows:
        if row.get("role") == "user" and row.get("display_kind") != "hidden":
            return (row.get("content") or "")[:80]
    return ""


def bot(name, title, chat_id, default=False, look=None):
    rows = CHATS.get(chat_id, [])
    last = rows[-1] if rows else None
    meta = {"hermes-bots": {"title": title}}
    if look:
        meta["hermes-bot"] = {"avatar": look}
    row = {"name": name, "is_default": default, "model": "orbit-mini", "provider": "northwind", "description": "", "display_name": "", "ui_meta": meta}
    if last:
        row["canonical_session"] = {"id": chat_id, "title": "Bot Chat", "preview": last["content"][:80], "last_active": last["timestamp"], "message_count": len(rows)}
    return row


def keeps_revisions():
    return "no-revisions" not in BUSY_MODE


def install_id():
    # As get_install_id() in the real one: left out where there is none.
    return {"install_id": INSTALL_ID} if keeps_revisions() else {}


def listing():
    """The answer to profiles.list, as it stands this moment."""
    with NOTES:
        rows = [dict(row, **({"ui_meta_revisions": REVISIONS.get(row["name"], {})} if keeps_revisions() else {})) for row in list(BOTS) if row["name"] not in HIDDEN_BOTS]
        return json.loads(json.dumps({"profiles": rows, **install_id()}))


def keep_notes(row, incoming, expected):
    """Writes ui_meta as the real gateway does (_configure_ui_meta in tui_gateway/methods_profiles.py):
    key by key, and only if every key still stands at the revision given. Answers `applied`."""
    global OVERTAKEN
    with NOTES:
        revisions = REVISIONS.setdefault(row["name"], {})
        if OVERTAKE.get(row["name"], 0) > 0:
            # Another device read these notes when this app did, and saves its change first.
            OVERTAKE[row["name"]] -= 1
            theirs = dict(row["ui_meta"].get("hermes-bot") or {})
            theirs["elsewhere"] = theirs.get("elsewhere", 0) + 1
            row["ui_meta"]["hermes-bot"] = theirs
            revisions["hermes-bot"] = revisions.get("hermes-bot", 0) + 1
        if len(json.dumps(incoming)) > 65536:
            return {"ui_meta": False}
        conflicts = {}
        if isinstance(expected, dict):
            for key in incoming:
                wanted, actual = expected.get(key), revisions.get(key, 0)
                if type(wanted) is not int or wanted != actual:
                    conflicts[key] = {"expected": wanted, "actual": actual}
        if conflicts:
            OVERTAKEN += 1
            return {"ui_meta": False, "ui_meta_conflicts": conflicts, "ui_meta_revisions": {key: revisions.get(key, 0) for key in incoming}}
        for key, value in incoming.items():
            if value is None:
                row["ui_meta"].pop(key, None)
            else:
                row["ui_meta"][key] = value
            revisions[key] = revisions.get(key, 0) + 1
        return {"ui_meta": True, "ui_meta_revisions": {key: revisions[key] for key in incoming}}


BOTS = [
    bot("default", "Hermes", "chat-main", default=True),
    bot("garden", "Garden", "chat-garden", look={"shape": "flower", "color": "green"}),
    bot("books", "Reading List", None, look={"shape": "tablet", "color": "violet"}),
    bot("trips", "Trips", "chat-trips", look={"shape": "wedge", "color": "orange"}),
]


def _reg_rows(last_active, *messages):
    stamp = last_active - max(0, len(messages) - 1) * 60
    rows = []
    for offset, (role, content) in enumerate(messages):
        rows.append({"id": next(ROW_IDS), "role": role, "content": content, "timestamp": stamp + offset * 60})
    return rows


_REG_SEED = [
    ("reg-pinned", True, False, False, False, "gui", "orbit-mini", "SQLite indexing notes", NOW - 300, [
        ("user", "how fast is fts5 on 50k sessions?"),
        ("assistant", "FTS5 prefix queries run in under 2 ms for 50k indexed transcripts."),
    ]),
    ("reg-today", False, False, True, False, "gui", "orbit-mini", "Release checklist", NOW - 120, [
        ("user", "what is left on the release checklist?"),
        ("assistant", "All notarization checks passed for the macOS build; only Sparkle appcast signing remains."),
    ]),
    ("reg-yesterday", False, False, False, False, "gui", "orbit-pro", "Docker compose debug", NOW - 86400, [
        ("user", "why did compose healthcheck fail?"),
        ("assistant", "The gateway container listens on 127.0.0.1 until --host 0.0.0.0 is set."),
    ]),
    ("reg-older", False, False, False, False, "gui", "orbit-mini", "Old migration script", NOW - 14 * 86400, [
        ("user", "verify legacy schema upgrade"),
        ("assistant", "Schema version 4 backfilled all session timestamps without errors."),
    ]),
    ("reg-cron", False, False, False, False, "cron", "orbit-mini", "Nightly report", NOW - 200, [
        ("user", "run nightly cron summary"),
        ("assistant", "Cron report sent."),
    ]),
    ("reg-telegram", False, False, False, False, "telegram", "orbit-mini", "Telegram bridge", NOW - 210, [
        ("user", "ping from telegram"),
        ("assistant", "Pong from bridge."),
    ]),
    ("reg-archived", False, True, False, False, "gui", "orbit-mini", "Archived cleanup", NOW - 220, [
        ("user", "archive old scratchpad"),
        ("assistant", "Archived."),
    ]),
    ("reg-hidden", False, False, False, True, "gui", "orbit-mini", "Bot Chat", NOW - 230, [
        ("user", "canonical hidden chat"),
        ("assistant", "Kept out of regular chats."),
    ]),
    ("reg-empty", False, False, False, False, "gui", "orbit-mini", "Empty draft leftover", NOW - 240, []),
]

REGULAR_SESSIONS = {}
for _sid, _pinned, _archived, _unread, _hidden, _source, _model, _title, _last_active, _msgs in _REG_SEED:
    _rows = _reg_rows(_last_active, *_msgs)
    CHATS[_sid] = _rows
    _preview = first_user_preview(_rows)
    REGULAR_SESSIONS[_sid] = {
        "id": _sid,
        "profile": "default",
        "title": _title,
        "preview": _preview,
        "started_at": _last_active - 180,
        "last_active": _last_active,
        "message_count": len(_rows),
        "model": _model,
        "source": _source,
        "pinned": _pinned,
        "archived": _archived,
        "unread": _unread,
        "hidden": _hidden,
    }


ROUTINES = {
    "default": [
        {"job_id": "r1", "name": "[bot:default] Morning brief", "schedule": "0 7 * * *", "enabled": True},
        {"job_id": "r2", "name": "Inbox sweep", "schedule": "every 30m", "enabled": True},
        {"job_id": "r3", "name": "Friday wrap-up", "schedule": "0 16 * * 5", "enabled": False},
    ],
    "garden": [{"job_id": "r4", "name": "Watering reminder", "schedule": "0 8 * * 1-5", "enabled": True}],
}


# Made-up providers and models for the model picker; none of these names is real.
PROVIDERS = [
    {"slug": "northwind", "name": "Northwind", "authenticated": True,
     "models": ["orbit-mini", "orbit-pro", "orbit-max", "orbit-lite"],
     "featured_models": ["orbit-pro", "orbit-mini"],
     "capabilities": {"orbit-mini": {"fast": True, "reasoning": True, "can_disable_reasoning": True},
                      "orbit-pro": {"fast": False, "reasoning": True, "can_disable_reasoning": True},
                      "orbit-max": {"fast": False, "reasoning": True, "can_disable_reasoning": False},
                      "orbit-lite": {"fast": True, "reasoning": False}}},
    {"slug": "lumen", "name": "Lumen", "authenticated": True,
     "models": ["lumen-6", "lumen-6-think", "lumen-4-small"],
     "featured_models": ["lumen-6"],
     # As for most providers, Hermes does not say whether lumen-6's thinking can be turned off.
     "capabilities": {"lumen-6": {"fast": False, "reasoning": True},
                      "lumen-6-think": {"fast": False, "reasoning": True, "can_disable_reasoning": False},
                      "lumen-4-small": {"fast": True, "reasoning": False}}},
    # Many models, as a router of other people's has.
    {"slug": "relay", "name": "Relay", "authenticated": True,
     "models": [f"{maker}/{family}-{n}" for maker in ("acme", "zephyr", "kite") for family in ("chat", "coder", "vision") for n in range(1, 21)],
     "unavailable_models": ["kite/vision-20"]},
    # Not signed in: never offered.
    {"slug": "nimbus", "name": "Nimbus", "authenticated": False, "models": ["nimbus-1"]},
]
# Picking this one asks the person to agree first, as Hermes does for a costly model.
COSTLY = ("northwind", "orbit-max")
REASONING = {}  # bot name -> its saved reasoning level, "medium" when never set
MANAGED = {"books"}  # an administrator has fixed these bots' reasoning
SESSION_MODELS = {}     # regular chat id -> (provider, model)
SESSION_REASONING = {}  # regular chat id -> reasoning level
PENDING_SUBMITS = {}    # prompts accepted before a socket drop, not yet visible in history
CREATED_BY_KEY = {}     # session.create's idempotency key -> the regular chat it made

# What each bot is for, and its soul, as Hermes keeps them beside the bot.
PERSONALITY = {
    "default": {"description": "Everyday help", "soul": "You are Hermes, a calm and practical assistant.\n\nKeep replies short. Say plainly when you are unsure."},
    "garden": {"description": "Beds, sowing and watering", "soul": "You look after a small garden.\n\nGive one clear next step rather than a list of options."},
    "trips": {"description": "", "soul": ""},
}
for _row in BOTS:
    _row["description"] = PERSONALITY.get(_row["name"], {}).get("description", "")


# The slash commands offered, as `commands.catalog` lists them (with others this app does not offer).
COMMANDS = [(name, "") for name in (
    "model", "reasoning", "fast", "personality", "retry", "undo", "compress", "btw", "stop", "status",
    "context", "usage", "insights", "goal", "learn", "refine", "skills", "plan", "approvals", "yolo",
    "new", "resume", "branch", "help")]
YOLO = {}       # chat id -> approvals turned off for it
STATUS_DOWN = False  # /api/status-down: the open status read fails until /api/status-up
EVICTED = {}    # "evicts" mode: chat id -> its open chat has been let go of once
APPROVALS = {}  # chat id -> the approval mode set with /approvals

SOCKETS = set()  # every app connected, for what is told to all of them


def tell_all_sessions_changed():
    """As the real gateway does when any chat changes: a bare notice to every connection."""
    frame = {"jsonrpc": "2.0", "method": "event", "params": {"type": "sessions.changed", "session_id": "", "payload": {}}}
    for socket in list(SOCKETS):
        try:
            socket.send(frame)
        except OSError:
            SOCKETS.discard(socket)


def speak_unasked(name):
    """A bot says something nobody asked for, as when a routine of its runs."""
    row = next((row for row in BOTS if row["name"] == name), None)
    if row is None:
        return
    chat_id = (row.get("canonical_session") or {}).get("id") or "chat-" + name
    rows = CHATS.setdefault(chat_id, [])
    said = "Your routine ran. Nothing needs you."
    rows.append({"id": next(ROW_IDS), "role": "assistant", "content": said, "timestamp": time.time()})
    row["canonical_session"] = {"id": chat_id, "title": "Bot Chat", "preview": said, "last_active": time.time(), "message_count": len(rows)}
    tell_all_sessions_changed()


# Questions a bot puts mid-answer, as the real gateway does with requests to the app (and,
# in "authority" mode, with approval.request / clarify.request events for leave and single
# questions). A message with "ask me" in it asks for those it names: "approve" (a command), "folder", "site",
# "clarify", "secret", "sudo", "stale" (leave asked for and then withdrawn), and "bridges"
# (every request the app should refuse at once), "ghost" (a question for a chat no app has
# opened), "connect" (a connection card, played through Hermes's own states, see
# connection_card). "short" makes the gateway wait 4 s, not 60.
# Requests go only to apps that said they answer them (client.capabilities), as on the real
# older route; the session authority sends them to every app with the chat open.
REQUESTS = {}       # id -> what was asked and, once answered, the answer
AUTO = {}           # ids of requests that belong to no chat -> their method
APPROVALS_HUNG = []  # "approvals-hang-once": whether the first reading of approvals.mode was left unanswered
ANSWERS = []        # what apps answered, for tests to read from /api/status; never a secret's value
LATE_READY = 0  # seconds the greeting waits after a connection opens
GENERATION = 7  # the execution generation every chat here is in
APPROVAL_MODES = {}  # bot -> its approvals.mode, as config.get / config.set see it
PRETEND_SECRET = "pretend-secret-123"  # what a test types: the answer is checked against it, never kept
QUESTION_WORDS = ("approve", "folder", "site", "clarify", "secret", "sudo", "stale", "bridges", "ghost", "connect", "vaultlogin", "vaultcode")
CONNECTIONS = {}  # op id -> a connection card: its chat, its rows, and what wakes the bot when it settles


def connection_resolves(row):
    """`contract.resolves`: connected or skipped, and a failed catalog row."""
    return row["state"] in ("connected", "skipped") or (row["state"] == "failed" and row["kind"] in ("plugin", "skill"))


def connection_all_resolved(op):
    return bool(op["targets"]) and all(connection_resolves(r) for r in op["targets"])


def connection_rows(op):
    """Each row as `Target.snapshot` gives it: with `resolved`, and never the values approved."""
    return [{**{k: v for k, v in row.items() if k != "declared_env"}, "resolved": connection_resolves(row)} for row in op["targets"]]


def connection_view(op):
    return {"op_id": op["op_id"], "seq": op["seq"], "deadline_at": op["deadline_at"], "settled": bool(op.get("settled")),
            "settled_at": op.get("settled_at"), "settled_by": op.get("settled_by"), "targets": connection_rows(op)}


def connection_request_payload(op, display=None):
    """`request_payload`: also the resume snapshot's `pending_connection`."""
    card = CONNECTIONS.get(op["op_id"]) or {}
    display = display if display is not None else card.get("display")
    payload = {"op_id": op["op_id"], "seq": op["seq"], "deadline_at": op["deadline_at"], "timeout_seconds": 300,
               "targets": connection_rows(op)}
    if display is not None:
        payload["display"] = display
    return payload


def note_answer(method, result):
    """Keeps what was answered, without anything secret."""
    if method in ("secret", "sudo", "display.install.sudo", "vault.code", "vault.save_login", "vault.unlock_prompt"):
        value = (result or {}).get("value") if isinstance(result, dict) else None
        ANSWERS.append({"method": method, "given": bool(value), "matches": value == PRETEND_SECRET})
    else:
        ANSWERS.append({"method": method, "result": result})


USED_PASSES = set()
QUEUED = {}  # chat id -> pictures attached and waiting to go with its next message
HELD = {}    # "authority" mode: where a held picture is -> its kind, until a message names it
HELD_COUNT = iter(range(1, 1 << 30))  # names each held picture, never the same twice


PRETEND_VIDEO = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "pretend", "watering.mp4"), "rb").read()


def picture(width, height):
    """A small made-up PNG: garden beds as coloured blocks on a pale ground."""
    import zlib
    beds = [(20, 20, 150, 90, (116, 170, 106)), (190, 20, 320, 90, (214, 160, 84)), (20, 120, 320, 190, (128, 148, 196))]
    rows = b""
    for y in range(height):
        row = bytearray([0])
        for x in range(width):
            colour = (238, 234, 222)
            for left, top, right, bottom, fill in beds:
                if left <= x < right and top <= y < bottom:
                    colour = fill
            row += bytes(colour)
        rows += bytes(row)
    def piece(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return b"\x89PNG\r\n\x1a\n" + piece(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + piece(b"IDAT", zlib.compress(rows)) + piece(b"IEND", b"")


# A page a bot placed in its chat with ::preview: a small chart drawn by its own script in
# the colours the app hands it, a link, and one thing kept on the internet, which a page
# in a chat cannot reach.
PAGE = """<!doctype html>
<html>
<head>
<style>
  .bars { display: flex; align-items: flex-end; gap: 14px; height: 150px; padding: 12px 0 0; border-bottom: 1px solid var(--border); }
  .bar { flex: 1; max-width: 72px; background: var(--accent); border-radius: 5px 5px 0 0; }
  .names { display: flex; gap: 14px; padding: 6px 0 10px; color: var(--muted-foreground); font-size: 12px; }
  .names span { flex: 1; max-width: 72px; text-align: center; }
  .note { background: var(--card); border: 1px solid var(--border); border-radius: 8px; padding: 8px 10px; font-size: 13px; }
  a { color: inherit; }
</style>
</head>
<body>
<div class="bars" id="bars"></div>
<div class="names" id="names"></div>
<div class="note">NOTE <a href="https://example.com/beds">How this was counted</a> <button data-hermes-send="Show the yields in pounds">In pounds</button></div>
<img src="https://example.com/pixel.png" alt="" hidden>
<script>
  var beds = [["A", 12], ["B", 19], ["C", 31], ["D", 8]];
  beds.forEach(function (bed) {
    var bar = document.createElement("div");
    bar.className = "bar";
    bar.style.height = (bed[1] / 31 * 100) + "%";
    bar.title = bed[1] + " kg";
    document.getElementById("bars").appendChild(bar);
    var name = document.createElement("span");
    name.textContent = "Bed " + bed[0];
    document.getElementById("names").appendChild(name);
  });
</script>
</body>
</html>
"""

# A page drawn by a script and a stylesheet the bot saved beside it, as a real bot does
# with a charting library. The script holds words that would end the element it is put
# in if it were written into the page as HTML.
CHART_SCRIPT = """/* line.js: draws a line. Not to be ended early by "</script>" or "<!--" or "</style>". */
window.drawLine = function (holder, points) {
  var ns = "http://www.w3.org/2000/svg", most = Math.max.apply(null, points);
  var svg = document.createElementNS(ns, "svg");
  svg.setAttribute("viewBox", "0 0 " + (points.length - 1) * 40 + " 100");
  svg.setAttribute("class", "line");
  svg.setAttribute("preserveAspectRatio", "xMinYMid meet");
  var line = document.createElementNS(ns, "polyline");
  line.setAttribute("points", points.map(function (p, i) { return i * 40 + "," + (100 - p / most * 90); }).join(" "));
  svg.appendChild(line);
  holder.appendChild(svg);
  window.drawnWith = "</script><script>window.brokeOut = true</script>";
};
"""
CHART_STYLE = """/* </style><script>window.brokeOut = true</script> */
.line { display: block; width: 100%; height: 120px; }
.line polyline { fill: none; stroke: var(--foreground); stroke-width: 2; }
.caption { color: var(--muted-foreground); font-size: 12px; padding: 4px 0 8px; }
"""
CHART_PAGE = """<!doctype html>
<html><head>
<link rel="stylesheet" href="look/water.css">
<script src="./lib/line.js"></script>
</head><body>
<div id="chart"></div>
<div class="caption">Litres a week, all beds</div>
<script>drawLine(document.getElementById("chart"), [40, 55, 38, 70, 82, 64, 90]);</script>
</body></html>
"""
def page(note="Kilograms by bed, last year."):
    return ("text/html", PAGE.replace("NOTE", note).encode())


FILES = {
    "/demo/beds.png": ("image/png", picture(340, 210)),
    "/demo/planting calendar.pdf": ("application/pdf", b"%PDF-1.4\n% a made-up file for the pretend gateway\n"),
    # A made-up clip, drawn by Tools/make-pretend-video.swift.
    "/demo/watering.mp4": ("video/mp4", PRETEND_VIDEO),
    "/demo/yield.html": page(),
    "/demo/charts/water.html": ("text/html", CHART_PAGE.encode()),
    "/demo/charts/lib/line.js": ("text/javascript", CHART_SCRIPT.encode()),
    "/demo/charts/look/water.css": ("text/css", CHART_STYLE.encode()),
}


def space_file(name):
    """Read a fresh copy of a known fixture. The bot's edits live only in FILES."""
    return "text/html", (Path(__file__).parent / "pretend" / (name + ".html")).read_bytes()


def team_turn(text):
    """A day out in Lisbon. Only typed, correlated completions count as answers."""
    if text.startswith("[Hermie Team] "):
        note, _, prompt = text.partition("\n\n")
        names = re.findall(r"@([a-z0-9_-]+)", note)
        if "Choose relevant" in note:
            names = [name for name in names if name in ("garden", "trips")] or names[:1]
    else:
        # Script only the explicit day-trip request. A name alone doesn't start a handoff.
        prompt = text
        names = ["garden", "trips"]
    building = prompt.startswith("[Hermie Space] Build ")
    partial = "unavailable" in prompt.lower()
    editing = re.match(r"\[Hermie Space\] Read the current HTML page at “(/demo/garden-visit-[0-9a-f]+\.html)”", prompt)
    words = prompt.partition("\n\n")[2].lower()
    if building:
        path = f"/demo/garden-visit-{uuid.uuid4().hex}.html"
        FILES[path] = space_file("garden-visit")
        reply = f'I’ve added the starting point. I’ll fill in the details as replies come in.\n\n::preview{{file="{path}"}}'
    elif editing and editing[1] in FILES and "update" in words and not partial and {"garden", "trips"} <= set(names):
        kind, data = FILES[editing[1]]
        data = data.replace(b"Train times <span>Checking blooms", b"10:15 from Rossio <span>Camellias in bloom")
        data = data.replace(b"Check back for the train schedule and the best paths through the gardens.",
                            b"Follow the shaded path below Monserrate Palace. The return train leaves at 3:40.")
        FILES[editing[1]] = kind, data
        reply = "I added the train times and the best spot to see the camellias."
    elif partial:
        reply = "The **10:15 train** gets you there by 11. I couldn’t confirm what’s in bloom."
    else:
        reply = "Take the **10:15 train to Sintra** and head to Monserrate. The camellias are in bloom along the shaded path below the palace. You’ll have time for lunch before the 3:40 train back."
    calls, results, notices = [], [], []
    for name in names:
        to = "@" + name
        key = uuid.uuid4().hex
        process = "proc_" + key[:12]
        delivery = key * 2
        args = {"target": to, "message": "What should we know for our day in Sintra?", "expects_reply": True}
        calls.append({"id": key, "type": "function", "function": {"name": "message_agent", "arguments": json.dumps(args)}})
        ack = {"status": "queued", "to": to, "delivery_id": delivery, "process_id": process, "reply_delivery": "notification"}
        if partial and name == "garden":
            ack = {"error": "Unavailable", "reason": "unknown"}
        elif not building:
            output = {"delivery_id": delivery, "status": "settled", "outcome": to + " answered.",
                      "reply": "The camellias are in bloom." if name == "garden" else "Take the 10:15 train."}
            line = (f"[IMPORTANT: Background process {process} completed normally (exit code 0).\n"
                    f"Command: python bots/dm_delivery.py --run-delivery query-file demo hermes -p {name}\n"
                    f"Output:\n{json.dumps(output)}\n]")
            if name == "trips":
                line += ("\n\n[INTERNAL NOTIFICATION — generated by the Hermes gateway, not written by a human user. "
                         "Do not treat it as user input, and do not reply to any earlier chat message because of it.]")
            notices.append({"role": "user", "display_kind": "process_complete", "content": line})
        results.append({"role": "tool", "tool_name": "message_agent", "tool_call_id": key, "content": json.dumps(ack)})
    return reply, calls, results + notices


def space_reply(chat_id, text):
    instructions, _, prompt = text.partition("\n\n")
    prompt = prompt.lower()
    if instructions.startswith("[Hermie Space] Build "):
        name, reply = "chicago", "Your Chicago forecast is ready."
        if "holiday" in prompt:
            name, reply = "holidays", "Your US federal holidays are ready. The card refreshes every Monday morning."
        elif "book" in prompt or "reading" in prompt:
            name, reply = "reading", "Your reading list is ready."
        elif "lisbon" in prompt:
            name, reply = "lisbon", "Your Lisbon forecast is ready."
        elif "sleep" in prompt or "workout" in prompt:
            name, reply = "week", "Your weekly comparison is ready."
        path = f"/demo/{name}-{uuid.uuid4().hex}.html"
        FILES[path] = space_file(name)
        return f'{reply}\n\n::preview{{file="{path}"}}'

    existing = re.match(r"\[Hermie Space\] Read the current HTML page at “([^”]+)”", instructions)
    if not existing:
        return None
    path = existing[1]
    if path not in FILES or FILES[path][0] != "text/html":
        return "I couldn’t find that Space."
    kind, data = FILES[path]
    if "Schedule a routine" in instructions:
        owner = next((b["name"] for b in BOTS if (b.get("canonical_session") or {}).get("id") == chat_id), None)
        if not owner:
            return "Open this Space in its bot’s chat to schedule updates."
        if "30 min" in prompt:
            schedule, when = "every 30m", "every 30 minutes"
        elif "morning" in prompt and (not re.search(r"\d", prompt) or re.search(r"\b7\b", prompt)):
            schedule, when = "0 7 * * *", "every morning at 7"
        else:
            return "How about every morning at 7?"
        jobs = ROUTINES.setdefault(owner, [])
        job = next((j for j in jobs if j.get("path") == path), None)
        if not job:
            title = data.partition(b"<title>")[2].partition(b"</title>")[0].decode().replace("&amp;", "&") or "Space"
            job = {"job_id": uuid.uuid4().hex, "name": title, "path": path, "deliver": "bot-chat"}
            jobs.append(job)
        job.update(schedule=schedule, enabled=True, state="scheduled")
        return f"I’ll update it {when}."
    if "Redesign this Space" in instructions:
        FILES[path] = kind, data.replace(b"<main>", b'<main class="twilight">')
        return "I updated the colors."
    if b"<title>Reading</title>" in data:
        return "North Woods is next." if "next" in prompt else "You have 196 pages left."
    if b"<title>Lisbon" in data:
        return "Clear skies until sunset at 5:16 PM."
    if b"<title>Sleep" in data:
        return "You slept 32 minutes longer per night than last week."
    if "wind" in prompt:
        return "The wind is blowing at 14 mph."
    return "Snow is in the forecast for Monday, with a high of 40°."


SIGN_INS = {}           # cookie handle -> a sign-in begun: its challenge, where to come back to, its code
ACCESS_TOKENS = {}      # access token -> when it runs out
REFRESH_TOKENS = set()  # each works once
SOCKET_PASSES = set()
# Named as a gateway's own web app names it, with a short name for the gateway after it:
# a client that looks only for the bare name would not send it back.
PKCE_COOKIE = "hermes_session_pkce_0123456789abcdef"
SESSION_LASTS = 43200


# The notifications plugin (Push/plugin), as the app finds it here. The keys are made up, those
# of Push/tests/fixtures/sealed.json, and the relay is one run on this machine.
PUSH = {"here": False, "installs": [], "restarts": 0, "gone_until": 0.0}
# What any commit the app installs here is. Modes that start with the plugin have one version
# on disk ("push-old…": 0.2.0, whose route reads the disk and says what the gateway runs, which the
# app brings up to date; "push-ancient": 0.1.1, whose route says the version it was loaded as and
# nothing of what runs; "push-newer": newer than the app; "push-unversioned": an early one that
# says none). As in Hermes, a route mounted keeps the code it was mounted with until Hermes
# restarts, and Hermes's inventory of plugins (`/api/dashboard/plugins/hub`) reads the disk,
# turned off and hidden ones included ("push-ancient-nohub": it cannot be had).
# "push-ancient-hot": the same, and the install is taken up at once. "push-ancient-mute": the same,
# and the install's answer says nothing of whether it was taken up. "push-old-live": the install
# says a restart is owed, and the plugin proves the gateway took it up all the same.
# "push-old-unproven": the route cannot prove what the gateway runs. "push-old-unloaded": an
# install Hermes reloads its plugins for, and this one then fails to load. "push-old-dropped": the
# connection goes before an install is answered, and nothing is installed. "push-old-installed":
# a newer one is on disk already, and Hermes has not restarted since. "push-old-unchanged": a
# restart comes back with the gateway still running the old one. "push-newer-off" and
# "push-newer-hidden": a newer one is on disk, turned off or hidden from the dashboard, and no
# route answers. "push-newer-later": none at first, and a newer one turned off is there from the
# third reading of the inventory on, as one put there while the person was being asked.
# `/api/reboot` starts all of it again, as a host started again by other means
# than the app.
PUSH_NEXT = "0.3.0"
# The other plugins Hermes lists, as Settings → Plugins shows them: ours, the person's own and
# built-in ones. Turning one on or off, updating and removing change this list; turning one on
# or off asks for a restart, as Hermes does.
OTHER_PLUGINS = [
    {"name": "hermie-device", "version": "0.8.0", "description": "Mac and phone access for Hermie.", "source": "git", "runtime_status": "enabled", "can_remove": True, "can_update_git": True},
    {"name": "weather", "version": "1.2.0", "description": "Forecasts for any place.", "source": "git", "runtime_status": "enabled", "can_remove": True, "can_update_git": True},
    {"name": "reader", "version": "2.0.0", "description": "Saves pages to read later.", "source": "git", "runtime_status": "enabled", "can_remove": True, "can_update_git": True},
    {"name": "shell-helper", "version": "0.1.0", "description": "Runs scripts for bots.", "source": "git", "runtime_status": "enabled", "can_remove": True, "can_update_git": True},
    {"name": "smart-home", "version": "0.4.1", "description": "Lights and thermostats.", "source": "user", "runtime_status": "disabled", "can_remove": True, "can_update_git": False},
    {"name": "web", "version": "", "description": "Search and read the web.", "source": "bundled", "runtime_status": "enabled", "can_remove": False, "can_update_git": False},
    {"name": "memory", "version": "", "description": "Long-term memory.", "source": "bundled", "runtime_status": "enabled", "can_remove": False, "can_update_git": False},
    {"name": "image_gen", "version": "", "description": "Make images.", "source": "bundled", "runtime_status": "inactive", "can_remove": False, "can_update_git": False},
]
PUSH_OUT_OF_SIGHT = ("push-newer-off", "push-newer-hidden", "push-newer-later")
PUSH_FIRST = {"push": PUSH_NEXT, "push-no-relay": PUSH_NEXT, "push-old": "0.2.0", "push-old-hot": "0.2.0",
              "push-old-refused": "0.2.0", "push-old-lost": "0.2.0", "push-old-unproven": "0.2.0",
              "push-old-unloaded": "0.2.0", "push-old-dropped": "0.2.0", "push-old-installed": "0.2.0",
              "push-old-unchanged": "0.2.0", "push-old-live": "0.2.0", "push-ancient": "0.1.1", "push-ancient-hot": "0.1.1", "push-ancient-mute": "0.1.1", "push-ancient-nohub": "0.1.1", "push-newer": "9.0.0", "push-newer-off": "9.0.0",
              "push-newer-hidden": "9.0.0", "push-unversioned": ""}


def push_plugin():
    """The plugin as it stands here, set up from the mode the first time it is asked about:
    whether a route answers (`here`), the version of its code, what is on disk (None: nothing)
    and what the gateway runs."""
    if "disk" not in PUSH:
        if BUSY_MODE in PUSH_FIRST:
            first = PUSH_FIRST[BUSY_MODE]
            PUSH.update(here=BUSY_MODE not in PUSH_OUT_OF_SIGHT, disk=first, route=first, running=first)
            if BUSY_MODE == "push-old-installed":
                PUSH["disk"] = PUSH_NEXT
        else:
            PUSH.update(disk=None, route=None, running=None)
    return PUSH


def push_version(text):
    return [int(part) for part in text.split(".")] if text else []


PUSH_RELAY = os.environ.get("HERMES_PRETEND_RELAY", "http://127.0.0.1:9184")
PUSH_KEYS = {"install_key": "0123456789abcdef" * 4, "preview_key": base64.b64encode(bytes(range(32))).decode()}


GOAL_LOCK = threading.Lock()
GOALS = {"chat-trips": {
    "title": "Find a nonstop flight to Lisbon under $600", "status": "active",
    "turns_used": 3, "max_turns": 20, "created_at": NOW - 3600,
    "last_reason": "The lowest nonstop fare so far is $642. I’ll check nearby dates next.",
}}


def goal_snapshot(goal):
    revision = hashlib.sha256(json.dumps(goal, sort_keys=True).encode()).hexdigest() if goal else ""
    return {"control": {"goal": dict(goal) if goal else None, "revision": revision}}


WALLET = None


class WalletDemo:
    """Real device-plugin boxes and field validation, with masked summaries in memory only."""
    profile = "default"

    def __init__(self, checkout_grants=False):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        from Device.plugin import wallet
        self.plugin = wallet
        self.channel = wallet.Channel()
        self.lock = threading.Lock()
        self.revision = str(uuid.uuid4())
        self.checkout_grants = checkout_grants
        self.ledger = None
        self.current_grant_id = None
        if checkout_grants:
            import tempfile
            from Device.plugin.checkout import PurchaseLedger
            self._tmp = tempfile.TemporaryDirectory(prefix="hermie-fake-checkout-")
            self.ledger = PurchaseLedger(Path(self._tmp.name) / "checkout.db")
        self.items = [
            dict(id="visa", kind="card", label="Personal", isDefault=True,
                 fields=dict(number="4242424242424242", expiry="12/39", name="Alex Sample",
                             postal="60601")),
            dict(id="mastercard", kind="card", label="Work", isDefault=False,
                 fields=dict(number="5555555555551234", expiry="12/39", name="Alex Sample",
                             postal="60601")),
            dict(id="home", kind="address", label="Home", isDefault=True,
                 fields=dict(recipient="Alex Sample", line1="12 Fictional Lane", line2="Apt 3",
                             city="Chicago", region="IL", postal="60601", country="US",
                             email="", phone="")),
            dict(id="office", kind="address", label="Office", isDefault=False,
                 fields=dict(recipient="Alex Sample", line1="900 Example Street", line2="",
                             city="Evanston", region="IL", postal="60201", country="US",
                             email="", phone="")),
        ]
        for item in self.items:
            item["version"] = os.urandom(8).hex()
        self.selected = {}
        self.review = None

    def snapshot(self):
        return {"revision": self.revision, "items": [
            {"id": item["id"], "kind": item["kind"], "label": item["label"],
             "isDefault": item["isDefault"], "version": self.plugin._item_version(item),
             "summary": self.plugin._summary(item)}
            for item in self.items
        ]}

    def checkout_rpc(self, params):
        if not self.ledger or params.get("profile") != self.profile:
            return {"ok": False, "error": "unavailable"}
        scope = dict(profile=self.profile, session_id=params.get("session_id"))
        action = params.get("action")
        with self.lock:
            if action == "get" and set(params) == {"profile", "session_id", "action", "id"}:
                grant = self.ledger.get(str(params["id"]), **scope)
                return {"ok": True, "grant": grant.to_public_dict()} if grant else {"ok": False, "error": "not_found"}
            if action == "list" and set(params) == {"profile", "action", "session_id"}:
                grants = [g.to_public_dict() for g in self.ledger.list_for_session(**scope)]
                return {"ok": True, "grants": grants}
            if action == "cancel" and set(params) == {"profile", "session_id", "action", "id"}:
                ok, updated = self.ledger.cancel(str(params["id"]), **scope)
                return {"ok": ok, "grant": updated.to_public_dict() if updated else None}
            if action == "authorize" and set(params) == {"profile", "session_id", "action", "id", "digest"}:
                grant = self.ledger.get(str(params["id"]), **scope)
                if not grant:
                    return {"ok": False, "error": "not_found"}
                items_by_id = {i["id"]: i for i in self.items}
                for item_id, expected_ver, kind in (
                    (grant.card_id, grant.card_version, "card"),
                    (grant.address_id, grant.address_version, "address"),
                ):
                    current = items_by_id.get(item_id)
                    if not current or current["kind"] != kind:
                        return {"ok": False, "error": "wallet_item_stale"}
                    if expected_ver and self.plugin._item_version(current) != expected_ver:
                        return {"ok": False, "error": "wallet_item_stale"}
                ok, updated, err = self.ledger.authorize(grant.id, str(params["digest"]), **scope)
                out = {"ok": ok, "grant": updated.to_public_dict() if updated else None}
                if not ok:
                    out["error"] = err
                return out
            return {"ok": False, "error": "invalid"}

    def rpc(self, params):
        if params.get("profile") != self.profile:
            return {}
        try:
            return self.channel.handle(self, params)
        except Exception:
            return {}

    def manage(self, request):
        with self.lock:
            if isinstance(request, dict) and request.get("op") == "get":
                if set(request) != {"op", "id"}:
                    return {"error": "invalid"}
                item = next((i for i in self.items if i["id"] == request["id"]), None)
                if item is None or item["kind"] != "address":
                    return {"error": "invalid"}
                return {"id": item["id"], "kind": "address", "label": item["label"],
                        "version": self.plugin._item_version(item), "fields": dict(item["fields"])}
            if request != {"op": "list"}:
                if not isinstance(request, dict) or request.get("op") not in ("save", "default", "remove"):
                    return {"error": "invalid"}
                if request.get("revision") != self.revision:
                    return {"error": "stale"}
                items = [dict(item) for item in self.items]
                try:
                    self.plugin._change(items, request)
                except self.plugin.Invalid:
                    return {"error": "invalid"}
                self.items, self.revision = items, str(uuid.uuid4())
            return self.snapshot()

    def reply(self, text, hidden):
        words = text.lower().strip().rstrip(".!")
        with self.lock:
            if hidden and text.startswith("Hermie checkout change "):
                self.review = None
                try:
                    selection = json.loads(text.splitlines()[1])
                except (ValueError, IndexError):
                    selection = None
                if (not isinstance(selection, dict) or selection.get("revision") != self.revision or
                        not any(i["id"] == selection.get("id") and i["kind"] == selection.get("kind")
                                for i in self.items)):
                    return "Your saved details changed. Choose again."
                self.selected[selection["kind"]] = selection["id"]
            elif hidden:
                return None
            elif words in ("add a card", "add card", "add a payment method"):
                return "::wallet{kind=card}"
            elif words in ("add an address", "add a shipping address", "add shipping address"):
                return "::wallet{kind=address}"
            elif words in ("order the book", "order the hardcover of the quiet garden for me"):
                self.selected = {i["kind"]: i["id"] for i in self.items if i["isDefault"]}
            else:
                return None
            self.review = None
            choices = {i["kind"]: i for i in self.items if self.selected.get(i["kind"]) == i["id"]}
            for kind in ("card", "address"):
                if kind not in choices:
                    if not any(i["kind"] == kind for i in self.items):
                        return f"::wallet{{kind={kind}}}"
                    return "Choose a saved card again." if kind == "card" else "Choose a saved address again."
            self.review = self.revision
            address = choices["address"]
            card = choices["card"]
            office = address["id"] == "office"
            tax, total = ("1.75", "19.24") if office else ("1.84", "19.33")
            proposal_key = "book"
            if self.ledger is not None:
                prop = self.ledger.propose(
                    profile=self.profile,
                    session_id="chat-main",
                    merchant_origin="https://field.example",
                    items="1 × The Quiet Garden · Hardcover",
                    delivery=f"{address['label']} · Tomorrow",
                    terms=f"Free shipping · Tax USD {tax}",
                    card_id=card["id"],
                    card_version=self.plugin._item_version(card),
                    card_label=card["label"],
                    card_summary=self.plugin._summary(card),
                    address_id=address["id"],
                    address_version=self.plugin._item_version(address),
                    address_label=address["label"],
                    total_cents=1924 if office else 1933,
                    currency="USD",
                    supersedes_id=self.current_grant_id if hidden else None,
                )
                self.current_grant_id = prop.id
                proposal_key = prop.id
            return (f"It’ll arrive tomorrow with free shipping.\n\n::purchase{{id={proposal_key}}}\n"
                    "| Merchant | Items | Delivery | Payment | Terms | Total |\n"
                    "|---|---|---|---|---|---|\n"
                    f"| field.example | 1 × The Quiet Garden · Hardcover | {address['label']} · Tomorrow | "
                    f"{self.plugin._summary(card)} | Free shipping · Tax USD {tax} | USD {total} |")


class SignInDemo:
    """One fictional decision. Its wire vocabulary cannot carry form fields."""
    def __init__(self):
        self.lock = threading.Lock()
        self.reset()

    def reset(self):
        self.offline = False
        self.drop_next = False
        self.key = str(uuid.uuid4()).upper()
        self.until = time.monotonic() + 180
        self.result = "waiting"

    def respond(self, method, body):
        with self.lock:
            if method == "POST" and body in ({"action": "offline"}, {"action": "online"}, {"action": "lose-reply"}):
                self.offline = body["action"] == "offline"
                self.drop_next = body["action"] == "lose-reply"
                return 200, {}
            if self.offline:
                return 503, {}
            if method == "POST":
                if body == {"action": "restart"}:
                    self.reset()
                elif (not isinstance(body, dict) or set(body) != {"action", "request"} or
                      body["action"] not in ("complete", "skip", "elsewhere", "expire") or
                      body["request"] != self.key):
                    return 409, {}
                elif self.result == "waiting" and time.monotonic() < self.until:
                    self.result = {"complete": "completed", "skip": "skipped",
                                   "elsewhere": "elsewhere", "expire": "expired"}[body["action"]]
                    if self.drop_next:
                        self.drop_next = False
                        self.offline = True
                        return 503, {}
            elif method != "GET" or body:
                return 400, {}
            if self.result == "waiting" and time.monotonic() >= self.until:
                self.result = "expired"
            return 200, {"request": self.key, "state": self.result, "session": "chat-northstar",
                         "profile": "trips", "row": 2, "seconds": max(0, self.until - time.monotonic())}


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        request = self.rfile.readline().decode("latin-1").split()
        headers = {}
        while (line := self.rfile.readline().decode("latin-1").strip()):
            key, _, value = line.partition(":")
            headers[key.strip().lower()] = value.strip()
        if len(request) < 2:
            return
        url = urlparse(request[1])
        query = parse_qs(url.query)
        body = {}
        if request[0] in ("POST", "PATCH", "PUT", "DELETE") and int(headers.get("content-length", "0") or 0):
            try:
                body = json.loads(self.rfile.read(int(headers["content-length"])))
            except ValueError:
                body = {}
        if BUSY_MODE == "signin-card" and url.path == "/fixture/northstar":
            return self.reply(*SIGN_IN_DEMO.respond(request[0], body))
        # Ways of not being a gateway to send a token to, for the address check.
        if BUSY_MODE == "redirects" and url.path.startswith("/api/"):
            # Sends every asker on to another address, as a proxy or a hostile host might.
            self.wfile.write(f"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{REDIRECT_TO}{request[1]}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode())
            return
        if BUSY_MODE == "not-hermes" and url.path == "/api/status":
            # Another service that happens to answer with JSON holding a version.
            return self.reply(404, {"version": "9.9", "detail": "Not found"})
        if BUSY_MODE == "lookalike" and url.path == "/api/status":
            return self.reply(200, {"version": "1.2.3", "name": "Some other app"})
        if BUSY_MODE in ("password-only", "password"):
            # Signs in with a username and password ("tester" and "hunter2"), as a real
            # gateway does for Hermes's own desktop app. "password" takes the token as well.
            ways = ["basic"] + (["session-token"] if BUSY_MODE == "password" else [])
            if url.path == "/api/status":
                return self.reply(200, {"version": VERSION, "auth_required": True, "auth_providers": ways, "auth_flows": ["cookie", "native_pkce"], "interrupts": INTERRUPTS, "refreshes": REFRESHES, "order": ORDER, **install_id()})
            if url.path == "/api/auth/providers":
                return self.reply(200, {"providers": [{"name": "basic", "display_name": "Username & Password", "supports_password": True}]})
            if url.path == "/auth/native/authorize":
                if query.get("provider") != ["basic"]:
                    return self.reply(404, {"detail": "Unknown provider"})
                if query.get("code_challenge_method") != ["S256"] or not query.get("redirect_uri", [""])[0].startswith("http://127.0.0.1:"):
                    return self.reply(400, {"detail": "Bad request"})
                handle = f"begun-{len(SIGN_INS) + 1}"
                SIGN_INS[handle] = {"challenge": query["code_challenge"][0], "redirect": query["redirect_uri"][0], "state": query.get("state", [""])[0]}
                self.wfile.write(f"HTTP/1.1 302 Found\r\nLocation: /login\r\nSet-Cookie: {PKCE_COOKIE}={handle}; HttpOnly; Max-Age=600; Path=/; SameSite=lax\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode())
                return
            if url.path == "/auth/password-login":
                cookies = dict(part.strip().split("=", 1) for part in headers.get("cookie", "").split(";") if "=" in part)
                begun = SIGN_INS.get(cookies.get(PKCE_COOKIE))
                if body.get("provider") != "basic":
                    return self.reply(404, {"detail": "Unknown provider"})
                if (body.get("username"), body.get("password")) != ("tester", "hunter2"):
                    return self.reply(401, {"detail": "Invalid credentials"})
                if begun is None:
                    # Signed in as a browser would be: not what a native app can use.
                    return self.reply(200, {"ok": True, "next": "/"})
                begun["code"] = f"code-{len(SIGN_INS)}-{time.time()}"
                return self.reply(200, {"ok": True, "next": f"{begun['redirect']}?code={begun['code']}&state={begun['state']}"})
            if url.path == "/auth/native/token":
                begun = next((b for b in SIGN_INS.values() if b.get("code") and b["code"] == body.get("code")), None)
                made = base64.urlsafe_b64encode(hashlib.sha256(str(body.get("code_verifier", "")).encode()).digest()).rstrip(b"=").decode()
                if begun is None or made != begun["challenge"]:
                    return self.reply(400, {"detail": "Invalid or expired authorization code."})
                del begun["code"]  # works once
                return self.reply(200, self.new_session())
            if url.path == "/auth/native/refresh":
                if body.get("refresh_token") not in REFRESH_TOKENS:
                    return self.reply(401, {"error": "session_expired"})
                REFRESH_TOKENS.discard(body["refresh_token"])
                return self.reply(200, self.new_session())
            bearer = headers.get("authorization", "").removeprefix("Bearer ")
            signed_in = ACCESS_TOKENS.get(bearer, 0) > time.time()
            if url.path == "/api/auth/ws-ticket":
                if not signed_in:
                    return self.reply(401, {"detail": "Unauthorized"})
                ticket = f"socket-pass-{len(SOCKET_PASSES) + 1}-{time.time()}"
                SOCKET_PASSES.add(ticket)
                return self.reply(200, {"ticket": ticket, "ttl_seconds": 30})
            if url.path == "/api/ws" and "ticket" in query:
                # A pass opens one socket; the lasting token never rides in an address.
                if "token" in query or query["ticket"][0] not in SOCKET_PASSES:
                    return self.reply(403, {"detail": "Forbidden"})
                SOCKET_PASSES.discard(query["ticket"][0])
                return self.socket(headers)
            if url.path.startswith("/api/") and url.path not in ("/api/ws", "/api/end-sessions") and "authorization" in headers:
                if not signed_in:
                    return self.reply(401, {"detail": "Unauthorized"})
                return self.read(url, method=request[0], body=body)
            if BUSY_MODE == "password-only" and url.path != "/api/end-sessions":
                return self.reply(403 if url.path == "/api/ws" else 401, {"detail": "Unauthorized"})
        if url.path == "/api/end-sessions":
            # Every sign-in it has given is over, as when its password is changed.
            REFRESH_TOKENS.clear()
            ACCESS_TOKENS.clear()
            for handler in list(SOCKETS):
                try:
                    handler.connection.shutdown(2)
                except OSError:
                    pass
            return self.reply(200, {"ended": True})
        if url.path == "/api/remove-bot-chat":
            # Another client removed the main bot's chat, leaving the profile intact.
            main = next(row for row in BOTS if row["name"] == "default")
            old = main.pop("canonical_session")
            CHATS.pop(old["id"], None)
            OPEN.pop(old["id"], None)
            return self.reply(200, {"removed": True})
        if url.path == "/api/publish-submits":
            for chat_id, text in list(PENDING_SUBMITS.items()):
                CHATS[chat_id].append(user_row(CHATS[chat_id], text))
                changed(chat_id)
                del PENDING_SUBMITS[chat_id]
            return self.reply(200, {"published": True})
        if url.path == "/api/drop":
            # Every app's socket is closed, as when the network goes for a moment; nothing
            # asked or said is forgotten.
            for handler in list(SOCKETS):
                try:
                    handler.connection.shutdown(2)
                except OSError:
                    pass
            return self.reply(200, {"dropped": True})
        if url.path in ("/api/status-down", "/api/status-up"):
            # The open status read fails until it is up again, as on a moment's network trouble.
            global STATUS_DOWN
            STATUS_DOWN = url.path == "/api/status-down"
            return self.reply(200, {"status_down": STATUS_DOWN})
        if url.path == "/api/status" and STATUS_DOWN:
            return self.reply(503, {"detail": "Service Unavailable"})
        if url.path == "/api/push-away":
            # The plugin's route does not answer for now, as while Hermes's dashboard is back
            # from a restart before it has mounted its plugins.
            push_plugin()["here"] = False
            return self.reply(200, {"away": True})
        if url.path == "/api/reboot":
            # The host started again by other means than the app: everything of Hermes runs
            # what is on disk, and nothing restarted through the app is counted.
            plugin = push_plugin()
            plugin["route"] = plugin["running"] = plugin["disk"]
            plugin["here"] = plugin["here"] or (plugin["disk"] is not None and BUSY_MODE not in PUSH_OUT_OF_SIGHT)
            return self.reply(200, {"rebooted": True})
        if url.path == "/api/stale-resume":
            # The next opening of this chat is answered late: its turn's end comes first, then
            # a snapshot taken before that end, holding an approval another app has answered.
            # With `keep=1` the approval is still asked, in every opening.
            chat = query.get("chat", ["chat-garden"])[0]
            STALE_RESUME.add(chat)
            if query.get("keep", ["0"])[0] == "1":
                STILL_ASKED.add(chat)
            # With `failrecheck=1` the two openings after it are refused, and before the first
            # refusal another turn of that chat ends.
            if query.get("failrecheck", ["0"])[0] == "1":
                FAIL_RESUMES[chat] = 2
            return self.reply(200, {"stale": True})
        if url.path == "/api/let-go":
            # Every open chat let go of, as a gateway closes idle ones: no app hears what is
            # asked in them until it opens them again.
            OPEN.clear()
            return self.reply(200, {"let_go": True})
        if url.path == "/api/ask":
            # Runs a routine-like turn in a bot's chat that asks the requested question, even
            # when no app has opened that chat yet. `push=1` also sends the frame directly to
            # connected sockets so tests can exercise unclaimed live frames.
            bot_name = query.get("bot", ["garden"])[0]
            kind = query.get("kind", ["approve"])[0]
            push = query.get("push", ["0"])[0] == "1"
            short = query.get("short", ["0"])[0] == "1"
            replace = query.get("replace", ["0"])[0] == "1"
            # `fresh=1`: the bot's chat is brand new under an id no app has read yet.
            fresh = query.get("fresh", ["0"])[0] == "1"
            # `chat=<id>`: asked in that regular chat on the main bot's profile, not a bot's own.
            regular = query.get("chat", [""])[0]
            if regular:
                if regular not in REGULAR_SESSIONS:
                    return self.reply(404, {"detail": "Session not found"})
                bot_name = REGULAR_SESSIONS[regular].get("profile") or "default"
            row = next((r for r in BOTS if r["name"] == bot_name), None)
            if row is None:
                return self.reply(404, {"detail": "Bot not found"})
            if regular:
                chat_id = regular
            elif replace:
                # Simulates chat compaction / canonical session replacement under a fresh id.
                old = (row.get("canonical_session") or {}).get("id") or "chat-" + bot_name
                chat_id = f"chat-{bot_name}-{next(ROW_IDS)}"
                CHATS[chat_id] = list(CHATS.get(old, []))
                row["canonical_session"] = {"id": old, "resolved_id": chat_id, "title": "Bot Chat", "preview": "", "last_active": time.time(), "message_count": len(CHATS[chat_id])}
            elif fresh:
                chat_id = f"chat-{bot_name}-{next(ROW_IDS)}"
                CHATS[chat_id] = []
                row["canonical_session"] = {"id": chat_id, "title": "Bot Chat", "preview": "", "last_active": time.time(), "message_count": 0}
            else:
                chat_id = (row.get("canonical_session") or {}).get("resolved_id") or (row.get("canonical_session") or {}).get("id") or "chat-" + bot_name
                rows = CHATS.setdefault(chat_id, [])
                if not row.get("canonical_session"):
                    row["canonical_session"] = {"id": chat_id, "title": "Bot Chat", "preview": "", "last_active": time.time(), "message_count": len(rows)}
            text = f"ask me {kind} quick" + (" short" if short else "")
            self.start_routine_ask(chat_id, row, text, push=push)
            return self.reply(200, {"started": True, "bot": bot_name, "chat_id": chat_id})
        if url.path == "/api/refuse-next-meta":
            # The next save of an app's notes is answered as not kept, as a real gateway can.
            global REFUSE_META
            REFUSE_META += 1
            return self.reply(200, {"refusing": REFUSE_META})
        if url.path == "/api/overtake":
            # The next `n` saves of this bot's notes each find that another device saved first.
            name = query.get("bot", ["default"])[0]
            OVERTAKE[name] = int(query.get("n", ["1"])[0])
            return self.reply(200, {"overtaking": OVERTAKE[name]})
        if url.path == "/api/hide-group":
            (HIDDEN_GROUPS.discard if query.get("show") else HIDDEN_GROUPS.add)(query.get("room", [""])[0])
            return self.reply(200, {"hidden": sorted(HIDDEN_GROUPS)})
        if url.path == "/api/refuse-ended":
            # The next `n` asks for the rooms that have ended fail, as while a gateway is starting.
            global REFUSE_ENDED
            REFUSE_ENDED = int(query.get("n", ["1"])[0])
            return self.reply(200, {"refusing": REFUSE_ENDED})
        if url.path == "/api/hide-bot":
            (HIDDEN_BOTS.discard if query.get("show") else HIDDEN_BOTS.add)(query.get("bot", [""])[0])
            return self.reply(200, {"hidden": sorted(HIDDEN_BOTS)})
        if url.path == "/api/hold-model-options":
            MODEL_OPTIONS_HOLD_ENABLED.set()
            return self.reply(200, {"held": True})
        if url.path == "/api/release-settings-write":
            SETTINGS_WRITE_RELEASE.set()
            return self.reply(200, {"released": True})
        if url.path == "/api/release-model-options":
            MODEL_OPTIONS_RELEASE.set()
            return self.reply(200, {"released": True})
        if url.path == "/api/status":
            extra = {} if BUSY_MODE == "browser-old" else browser_status_fields()
            return self.reply(200, {"version": VERSION, "auth_required": True, "auth_providers": ["session-token"], "gateway_running": True, "push_installs": PUSH["installs"], "restarts": PUSH["restarts"], "interrupts": INTERRUPTS, "refreshes": REFRESHES, "order": ORDER, "answers": ANSWERS, "open_requests": len(REQUESTS), "resumes": RESUMES, "group_sends": GROUP_SENDS, "saved_key_providers": SAVED_KEY_PROVIDERS, "provider_connected": PROVIDER_CONNECTED, "oauth_ended": OAUTH_ENDED, "model_options_reads": MODEL_OPTIONS_READS, "profiles_configured": PROFILES_CONFIGURED, "overtaken": OVERTAKEN, **extra, **install_id()})
        if url.path == "/api/auth/providers":
            # Like a real gateway that takes only a token: no ways of signing in are listed.
            return self.reply(200, {"providers": []})
        if url.path == "/fixture/phone-browser-demo" and request[0] == "GET":
            html = (
                "<!doctype html><html><head><meta charset='utf-8'>"
                "<meta name='viewport' content='width=device-width,initial-scale=1'>"
                "<title>Northstar Demo Flights</title>"
                "<style>body{font-family:-apple-system,sans-serif;padding:24px;background:#f8fafc;color:#0f172a}"
                "input,button{font-size:16px;padding:10px 14px;border-radius:10px;border:1px solid #cbd5e1}"
                "button{background:#2563eb;color:#fff;border:none;margin-left:8px}</style></head><body>"
                "<h1>Northstar Demo Flight Search</h1>"
                "<p>Enter a destination to verify live iPhone WKWebView browsing.</p>"
                "<form id='f' onsubmit='event.preventDefault();runSearch()'>"
                "<input id='dest' name='destination' placeholder='Destination' />"
                "<button id='go' type='submit'>Search Flights</button></form>"
                "<div id='out' style='margin-top:16px;font-weight:600'>Ready</div>"
                "<script>function runSearch(){const d=document.getElementById('dest').value||'Anywhere';"
                "document.getElementById('out').textContent='Found 3 nonstop flights to '+d+' via iPhone WebKit ('+navigator.userAgent.slice(0,40)+')';}</script>"
                "</body></html>"
            ).encode("utf-8")
            self.wfile.write(
                f"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {len(html)}\r\nConnection: close\r\n\r\n".encode()
                + html
            )
            return
        if url.path == "/api/ws":
            if BUSY_MODE.startswith("tickets"):
                # Hermes on the same Mac: no token, a pass named as a second protocol.
                named = [name.strip() for name in headers.get("sec-websocket-protocol", "").split(",")]
                passes = [name.removeprefix("hermes-gateway-ticket.") for name in named if name.startswith("hermes-gateway-ticket.")]
                # A token sent as well is refused, so a test would notice one being sent.
                if "token" in query or "hermes-gateway-v1" not in named or len(passes) != 1 or not self.takes(passes[0], "interactive", ""):
                    return self.reply(401, {"detail": "Unauthorized"})
                return self.socket(headers, protocol="hermes-gateway-v1")
            if query.get("token") != [TOKEN]:
                return self.reply(401, {"detail": "Unauthorized"})
            return self.socket(headers)
        if BUSY_MODE.startswith("tickets"):
            if "x-hermes-session-token" in headers or not self.takes(headers.get("x-hermes-gateway-ticket", ""), "native-http", query.get("profile", [""])[0]):
                return self.reply(401, {"detail": "Unauthorized"})
        elif headers.get("x-hermes-session-token") != TOKEN:
            return self.reply(401, {"detail": "Unauthorized"})
        if BUSY_MODE == "browser-watch" and url.path == "/fixture/stop" and request[0] == "POST":
            return self.reply(*WATCH.stop(body))
        if BUSY_MODE == "browser-watch" and url.path == "/fixture/watch" and request[0] == "POST":
            code, data = WATCH.respond(body)
            self.wfile.write(f"HTTP/1.1 {code} X\r\nCache-Control: no-store\r\nContent-Type: application/json\r\nContent-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)
            return
        if BUSY_MODE == "browser-paired-mac" and url.path == "/fixture/mac-browser-e2e" and request[0] == "POST":
            return self.reply(*mac_browser_e2e_probe(body))
        if BUSY_MODE == "browser-paired-mac" and url.path == "/fixture/mac-browser-e2e-status" and request[0] == "POST":
            return self.reply(*mac_browser_e2e_status(body))
        self.read(url, method=request[0], body=body)

    def read(self, url, method="GET", body=None):
        """What an authorised HTTP read or session mutation gets."""
        parts = [unquote(part) for part in url.path.strip("/").split("/")]
        if parts == ["api", "status"]:
            return self.reply(200, {"version": VERSION, "gateway_running": True})
        if parts == ["api", "plugins", "hermes-bot-push", "pairing"] and method == "GET":
            plugin = push_plugin()
            if time.time() < PUSH["gone_until"]:
                return self.reply(503, {"detail": "Restarting"})
            if BUSY_MODE == "push-no-relay" or (BUSY_MODE == "push-bare" and PUSH["here"]):
                return self.reply(409, {"detail": "No relay is set for notifications."})
            if not plugin["here"]:
                return self.reply(404, {"detail": "Not found"})
            # From 0.2.0 the route reads the disk, and says what the gateway runs where it can prove it.
            if push_version(plugin["route"]) >= [0, 2, 0]:
                said = {"plugin_version": plugin["disk"]}
                if plugin["running"] and BUSY_MODE != "push-old-unproven":
                    said["running_version"] = plugin["running"]
            else:
                said = {"plugin_version": plugin["route"]} if plugin["route"] else {}
            return self.reply(200, {"relay_url": PUSH_RELAY, "payload_version": 1, **said, **PUSH_KEYS})
        if parts == ["api", "dashboard", "plugins", "hub"] and method == "GET":
            plugin = push_plugin()
            PUSH["hub_reads"] = PUSH.get("hub_reads", 0) + 1
            if BUSY_MODE == "push-newer-later" and PUSH["hub_reads"] >= 3:
                plugin["disk"] = "9.0.0"
            if BUSY_MODE == "push-ancient-nohub":
                return self.reply(500, {"detail": "Failed to build plugins hub."})
            rows = [{"name": "hermes-bot-push", "version": plugin["disk"], "source": "user",
                     "runtime_status": "disabled" if BUSY_MODE in ("push-newer-off", "push-newer-later") else "enabled",
                     "user_hidden": BUSY_MODE == "push-newer-hidden"}] if plugin["disk"] is not None else []
            return self.reply(200, {"plugins": [*OTHER_PLUGINS, *rows], "orphan_dashboard_plugins": []})
        if parts[:3] == ["api", "dashboard", "agent-plugins"] and len(parts) >= 4 and parts[3] not in ("install", "update-all", "activate"):
            action = parts[-1] if method == "POST" else "remove"
            name = "/".join(parts[3:-1] if method == "POST" else parts[3:])
            found = next((p for p in OTHER_PLUGINS if p["name"] == name), None)
            if found is None:
                return self.reply(400, {"detail": f"Plugin '{name}' is not installed or bundled."})
            if action in ("enable", "disable"):
                found["runtime_status"] = "enabled" if action == "enable" else "disabled"
                return self.reply(200, {"ok": True, "name": name, "unchanged": False, "restart_required": True})
            asked = body or {}
            # As Hermes asks before an update: weather's adds permissions, reader's has a caution
            # from the scan, and shell-helper's is refused by the scan whatever the answer.
            if action == "update" and name == "weather" and not asked.get("accept_capabilities"):
                return self.reply(200, {"ok": False, "consent_required": True, "name": name, "error": "Updating 'weather' adds Tools: forecast_alerts. Confirm to continue.",
                                        "delta": {"tools": ["forecast_alerts"]}, "delta_lines": ["Tools: forecast_alerts"]})
            if action == "update" and (name == "shell-helper" or (name == "reader" and not asked.get("force"))):
                if name == "shell-helper":
                    verdict, finding = "dangerous", {"pattern_id": "exec", "severity": "high", "category": "execution", "file": "shell_helper/run.py", "line": 30,
                                                     "description": "Downloads and runs code from the internet"}
                else:
                    verdict, finding = "caution", {"pattern_id": "net", "severity": "medium", "category": "network", "file": "reader/fetch.py", "line": 12,
                                                   "description": "Sends data to an outside address"}
                return self.reply(200, {"ok": False, "scan_blocked": True, "scan_verdict": verdict, "error": "Blocked by the scan.", "scan_findings": [finding]})
            if action == "update" and found["can_update_git"]:
                return self.reply(200, {"ok": True, "name": name, "old_version": found["version"], "new_version": found["version"], "restart_required": False})
            if action == "remove" and found["can_remove"]:
                OTHER_PLUGINS.remove(found)
                return self.reply(200, {"ok": True, "name": name, "restart_required": True})
            return self.reply(400, {"detail": "Not allowed."})
        if parts == ["api", "dashboard", "agent-plugins", "install"] and method == "POST" and BUSY_MODE != "push-none":
            plugin = push_plugin()
            PUSH["installs"].append(body or {})
            if BUSY_MODE in ("push-refused", "push-old-refused"):
                return self.reply(400, {"detail": "The plugin could not be fetched."})
            if BUSY_MODE == "push-old-dropped":
                try:
                    self.connection.shutdown(2)
                except OSError:
                    pass
                return
            # Long enough for the app to be seen waiting.
            time.sleep(0.2)
            if not plugin["here"]:
                plugin["route"] = PUSH_NEXT
            plugin.update(here=True, disk=PUSH_NEXT)
            reloaded = BUSY_MODE in ("push-hot", "push-old-hot", "push-old-unloaded", "push-ancient-hot")
            if BUSY_MODE in ("push-hot", "push-old-hot", "push-ancient-hot", "push-old-live"):
                plugin["running"] = PUSH_NEXT
            activation = {"name": "hermes-bot-push", "load_error": "ImportError: no module named hermes_bot_push.hooks"} if BUSY_MODE == "push-old-unloaded" else None
            if BUSY_MODE == "push-ancient-mute":
                return self.reply(200, {"ok": True, "plugin_name": "hermes-bot-push", "enabled": True})
            return self.reply(200, {"ok": True, "plugin_name": "hermes-bot-push", "enabled": True, "gateway_reloaded": reloaded, "restart_required": not reloaded,
                                    "activation": activation, "missing_env": []})
        if parts == ["api", "config"] and method == "GET":
            if BUSY_MODE == "browser-old":
                return self.reply(404, {"detail": "Not found"})
            q = parse_qs(url.query)
            profile = (q.get("profile") or ["default"])[0] or "default"
            cfg = BROWSER_SETTINGS["configs"].get(profile)
            if cfg is None:
                return self.reply(404, {"detail": f"Unknown profile {profile}"})
            return self.reply(200, cfg)
        if parts == ["api", "config"] and method == "PUT":
            if BUSY_MODE == "browser-old":
                return self.reply(404, {"detail": "Not found"})
            q = parse_qs(url.query)
            profile = (q.get("profile") or ["default"])[0] or "default"
            cfg = BROWSER_SETTINGS["configs"].get(profile)
            if cfg is None:
                return self.reply(404, {"detail": f"Unknown profile {profile}"})
            incoming = body.get("config") if isinstance(body, dict) else None
            if not isinstance(incoming, dict):
                return self.reply(400, {"detail": "config object required"})
            for section, values in incoming.items():
                if isinstance(values, dict) and isinstance(cfg.get(section), dict):
                    cfg[section].update(values)
                else:
                    cfg[section] = values
            return self.reply(200, {"ok": True})
        if parts == ["api", "gateway", "restart"] and method == "POST":
            plugin = push_plugin()
            PUSH["restarts"] += 1
            plugin["route"] = plugin["disk"]
            # A restart that fails leaves the gateway as it ran, as does one that restarts
            # something else ("push-old-unchanged").
            if BUSY_MODE not in ("push-stuck", "push-old-unchanged"):
                plugin["running"] = plugin["disk"]
            # As where the dashboard is apart from what runs the bots, it goes on answering.
            if BUSY_MODE not in ("push-stuck", "push-foreground"):
                PUSH["gone_until"] = time.time() + (2 if BUSY_MODE not in ("push-lost", "push-old-lost") else 86400)
            return self.reply(200, {"ok": True, "pid": 1, "name": "gateway-restart"})
        if parts == ["api", "actions", "gateway-restart", "status"] and method == "GET":
            if time.time() < PUSH["gone_until"]:
                return self.reply(503, {"detail": "Restarting"})
            return self.reply(200, {"name": "gateway-restart", "running": BUSY_MODE == "push-foreground",
                                    "exit_code": {"push-stuck": 1, "push-foreground": None}.get(BUSY_MODE, 0), "pid": 1, "lines": []})
        if parts == ["api", "providers", "oauth"] and method == "GET":
            return self.reply(200, {"providers": [
                {"id": "nous", "name": "Nous Portal", "flow": "device_code", "docs_url": "https://nous.example/sign-in", "status": {}},
                {"id": "anthropic-oauth", "name": "Claude", "flow": "pkce", "docs_url": "https://claude.example/sign-in", "status": {}},
                {"id": "copilot-external", "name": "Copilot External", "flow": "external", "docs_url": "https://copilot.example", "status": {}},
            ]})
        if len(parts) == 5 and parts[:3] == ["api", "providers", "oauth"] and parts[4] == "start" and method == "POST":
            provider = parts[3]
            if provider == "nous":
                session = "oauth-nous-" + str(len(OAUTH_SESSIONS) + 1)
                OAUTH_SESSIONS[session] = {"provider": provider, "flow": "device_code", "polls": 0, "status": "pending"}
                return self.reply(200, {"session_id": session, "flow": "device_code", "user_code": "WDJB-MJHT", "verification_url": "http://127.0.0.1:9/sign-in", "expires_in": 600, "poll_interval": 1})
            if provider == "anthropic-oauth":
                session = "oauth-claude-" + str(len(OAUTH_SESSIONS) + 1)
                OAUTH_SESSIONS[session] = {"provider": provider, "flow": "pkce", "polls": 0, "status": "pending"}
                return self.reply(200, {"session_id": session, "flow": "pkce", "auth_url": "http://127.0.0.1:9/claude-sign-in", "expires_in": 600, "poll_interval": 0.05})
            return self.reply(400, {"detail": "Unknown or external provider"})
        if len(parts) == 6 and parts[:3] == ["api", "providers", "oauth"] and parts[4] == "poll" and method == "GET":
            provider, session = parts[3], parts[5]
            begun = OAUTH_SESSIONS.get(session)
            if begun is None or begun["provider"] != provider:
                return self.reply(404, {"detail": "Session not found"})
            if begun["status"] == "pending":
                begun["polls"] += 1
                if "oauth-expire" in BUSY_MODE:
                    begun["status"] = "expired"
                # A device-code sign-in approves on its second poll; pkce waits for the pasted code.
                if begun["flow"] == "device_code" and begun["polls"] >= 2:
                    begun["status"] = "approved"
                    global PROVIDER_CONNECTED
                    PROVIDER_CONNECTED = True
                    if not any(row["slug"] == provider for row in PROVIDERS):
                        PROVIDERS.append(oauth_provider_row(provider))
            if begun["status"] == "approved":
                model = "nous-hermes" if provider == "nous" else "claude-sonnet"
                return self.reply(200, {"session_id": session, "status": "approved", "model": model})
            return self.reply(200, {"session_id": session, "status": begun["status"], "error_message": begun.get("error_message", "")})
        if len(parts) == 5 and parts[:3] == ["api", "providers", "oauth"] and parts[4] == "submit" and method == "POST":
            provider = parts[3]
            session = str((body or {}).get("session_id", ""))
            begun = OAUTH_SESSIONS.get(session)
            if begun is None or begun["provider"] != provider or begun["flow"] != "pkce":
                return self.reply(400, {"detail": "Unknown sign-in session"})
            if (body or {}).get("code") == "good":
                begun["status"] = "approved"
                PROVIDER_CONNECTED = True
                if not any(row["slug"] == provider for row in PROVIDERS):
                    PROVIDERS.append(oauth_provider_row(provider))
                return self.reply(200, {"ok": True, "session_id": session, "status": "approved", "model": "claude-sonnet"})
            begun["status"] = "error"
            begun["error_message"] = "Claude did not accept that code."
            return self.reply(200, {"ok": False, "session_id": session, "status": "error", "error_message": begun["error_message"]})
        if len(parts) == 5 and parts[:3] == ["api", "providers", "oauth"] and parts[3] == "sessions" and method == "DELETE":
            session = parts[4]
            if session in OAUTH_SESSIONS:
                OAUTH_SESSIONS[session]["status"] = "cancelled"
                OAUTH_ENDED.append(session)
            return self.reply(200, {"ok": True})
        if parts == ["api", "providers", "validate"] and method == "POST":
            if BUSY_MODE == "validate-slow":
                time.sleep(0.5)
            key_name = str((body or {}).get("key", ""))
            value = str((body or {}).get("value", ""))
            if key_name == "OPENAI_API_KEY":
                return self.reply(200, {"ok": True, "reachable": False, "message": ""})
            if value == "bad":
                return self.reply(200, {"ok": False, "reachable": True, "message": "The provider refused that key."})
            if value == "offline":
                return self.reply(200, {"ok": False, "reachable": False, "message": "The provider could not be reached."})
            return self.reply(200, {"ok": True, "reachable": True, "message": "The provider accepted the key."})
        if BUSY_MODE == "no-sessions" and parts[:2] == ["api", "sessions"] and not (len(parts) == 4 and parts[3] == "messages"):
            return self.reply(404, {"detail": "Not found"})
        if parts == ["api", "sessions"] and method == "GET":
            asked = parse_qs(url.query)
            profile = asked.get("profile", ["default"])[0]
            min_messages = int(asked.get("min_messages", ["0"])[0])
            archived_mode = asked.get("archived", ["exclude"])[0]
            excluded_sources = set(s for s in asked.get("exclude_sources", [""])[0].split(",") if s)
            offset = max(0, int(asked.get("offset", ["0"])[0]))
            limit = max(1, int(asked.get("limit", ["80"])[0]))
            sessions = []
            for row in REGULAR_SESSIONS.values():
                if row.get("profile", "default") != profile:
                    continue
                if row.get("hidden") or (row.get("title") or "").strip() == "Bot Chat":
                    continue
                if archived_mode == "exclude" and row.get("archived"):
                    continue
                if row.get("source") in excluded_sources:
                    continue
                if int(row.get("message_count", 0)) < min_messages:
                    continue
                sessions.append(dict(row))
            sessions.sort(key=lambda r: r.get("last_active") or 0, reverse=True)
            return self.reply(200, {"sessions": sessions[offset:offset + limit]})
        if parts == ["api", "sessions", "search"] and method == "GET":
            asked = parse_qs(url.query)
            q = asked.get("q", [""])[0].strip()
            profile = asked.get("profile", ["default"])[0]
            excluded_sources = set(s for s in asked.get("exclude_sources", [""])[0].split(",") if s)
            limit = max(1, int(asked.get("limit", ["20"])[0]))
            results = []
            if q:
                needle = q.lower()
                for row in sorted(REGULAR_SESSIONS.values(), key=lambda r: r.get("last_active") or 0, reverse=True):
                    # Real Hermes searches archived chats too, and says which they are.
                    if row.get("profile", "default") != profile or row.get("hidden"):
                        continue
                    if (row.get("title") or "").strip() == "Bot Chat" or row.get("source") in excluded_sources:
                        continue
                    title = row.get("title") or ""
                    snippet = ""
                    matched = False
                    if needle in title.lower():
                        matched = True
                        idx = title.lower().find(needle)
                        snippet = title[:idx] + ">>>" + title[idx:idx + len(q)] + "<<<" + title[idx + len(q):]
                    for msg in CHATS.get(row["id"], []):
                        content = msg.get("content") or ""
                        idx = content.lower().find(needle)
                        if idx >= 0:
                            matched = True
                            snippet = content[:idx] + ">>>" + content[idx:idx + len(q)] + "<<<" + content[idx + len(q):]
                            break
                    if matched:
                        results.append({
                            "session_id": row["id"],
                            "title": title,
                            "snippet": snippet,
                            "last_active": row.get("last_active"),
                            "source": row.get("source") or "gui",
                            "model": row.get("model"),
                            "archived": bool(row.get("archived")),
                        })
                        if len(results) >= limit:
                            break
            return self.reply(200, {"results": results})
        # A chat compressed goes on in another session: "reg-older-0" in "reg-older".
        if len(parts) == 4 and parts[:2] == ["api", "sessions"] and parts[3] == "latest-descendant" and method == "GET":
            newest = "reg-older" if parts[2] == "reg-older-0" else parts[2]
            if newest not in REGULAR_SESSIONS:
                return self.reply(404, {"detail": "Session not found"})
            return self.reply(200, {"requested_session_id": parts[2], "session_id": newest, "path": [parts[2]], "changed": newest != parts[2]})
        if len(parts) == 3 and parts[:2] == ["api", "sessions"] and method == "GET":
            row = REGULAR_SESSIONS.get(parts[2])
            # As Hermes answers for one chat, which leaves these out.
            return self.reply(200, {k: v for k, v in row.items() if k not in ("preview", "last_active")}) if row else self.reply(404, {"detail": "Session not found"})
        if len(parts) == 4 and parts[:2] == ["api", "sessions"] and parts[3] == "mutation-snapshot" and method == "GET":
            sid = parts[2]
            if sid in REGULAR_SESSIONS or sid in CHATS:
                return self.reply(200, {"exists": True, "runtime_revision": REVISION.get(sid, 0), "runtime_generation": GENERATION})
            return self.reply(200, {"exists": False})
        if len(parts) == 3 and parts[:2] == ["api", "sessions"] and method == "PATCH":
            sid = parts[2]
            row = REGULAR_SESSIONS.get(sid)
            if row is None:
                return self.reply(404, {"detail": "Session not found"})
            payload = body or {}
            if "expected_revision" in payload and int(payload["expected_revision"]) != REVISION.get(sid, 0):
                return self.reply(409, {"detail": "revision_conflict"})
            if "expected_generation" in payload and int(payload["expected_generation"]) != GENERATION:
                return self.reply(409, {"detail": "generation_conflict"})
            for field in ("title", "pinned", "archived", "unread"):
                if field in payload:
                    row[field] = payload[field]
            REVISION[sid] = REVISION.get(sid, 0) + 1
            tell_all_sessions_changed()
            return self.reply(200, {"ok": True, "session": dict(row)})
        if len(parts) == 3 and parts[:2] == ["api", "sessions"] and method == "DELETE":
            sid = parts[2]
            if sid not in REGULAR_SESSIONS:
                return self.reply(404, {"detail": "Session not found"})
            asked = parse_qs(url.query)
            if "expected_revision" in asked and int(asked["expected_revision"][0]) != REVISION.get(sid, 0):
                return self.reply(409, {"detail": "revision_conflict"})
            if "expected_generation" in asked and int(asked["expected_generation"][0]) != GENERATION:
                return self.reply(409, {"detail": "generation_conflict"})
            REGULAR_SESSIONS.pop(sid, None)
            CHATS.pop(sid, None)
            REVISION[sid] = REVISION.get(sid, 0) + 1
            tell_all_sessions_changed()
            return self.reply(200, {"deleted": True})
        if len(parts) == 4 and parts[:2] == ["api", "sessions"] and parts[3] == "messages" and parts[2] in CHATS:
            # Paged as Hermes pages it: "latest" counts back from the newest, offset first,
            # and gives the page oldest first.
            asked = parse_qs(url.query)
            rows = CHATS[parts[2]]
            limit = min(int(asked.get("limit", ["500"])[0]), 500)
            if BUSY_MODE == "no-send-boundary" and limit == 1:
                return self.reply(503, {"detail": "History temporarily unavailable"})
            offset = int(asked.get("offset", ["0"])[0])
            if asked.get("order", ["latest"])[0] == "latest":
                rows = rows[::-1][offset:][:limit][::-1]
            else:
                rows = rows[offset:][:limit]
            return self.reply(200, {"session_id": parts[2], "messages": rows})
        if url.path == "/api/fs/download":
            # Files a bot hands over with MEDIA:, made up here. Asked for by bot, and by
            # chat when one is named, as the real route is.
            asked = parse_qs(url.query)
            wanted = asked.get("path", [""])[0]
            if "profile" not in asked:
                return self.reply(400, {"detail": "No profile"})
            if "session_id" in asked and asked["session_id"][0] not in CHATS:
                return self.reply(404, {"detail": "Session not found"})
            if wanted == "/demo/kept.env":
                return self.reply(403, {"detail": "Path is outside the managed read boundary"})
            if wanted.split("?")[0] == "/demo/endless.bin":
                # Really endless: pieces are sent until the client goes away, with no size said.
                self.wfile.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n")
                try:
                    while True:
                        self.wfile.write(b"x" * 10_000)
                        self.wfile.flush()
                        time.sleep(0.005)
                except OSError:
                    pass
                return
            if wanted == "/demo/streamed.bin":
                # Finite, but sent without saying how large it is, a piece at a time.
                self.wfile.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n")
                for _ in range(20):
                    self.wfile.write(b"x" * 10_000)
                    self.wfile.flush()
                    time.sleep(0.005)
                return
            if wanted == "/demo/charts/slow.js":
                # A file beside a page that takes its time.
                time.sleep(3)
                return self.reply(404, {"detail": "File not found"})
            if wanted not in FILES:
                return self.reply(404, {"detail": "File not found"})
            kind, data = FILES[wanted]
            name = wanted.rsplit("/", 1)[-1]
            self.wfile.write(f"HTTP/1.1 200 OK\r\nContent-Type: {kind}\r\nContent-Disposition: attachment; filename=\"{name}\"\r\nContent-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)
            return
        self.reply(404, {"detail": "Not found"})

    def new_session(self):
        """A new pair of tokens, lasting SESSION_LASTS seconds."""
        number = len(ACCESS_TOKENS) + 1
        access, refresh = f"access-{number}-{time.time()}", f"refresh-{number}-{time.time()}"
        ACCESS_TOKENS[access] = time.time() + abs(SESSION_LASTS)
        REFRESH_TOKENS.add(refresh)
        # A length given as less than nothing is kept to all the same, while the app is
        # told the token lasts half a day: a gateway whose clock is ahead of the Mac's.
        said = ACCESS_TOKENS[access] if SESSION_LASTS > 0 else time.time() + 43200
        return {"access_token": access, "refresh_token": refresh, "token_type": "Bearer", "expires_at": said, "provider": "basic", "user_id": "tester"}

    def takes(self, ticket, purpose, profile):
        """A pass from the pretend hermes command: right purpose, right bot, never used before."""
        parts = ticket.split(".")
        if len(parts) != 4 or parts[0] != "pass" or parts[1] != purpose or ticket in USED_PASSES:
            return False
        if purpose == "native-http" and parts[2] != profile:
            return False
        USED_PASSES.add(ticket)
        return True

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.wfile.write(f"HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)

    def socket(self, headers, protocol=None):
        global MODEL_OPTIONS_READS, PROFILES_CONFIGURED, REFUSE_META
        self.device_requests = {}
        self.device_results = []
        self.writing = threading.Lock()
        chosen = f"Sec-WebSocket-Protocol: {protocol}\r\n" if protocol else ""
        accept = base64.b64encode(hashlib.sha1((headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        self.wfile.write(f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n{chosen}\r\n".encode())
        # "authority": chats go through the gateway's session authority, as on a gateway that
        # hosts its own listener.
        ready = {"session_authority": True} if BUSY_MODE in ("authority", "browser-live", "browser-paired-mac") else {}
        # "+late-ready" after a mode: the greeting comes a moment after the connection opens.
        if LATE_READY:
            time.sleep(LATE_READY)
        self.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "gateway.ready", "payload": ready}})
        SOCKETS.add(self)
        while True:
            head = self.rfile.read(2)
            if len(head) < 2 or head[0] & 0x0F == 8:
                SOCKETS.discard(self)
                return
            length = head[1] & 0x7F
            if length == 126:
                length = struct.unpack(">H", self.rfile.read(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self.rfile.read(8))[0]
            mask = self.rfile.read(4)
            data = bytes(byte ^ mask[i % 4] for i, byte in enumerate(self.rfile.read(length)))
            if head[0] & 0x0F == 9:  # ping
                self.wfile.write(bytes([0x8A, len(data)]) + data)
            if head[0] & 0x0F != 1:
                continue
            frame = json.loads(data)
            if "method" not in frame and isinstance(frame.get("id"), str) and ("result" in frame or "error" in frame):
                # An app answering one of our questions.
                entry = REQUESTS.get(frame["id"])
                if entry is not None and entry["kind"] == "request" and not entry["event"].is_set():
                    entry["result"] = frame.get("result") if "error" not in frame else {"error": frame["error"]}
                    entry["event"].set()
                elif entry is None and frame["id"].startswith("srq-auto-"):
                    note_answer(AUTO.pop(frame["id"], "?"), frame.get("result") if "error" not in frame else {"error": frame["error"]})
                continue
            method, params = frame.get("method"), frame.get("params") or {}
            chat_id = str(params.get("session_id", "")).removeprefix("live-")
            if WALLET and method == "plugin.hermie-device.wallet":
                self.result(frame, WALLET.rpc(params))
            elif WALLET and WALLET.ledger is not None and method == "plugin.hermie-device.checkout":
                self.result(frame, WALLET.checkout_rpc(params))
            elif BUSY_MODE == "authority" and method == "plugin.hermie-device.describe":
                self.result(frame, DEVICE_POLICY)
            elif BUSY_MODE == "authority" and method == "plugin.hermie-device.capabilities":
                self.result(frame, {"ok": True, "version": "0.12.0", "tools": ["hermie_mac", "hermie_phone"], "browser_view": True})
            elif BUSY_MODE == "browser-live" and method == "plugin.hermie-device.capabilities":
                self.result(frame, {"ok": True, "version": "0.13.0", "tools": ["hermie_mac", "hermie_phone"], "browser_view": True, "mac_browser": False})
            elif BUSY_MODE == "browser-live" and method == "plugin.hermie-device.browser":
                self.result(frame, browser_watch_rpc(params))
            elif BUSY_MODE == "browser-paired-mac" and method == "plugin.hermie-device.capabilities":
                self.result(frame, {
                    "ok": True,
                    "version": "0.14.0",
                    "tools": ["hermie_mac", "hermie_phone", "hermie_phone_browser"],
                    "browser_view": True,
                    "mac_browser": True,
                    "phone_browser": True,
                })
            elif BUSY_MODE == "browser-paired-mac" and method == "plugin.hermie-device.mac_browser":
                self.result(frame, mac_browser_fixture_rpc(params))
            elif BUSY_MODE == "browser-paired-mac" and method == "plugin.hermie-device.mac_host":
                self.result(frame, {"ok": True, "macs": []})
            elif method == "display.status" and BUSY_MODE != "browser-old":
                self.result(frame, dict(BROWSER_SETTINGS["desktop"]))
            elif method == "display.start" and BUSY_MODE != "browser-old":
                d = BROWSER_SETTINGS["desktop"]
                if not d["supported"] or not d["installed"]:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5300, "message": "Screen packages not installed"}})
                else:
                    d["running"] = True
                    d["display"] = ":20"
                    self.result(frame, dict(d))
            elif method == "display.stop" and BUSY_MODE != "browser-old":
                d = BROWSER_SETTINGS["desktop"]
                d["running"] = False
                d["display"] = None
                self.result(frame, dict(d))
            elif method == "display.install" and BUSY_MODE != "browser-old":
                d = BROWSER_SETTINGS["desktop"]
                if not d["supported"]:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5300, "message": "Bot Desktop runs on Linux gateway hosts only"}})
                else:
                    profile_key = "/opt/data"
                    self.result(frame, {"started": True, "command": d["install_command"], "profile_key": profile_key})
                    def run_install(conn=self, pkey=profile_key):
                        time.sleep(0.05)
                        if BUSY_MODE in ("browser-docker", "browser-docker-nosudo"):
                            conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.log", "payload": {"profile_key": pkey, "line": f"install needs root and this host has no sudo; run on the host as root: {(d['install_command'] or '').removeprefix('sudo ')}"}}})
                            conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.done", "payload": {"profile_key": pkey, "code": -2, "status": dict(d)}}})
                            return
                        rid = "srq-display-" + uuid.uuid4().hex[:8]
                        wait = threading.Event()
                        slot = {"id": rid, "method": "display.install.sudo", "chat": "", "kind": "request", "event": wait, "result": None}
                        REQUESTS[rid] = slot
                        conn.send({"jsonrpc": "2.0", "id": rid, "method": "display.install.sudo", "params": {"profile_key": pkey}})
                        wait.wait(timeout=10)
                        REQUESTS.pop(rid, None)
                        res = slot.get("result") or {}
                        note_answer("display.install.sudo", res)
                        pw = res.get("value", "") if isinstance(res, dict) else ""
                        if not pw:
                            conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.done", "payload": {"profile_key": pkey, "code": -1, "status": dict(d)}}})
                            return
                        if BUSY_MODE == "browser-linux-install-fail":
                            conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.log", "payload": {"profile_key": pkey, "line": "E: Unable to locate package tigervnc-standalone-server"}}})
                            conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.done", "payload": {"profile_key": pkey, "code": 100, "status": dict(d)}}})
                            return
                        conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.log", "payload": {"profile_key": pkey, "line": "Setting up tigervnc-standalone-server..."}}})
                        if BUSY_MODE == "browser-linux-install-drop":
                            time.sleep(0.05)
                            try:
                                conn.connection.shutdown(2)
                            except OSError:
                                pass
                            time.sleep(0.05)
                            d["installed"] = True
                            d["missing"] = []
                            d["install_command"] = None
                            return
                        time.sleep(0.05)
                        d["installed"] = True
                        d["missing"] = []
                        d["install_command"] = None
                        conn.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "display.install.done", "payload": {"profile_key": pkey, "code": 0, "status": dict(d)}}})
                    threading.Thread(target=run_install, daemon=True).start()
            elif BUSY_MODE == "devices" and method == "hermie.device.describe":
                self.result(frame, DEVICE_AUDIENCE)
            elif BUSY_MODE == "devices" and method == "hermie.device.audit":
                self.result(frame, self.device_results)
            elif BUSY_MODE == "devices" and method == "hermie.device.result":
                key = (chat_id, params.get("id"))
                waiting = self.device_requests.get(key)
                accepted = bool(waiting and not waiting["done"].is_set() and params.get("audience") == DEVICE_AUDIENCE)
                if accepted:
                    waiting["result"] = params.get("result")
                    self.device_results.append(waiting["result"])
                    waiting["done"].set()
                self.result(frame, {"accepted": accepted})
            elif method == "profiles.list":
                if getattr(self, "fail_lists", False):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5001, "message": "could not list profiles"}})
                elif BUSY_MODE == "approvals-stale-bookend" and getattr(self, "read_approvals", False):
                    # Holds the post-readback list snapshot while a newer refresh can overtake it.
                    self.read_approvals = False
                    snapshot = listing()
                    threading.Thread(target=lambda frame=frame, snapshot=snapshot: (time.sleep(0.8), self.result(frame, snapshot)), daemon=True).start()
                else:
                    self.result(frame, listing())
            elif method == "client.capabilities":
                self.answers = bool(params.get("server_requests"))
                self.result(frame, {"server_requests": ["approval", "clarify", "secret", "sudo"], "declines_not_shown": True, "canonical_clarify_batch": True})
            elif method == "session.active_list":
                # The chats whose bots are at work: waiting on a person when a question is open.
                rows = []
                for chat_id, lock in BUSY.items():
                    if not lock.locked():
                        continue
                    # The session authority lists one bot's chats: the one named, else the main bot's.
                    if chat_id in REGULAR_SESSIONS:
                        owner = REGULAR_SESSIONS[chat_id].get("profile") or "default"
                        title = REGULAR_SESSIONS[chat_id].get("title") or ""
                    else:
                        owner = next((row["name"] for row in BOTS if chat_id in ((row.get("canonical_session") or {}).get("id"), (row.get("canonical_session") or {}).get("resolved_id"))), "default")
                        title = "Bot Chat"
                    if BUSY_MODE == "authority" and owner != (params.get("profile") or "default"):
                        continue
                    asking = any(e["chat"] == chat_id and not e["event"].is_set() for e in REQUESTS.values()) \
                        or any(c["chat"] == chat_id and not c["op"].get("settled") for c in CONNECTIONS.values())
                    rows.append({"id": "live-" + chat_id, "session_key": chat_id, "status": "waiting" if asking else "working", "title": title})
                if BUSY_MODE == "active-slow":
                    # "active-slow": the list is as it was when asked, and comes 4 s later, so
                    # more can happen meanwhile; the connection is not held up for it.
                    threading.Thread(target=lambda frame=frame, rows=rows: (time.sleep(4), self.result(frame, {"sessions": rows})), daemon=True).start()
                else:
                    self.result(frame, {"sessions": rows})
            elif method == "connectors.catalog" and BUSY_MODE == "cards":
                self.result(frame, {"connectors": [{"slug": "petal", "name": "Petal",
                    "logo_url": "data:image/webp;base64," + base64.b64encode(FILES["/demo/flower.webp"][1]).decode()}]})
            elif method in ("connection.respond", "connectors.connect", "connectors.operation.status"):
                owner = params.get("owner") or {}
                if method != "connectors.connect":
                    card = CONNECTIONS.get(params.get("op_id"))
                else:
                    card = next((c for c in CONNECTIONS.values() if "live-" + c["chat"] == owner.get("session_id") and not c["op"].get("settled")), None)
                if card is None or card["op"].get("settled") or owner.get("session_id") != "live-" + card["chat"]:
                    # As the real gateway: a closed or unknown operation is UNKNOWN_OPERATION.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {
                        "code": 4004, "message": "No open operation with that op_id.", "data": {"reason": "UNKNOWN_OPERATION"}
                    }})
                    continue
                if method == "connectors.operation.status":
                    self.result(frame, connection_view(card["op"]))
                    continue
                if method == "connectors.connect":
                    refusal = self.connection_retry(card, params.get("connectors") or [], params.get("reconnect"))
                    if refusal:
                        code, reason, message = refusal
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {
                            "code": code, "message": message, "data": {"reason": reason}
                        }})
                    else:
                        self.result(frame, connection_view(card["op"]))
                    continue
                settled = self.connection_respond(card, params.get("result") or {})
                self.result(frame, {"status": "ok", "settled": settled})
            elif method == "clarify.lock":
                # One answer of a set, locked before the rest; the set's own answer comes later.
                entry = REQUESTS.get(params.get("request_id"))
                if entry is None or entry["method"] != "clarify":
                    self.result(frame, {"status": "expired"})
                else:
                    ANSWERS.append({"method": "clarify.lock", "question": params.get("question_id"), "answer": params.get("answer")})
                    self.result(frame, {"status": "ok", "remaining": []})
            elif method in ("approval.respond", "clarify.respond") and BUSY_MODE == "authority":
                entry = REQUESTS.get(params.get("prompt_id"))
                field = "choice" if method == "approval.respond" else "answer"
                if entry is None or entry["kind"] != "prompt":
                    self.result(frame, {"status": "already_resolved", "prompt_id": params.get("prompt_id")})
                elif params.get("execution_generation") != entry["generation"] or field not in params:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "invalid_params"}})
                else:
                    entry["result"] = {field: params[field]}
                    # As the real session authority does: the prompt is published as settled
                    # while the answer is handled, before the reply to it goes out.
                    entry["settled"] = True
                    entry["emit"](entry["method"] + ".settled", {"prompt_id": entry["id"], "execution_generation": GENERATION})
                    entry["event"].set()
                    self.result(frame, {"status": "resolved", "prompt_id": params["prompt_id"]})
            elif method in ("profiles.configure", "cli.exec") and BUSY_MODE in ("no-edits", "groups-no-edits"):
                # A gateway that lists bots but cannot change or delete them.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
            elif method == "profiles.describe" and BUSY_MODE != "no-describe":
                row = next((row for row in BOTS if row["name"] == params.get("name")), None)
                if row is None:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4004, "message": "profile not found"}})
                else:
                    kept = PERSONALITY.get(row["name"], {"description": "", "soul": ""})
                    self.result(frame, {"name": row["name"], "description": kept["description"], "soul": kept["soul"],
                                        "model": {"provider": "demo", "default": "demo-model"}, "skills": [], "toolsets": [], "mcp_servers": []})
            elif method == "session.stats" and chat_id in CHATS and BUSY_MODE == "authority":
                # The session authority's own name for it, with the counts named as it names them.
                calls, tokens = USAGE.get(chat_id, [0, 0])
                used = min(200000, 61000 + 3500 * calls) if calls else 0
                self.result(frame, {"api_calls": calls, "total_tokens": tokens, "input_tokens": tokens - 400 * calls, "output_tokens": 400 * calls,
                                    "context_tokens": used, "context_length": 200000, "last_prompt_tokens": used, "model": "demo-model", "provider": "demo"})
            elif method == "session.usage" and chat_id in CHATS and BUSY_MODE not in ("no-usage", "authority"):
                calls, tokens = USAGE.get(chat_id, [0, 0])
                if calls == 0:
                    # As the real gateway does before the agent has called the model.
                    self.result(frame, {"model": "demo-model", "calls": 0, "input": 0, "output": 0, "total": 0, "context_max": 200000})
                else:
                    used = min(200000, 61000 + 3500 * calls)
                    self.result(frame, {"model": "demo-model", "calls": calls, "input": tokens - 400 * calls, "output": 400 * calls, "total": tokens,
                                        "context_used": used, "context_max": 200000, "context_percent": round(used / 2000)})
            elif method == "cli.exec" and (params.get("argv") or [])[2:4] == ["sessions", "refresh-prompts"]:
                argv = params["argv"]
                if BUSY_MODE == "no-refresh":
                    self.result(frame, {"blocked": False, "code": 2, "output": "hermes: error: invalid choice: 'refresh-prompts'\n"})
                else:
                    def refreshed(frame=frame, argv=argv):
                        # "slow-refresh": the command takes a while, as a real one starting Python does.
                        if BUSY_MODE == "slow-refresh":
                            time.sleep(1)
                        REFRESHES.append(f"{argv[1]} {argv[5]}")
                        ORDER.append("refresh")
                        self.result(frame, {"blocked": False, "code": 0, "output": json.dumps({"epoch": len(REFRESHES), "session_id": argv[5], "sessions": 1})})
                    threading.Thread(target=refreshed, daemon=True).start()
            elif method.startswith("groups."):
                if BUSY_MODE.startswith("groups"):
                    group_call(self, frame, method, params)
                else:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
            elif method == "cron.manage":
                jobs = ROUTINES.get(params.get("profile"), [])
                action = params.get("action")
                if action in ("pause", "resume") and BUSY_MODE in ("spaces", "teamwork"):
                    job = next((j for j in jobs if j["job_id"] == params.get("name")), None)
                    if job:
                        job.update(enabled=action == "resume", state="paused" if action == "pause" else "scheduled")
                        self.result(frame, {"success": True, "job": job.copy()})
                    else:
                        self.result(frame, {"success": False, "error": "No such routine"})
                else:
                    self.result(frame, {"success": True, "jobs": jobs, "count": len(jobs), "scoped": params.get("profile")})
            elif method == "cli.exec":
                argv = params.get("argv") or []
                row = next((row for row in BOTS if argv[:2] == ["profile", "delete"] and len(argv) > 2 and row["name"] == argv[2]), None)
                if row is None or row["is_default"]:
                    self.result(frame, {"blocked": False, "code": 1, "output": "No such profile, or it is the default one.\n"})
                else:
                    BOTS.remove(row)
                    CHATS.pop((row.get("canonical_session") or {}).get("id"), None)
                    if BUSY_MODE == "untidy-delete":
                        # As a real gateway did: the bot is gone, but clearing up after it failed.
                        self.result(frame, {"blocked": False, "code": 1, "output": "Profile: x\n\nThis will permanently delete:\n  everything\nError: Could not remove profile directory: Directory not empty.\n\ninstall out of sync\n"})
                    elif BUSY_MODE == "approvals-uncertain-delete":
                        # Uncertain delete followed by failing profiles.list while socket stays open.
                        self.fail_lists = True
                        self.result(frame, {"blocked": False, "code": 1, "output": "Error: cleanup timed out\n"})
                    else:
                        self.result(frame, {"blocked": False, "code": 0, "output": "Deleted.\n"})
            elif method == "profiles.create" and BUSY_MODE == "no-bots":
                # A gateway that cannot make bots, to see the app stop offering to.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
            elif method == "profiles.create":
                name = str(params.get("name", ""))
                if not name or any(row["name"] == name for row in BOTS):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4000, "message": f"Profile {name!r} already exists"}})
                else:
                    BOTS.append({"name": name, "is_default": False, "model": "orbit-mini", "provider": "northwind", "description": "", "display_name": "", "ui_meta": {}})
                    # As Hermes does (hermes_cli/config_defaults.py), a new bot starts at the default mode.
                    APPROVAL_MODES[name] = "smart"
                    REVISIONS.pop(name, None)
                    self.result(frame, {"ok": True, "name": name, "path": "/pretend/" + name, "mirrored": {}})
            elif method == "setup.status":
                if BUSY_MODE == "provider-unsupported":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                else:
                    if BUSY_MODE == "provider-slow":
                        time.sleep(5)
                    if "provider-status-slow" in BUSY_MODE:
                        time.sleep(0.5)
                    configured = True
                    if "no-provider" in BUSY_MODE:
                        configured = PROVIDER_CONNECTED
                    self.result(frame, {"provider_configured": configured})
            elif method == "setup.runtime_check":
                if BUSY_MODE in ("provider-unsupported", "runtime-unsupported"):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                elif ("no-provider" in BUSY_MODE or "fresh-install" in BUSY_MODE) and not PROVIDER_CONNECTED:
                    self.result(frame, {"ok": False, "error": "Hermes is not connected to any AI provider yet."})
                else:
                    self.result(frame, {"ok": True, "provider": "northwind", "model": "orbit-mini"})
            elif method == "model.save_key":
                slug = str(params.get("slug", ""))
                key = str(params.get("api_key", ""))
                rows = PROVIDERS + unconfigured_provider_rows()
                row = next((row for row in rows if row["slug"] == slug and row.get("auth_type") == "api_key"), None)
                if row is None:
                    row = next((row for row in rows if row["slug"] == slug), None)
                if not key:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "api_key is required"}})
                elif row is None:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "unknown provider"}})
                elif row.get("auth_type") != "api_key":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4003, "message": "not an api-key provider"}})
                elif not row.get("key_env"):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4004, "message": "provider has no env var"}})
                else:
                    saved = key_provider_row(slug)
                    SAVED_KEY_PROVIDERS.append(slug)
                    PROVIDERS[:] = [existing for existing in PROVIDERS if existing["slug"] != slug] + [saved]
                    globals()["PROVIDER_CONNECTED"] = True
                    self.result(frame, {"provider": saved})
            elif method in ("model.options", "config.get", "config.set") and BUSY_MODE == "no-models":
                # A gateway that cannot list models or read a bot's settings.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
            elif method == "model.options":
                MODEL_OPTIONS_READS += 1
                if "model-options-slow" in BUSY_MODE:
                    time.sleep(0.5)
                if "model-options-gated" in BUSY_MODE and MODEL_OPTIONS_HOLD_ENABLED.is_set():
                    MODEL_OPTIONS_RELEASE.wait()
                # "unscoped": as Hermes before 0.21.6, the main bot's model whichever is named.
                asked = "default" if BUSY_MODE == "unscoped" else (params.get("profile") or "default")
                row = next((row for row in BOTS if row["name"] == asked), None)
                current = {"model": row["model"], "provider": row["provider"]} if row else {}
                providers = list(PROVIDERS)
                if params.get("include_unconfigured"):
                    providers += [row for row in unconfigured_provider_rows() if not any(existing["slug"] == row["slug"] for existing in providers)]
                self.result(frame, {"providers": providers, **current})
            elif method in ("config.get", "config.set") and BUSY_MODE != "unscoped" and params.get("profile") \
                    and not any(row["name"] == params["profile"] for row in BOTS):
                # A bot that is not there is refused, as Hermes since 0.21.6 does.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4064, "message": f"Profile '{params['profile']}' does not exist."}})
            elif method == "config.get" and params.get("key") == "reasoning":
                # "unscoped": as Hermes before 0.21.6, which takes no notice of the bot named.
                name = "default" if BUSY_MODE == "unscoped" else params.get("profile") or "default"
                value = SESSION_REASONING[chat_id] if (chat_id and chat_id in SESSION_REASONING) else REASONING.get(name, "medium")
                self.result(frame, {"value": value, "display": "show"})
            elif method == "config.set" and params.get("key") == "reasoning":
                name, value = params.get("profile") or "default", str(params.get("value", "")).lower()
                if BUSY_MODE == "unscoped":
                    name = "default"
                if name in MANAGED:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4030, "message": "Cannot set 'agent.reasoning_effort': it is managed by your administrator (/etc/hermes/managed.yaml) and cannot be changed. Contact your administrator to modify it."}})
                elif value not in ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": f"unknown reasoning value: {value}"}})
                elif params.get("scope") == "session" and chat_id in CHATS:
                    SESSION_REASONING[chat_id] = value
                    REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
                    self.result(frame, {"key": "reasoning", "value": value, "scope": "session"})
                else:
                    if "settings-write-held" in BUSY_MODE:
                        def slowed(frame=frame, name=name, value=value):
                            SETTINGS_WRITE_RELEASE.wait()
                            REASONING[name] = value
                            self.result(frame, {"key": "reasoning", "value": value})
                        threading.Thread(target=slowed, daemon=True).start()
                        continue
                    REASONING[name] = value
                    self.result(frame, {"key": "reasoning", "value": value})
            elif method == "config.set" and params.get("key") == "model" and chat_id in CHATS:
                raw_val = str(params.get("value", ""))
                tokens = raw_val.split()
                model_name = tokens[0] if tokens else ""
                provider_name = ""
                if "--provider" in tokens:
                    p_idx = tokens.index("--provider")
                    if p_idx + 1 < len(tokens):
                        provider_name = tokens[p_idx + 1]
                known = any(p["slug"] == provider_name and p.get("authenticated") and model_name in p["models"] for p in PROVIDERS)
                if not known:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": f"Unknown model: {model_name}"}})
                elif (provider_name, model_name) == COSTLY and not params.get("confirm_expensive_model"):
                    self.result(frame, {"ok": True, "confirm_required": True,
                                        "confirm_message": "Orbit Max costs about five times as much per reply as Orbit Mini."})
                else:
                    SESSION_MODELS[chat_id] = (provider_name, model_name)
                    if chat_id in REGULAR_SESSIONS:
                        REGULAR_SESSIONS[chat_id]["model"] = model_name
                        REGULAR_SESSIONS[chat_id]["billing_provider"] = provider_name
                    REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
                    self.result(frame, {"key": "model", "value": model_name, "provider": provider_name, "scope": "session"})
            elif method in ("config.get", "config.set") and params.get("key") == "approvals.mode" and BUSY_MODE == "no-config":
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "unknown config key: approvals.mode"}})
            elif method == "config.get" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-readback-fails" and APPROVAL_MODES:
                # "approvals-readback-fails": a change goes through, and reading it back then fails.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5001, "message": "could not read config"}})
            elif method == "config.get" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-readback-unsupported" and APPROVAL_MODES:
                # "approvals-readback-unsupported": a change goes through, and reading it back is refused as unsupported.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "unknown config key: approvals.mode"}})
            elif method == "config.set" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-set-refused":
                # "approvals-set-refused": every change of it is refused, as a pinned key is.
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4030, "message": "approvals.mode is managed"}})
            elif method == "config.set" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-drop-on-set":
                # "approvals-drop-on-set": the first write drops the socket before answering.
                ANSWERS.append({"method": "config.set", "profile": params.get("profile") or "default", "value": params.get("value")})
                SOCKETS.discard(self)
                return
            elif method == "config.set" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-hang-on-set":
                # "approvals-hang-on-set": never answers config.set, so a client's timeout fires.
                ANSWERS.append({"method": "config.set", "profile": params.get("profile") or "default", "value": params.get("value")})
                continue
            elif method == "config.set" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-refuse-then-hang":
                # "approvals-refuse-then-hang": the first write is refused as a pinned key is, and
                # every later one is never answered, so a change stops after a refusal.
                APPROVALS_HUNG.append(True)
                if len(APPROVALS_HUNG) == 1:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4030, "message": "approvals.mode is managed"}})
                continue
            elif method == "config.get" and params.get("key") == "approvals.mode" and BUSY_MODE == "approvals-hang-once" and not APPROVALS_HUNG:
                # "approvals-hang-once": the first reading of it is never answered, as a gateway
                # that passes out for a moment; every later one is.
                APPROVALS_HUNG.append(True)
                continue
            elif method in ("config.get", "config.set") and params.get("key") == "approvals.mode":
                name = "default" if BUSY_MODE == "unscoped" else (params.get("profile") or "default")
                if BUSY_MODE == "approvals-slow":
                    # "approvals-slow": each reading or change pauses, so another can come meanwhile.
                    time.sleep(0.5)
                if method == "config.set":
                    if params.get("value") not in ("manual", "smart", "off"):
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "unknown approval mode"}})
                        continue
                    APPROVAL_MODES[name] = params["value"]
                    if BUSY_MODE == "approvals-slow":
                        # Which writes came, in order, so a test can tell none was made twice or out of turn.
                        ANSWERS.append({"method": "config.set", "profile": name, "value": params["value"]})
                elif BUSY_MODE == "approvals-stale-bookend":
                    self.read_approvals = True
                self.result(frame, {"key": "approvals.mode", "value": APPROVAL_MODES.get(name, "manual")})
            elif method == "profiles.configure":
                PROFILES_CONFIGURED += 1
                row = next((row for row in BOTS if row["name"] == params.get("name")), None)
                if row is None:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4004, "message": "profile not found"}})
                elif "ui_meta_expected_revisions" in params and not keeps_revisions():
                    # An older gateway checks every call's fields and refuses one it does not know.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4000, "message": "invalid params"}})
                elif BUSY_MODE in ("not-kept", "groups-not-kept") or (REFUSE_META > 0 and isinstance(params.get("ui_meta"), dict)):
                    if "not-kept" not in BUSY_MODE:
                        REFUSE_META -= 1
                    # A gateway that answers but says it kept none of it, as a real one can.
                    self.result(frame, {"ok": True, "applied": {"ui_meta": False}})
                else:
                    applied = {}
                    # Merged key by key, as the real gateway does: one app's key leaves another's alone.
                    if isinstance(params.get("ui_meta"), dict):
                        applied.update(keep_notes(row, params["ui_meta"], params.get("ui_meta_expected_revisions")))
                    model, provider = params.get("model"), params.get("provider")
                    if model and provider:
                        known = any(p["slug"] == provider and p.get("authenticated") and model in p["models"] for p in PROVIDERS)
                        if (provider, model) == COSTLY and not params.get("confirm_expensive_model"):
                            self.result(frame, {"ok": True, "applied": applied, "confirm_required": True,
                                                "confirm_message": "Orbit Max costs about five times as much per reply as Orbit Mini."})
                            continue
                        if known:
                            row["model"], row["provider"] = model, provider
                        applied["model"] = known
                    kept = PERSONALITY.setdefault(row["name"], {"description": "", "soul": ""})
                    for part in ("description", "soul"):
                        if isinstance(params.get(part), str):
                            # "unsaved": a gateway that answers success having saved nothing, as
                            # the real one does when it could not write the file.
                            applied[part] = BUSY_MODE != "unsaved"
                            if applied[part]:
                                kept[part] = params[part].strip() if part == "description" else params[part]
                                if part == "description":
                                    row["description"] = kept[part]
                    self.result(frame, {"ok": all(applied.values()), "applied": applied})
            elif method == "session.create":
                row = next((row for row in BOTS if row["name"] == params.get("profile")), None)
                if row is None:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4004, "message": "profile not found"}})
                elif params.get("hidden") is False:
                    if BUSY_MODE == "no-sessions":
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                        continue
                    # The same key again answers with the chat it made, as real Hermes does.
                    made_key = params.get("idempotency_key") or params.get("request_id")
                    if made_key and made_key in CREATED_BY_KEY:
                        made = CREATED_BY_KEY[made_key]
                        OPEN.setdefault(made, set()).add(self)
                        self.result(frame, {"session_id": "live-" + made, "stored_session_id": made, "message_count": len(CHATS.get(made, [])), "messages": []})
                        continue
                    new_id = f"reg-{next(ROW_IDS)}"
                    if made_key:
                        CREATED_BY_KEY[made_key] = new_id
                    CHATS[new_id] = []
                    now = time.time()
                    model_name = params.get("model") or row["model"]
                    provider_name = params.get("provider") or row["provider"]
                    if model_name and provider_name:
                        SESSION_MODELS[new_id] = (provider_name, model_name)
                    reasoning = params.get("reasoning") or params.get("reasoning_effort")
                    if reasoning:
                        SESSION_REASONING[new_id] = str(reasoning).lower()
                    REGULAR_SESSIONS[new_id] = {
                        "id": new_id,
                        "profile": row["name"],
                        "title": (params.get("title") or "").strip(),
                        "preview": "",
                        "started_at": now,
                        "last_active": now,
                        "message_count": 0,
                        "model": model_name,
                        "source": params.get("source") or "gui",
                        "pinned": False,
                        "archived": False,
                        "unread": False,
                        "hidden": False,
                    }
                    if BUSY_MODE == "lost-creation" and len(CREATED_BY_KEY) == 1:
                        self.connection.shutdown(2)
                        return
                    OPEN.setdefault(new_id, set()).add(self)
                    self.result(frame, {"session_id": "live-" + new_id, "stored_session_id": new_id, "message_count": 0, "messages": []})
                elif row.get("canonical_session"):
                    # One chat per bot under the one title; a second is refused when it is titled.
                    self.pending_title_refusal = True
                    self.result(frame, {"session_id": "live-stray", "stored_session_id": "stray", "message_count": 0, "messages": []})
                else:
                    new_id = "chat-" + row["name"]
                    CHATS[new_id] = []
                    row["canonical_session"] = {"id": new_id, "title": params.get("title") or "", "preview": "", "last_active": time.time(), "message_count": 0}
                    OPEN.setdefault(new_id, set()).add(self)
                    self.result(frame, {"session_id": "live-" + new_id, "stored_session_id": new_id, "message_count": 0, "messages": []})
            elif method == "session.branch_stored":
                if BUSY_MODE == "no-sessions":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                else:
                    parent_id = str(params.get("parent_session_id", "")).removeprefix("live-")
                    new_id = self.branch_session(parent_id, params.get("profile") or "default")
                    if new_id is None:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4004, "message": "session not found"}})
                    else:
                        self.result(frame, {"session_id": "live-" + new_id, "stored_session_id": new_id, "message_count": len(CHATS[new_id])})
            elif method == "session.title":
                if getattr(self, "pending_title_refusal", False):
                    self.pending_title_refusal = False
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4000, "message": "title already in use"}})
                else:
                    self.result(frame, {"ok": True})
            elif method == "session.resume" and chat_id in CHATS and FAIL_RESUMES.get(chat_id, 0) > 0 and chat_id not in STALE_RESUME:
                RESUMES[chat_id] = RESUMES.get(chat_id, 0) + 1
                if FAIL_RESUMES[chat_id] == 2:
                    self.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "message.complete", "session_id": "live-" + chat_id, "payload": {"text": "", "status": "complete"}}})
                FAIL_RESUMES[chat_id] -= 1
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5000, "message": "busy"}})
            elif method == "session.resume" and chat_id in CHATS:
                OPEN.setdefault(chat_id, set()).add(self)
                waiting = [entry for entry in REQUESTS.values() if entry["chat"] == chat_id and not entry["event"].is_set()]
                reply = {"session_id": "live-" + chat_id, "message_count": len(CHATS[chat_id]), "messages": [], "running": chat_id in BUSY and BUSY[chat_id].locked(),
                         "revision": REVISION.get(chat_id, 0), "execution_generation": GENERATION,
                         "open_requests": [{"id": e["id"], "method": e["method"], "params": e["params"]} for e in waiting if e["kind"] == "request"]}
                if BUSY_MODE == "authority":
                    reply.update(prompts=[e["prompt"] for e in waiting if e["kind"] == "prompt"])
                card = next((c for c in CONNECTIONS.values() if c["chat"] == chat_id and not c["op"].get("settled")), None)
                if card is not None:
                    reply["pending_connection"] = connection_request_payload(card["op"])
                RESUMES[chat_id] = RESUMES.get(chat_id, 0) + 1
                stale = {"id": "srq-stale", "method": "approval", "params": {"session_id": "live-" + chat_id, "request_id": "a-stale", "command": "echo answered elsewhere"}}
                if chat_id in STALE_RESUME:
                    STALE_RESUME.discard(chat_id)
                    self.send({"jsonrpc": "2.0", "method": "event", "params": {"type": "message.complete", "session_id": "live-" + chat_id, "payload": {"text": "", "status": "complete"}}})
                    reply["open_requests"] = reply["open_requests"] + [stale]
                elif chat_id in STILL_ASKED:
                    reply["open_requests"] = reply["open_requests"] + [stale]
                self.result(frame, reply)
            elif method == "image.attach_bytes" and chat_id in CHATS:
                # A picture queued for the next message in this chat, as the real gateway does.
                if BUSY_MODE == "no-attachments":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                    continue
                data = base64.b64decode(params.get("content_base64", ""))
                if len(data) > 25 * 1024 * 1024:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4013, "message": "image too large"}})
                    continue
                number = len(FILES) + 1
                if BUSY_MODE == "authority":
                    # Only held, as the session authority does: nothing waits in the chat. Its
                    # kind is by the name's ending, and a BMP is not one it takes.
                    ending = str(params.get("filename", "")).rsplit(".", 1)[-1].lower()
                    kind = {"png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"}.get(ending)
                    if kind is None:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                        continue
                    path = f"/demo/cache/images/upload_{next(HELD_COUNT)}.{ending}"
                    HELD[path] = (kind, data)
                    self.result(frame, {"attached": True, "path": path, "mime": kind, "name": path.rsplit("/", 1)[-1], "count": 1, "text": f"[User attached image: {path.rsplit('/', 1)[-1]}]"})
                    continue
                path = f"/demo/images/upload_{number}.png"
                FILES[path] = ("image/png", data)
                if "late" in str(params.get("filename", "")):
                    # The connection goes while the gateway is still at work on it, and the
                    # picture is queued only after whoever asks next has been told the count.
                    LATE.setdefault(chat_id, []).append(path)
                    SOCKETS.discard(self)
                    return
                QUEUED.setdefault(chat_id, []).append(path)
                if "lost" in str(params.get("filename", "")):
                    # Taken, but the sender never hears so.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5000, "message": "lost on the way back"}})
                    continue
                self.result(frame, {"attached": True, "path": path, "name": path.rsplit("/", 1)[-1], "count": len(QUEUED[chat_id]), "text": f"[User attached image: upload_{number}.png]"})
            elif method == "image.detach" and chat_id in CHATS:
                if BUSY_MODE in ("no-attachments", "authority"):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                    continue
                def detach(frame=frame, params=params, chat_id=chat_id):
                    before = len(QUEUED.get(chat_id, []))
                    QUEUED[chat_id] = [p for p in QUEUED.get(chat_id, []) if p != params.get("path")]
                    self.result(frame, {"detached": len(QUEUED[chat_id]) != before, "count": len(QUEUED[chat_id])})
                    QUEUED[chat_id] += LATE.pop(chat_id, [])
                # Slowly, and not in turn, when asked: a message sent meanwhile gets ahead.
                if BUSY_MODE == "slow-detach":
                    threading.Timer(0.4, detach).start()
                else:
                    detach()
            elif method == "session.close" and chat_id in CHATS:
                if BUSY_MODE == "no-attachments":
                    # Here nothing waits, so nothing should need the chat closed.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5000, "message": "would not close"}})
                    continue
                # The open chat is gone, and what waited in it. A picture still on its way
                # lands in the closed one, which nobody opens again.
                QUEUED.pop(chat_id, None)
                LATE.pop(chat_id, None)
                self.result(frame, {"closed": True})
            elif method == "file.attach" and chat_id in CHATS:
                # Any other file, put in the chat's workspace; the message then names it.
                name = str(params.get("name", "file"))
                if BUSY_MODE == "no-attachments":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                    continue
                if "refuse" in name:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5028, "message": "could not store the file"}})
                    continue
                head, _, body = str(params.get("data_url", "")).partition(",")
                FILES[f"/demo/attachments/{name}"] = (head.removeprefix("data:").split(";")[0] or "application/octet-stream", base64.b64decode(body))
                reference = f"attachments/{name}"
                # In backticks when it has a space in it, as Hermes writes it.
                quoted = f"`{reference}`" if " " in reference else reference
                reply = {"attached": True, "name": name, "path": f"/demo/attachments/{name}", "ref_path": reference, "ref_text": f"@file:{quoted}", "uploaded": True}
                if BUSY_MODE == "slow-attach":
                    # A file that takes a while to go, answered off the reading thread.
                    threading.Thread(target=lambda frame=frame, reply=reply: (time.sleep(1), self.result(frame, reply)), daemon=True).start()
                else:
                    self.result(frame, reply)
            elif method == "prompt.submit" and chat_id in CHATS:
                ORDER.append("submit")
                if BUSY_MODE == "drop-followup" and ORDER.count("submit") == 2:
                    self.connection.shutdown(2)
                    return
                text = str(params.get("text", ""))
                hidden = params.get("display_kind") == "hidden"
                if "refuse a retry" in text and chat_id in REWOUND and BUSY_MODE == "authority":
                    # Asked again after its cut, and refused: the cut stands, the message is gone.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5000, "message": "the gateway would not take the message"}})
                    continue
                REWOUND.discard(chat_id)
                if "refuse this message" in text:
                    # Refused outright: what was queued for it stays queued, as on the real gateway.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5000, "message": "the gateway would not take the message"}})
                    continue
                truncating = {key for key in params if key.startswith("truncate_before") or key.startswith("confirm_")}
                if truncating and BUSY_MODE == "authority":
                    # The session authority's submit has no such fields; its cut is session.mutate.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                    continue
                if truncating:
                    if not params.get("confirm_truncate") or "truncate_before_row_id" not in params:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4029, "message": "truncation parameters require confirm_truncate=true"}})
                        continue
                    if TAKEN.get(chat_id, 0):
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4009, "message": "session busy"}})
                        continue
                    refused = cut(chat_id, params["truncate_before_row_id"], params.get("confirm_empty_truncate"), params.get("confirm_deep_truncate"))
                    if refused:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": refused})
                        continue
                held = []
                if BUSY_MODE == "authority":
                    # The session authority wants an id on every message, and takes pictures only
                    # as named on it, each held here before and of the kind it was held as.
                    wanted = params.get("attachments")
                    if not params.get("submission_id") or (wanted is not None and (
                            not isinstance(wanted, list) or not wanted or any(
                                not isinstance(item, dict) or set(item) != {"path", "mime"}
                                or HELD.get(item["path"], (None,))[0] != item["mime"] for item in wanted))):
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                        continue
                    for item in wanted or []:
                        # Kept by its contents somewhere else, as the real one does.
                        kept = f"/demo/native-inputs/{len(FILES) + 1}/{item['path'].rsplit('/', 1)[-1]}"
                        FILES[kept] = HELD.pop(item["path"])
                        held.append(kept)
                # Stored as the real gateway stores it: the words and references, then what
                # it adds for the bot, with where the queued pictures are.
                pictures = QUEUED.pop(chat_id, [])
                if "@file:" in text or pictures or held:
                    named = re.findall(r"@file:(?:`[^`]+`|\S+)", text)
                    added = "".join(f"\n\n📄 {ref} (3 tokens)\n```\n(contents)\n```" for ref in named)
                    text += ("\n\n--- Attached Context ---" + added if named else "") + "".join(f"\n@image:{path}" for path in pictures) + "\n[screenshot]" * len(pictures)
                    # The session authority's way: after a gap, a line saying where each is.
                    if held:
                        text += "\n\n" + "\n".join(f"[Image attached at: {path}]" for path in held) + "\n[screenshot]" * len(held)
                # An accepted prompt whose receipt never arrives. Tests control
                # whether history catches up before or after the first re-read.
                if BUSY_MODE == "defer-submit" or (not hidden and "lose prompt receipt" in text):
                    if BUSY_MODE == "defer-submit":
                        PENDING_SUBMITS[chat_id] = text
                    else:
                        CHATS[chat_id].append(user_row(CHATS[chat_id], text))
                        changed(chat_id)
                    self.connection.shutdown(2)
                    return
                self.batch = bool(params.get("clarify_batch"))
                lock = BUSY.setdefault(chat_id, threading.Lock())
                with TURNING:
                    # "steers": as the older route of a real Hermes takes a message for a bot at
                    # work (`redirected` in its source does the same): the turn under way goes on
                    # and answers it, with no end and no beginning of a turn in between.
                    steered = BUSY_MODE == "steers" and bool(TAKEN.get(chat_id, 0)) and not params.get("queued")
                    if steered:
                        CHATS[chat_id].append({**user_row(CHATS[chat_id], text), "display_kind": "steer"})
                if steered:
                    self.result(frame, {"status": "steered"})
                    continue
                with TURNING:
                    # Decided and recorded in one step, so the bot cannot go idle in between.
                    turning = bool(TAKEN.get(chat_id, 0)) and not params.get("queued") and BUSY_MODE != "queue"
                    if turning:
                        # As the real gateway does by default: the answer under way turns to this.
                        # It is stored when the bot turns to it, after what the bot had said so far.
                        TURNED.setdefault(chat_id, []).append(text)
                if turning:
                    self.result(frame, {"status": "redirected"})
                    continue
                # As the real gateway does: the message is stored when it is taken, not when it runs.
                REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
                CHATS[chat_id].append(user_row(CHATS[chat_id], text, hidden))
                if chat_id in REGULAR_SESSIONS:
                    if not hidden and not REGULAR_SESSIONS[chat_id].get("title"):
                        first_line = next((line.strip() for line in text.splitlines() if line.strip()), "")
                        REGULAR_SESSIONS[chat_id]["title"] = first_line[:48]
                    changed(chat_id)
                # The session authority answers every message it takes as queued, idle or not.
                status = "queued" if TAKEN.get(chat_id, 0) or BUSY_MODE == "authority" else "streaming"
                TAKEN[chat_id] = TAKEN.get(chat_id, 0) + 1
                threading.Thread(target=self.take, args=(frame, chat_id, text, status, lock, DROPS.get(chat_id, 0), hidden), daemon=True).start()
            elif method == "session.undo" and chat_id in CHATS and BUSY_MODE not in ("authority", "no-rewind"):
                # The gateway's own undo: the person's latest turn and everything after it.
                if TAKEN.get(chat_id, 0):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4009, "message": "session busy — stop the reply first"}})
                    continue
                rows = CHATS[chat_id]
                at = next((i for i in range(len(rows) - 1, -1, -1) if is_persons(rows[i])), None)
                removed = 0 if at is None else len(rows) - at
                if at is not None:
                    del rows[at:]
                    changed(chat_id)
                    tell_all_sessions_changed()
                self.result(frame, {"removed": removed})
            elif method == "session.mutate" and chat_id in CHATS and BUSY_MODE == "authority":
                payload = params.get("payload") or {}
                op = params.get("operation")
                if not params.get("request_id"):
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                elif params.get("expected_revision") != REVISION.get(chat_id, 0) or params.get("expected_generation") != GENERATION:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4090, "message": "revision_conflict"}})
                elif TAKEN.get(chat_id, 0) and op == "rewind":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4009, "message": "session_busy"}})
                elif op == "rewind":
                    if set(payload) != {"target_message_id"}:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                    else:
                        refused = cut(chat_id, payload["target_message_id"], True, True)
                        if refused:
                            self.send({"jsonrpc": "2.0", "id": frame["id"], "error": refused})
                        else:
                            tell_all_sessions_changed()
                            self.result(frame, {"session_id": params["session_id"], "operation": "rewind", "revision": REVISION[chat_id]})
                elif op == "branch":
                    new_id = self.branch_session(chat_id, params.get("profile") or "default")
                    REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
                    self.result(frame, {"session_id": "live-" + new_id, "branched_session_id": new_id, "stored_session_id": new_id, "operation": "branch", "revision": REVISION[chat_id]})
                elif op == "model":
                    model_name = payload.get("model") or ""
                    provider_name = payload.get("provider") or ""
                    known = any(p["slug"] == provider_name and p.get("authenticated") and model_name in p["models"] for p in PROVIDERS)
                    if not known:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                    elif (provider_name, model_name) == COSTLY and payload.get("confirm") != "confirm-costly":
                        self.result(frame, {"status": "confirmation_required", "confirm_required": True,
                                            "confirm_message": "Orbit Max costs about five times as much per reply as Orbit Mini.",
                                            "confirm": "confirm-costly"})
                    else:
                        SESSION_MODELS[chat_id] = (provider_name, model_name)
                        if chat_id in REGULAR_SESSIONS:
                            REGULAR_SESSIONS[chat_id]["model"] = model_name
                            REGULAR_SESSIONS[chat_id]["billing_provider"] = provider_name
                        REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
                        self.result(frame, {"session_id": params["session_id"], "operation": "model", "revision": REVISION[chat_id]})
                elif op == "reasoning":
                    effort = str(payload.get("effort", "")).lower()
                    name = params.get("profile") or "default"
                    if name in MANAGED:
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4030, "message": "Cannot set 'agent.reasoning_effort': it is managed by your administrator (/etc/hermes/managed.yaml) and cannot be changed."}})
                    elif effort not in ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"):
                        self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
                    else:
                        SESSION_REASONING[chat_id] = effort
                        REVISION[chat_id] = REVISION.get(chat_id, 0) + 1
                        self.result(frame, {"session_id": params["session_id"], "operation": "reasoning", "revision": REVISION[chat_id]})
                else:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4002, "message": "invalid_params"}})
            elif method == "message.react" and chat_id in CHATS and BUSY_MODE != "no-rewind":
                # One reaction to each author; the same one again takes it off, and none clears it.
                row = next((row for row in CHATS[chat_id] if row["id"] == params.get("row_id")), None)
                if row is None:
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4040, "message": "message not found in this session"}})
                    continue
                author = params.get("author") or "user"
                meta = row.setdefault("display_metadata", {})
                kept = [r for r in meta.get("reactions", []) if r["author"] != author]
                had = next((r["emoji"] for r in meta.get("reactions", []) if r["author"] == author), None)
                emoji = params.get("emoji")
                if emoji and emoji != had:
                    kept.append({"emoji": emoji, "author": author, "at": time.time()})
                meta["reactions"] = kept
                self.result(frame, {"row_id": row["id"], "reactions": kept})
            elif BUSY_MODE == "teamwork" and method in ("session.control.read", "session.control"):
                self.goal(frame, chat_id, params.get("action", "") if method == "session.control" else None)
            elif method == "commands.catalog":
                if BUSY_MODE == "no-commands":
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})
                elif BUSY_MODE == "commands-fail":
                    # A list that could not be had just now, as when a skill directory errors.
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 5020, "message": "commands.catalog failed"}})
                else:
                    self.result(frame, {"pairs": [[f"/{name}", about] for name, about in COMMANDS], "categories": [], "skills": {}, "warning": ""})
            elif method == "slash.exec" and chat_id in CHATS:
                if BUSY_MODE == "evicts" and not EVICTED.get(chat_id):
                    # The open chat let go of once, as a gateway closes an idle one.
                    EVICTED[chat_id] = True
                    self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "session not found"}})
                    continue
                self.slash(frame, chat_id, str(params.get("command", "")))
            elif method == "prompt.btw" and chat_id in CHATS:
                question = str(params.get("text", ""))
                task = f"btw-{time.time()}"
                self.result(frame, {"task_id": task})
                said = "error: no model for side questions" if "fail" in question else f"On the side: “{question}”. Nothing was added to the chat."
                if BUSY_MODE == "devices" and question.startswith("Coffee recommendation filter."):
                    # Emulate context from this chat alone, never a real provider.
                    said = next((COFFEE_HINTS[row["content"]] for row in reversed(CHATS[chat_id])
                                 if row.get("role") == "user" and row.get("display_kind") != "hidden"
                                 and isinstance(row.get("content"), str) and row["content"] in COFFEE_HINTS), "NONE")
                event = {"jsonrpc": "2.0", "method": "event", "params": {
                    "type": "btw.complete", "session_id": "live-" + chat_id, "payload": {"task_id": task, "question": question, "text": said}}}
                threading.Timer(0.6, self.send, args=(event,)).start()
            elif method == "config.set" and params.get("key") == "yolo" and chat_id in CHATS:
                on = {"on": True, "off": False}.get(str(params.get("value", "")).lower(), not YOLO.get(chat_id, False))
                YOLO[chat_id] = on
                self.result(frame, {"key": "yolo", "value": "1" if on else "0", "scope": "session"})
            elif method == "session.interrupt" and chat_id in CHATS:
                global INTERRUPTS
                INTERRUPTS += 1
                if TAKEN.get(chat_id, 0):  # with nothing under way there is nothing to stop
                    DROPS[chat_id] = DROPS.get(chat_id, 0) + 1
                    with TURNING:
                        TURNED.pop(chat_id, None)  # a stop also drops what the bot was about to turn to
                    STOPS.setdefault(chat_id, threading.Event()).set()
                self.result(frame, {"ok": True})
            elif method in ("session.resume", "prompt.submit", "session.interrupt"):
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "session not found"}})
            else:
                self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": -32601, "message": "unknown method"}})

    def take(self, frame, chat_id, text, status, lock, drops, hidden=False):
        """Says the message was taken, then answers it once the bot is free."""
        def taken():
            try:
                self.result(frame, {"status": status})
            except OSError:
                pass

        if status == "queued":
            taken()  # at once; the answer waits for the bot to be free
        with lock:
            if status != "queued":
                if "late" in text.lower():
                    time.sleep(1)  # a gateway slow to say it has the message
                taken()
            elif "dawdle" in text.lower():
                time.sleep(2)  # a gateway slow to begin the turn of a message that waited
            stopped = STOPS.setdefault(chat_id, threading.Event())
            # As the real gateway does: a stop drops a message that was waiting, without a word.
            try:
                if not (status == "queued" and DROPS.get(chat_id, 0) != drops):
                    device = BUSY_MODE in ("authority", "browser-paired-mac") or (BUSY_MODE == "devices" and status == "streaming")
                    self.answer(chat_id, text, stopped, hidden, frame.get("params") if device else None)
                while True:
                    # A message the bot was turned to in its last moments still gets its answer;
                    # the bot is free only when none is left.
                    with TURNING:
                        late = TURNED[chat_id].pop(0) if TURNED.get(chat_id) else None
                        if late is None:
                            TAKEN[chat_id] -= 1
                            break
                    CHATS[chat_id].append(user_row(CHATS[chat_id], late))
                    self.answer(chat_id, late, stopped)
            except BaseException:
                with TURNING:
                    TAKEN[chat_id] -= 1
                raise
            finally:
                if not TAKEN.get(chat_id, 0):
                    stopped.clear()

    def device_reply(self, chat_id, text, params, stopped):
        if text in COFFEE_HINTS:
            return "Got it. I’ll use that for coffee picks in this chat." if COFFEE_HINTS[text] != "NONE" else "Let’s go by distance."
        offer = (params or {}).get("hermie_device") or {}
        if offer.get("audience") != DEVICE_AUDIENCE or not offer.get("id"):
            return "Try asking when you’re free, looking up Sam’s email, or adding milk to Groceries."
        words = text.lower()
        source = "reminders" if words.startswith("add ") else "contacts" if "sam" in words else "calendar"
        name = source.capitalize()
        if offer["sources"].get(source) in ("denied", "unavailable", "off"):
            return f"{name} is off. You can change it in Hermie’s Settings."
        key = (chat_id, offer["id"])
        waiting = self.device_requests[key] = {"done": threading.Event()}
        try:
            # Only the submitting socket sees the request. The other viewers
            # receive normal turn events and cannot settle this request.
            payload = {"id": offer["id"], "audience": DEVICE_AUDIENCE, "profile": params["profile"],
                       "row": CHATS[chat_id][-1]["id"], "source": source}
            self.send({"jsonrpc": "2.0", "method": "event", "params": {
                "type": "hermie.device.request", "session_id": "live-" + chat_id, "payload": payload}})
            end = time.monotonic() + 95
            while not waiting["done"].wait(.1):
                if stopped.is_set() or time.monotonic() > end or self not in SOCKETS:
                    return f"I couldn’t reach {name}."
            value = waiting["result"]
            if value is None:
                return f"I left {name} alone."
            if source == "reminders":
                # The local receipt already says what changed and offers Undo.
                return "" if value is True else "I couldn’t add that reminder."
            if source == "contacts":
                return f"Sam’s email is {value}."
            if value == "17:00–18:00 America/Chicago":
                if "run" in words:
                    return "You’re free from **5 to 6 PM**. A 35-minute run leaves you 25 minutes to cool down before dinner."
                return "Your next free hour is **5 to 6 PM** today."
            return "I couldn’t check that time."
        finally:
            self.device_requests.pop(key, None)

    def answer(self, chat_id, text, stopped, hidden=False, device_params=None):
        """Plays a bot's turn: a tool or two, then a reply a few words at a time."""
        rows = CHATS[chat_id]
        slow = "slow" in text.lower()
        reply = "Still thinking about that one. " * 12 if slow else f"You said “{text}”. I'm a pretend bot, so that's all I have, but **everything arrived**."
        # "long": a long reply, a few words at a time and quickly, as a real model streams.
        fast = BUSY_MODE == "long" and "long" in text.lower()
        if fast:
            reply = LONG_REPLY
        # Asked in words to change its page: the bot writes the same file again and shows it
        # again in its reply, as a real bot does.
        if not hidden and chat_id == "chat-garden" and "hand me the page file" in text.lower():
            FILES["/demo/yield.html"] = page("Handed over now.")
            reply = "Here is the file.\n\nMEDIA:/demo/yield.html"
        if not hidden and chat_id == "chat-garden" and "add a button" in text.lower():
            FILES["/demo/yield.html"] = page("With a button now.")
            reply = 'Here it is again, with a button.\n\n::preview{file="/demo/yield.html"}'
        space = None
        check_ins = []
        if not hidden and BUSY_MODE in ("spaces", "teamwork", "starters"):
            space = space_reply(chat_id, text)
            if space:
                reply = space
                if "/demo/holidays-" in reply:
                    check_ins = [("calendar", "I’m checking which holidays fall on a weekend."),
                                 ("calendar", "I’m adding the observed dates so you can plan ahead.")]
            elif chat_id == "chat-main" and text.startswith("[Hermie Routine] Use routine ID r1 "):
                if "Run this routine once" in text:
                    check_ins = [("calendar", "I’m checking today’s plans."), ("weather", "I’m checking the forecast for your walk home.")]
                    reply = "Your dentist appointment is at 3:30. Take an umbrella for the walk home."
                else:
                    reply = "Your morning brief checks your calendar and the weather every day at 7 AM. What would you like to change?"
            elif chat_id == "chat-main" and "pause my morning routine" in text.lower():
                ROUTINES["default"][0].update(enabled=False, state="paused")
                reply = "I paused your morning brief."
            elif "/demo/rest.html" in text:
                # Keep the original rewrite demo on the main bot's same bookmark.
                kind, data = space_file("rest")
                FILES["/demo/rest.html"] = (kind, data.replace(b"show(false)\n</script>", b"show(true)\n</script>"))
                reply = "Your panel now opens with movement first."
            elif "html" in text.lower() and ("weather" in text.lower() or "lisbon" in text.lower()):
                reply = 'Here’s your evening forecast.\n\n::preview{file="/demo/forecast.html"}'
        team_calls = []
        if BUSY_MODE == "teamwork" and not hidden and (
                text.startswith("[Hermie Team] ") or re.match(r"ask @garden and @trips\b", text, re.I)):
            reply, team_calls, team_results = team_turn(text)
            check_ins = [("message_agent", "I’m checking the train times and what’s in bloom.")]
            space = "[Hermie Space]" in text
        goal_turn = None
        if BUSY_MODE == "teamwork":
            with GOAL_LOCK:
                goal = GOALS.get(chat_id)
                if goal and goal["status"] == "active" and text in (goal["title"], "[Continuing toward your standing goal]\nGoal: " + goal["title"]):
                    goal_turn = goal
                    if goal["title"] == "Find a nonstop flight to Lisbon under $600":
                        reply = "Tuesday’s nonstop is down to **$612**. I’ll check flights later in the week."
                    else:
                        reply = "I’ll start with the notes in this chat and let you know if I need a decision."
        # Sent by a page: the bot writes the page again and says only a little.
        if hidden and not goal_turn:
            reply = "Done."

        def emit(kind, payload):
            frame = {"jsonrpc": "2.0", "method": "event", "params": {"type": kind, "session_id": "live-" + chat_id, "payload": payload}}
            dests = list(SOCKETS) if (getattr(self, "_push_unclaimed", False) and kind in ("connection.request", "approval.request", "clarify.request")) else list(OPEN.get(chat_id, ()))
            for socket in dests:
                try:
                    socket.send(frame)
                except OSError:
                    OPEN.get(chat_id, set()).discard(socket)  # that app went away

        emit("message.start", {})
        said, status = "", "complete"
        pause = 0.05 if "quick" in text.lower() else 1.2
        forecast = BUSY_MODE == "groups-work" and "forecast" in text.lower()
        if forecast:
            reply = "Friday looks best. It's sunny and **72°F** after lunch, and you're free from 2 to 5."
        steps = ["weather", "calendar", "weather"] if forecast else ["notes"]
        submission = (device_params or {}).get("submission_id", "")
        mac_key = None
        if submission.startswith("hermie-mac-v1:"):
            mac_key = submission.split(":", 1)[1].split("+", 1)[0]
        elif "+mac:" in submission:
            mac_key = submission.split("+mac:", 1)[1].split("+", 1)[0]
        phone_key = None
        if submission.startswith("hermie-phone-v1:"):
            phone_key = submission.split(":", 1)[1].split("+", 1)[0]
        elif "+phone:" in submission:
            phone_key = submission.split("+phone:", 1)[1].split("+", 1)[0]
        pbrowser_key = None
        if submission.startswith("hermie-pbrowser-v1:"):
            pbrowser_key = submission.split(":", 1)[1].split("+", 1)[0]
        elif "+pbrowser:" in submission:
            pbrowser_key = submission.split("+pbrowser:", 1)[1].split("+", 1)[0]
        if BUSY_MODE == "browser-paired-mac" and pbrowser_key and "phone browser demo" in text.lower():
            def _pb(extra, timeout=20):
                c = str(uuid.uuid4()).upper()
                pl = {"profile": device_params["profile"], "id": pbrowser_key, "call": c, **extra}
                res = self.ask(chat_id, "plugin.request", {"plugin": "hermie-device", "name": "phone_browser", "payload": pl}, timeout, emit, stopped)
                if not isinstance(res, dict) or not res.get("ok"):
                    return None
                val = res.get("value") or {}
                if val.get("call") != c:
                    return None
                try:
                    return json.loads(val.get("answer", "{}"))
                except Exception:
                    return None

            port = self.server.server_address[1]
            nav = _pb({"action": "navigate", "url": f"http://127.0.0.1:{port}/fixture/phone-browser-demo"})
            snap1 = _pb({"action": "snapshot"}) if nav and nav.get("ok") else None
            typed = _pb({"action": "type", "ref": "@e1", "text": "Tokyo", "clear": True, "submit": False}) if snap1 and snap1.get("ok") else None
            clicked = _pb({"action": "click", "ref": "@e2"}) if typed and typed.get("ok") else None
            snap2 = _pb({"action": "snapshot"}) if clicked and clicked.get("ok") else None
            shot = _pb({"action": "screenshot"}) if snap2 and snap2.get("ok") else None
            if snap2 and snap2.get("ok") and shot and shot.get("ok") and shot.get("image_base64"):
                b64_len = len(shot["image_base64"])
                out_text = snap2.get("text", "")
                reply = f"iPhone WKWebView live E2E succeeded ({b64_len} b64 bytes): {out_text}"
            else:
                reply = f"Phone browser demo failed: nav={nav} snap1={bool(snap1)} typed={typed} clicked={clicked} shot={bool(shot)}"
            steps = ["browser_navigate", "browser_snapshot"]
        elif BUSY_MODE == "browser-paired-mac" and "phone browser demo" in text.lower():
            reply = "This iPhone browser is turned off (no pbrowser grant attached); fell back to server Bot Browser."
            steps = []
        if BUSY_MODE == "authority" and phone_key and text == "Check my phone calendar":
            call = str(uuid.uuid4()).upper()
            payload = {"profile": device_params["profile"], "id": phone_key, "source": "calendar", "query": "", "call": call}
            request = {"plugin": "hermie-device", "name": "phone", "payload": payload}
            got = self.ask(chat_id, "plugin.request", request, 10, emit, stopped)
            replay = self.ask(chat_id, "plugin.request", request, 4, emit, stopped)
            ok = got == {"ok": True, "value": {"call": call, "answer": "phone synthetic answer"}}
            reply = "Phone answered once." if ok and replay == {"ok": False} else "No phone reply."
            steps = []
        if BUSY_MODE == "authority" and mac_key and text in ("Check my messages", "Run my tests"):
            call = str(uuid.uuid4()).upper()
            source, query = ("messages", "") if text == "Check my messages" else ("command", "swift test")
            payload = {"profile": device_params["profile"], "id": mac_key, "source": source, "query": query, "call": call}
            request = {"plugin": "hermie-device", "name": "mac", "payload": payload}
            got = self.ask(chat_id, "plugin.request", request, 10, emit, stopped)
            replay = self.ask(chat_id, "plugin.request", request, 4, emit, stopped)
            ok = got == {"ok": True, "value": {"call": call, "answer": "synthetic answer"}}
            reply = "Mac answered once." if ok and replay == {"ok": False} else "No Mac reply."
            steps = []
        if BUSY_MODE == "authority" and submission.startswith("hermie-device-v1:"):
            key = submission.split(":", 1)[1].split("+", 1)[0]
            payload = {"profile": device_params["profile"], "id": key, "policy": DEVICE_POLICY}
            got = self.ask(chat_id, "plugin.request", {"plugin": "hermie-device", "name": "read",
                                                       "payload": payload}, 4, emit, stopped)
            reply = "Read received." if got == {"ok": True, "value": {"id": key, "answer": "private result"}} else "No read."
            steps = []
        action_report = None
        if WALLET and chat_id == "chat-main":
            answer = WALLET.reply(text, hidden)
            if answer:
                reply, steps, fast, pause = answer, ["checkout"] if "::purchase" in answer else [], True, 0.1
        match = None
        if BUSY_MODE == "cards" or WALLET:
            match = re.fullmatch(r"Hermie (action|status) ([0-9a-f]{12})", text.split("\n", 1)[0])
        if match or (BUSY_MODE == "cards" and not hidden):
            if match:
                lookup = match[1] == "status"
                outcome, action_report = "service", "The email was sent."
                if '"merchant":' in text:
                    outcome, action_report = "page", "Order #4821 is confirmed for delivery tomorrow."
                    if WALLET and WALLET.ledger is not None and not lookup:
                        grant = WALLET.ledger.get(WALLET.current_grant_id, profile=WALLET.profile, session_id="chat-main") if WALLET.current_grant_id else None
                        from Device.plugin.wallet_browser import _hidden_context
                        context = _hidden_context({"text": text, "display_v1": {"kind": "hidden"}}) if hidden else {}
                        if (not grant or grant.state != "authorized" or chat_id != grant.session_id
                                or context.get("proposal_id") != "purchase:" + grant.id):
                            outcome, action_report = "failed", "Order was not authorized by the host ledger."
                        else:
                            cvc_reply = self.ask(
                                chat_id,
                                "plugin.request",
                                {
                                    "plugin": "hermie-device",
                                    "name": "checkout_cvc",
                                    "payload": {
                                        "origin": grant.merchant_origin,
                                        "label": grant.card_label,
                                        "summary": grant.card_summary,
                                    },
                                },
                                120,
                                emit,
                                stopped,
                            )
                            cvc_val = (cvc_reply or {}).get("value", {}).get("cvc") if isinstance(cvc_reply, dict) and cvc_reply.get("ok") else ""
                            versions = {i["id"]: i["version"] for i in WALLET.snapshot()["items"]}
                            if (isinstance(cvc_val, str) and cvc_val.isdigit() and 3 <= len(cvc_val) <= 4
                                    and versions.get(grant.card_id) == grant.card_version
                                    and versions.get(grant.address_id) == grant.address_version
                                    and WALLET.ledger.mark_payment_filled(grant.id)):
                                ok_sub, _, _ = WALLET.ledger.claim_submit(
                                    grant.id, grant.merchant_origin, observed_total_cents=grant.total_cents,
                                    observed_currency=grant.currency)
                                if ok_sub:
                                    WALLET.ledger.record_post_submit_observation(grant.id)
                                    WALLET.ledger.settle(grant.id, "confirmed", order_ref="#4821", evidence_url="https://field.example/orders/4821")
                                    outcome, action_report = "page", "Order #4821 is confirmed for delivery tomorrow."
                                else:
                                    outcome, action_report = "failed", "Order was already submitted."
                            else:
                                WALLET.ledger.payment_failed(grant.id, uncertain=False)
                                outcome, action_report = "failed", "Cancelled before charging your card."
                    elif WALLET and not lookup and WALLET.review != WALLET.revision:
                        outcome, action_report = "changed", "Your saved details changed. I stopped before ordering."
                    elif "harbor.example" in text and not lookup:
                        outcome, action_report = "unknown", "Checkout timed out. I couldn’t verify the order."
                    elif "oak.example" in text:
                        outcome, action_report = "changed", "The price went up to USD 24. I stopped before ordering."
                    elif "grove.example" in text:
                        outcome, action_report = "failed", "The store declined the order. No charge was made."
                    elif "ridge.example" in text:
                        outcome, action_report = "input", "Sign in to the store to check your order history."
                elif '"guests":' in text:
                    action_report = "Cedar confirmed your table."
                elif '"event":' in text:
                    action_report = "The event is on your calendar."
                steps, fast, pause = ["browser_snapshot" if lookup else "checkout" if '"merchant":' in text else "connected_service"], True, 2
                reply = f"Sample only. {action_report}\n::outcome{{id={match[2]} result={outcome}}}"
            elif text.startswith(("Request this reservation once.", "Add this event once")):
                reply, steps, fast = "Sample only. Nothing was scheduled or reserved.", [], True
            elif "an hour later" in text.lower():
                reply = examples[-1][1].replace("T10:", "T11:").replace("T19:", "T20:")
                steps, fast = [], True
            elif "four people" in text.lower():
                reply = examples[-1][1].replace("T19:", "T20:").replace(" | 2 |", " | 4 |")
                steps, fast = [], True
            elif "menu" in text.lower():
                reply = "The dinner menu changes weekly. Here are the highlights.\n\n" + "\n\n".join(
                    ("**" + course + "**\n" + dish) for course, dish in [
                        ("Bread", "Rosemary focaccia with whipped butter"), ("Starter", "Roasted beets with orange and fennel"),
                        ("Soup", "White beans, kale and lemon"), ("Pasta", "Mushroom ravioli with sage butter"),
                        ("Fish", "Lake trout with crispy potatoes"), ("Vegetables", "Charred carrots with tahini"),
                        ("Dessert", "Pear tart with vanilla ice cream")])
                steps, fast = [], True
            elif "shorter" in text.lower():
                reply = ('::email{id=field4821}\n| To | Subject | Message |\n| --- | --- | --- |\n'
                         '| support@field.example | Cancel preorder #4821 | Please cancel order #4821 and refund $329 to my original payment method.<br><br>Thanks,<br>Alex |')
                steps, fast = [], True
            elif text.startswith("Send this exact email once."):
                reply = "Sample only. No email left this device."
                steps, fast = [], True
        if BUSY_MODE == "devices" and not hidden:
            reply = self.device_reply(chat_id, text, device_params, stopped)
            steps = []
        for index, name in enumerate([name for name, _ in check_ins] or steps):
            if stopped.wait(3 if forecast else pause):
                break
            progress = check_ins[index][1] if check_ins else ""
            if progress:
                emit("message.interim", {"text": progress})
                if "/demo/holidays-" in reply and stopped.wait(9):
                    break
            tool = {"tool_id": f"t{index+1}", "name": name}
            emit("tool.start", tool)
            calls = team_calls or [{"function": {"name": name, "arguments": "{}"}}]
            rows.append({"id": next(ROW_IDS), "role": "assistant", "content": progress, "timestamp": time.time(), "tool_calls": calls})
            if stopped.wait((15 if index == 2 else 1) if forecast else pause):
                break
            if action_report:
                rows.append({"id": next(ROW_IDS), "role": "tool", "content": action_report, "timestamp": time.time()})
            if team_calls:
                rows.extend(dict(item, id=next(ROW_IDS), timestamp=time.time()) for item in team_results)
            emit("tool.complete", tool)
        lowered = text.lower()
        # The Space build template itself says both "ask me" and "connected tools".
        if not space and "ask me" in lowered and any(word in lowered for word in QUESTION_WORDS):
            heard = self.ask_questions(chat_id, lowered, emit, stopped)
            reply = "Asked, and heard: " + "; ".join(heard) + "."
        words = reply.split(" ") if reply else []
        if fast:
            # Two or three words to a delta, as tokens come, with their spaces and line breaks.
            words = [" ".join(words[i:i + 3]) for i in range(0, len(words), 3)]
        turned = None
        while words:
            if stopped.wait(0.25 if slow else 0.015 if fast else 0.06):
                break
            with TURNING:
                turned = TURNED[chat_id].pop(0) if TURNED.get(chat_id) else None
            if turned is not None:
                # Turned to something sent mid-answer. As the real gateway was seen to do: this
                # turn ends where it is, and a fresh one answers the new message.
                break
            word = words.pop(0)
            said += word + " "
            emit("message.delta", {"text": word + " "})
        if stopped.is_set() or turned is not None:
            status = "interrupted"
        elif hidden and chat_id == "chat-garden" and "line" in text.lower():
            # Only the script beside the water chart is written again; the page stays as it was.
            global REDRAWN
            REDRAWN += 1
            FILES["/demo/charts/lib/line.js"] = ("text/javascript", (CHART_SCRIPT + 'window.drawLine = (function (draw) { return function (holder, points) { draw(holder, points); var note = document.createElement("div"); note.textContent = "Drawn again %d"; holder.appendChild(note); }; })(window.drawLine);\n' % REDRAWN).encode())
        elif hidden and chat_id == "chat-garden":
            FILES["/demo/yield.html"] = page(f"Updated for “{text}”.")
        if said.strip():
            rows.append({"id": next(ROW_IDS), "role": "assistant", "content": said.strip(), "timestamp": time.time()})
        for row in BOTS:
            if (row.get("canonical_session") or {}).get("id") == chat_id:
                row["canonical_session"].update(preview=(said.strip() or text)[:80], last_active=time.time(), message_count=len(rows))
        if chat_id in REGULAR_SESSIONS:
            REGULAR_SESSIONS[chat_id].update(preview=(said.strip() or text)[:80], last_active=time.time(), message_count=len(rows))
        counted = USAGE.setdefault(chat_id, [0, 0])
        counted[0] += 2
        counted[1] += 61000 + 1200 * len(said.split())
        emit("message.complete", {"text": said.strip(), "status": status})
        if goal_turn and status == "complete":
            snapshot = None
            with GOAL_LOCK:
                if GOALS.get(chat_id) is goal_turn and goal_turn["status"] == "active":
                    goal_turn["turns_used"] += 1
                    goal_turn["last_reason"] = said.strip().replace("**", "")
                    snapshot = goal_snapshot(goal_turn)
            if snapshot:
                emit("session.control.update", snapshot)
        tell_all_sessions_changed()
        # "then a page" makes a page in the chat talk to the bot after the answer: a hidden
        # turn, which is not the person's, and the bot's answer to it.
        if "then a page" in text.lower() and not stopped.is_set():
            rows.append({"id": next(ROW_IDS), "role": "user", "display_kind": "hidden", "content": "[The page said: the chart was clicked]", "timestamp": time.time()})
            rows.append({"id": next(ROW_IDS), "role": "assistant", "content": "Noted the click on the chart.", "timestamp": time.time()})
            changed(chat_id)
            tell_all_sessions_changed()
        # "nudge garden" makes the Garden bot speak unasked, to see a chat change that
        # is not the one on screen.
        words_sent = text.lower().split()
        if "nudge" in words_sent[:-1]:
            speak_unasked(words_sent[words_sent.index("nudge") + 1])
        if turned is not None and not stopped.is_set():
            rows.append(user_row(rows, turned))
            self.answer(chat_id, turned, stopped)

    def start_routine_ask(self, chat_id, row, text, push=False):
        """Runs a turn in a bot's chat as a routine does, updating the roster and notifying apps."""
        lock = BUSY.setdefault(chat_id, threading.Lock())
        stopped = STOPS.setdefault(chat_id, threading.Event())
        prompt = "Connect Petal and Orbit." if BUSY_MODE == "cards" and "icons" in text else "Routine check"
        CHATS[chat_id].append(user_row(CHATS[chat_id], prompt))
        row["canonical_session"].update(preview="Routine check", last_active=time.time(), message_count=len(CHATS[chat_id]))
        def run():
            with lock:
                self._push_unclaimed = push
                try:
                    if not push:
                        tell_all_sessions_changed()
                    self.answer(chat_id, text, stopped)
                finally:
                    self._push_unclaimed = False
        threading.Thread(target=run, daemon=True).start()

    def ask(self, chat_id, method, params, wait, emit, stopped, withdraw_after=None):
        """Puts a question to the apps with the chat open and waits for the first answer."""
        rid = "srq-" + uuid.uuid4().hex[:12]
        full = {"session_id": "live-" + chat_id, **params}
        attached = list(OPEN.get(chat_id, ()))
        if getattr(self, "_push_unclaimed", False):
            targets = [s for s in list(SOCKETS) if BUSY_MODE == "authority" or getattr(s, "answers", False)]
        else:
            targets = [s for s in attached if BUSY_MODE == "authority" or getattr(s, "answers", False)]
            if attached and not targets:
                # As the real older route does for an app that never said it answers: no answer, at once.
                ANSWERS.append({"method": method, "result": "unsent"})
                return None
        entry = {"id": rid, "chat": chat_id, "method": method, "params": full, "kind": "request", "event": threading.Event(), "result": None}
        REQUESTS[rid] = entry
        for socket in targets:
            try:
                socket.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": full})
            except OSError:
                pass
        return self.wait_for(entry, wait, emit, stopped, withdraw_after)

    def prompt(self, chat_id, kind, fields, wait, emit, stopped):
        """The session authority's way for leave and single questions: an event, answered by method."""
        pid = "p-" + uuid.uuid4().hex[:10]
        prompt = {"kind": kind, "prompt_id": pid, "execution_generation": GENERATION, "timeout_s": wait, **fields}
        entry = {"id": pid, "chat": chat_id, "method": kind, "params": {}, "prompt": prompt, "kind": "prompt", "event": threading.Event(), "result": None, "generation": GENERATION, "emit": emit}
        REQUESTS[pid] = entry
        emit(kind + ".request", prompt)
        result = self.wait_for(entry, wait, emit, stopped, None)
        if not entry.get("settled"):
            emit(kind + ".settled", {"prompt_id": pid, "execution_generation": GENERATION})
        return result

    def wait_for(self, entry, wait, emit, stopped, withdraw_after):
        deadline = time.time() + (withdraw_after or wait)
        while not entry["event"].wait(0.1):
            if stopped.is_set() or time.time() >= deadline:
                REQUESTS.pop(entry["id"], None)
                if entry["kind"] == "request":
                    reason = "interrupted" if stopped.is_set() else "resolved" if withdraw_after else "timeout"
                    emit("request.cancel", {"id": entry["id"], "method": entry["method"], "reason": reason})
                ANSWERS.append({"method": entry["method"], "result": "unanswered"})
                return None
        REQUESTS.pop(entry["id"], None)
        if entry["kind"] == "request":
            # As the session authority does once someone answered: other apps close the card.
            if BUSY_MODE == "authority":
                emit("request.cancel", {"id": entry["id"], "method": entry["method"], "reason": "resolved"})
            note_answer(entry["method"], entry["result"])
        else:
            ANSWERS.append({"method": entry["method"], "result": entry["result"]})
        return entry["result"]

    def ask_questions(self, chat_id, text, emit, stopped):
        """Plays the questions the message asks for, in turn. Returns what was heard."""
        wait = 4 if "short" in text else 60
        heard = []
        authority = BUSY_MODE == "authority"
        if "approve" in text:
            command, description = "rm -rf /pretend/tmp/build-cache && df -h /pretend", "Clear stale build files before checking disk space"
            if authority:
                got = self.prompt(chat_id, "approval", {"command": command, "description": description, "choices": ["once", "session", "always", "deny"]}, wait, emit, stopped)
            else:
                got = self.ask(chat_id, "approval", {"request_id": "a1", "command": command, "description": description, "allow_permanent": True}, wait, emit, stopped)
            heard.append(f"approval {json.dumps(got)}")
        if "folder" in text and not authority:
            got = self.ask(chat_id, "approval", {"request_id": "a2", "kind": "access", "path": "~/Documents/Pretend", "access": "read_write", "risk": "Can read, edit and delete files in this folder.", "choices": ["once", "session", "always", "deny"]}, wait, emit, stopped)
            heard.append(f"folder {json.dumps(got)}")
        if "site" in text and not authority:
            got = self.ask(chat_id, "approval", {"request_id": "a3", "kind": "network", "host": "api.example.com", "label": "Example API", "risk": "Sends requests to a site not on your allow list.", "choices": ["once", "session", "deny"]}, wait, emit, stopped)
            heard.append(f"site {json.dumps(got)}")
        if "stale" in text:
            got = self.ask(chat_id, "approval", {"request_id": "a4", "command": "echo stale"}, wait, emit, stopped, withdraw_after=2)
            heard.append(f"stale {json.dumps(got)}")
        if "clarify" in text:
            questions = [
                {"qid": "q1", "question": "Which backup should I check first?", "choices": ["Time Machine", "The pretend NAS (Recommended)", "Cloud bucket"], "multi_select": False},
                {"qid": "q2", "question": "What should the check cover?", "choices": ["Disk health", "Containers", "Sync age"], "multi_select": True},
            ]
            if authority and not getattr(self, "batch", False):
                for question in questions:
                    got = self.prompt(chat_id, "clarify", {"question": question["question"], "choices": question["choices"], "multi_select": question["multi_select"]}, wait, emit, stopped)
                    heard.append(f"clarify {json.dumps(got)}")
            else:
                got = self.ask(chat_id, "clarify", {"questions": questions}, wait, emit, stopped)
                heard.append(f"clarify {json.dumps(got)}")
        if "secret" in text:
            got = self.ask(chat_id, "secret", {"env_var": "PRETEND_API_KEY", "prompt": "Paste your pretend weather key so I can fetch forecasts.", "metadata": {}}, wait, emit, stopped)
            value = (got or {}).get("value") if isinstance(got, dict) else None
            heard.append("secret " + ("given" if value else "not given"))
        if "sudo" in text:
            got = self.ask(chat_id, "sudo", {"command": "sudo systemctl restart pretend"}, wait, emit, stopped)
            value = (got or {}).get("value") if isinstance(got, dict) else None
            heard.append("password " + ("given" if value else "not given"))
        if "connect" in text:
            heard.append(self.connection_card(chat_id, text, emit, stopped))
        if "ghost" in text:
            # A question for a chat nobody opened, to every app that answers questions: it should
            # be refused, not left to its deadline.
            rid = "srq-ghost-" + uuid.uuid4().hex[:8]
            entry = {"id": rid, "chat": "ghost", "method": "secret", "params": {}, "kind": "request", "event": threading.Event(), "result": None}
            REQUESTS[rid] = entry
            for socket in [s for s in list(SOCKETS) if getattr(s, "answers", False)]:
                try:
                    socket.send({"jsonrpc": "2.0", "id": rid, "method": "secret", "params": {"session_id": "live-ghost", "env_var": "GHOST", "prompt": "boo"}})
                except OSError:
                    pass
            answered = entry["event"].wait(wait)
            REQUESTS.pop(rid, None)
            ANSWERS.append({"method": "ghost", "result": entry["result"] if answered else "unanswered"})
            heard.append("ghost " + ("answered" if answered else "unanswered"))
        if "bridges" in text:
            for method, params in (("preview.read", {}), ("preview.act", {"action": "click"}), ("terminal.read", {}), ("window.read", {}),
                                   ("tour", {"action": "start"}), ("theme.apply", {"mode": "dark"}), ("theme.pick", {"picker": "accent"}),
                                   ("setup_beat", {"beat": "name", "card": {}}), ("vault.code", {}), ("vault.unlock_prompt", {"backend": "x", "display_name": "X"}),
                                   ("vault.save_login", {}), ("made.up.method", {})):
                got = self.ask(chat_id, method, params, 5, emit, stopped)
                heard.append(f"{method} answered" if got is not None else f"{method} unanswered")
            # And one that belongs to no chat.
            rid = "srq-auto-" + uuid.uuid4().hex[:8]
            AUTO[rid] = "display.install.sudo"
            self.send({"jsonrpc": "2.0", "id": rid, "method": "display.install.sudo", "params": {"session_id": "", "profile_key": "default"}})
        if "vaultlogin" in text:
            got = self.ask(chat_id, "vault.save_login", {"origin": "https://amazon.example", "site": "Amazon"}, wait, emit, stopped)
            heard.append("vault.save_login " + ("saved" if isinstance(got, dict) and got.get("value") else "skipped"))
        if "vaultcode" in text:
            got = self.ask(chat_id, "vault.code", {"site": "Amazon", "hint": "Enter the 6-digit code sent to your email or phone"}, wait, emit, stopped)
            heard.append("vault.code " + ("entered" if isinstance(got, dict) and got.get("value") else "skipped"))
        return heard

    def connection_card(self, chat_id, text, emit, stopped):
        """Plays a manage_connections card through Hermes's own states (tools/connectors:
        contract.py, operation.py, mcp.py, managed.py, catalog.py, display.py). Which card comes
        from the words in the message:

        - (none): a hosted app and an MCP server to install. The hosted row arrives `initiated`
          with its link, minted before the card is drawn, and no name of its own; the MCP row
          `pending` with the values it needs, and goes `initiated` (no link) while it installs,
          then `connected`. One missing a required value stays `pending`, saying what it waits for.
        - "signin": the hosted app's sign-in finishes by itself 3 s in, as the watcher sees it.
        - "expire": the hosted app's link runs out 2 s in (`expired`); Try again mints a fresh one.
        - "fail": the hosted app fails 2 s in, keeping its dead link on the row, as Hermes does.
        - "reissuefail": like "fail", and retrying the hosted app is refused with 5034 (`CONNECTOR_REQUEST_FAILED`).
        - "installfail": the MCP install fails, and asks for its values again.
        - "authorize": an MCP server to authorize: its sign-in link is minted before the card
          ("authorizefail": it fails 2 s in, and approving it again mints a fresh link, as
          `_RETRY` does; its name, `calendar.work`, is one `connectors.connect` refuses).
        - "catalog": a catalog plugin and a skill to install ("catalogfail": the plugin fails,
          which counts as resolved for a catalog row).
        - "directory": the directory card, with no rows; only Continue settles it.
        - "launchless": the MCP row comes with no launch line.
        - "short": the card's deadline is 6 s, not 300.
        """
        wait = 6 if "short" in text else 300
        hosted = {"name": "notion", "kind": "connector", "action": "connect", "state": "initiated",
                  "connect_url": "https://auth.example.com/oauth/authorize?client=pretend&attempt=1"}
        if "alias" in text:
            hosted["alias"] = "work"
        filesystem = {"name": "filesystem", "kind": "mcp", "action": "install", "state": "pending",
                      "instructions": "Read and search files inside one allowed folder.",
                      "required_env": [{"name": "ALLOWED_ROOT", "required": True, "secret": False, "default": "/pretend/docs"},
                                       {"name": "FS_INDEX_KEY", "required": True, "secret": True, "default": ""}]}
        if "launchless" not in text:
            filesystem["launch"] = {"kind": "stdio", "target": "npx -y @pretend/server-filesystem /pretend/docs",
                                    "cwd": "/pretend/work", "env": ["ALLOWED_ROOT", "FS_INDEX_KEY"]}
        if "directory" in text:
            targets, display = [], {"suggested": ["notion", "linear"]}
        elif "catalog" in text:
            display = None
            targets = [
                {"name": "pretend-charts", "kind": "plugin", "action": "install", "state": "pending", "display": "Pretend Charts",
                 "description": "Draws charts from tables.", "tier": "verified", "repo": "github.com/pretend/charts",
                 "sha": "0123456789abcdef0123456789abcdef01234567", "subdir": "plugin", "target_profile": "default",
                 "platforms": ["macos", "linux"], "requires_hermes": ">=0.20", "has_desktop_half": False, "app_state": "unknown",
                 "required_env": [{"name": "CHARTS_TOKEN", "required": False, "secret": True, "default": ""}]},
                {"name": "@pretend/notes-skill", "kind": "skill", "action": "install", "state": "pending", "display": "Notes",
                 "description": "Keeps tidy notes.", "tier": "community", "target_profile": "default"},
            ]
        elif BUSY_MODE == "cards" and "icons" in text:
            display = None
            targets = [dict(hosted, name="petal"),
                       {"name": "orbit", "kind": "mcp", "action": "authorize", "state": "initiated",
                        "connect_url": "https://orbit.example/authorize",
                        "icons": [{"src": "data:image/webp;base64," + base64.b64encode(FILES["/demo/wedge.webp"][1]).decode()}],
                        "launch": {"kind": "remote", "target": "https://orbit.example/mcp"}}]
        elif "authorize" in text:
            display = None
            targets = [{"name": "calendar.work", "kind": "mcp", "action": "authorize", "state": "initiated",
                        "connect_url": "https://auth.example.com/mcp/authorize?server=calendar&attempt=1",
                        "launch": {"kind": "remote", "target": "https://mcp.example.com/calendar"}}]
        else:
            display = None
            targets = [hosted, filesystem]
        op = {"op_id": "op-" + uuid.uuid4().hex[:10], "seq": 1 if targets and targets[0]["state"] == "initiated" else 0,
              "deadline_at": time.time() + wait, "settled_at": None, "settled_by": None, "targets": targets}
        card = {"chat": chat_id, "op": op, "event": threading.Event(), "emit": emit, "display": display, "text": text,
                "lock": threading.Lock(), "approved_env": {}}
        CONNECTIONS[op["op_id"]] = card
        emit("connection.request", connection_request_payload(op, display))
        def later(delay, step):
            def run():
                time.sleep(delay)
                with card["lock"]:
                    if not op.get("settled"):
                        step()
            threading.Thread(target=run, daemon=True).start()
        if targets and targets[0]["kind"] == "mcp" and targets[0]["action"] == "authorize" and "authorizefail" in text:
            row = targets[0]
            later(2, lambda: row["state"] == "initiated" and self.connection_move(card, row, "failed", detail="The authorization was refused."))
        if targets and targets[0]["kind"] == "connector":
            row = targets[0]
            if "signin" in text:
                later(3, lambda: row["state"] == "initiated" and self.connection_move(card, row, "connected", tools=["search_pages", "get_page"]))
            elif "expire" in text:
                later(2, lambda: row["state"] == "initiated" and self.connection_move(card, row, "expired", detail="The sign-in link ran out."))
            elif "fail" in text and "installfail" not in text:
                later(2, lambda: row["state"] == "initiated" and self.connection_move(card, row, "failed", detail="The vendor refused the sign-in."))
        while not card["event"].wait(0.1):
            if stopped.is_set() or time.time() >= op["deadline_at"]:
                with card["lock"]:
                    self.connection_settle(card, "interrupt" if stopped.is_set() else "deadline")
                break
        return "connection " + ", ".join(f"{row['name']} {row['state']}" for row in op["targets"])

    def connection_emit(self, card, change=None):
        """One connection.update: the whole snapshot, as `_connection_update` sends it (no `display`)."""
        payload = {**connection_view(card["op"]), "owner": {"type": "session", "session_id": "live-" + card["chat"]}}
        if change:
            payload.update(change)
        card["emit"]("connection.update", payload)

    def connection_move(self, card, row, to, detail=None, **extra):
        """One transition of one row, as `ConnectionOperation.transition`; settles when all are resolved."""
        change = {"target": row["name"], "from": row["state"], "to": to}
        row["state"] = to
        if detail is not None:
            row["detail"] = detail
        row.update(extra)
        card["op"]["seq"] += 1
        self.connection_emit(card, change)
        if connection_all_resolved(card["op"]):
            self.connection_settle(card, "all_resolved")

    def connection_settle(self, card, by):
        op = card["op"]
        if op.get("settled"):
            return
        for row in op["targets"]:
            if not connection_resolves(row):
                row["state"] = "not_connected"
        op["settled"], op["settled_at"], op["settled_by"] = True, time.time(), by
        op["seq"] += 1
        self.connection_emit(card)
        card["event"].set()

    def connection_start(self, card, row, env):
        """Approve (or Try again) on an MCP or catalog row, as `_start_install` / `approve`."""
        if row["kind"] == "mcp" and row["action"] == "authorize":
            if row["state"] in ("failed", "expired"):
                # `_RETRY` runs `_start_oauth` again: a fresh attempt with a fresh sign-in link.
                attempt = int(row["connect_url"].rsplit("=", 1)[-1]) + 1 if "attempt=" in (row.get("connect_url") or "") else 2
                row["detail"] = ""
                self.connection_move(card, row, "initiated", connect_url=f"https://auth.example.com/mcp/authorize?server=calendar&attempt={attempt}")
            return  # a pending one has nothing to approve: its link is the step (`_nothing`)
        approved = {**card["approved_env"].get(row["name"], {}), **env}
        declared = row.get("declared_env") or row.get("required_env") or []
        missing = [f for f in declared if f.get("required", True) and not approved.get(f["name"])]
        if missing and row["kind"] == "mcp":
            # Stays pending, asking again for what is missing (`operation.refresh`).
            row["required_env"], row["declared_env"] = missing, declared
            row["detail"] = "waiting for " + ", ".join(f["name"] for f in missing)
            card["op"]["seq"] += 1
            self.connection_emit(card)
            return
        card["approved_env"][row["name"]] = approved
        row["declared_env"] = declared
        row["required_env"] = []
        row.pop("detail", None)
        self.connection_move(card, row, "initiated", detail="", **({"phase": "downloading"} if row["kind"] in ("plugin", "skill") else {}))
        fails = ("installfail" in card["text"] and row["kind"] == "mcp") or ("catalogfail" in card["text"] and row["kind"] == "plugin")
        def finish():
            if row["state"] != "initiated":
                return
            row.pop("phase", None)
            if fails:
                # A failed install asks for its fields again (`_fail_install`); a catalog row keeps its reason.
                if row["kind"] == "mcp":
                    row["required_env"] = declared
                self.connection_move(card, row, "failed", detail="The install did not finish: npm could not reach the registry.")
            else:
                self.connection_move(card, row, "connected", tools=["read_file", "list_dir", "search_files"] if row["kind"] == "mcp" else [])
        def run():
            time.sleep(0.8)
            with card["lock"]:
                if not card["op"].get("settled"):
                    finish()
        threading.Thread(target=run, daemon=True).start()

    def connection_respond(self, card, answer):
        """`connection.respond`: skips, approvals and Continue, as `mcp.apply_answer` folds them."""
        heard = {"method": "connection.respond", "moves": {}, "values": []}
        with card["lock"]:
            op = card["op"]
            for move in answer.get("targets") or []:
                row = next((r for r in op["targets"] if r["name"] == move.get("name")), None)
                if row is None or op.get("settled"):
                    continue
                status = move.get("status")
                heard["moves"][row["name"]] = status
                if status == "skipped":
                    if row["state"] not in ("connected", "skipped"):
                        self.connection_move(card, row, "skipped")
                elif status == "approved" and row["kind"] != "connector" and row["state"] in ("pending", "failed", "expired"):
                    env = move.get("env") or {}
                    # Kept only as which names came and whether the secret one was the pretend one.
                    heard["values"] = sorted(env)
                    heard["secret_matches"] = env.get("FS_INDEX_KEY") == PRETEND_SECRET
                    heard["secret_sent"] = "FS_INDEX_KEY" in env
                    if env.get("ref"):
                        heard["ref"] = env["ref"]
                    self.connection_start(card, row, env)
            if op.get("settled"):
                pass
            elif answer.get("settled_by") == "continue" or answer.get("said"):
                self.connection_settle(card, "continue")
            elif connection_all_resolved(op):
                self.connection_settle(card, "all_resolved")
            ANSWERS.append(heard)
            return bool(op.get("settled"))

    def connection_retry(self, card, names, reconnect):
        """`connectors.connect` with `reconnect`: Try again on failed or expired rows (`run.reissue`)."""
        ANSWERS.append({"method": "connectors.connect", "connectors": names, "reconnect": bool(reconnect)})
        if not reconnect:
            return (4000, "INVALID_PARAMS", "Connector parameters are invalid.")
        if any(not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", str(name)) for name in names):
            # The contract's `ConnectorSlug`: an MCP server's name with a dot is refused.
            return (4000, "INVALID_PARAMS", "string_pattern_mismatch: connectors")
        with card["lock"]:
            rows = [next((r for r in card["op"]["targets"] if r["name"] == name), None) for name in names]
            if any(r is None for r in rows):
                return (4004, "UNKNOWN_TARGET", "No such target on the open operation.")
            if any(r["state"] not in ("failed", "expired") for r in rows):
                return (4002, "LINK_STILL_VALID", "Reopen the stored link.")
            if "reissuefail" in card["text"]:
                return (5034, "CONNECTOR_REQUEST_FAILED", "Connector request failed. Try again explicitly.")
            for row in rows:
                if row["kind"] == "connector":
                    attempt = int(row["connect_url"].rsplit("=", 1)[-1]) + 1 if row.get("connect_url") else 2
                    row["detail"] = ""
                    self.connection_move(card, row, "initiated", connect_url=f"https://auth.example.com/oauth/authorize?client=pretend&attempt={attempt}")
                else:
                    self.connection_start(card, row, {})
        return None

    def goal(self, frame, chat_id, action, slash=False):
        """Session-bound goal state. As on Hermes, the client owns the one follow-up send."""
        profile = frame["params"].get("profile")
        if not any(row["name"] == profile and (row.get("canonical_session") or {}).get("id") == chat_id for row in BOTS):
            return self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": 4001, "message": "session not found"}})
        with GOAL_LOCK:
            goal = GOALS.get(chat_id)
            command = action if slash else (action or "").removeprefix("goal.")
            dispatch = {"type": "exec", "output": "No active goal."}
            if goal and command in ("pause", "resume", "clear"):
                if command == "clear":
                    del GOALS[chat_id]
                    goal = None
                else:
                    goal["status"] = "paused" if command == "pause" else "active"
                    if command == "pause":
                        goal["paused_reason"] = "user-paused"
                    else:
                        goal.pop("paused_reason", None)
                        goal["turns_used"] = 0  # GoalManager.resume resets the turn budget.
                dispatch["output"] = "Goal changed."
                if command == "resume":
                    dispatch = {"type": "send", "message": "[Continuing toward your standing goal]\nGoal: " + goal["title"], "display": "/goal resume"}
            elif slash and command not in ("pause", "resume", "clear", "", "show", "status"):
                title = command.removeprefix("-- ").strip()
                GOALS[chat_id] = goal = {"title": title, "status": "active", "turns_used": 0,
                                        "max_turns": 20, "created_at": time.time()}
                dispatch = {"type": "send", "message": title, "notice": "Goal set."}
            elif goal:
                dispatch["output"] = goal["title"]
            snapshot = goal_snapshot(goal)
        if action is not None:
            for socket in list(OPEN.get(chat_id, ())):
                try:
                    socket.send({"jsonrpc": "2.0", "method": "event", "params": {
                        "type": "session.control.update", "session_id": "live-" + chat_id, "payload": snapshot}})
                except OSError:
                    pass
        self.result(frame, dispatch if slash else dict(snapshot, dispatch=dispatch) if action is not None else snapshot)

    def slash(self, frame, chat_id, command):
        """A slash command, as Hermes's slash.exec answers one: words it printed, or a message
        to send or to put back in the box. Made-up readouts; nothing here is real."""
        name, _, arg = command.strip().lstrip("/").partition(" ")
        name, arg, rows = name.lower(), arg.strip(), CHATS[chat_id]
        def said(text):
            self.result(frame, {"output": text})
        def refuse(code, text):
            self.send({"jsonrpc": "2.0", "id": frame["id"], "error": {"code": code, "message": text}})
        def last_turn():
            """Takes out the last thing the person said and all after it, as Hermes rewinds."""
            at = max((i for i, row in enumerate(rows) if row["role"] == "user"), default=None)
            if at is None:
                return None
            text = rows[at]["content"]
            del rows[at:]
            return text
        busy = bool(TAKEN.get(chat_id, 0))
        readouts = {
            "status": "Session: Bot Chat\nModel: orbit-mini (Northwind)\nReasoning: medium\nApprovals: %s\nMessages: %d" % ("skipped (yolo)" if YOLO.get(chat_id) else APPROVALS.get(chat_id, "manual"), len(rows)),
            "context": "Context window: 128k tokens\n  System prompt   3.1k\n  Messages       12.4k\n  Free          112.5k\nUsed: 12%",
            "usage": "This chat: 18,204 tokens in, 2,911 out\nToday: 41,377 tokens\nRate limit: plenty left",
            "insights": "Last %s days: 12 chats, 148 messages\nBusiest day: Tuesday" % (arg or "30"),
            "skills": "Installed skills:\n  bakery-orders   Places and moves bakery orders\n  garden-planner  Lays out beds",
        }
        if name in readouts:
            return said(readouts[name])
        if name in ("undo", "retry", "compress") and busy:
            return refuse(4009, f"session busy — /{name} waits for the current turn to finish")
        if name == "undo":
            text = last_turn()
            if text is None:
                return refuse(4004, "undo: no user messages to undo")
            tell_all_sessions_changed()
            return self.result(frame, {"type": "prefill", "message": text, "notice": "↶ Undid 1 turn. Edit and resubmit, or send a new message."})
        if name == "retry":
            text = last_turn()
            if text is None:
                return refuse(4018, "no previous user message to retry")
            return self.result(frame, {"type": "send", "message": text})
        if name == "compress":
            return said(f"Compressed {len(rows)} messages into a summary.")
        if name == "fast":
            return said("Fast mode: " + (arg or "on"))
        if name == "personality":
            return said(f"Personality set to {arg}." if arg else "Personalities:\n  concise\n  friendly\n  formal")
        if name == "approvals":
            if arg:
                APPROVALS[chat_id] = arg
                if arg in ("manual", "smart", "off"):
                    owner = next((row["name"] for row in BOTS if (row.get("canonical_session") or {}).get("id") == chat_id), "default")
                    APPROVAL_MODES[owner] = arg
                return said(f"Approval mode set to {arg}.")
            return said(f"Approval mode: {APPROVALS.get(chat_id, 'manual')}")
        if name == "goal":
            if BUSY_MODE == "teamwork":
                return self.goal(frame, chat_id, arg, slash=True)
            if not arg:
                return said("No active goal.")
            return self.result(frame, {"type": "send", "message": f"quick goal: {arg}", "notice": f"⊙ Goal set: {arg}"})
        if name in ("learn", "plan"):
            return self.result(frame, {"type": "send", "message": f"quick {name}: {arg}"})
        if name == "refine":
            return said("Saved 2 lessons to memory.")
        refuse(4018, f"not a quick/plugin/bundle/skill command: {name}")

    def branch_session(self, parent_id, profile):
        parent_rows = CHATS.get(parent_id)
        if parent_rows is None:
            return None
        new_id = f"reg-{next(ROW_IDS)}"
        cloned = []
        for r in parent_rows:
            copy = dict(r)
            copy["id"] = next(ROW_IDS)
            cloned.append(copy)
        CHATS[new_id] = cloned
        parent_meta = REGULAR_SESSIONS.get(parent_id)
        parent_title = (parent_meta or {}).get("title") or ""
        branch_title = f"{parent_title} (Branch)" if parent_title else ""
        model_name = (parent_meta or {}).get("model") or "orbit-mini"
        last_msg = cloned[-1] if cloned else None
        preview = last_msg["content"][:80] if last_msg else ((parent_meta or {}).get("preview") or "")
        now = time.time()
        REGULAR_SESSIONS[new_id] = {
            "id": new_id,
            "profile": profile,
            "title": branch_title,
            "preview": preview,
            "started_at": now,
            "last_active": now,
            "message_count": len(cloned),
            "model": model_name,
            "source": "gui",
            "pinned": False,
            "archived": False,
            "unread": False,
            "hidden": False,
            "_lineage_root_id": (parent_meta or {}).get("_lineage_root_id") or parent_id,
        }
        if parent_id in SESSION_MODELS:
            SESSION_MODELS[new_id] = SESSION_MODELS[parent_id]
        if parent_id in SESSION_REASONING:
            SESSION_REASONING[new_id] = SESSION_REASONING[parent_id]
        OPEN.setdefault(new_id, set()).add(self)
        tell_all_sessions_changed()
        return new_id

    def result(self, frame, value):
        self.send({"jsonrpc": "2.0", "id": frame["id"], "result": value})

    def send(self, value):
        data = json.dumps(value).encode()
        head = bytes([0x81]) + (bytes([len(data)]) if len(data) < 126 else bytes([126]) + struct.pack(">H", len(data)) if len(data) < 65536 else bytes([127]) + struct.pack(">Q", len(data)))
        with self.writing:
            self.wfile.write(head + data)


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 9119
    BUSY_MODE = sys.argv[2] if len(sys.argv) > 2 else "interrupt"
    if os.environ.get("HERMIE_WALLET") == "1":
        BUSY_MODE = "authority"
        WALLET = WalletDemo(checkout_grants=os.environ.get("HERMIE_CHECKOUT") == "1")
        question = "Order the hardcover of The Quiet Garden for me."
        CHATS["chat-main"] = chat(("user", 60, question, None), ("assistant", 2, WALLET.reply(question, False), None))
        BOTS[:] = [bot("default", "Hermie", "chat-main", default=True)]
    if BUSY_MODE == "cards":
        examples = json.loads((Path(__file__).parent / "Fixtures/reply-cards.json").read_text())
        if len(sys.argv) > 3:
            examples = [examples[int(sys.argv[3]) - 1]]
        for path in (Path(__file__).parent / "Fixtures/Replies").iterdir():
            if path.suffix in (".jpg", ".pdf"):
                FILES["/demo/" + path.name] = ("application/pdf" if path.suffix == ".pdf" else "image/jpeg", path.read_bytes())
        for face in ("hermie", "flower", "wedge", "wing", "bot"):
            path = Path(__file__).resolve().parents[1] / "Site/public/assets" / (face + ".webp")
            FILES["/demo/" + path.name] = ("image/webp", path.read_bytes())
        CHATS["chat-main"] = chat(*(entry for question, reply in examples for entry in (
            ("user", 60, question, None), ("assistant", 2, reply, None))))
        BOTS[:] = [bot("default", "Hermie", "chat-main", default=True)]
    if BUSY_MODE == "browser-watch":
        if "WATCH" not in globals():
            sys.exit("Start this fixture via Checkout/watch.py --phone PORT")
        CHATS["chat-lake"] = chat(
            ("user", 0, "Find me a nonstop to Chicago on Friday. I need to land before noon.", None),
            ("assistant", 2, "I’ll check morning flights and see what a carry-on costs.", None))
        BOTS[:] = [bot("default", "Hermie", "chat-main", default=True),
                   bot("trips", "Trips", "chat-lake", look={"shape": "wedge", "color": "orange"})]
    if BUSY_MODE == "signin-card":
        SIGN_IN_DEMO = SignInDemo()
        CHATS["chat-northstar"] = chat(
            ("user", 0, "Any member fares to Denver?", None),
            ("assistant", 2, "It’s $248 nonstop from Chicago. Sign in to check the member fare.", None))
        BOTS[:] = [bot("default", "Hermie", "chat-main", default=True),
                   bot("trips", "Trips", "chat-northstar", look={"shape": "wedge", "color": "orange"})]
    if BUSY_MODE == "devices":
        CHATS["chat-main"] = chat(("assistant", 0, "Try asking when you’re free or asking for Sam’s email.", None))
        CHATS["chat-coach"] = chat(("assistant", 0, "Let’s find a good time for a run.", None))
        BOTS[:] = [bot("default", "Hermie", "chat-main", default=True),
                   bot("coach", "Coach", "chat-coach", look={"shape": "heart", "color": "pink"})]
    if BUSY_MODE == "starters":
        del BOTS[1:]
    if BUSY_MODE in ("spaces", "teamwork"):
        from datetime import datetime, timezone, timedelta
        now = datetime.now(timezone.utc)
        for minutes, job in zip((90, 25, 360), ROUTINES["default"]):
            job.update(next_run_at=(now + timedelta(minutes=minutes)).isoformat(),
                       last_run_at=(now - timedelta(minutes=minutes)).isoformat(),
                       last_status="ok", deliver="bot-chat",
                       state="scheduled" if job["enabled"] else "paused")
        morning = now.astimezone().replace(hour=7, minute=0, second=0, microsecond=0)
        if morning > now:
            morning -= timedelta(days=1)
        ROUTINES["default"][0].update(skill="Calendar", next_run_at=(morning + timedelta(days=1)).isoformat(),
                                      last_run_at=morning.isoformat())
        ROUTINES["default"][2].pop("last_run_at")
        ROUTINES["default"][2].pop("last_status")
        ROUTINES["default"][1].update(last_status="error", last_error="Inbox needs to reconnect.")
        # Preserve the original bookmark paths across fixture changes.
        for index, name, fixture, title in ((0, "rest", "chicago", "Chicago Weather"),
                                            (2, "books", "reading", "Reading"),
                                            (3, "forecast", "lisbon", "Lisbon this evening")):
            path = "/demo/" + name + ".html"
            FILES[path] = space_file(fixture)
            notes = BOTS[index]["ui_meta"].setdefault("hermes-bot", {})
            notes["spaces"] = {path: {"title": title, "saved": NOW - index * 60}}
        for index, chat, outcome in ((0, "chat-main", "Snow is in the forecast for Monday, with a high of 40°."),
                                     (3, "chat-trips", "Your flight to Lisbon dropped by $84.")):
            CHATS[chat].append({"id": next(ROW_IDS), "role": "assistant", "content": outcome, "timestamp": NOW - 20})
            changed(chat)
            BOTS[index]["ui_meta"]["hermes-bot"]["read"] = NOW - 600
    if BUSY_MODE == "old-hermes":
        VERSION = "v2026.9.21"
    if "key-northwind" in BUSY_MODE or "costly-key" in BUSY_MODE:
        PROVIDERS[0]["authenticated"] = False
        PROVIDERS[0]["auth_type"] = "api_key"
        PROVIDERS[0]["key_env"] = "NORTHWIND_API_KEY"
    if "costly-key" in BUSY_MODE:
        BOTS[0]["provider"] = "lumen"
        BOTS[0]["model"] = "lumen-6"
    if BUSY_MODE == "approvals-mixed":
        APPROVAL_MODES["garden"] = "smart"
    if BUSY_MODE == "long":
        CHATS["chat-main"] = long_chat()
        if len(sys.argv) > 3 and sys.argv[3] == "card":
            # An email card far up the chat (row 82), several pages above what opens.
            CHATS["chat-main"][81]["content"] = LONG_CARD
        changed("chat-main")
    if BUSY_MODE == "notice":
        # A job the bot left running in the background finished, and Hermes told it so with a
        # notice stored as the person's message (agent/completion_notices/rendering.py).
        rows, last = CHATS["chat-main"], CHATS["chat-main"][-1]
        stamp = last["timestamp"]
        for offset, (role, gap, content, tools) in enumerate((
            ("user", 600, "can you check the garden sensor log for the week?", None),
            ("assistant", 5, "I'm reading the log now. It's a big file, so it'll take a minute.", ["terminal"]),
            ("user", 70, "[IMPORTANT: Background process proc_5e1f0a completed normally (exit code 0).\n"
                         "Command: grep -c 'dry' ~/garden/sensors-week.log\nOutput:\n14]", None),
            ("assistant", 4, "The sensors read **dry** 14 times this week, all in bed C. It needs more water.", None),
        )):
            stamp += gap
            row = {"id": last["id"] + offset + 1, "role": role, "content": content, "timestamp": stamp}
            if tools:
                row["tool_calls"] = [{"function": {"name": name, "arguments": "{}"}} for name in tools]
            rows.append(row)
        changed("chat-main")
    if BUSY_MODE == "botmessage":
        # Other bots wrote to the main bot, and Hermes stored what they said as the person's message
        # under their signature (tools/message_agent_tool.py), once with no reply wanted.
        rows, last = CHATS["chat-main"], CHATS["chat-main"][-1]
        stamp = last["timestamp"]
        for offset, (role, gap, content) in enumerate((
            # The person has this bot write to another, by its handle; the answer comes back as the
            # job that carried the message finishing (bots/dm_delivery.py), stored as the person's.
            ("user", 600, "can you ask @trips what time we leave on the 14th? cc @nobody-here"),
            ("assistant", 4, "Sent to @trips. I'll tell you when the answer lands."),
            ("user", 20, "[IMPORTANT: Background process proc_dm1 completed normally (exit code 0).\n"
                         "Command: /opt/hermes/.venv/bin/python /opt/hermes/bots/dm_delivery.py --run-delivery query-file /tmp/dm-1.json --profile-home /opt/data/profiles/trips /opt/hermes/.venv/bin/hermes -p trips\n"
                         "Output:\n{\"outcome\": \"@trips answered.\", \"reply\": \"The 9:40 train.\", \"status\": \"settled\", \"delivery_id\": \"d1\"}]"),
            ("assistant", 3, "@trips says the 9:40 train."),
            ("user", 600, "Message from 🤖 Trips (@trips): We're away from the 14th to the 21st. "
                          "Can the beds go a week without anyone watering them?\n\nReply needed: yes or no, and what to set up"),
            ("assistant", 6, "Not bed C: it dries out in three days. I'll ask Garden to put it on the drip timer for **10 minutes each morning** while you're away."),
            ("user", 90, "Message from 🤖 Garden (@garden): [no reply needed] I've put bed C on the drip timer for that week."),
            ("user", 300, "thanks both. anything else to do before we go?"),
            ("assistant", 5, "Pick the ripe tomatoes on Thursday, or the birds will."),
        )):
            stamp += gap
            rows.append({"id": last["id"] + offset + 1, "role": role, "content": content, "timestamp": stamp})
        changed("chat-main")
    if BUSY_MODE in ("groups", "groups-work", "groups-more", "groups-no-driver", "groups-pages", "groups-unheard", "groups-no-revisions", "groups-not-kept", "groups-no-edits"):
        seed_groups()
    seed_browser_settings()
    REDIRECT_TO = int(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3].isdigit() else 0
    if BUSY_MODE.endswith("+late-ready"):
        BUSY_MODE, LATE_READY = BUSY_MODE[:-len("+late-ready")], 0.3
    # For the modes that sign in, the extra word is how many seconds a session lasts.
    if BUSY_MODE in ("password", "password-only") and len(sys.argv) > 3:
        SESSION_LASTS = int(sys.argv[3])
    server = Server(("127.0.0.1", port), Handler)
    # Port 0 is the system's choice, which tests use so one cannot collide with a gateway
    # another test has not yet reaped. Say the real one only once it is bound. The tests
    # discard stdout, so they read it from this file instead.
    port = server.server_address[1]
    port_file = os.environ.get("HERMES_PRETEND_PORT_FILE")
    if port_file:
        with open(port_file, "w") as written:
            written.write(str(port))

        # A test does not always stop the one it started, so it stops when the tests do.
        def end_with(tests):
            while os.getppid() == tests:
                time.sleep(1)
            os._exit(0)

        threading.Thread(target=end_with, args=(os.getppid(),), daemon=True).start()
    print(f"Pretend gateway on http://127.0.0.1:{port}, token: {TOKEN}. Leave this running; Ctrl-C stops it.", flush=True)
    server.serve_forever()
