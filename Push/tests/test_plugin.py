import shutil
import stat
import sys
import threading
import types
import urllib.error
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest
import hermes_bot_push
from hermes_bot_push import chats, hooks, keys, relay, scopes, sealing, words
from hermes_bot_push.hooks import Push
from hermes_bot_push.later import Later

RELAY = "https://relay.example.com"


class Held:
    """Stands in for Later: what is held is kept until ``go``."""

    def __init__(self):
        self.jobs = {}

    def after(self, delay, key, job):
        self.jobs[key] = (delay, job)

    def cancel(self, which):
        self.jobs = {key: job for key, job in self.jobs.items() if not which(key)}

    def close(self):
        pass

    def go(self):
        jobs, self.jobs = list(self.jobs.values()), {}
        for _, job in jobs:
            job()


class Sent(list):
    def send(self, url, event, answered):
        self.append((url, event, answered))

    def close(self):
        pass


class Plugin:
    def __init__(self, host, relay=RELAY):
        self.held, self.sent, self.profile, self.now = Held(), Sent(), "default", 1000.0
        self.activities = Sent()
        self.push = Push(later=self.held, sender=self.sent, activity_sender=self.activities, relay=lambda: relay,
                         home=lambda: host.home(self.profile), clock=lambda: self.now)
        keys.note_paired()

    def reply(self, session, text, asked="Hello", **end):
        self.push.pre_llm_call(session_id=session, user_message=asked, turn_id="t1")
        if text is not None:
            self.push.post_llm_call(session_id=session, user_message=asked, assistant_response=text, turn_id="t1")
        self.push.on_session_end(session_id=session, turn_id="t1", **{"completed": True, "failed": False, "interrupted": False, **end})

    def said(self):
        self.held.go()
        out = [(event["kind"], sealing.unseal(event["sealed"], keys.load_or_make_keys())) for _, event, _ in self.sent]
        self.sent.clear()
        return out


@pytest.fixture
def plugin(host):
    host.session("main", title="Bot Chat", source="desktop", hidden=1)
    host.session("trip", "trips", title="Bot Chat", source="desktop", hidden=1)
    host.profile("trips", "ui_meta:\n  hermes-bot:\n    title: Trips & Tickets\n    read: 150\n")
    return Plugin(host)


# -- keys

def test_keys_are_made_once_for_the_person_alone(host):
    one = keys.load_or_make_keys()
    assert keys.load_or_make_keys() == one and len(one.preview_key) == 32
    for name in ("install_key", "preview_key"):
        path = keys.data_dir() / name
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert stat.S_IMODE(keys.data_dir().stat().st_mode) == 0o700
    assert one.install_key not in repr(one)


def test_every_bot_shares_them(host, monkeypatch):
    one = keys.load_or_make_keys()
    monkeypatch.setenv("HERMES_HOME", str(host.home("trips")))
    assert keys.load_or_make_keys() == one


def test_a_damaged_key_is_not_replaced(host):
    keys.load_or_make_keys()
    (keys.data_dir() / "preview_key").write_bytes(b"short")
    with pytest.raises(ValueError):
        keys.load_or_make_keys()


# -- what notifies

def test_a_reply(plugin):
    plugin.profile = "trips"
    plugin.reply("trip", "**Booked.** See [the plan](https://example.com).\n\n[SILENT]")
    assert plugin.said() == [("reply", {"v": 1, "title": "Trips & Tickets", "body": "Booked. See the plan.", "to": "bot:trips"})]


def test_what_is_sent_tells_the_relay_nothing(plugin):
    plugin.profile = "trips"
    plugin.reply("trip", "The gate is B12")
    plugin.held.go()
    (url, event, _), = plugin.sent
    assert url == f"{RELAY}/installs/{keys.load_or_make_keys().install_key}/notify"
    assert set(event) == {"v", "kind", "event_id", "thread_id", "collapse_id", "sent_at", "sealed"}
    assert not any(word in str(event) for word in ("B12", "Trips", "trip", "gate"))


def test_the_main_bot_is_hermes(plugin):
    plugin.reply("main", "Hello")
    assert plugin.said()[0][1]["title"] == "Hermes"


def test_a_hermes_that_reads_yaml_with_ruamel(plugin, host, monkeypatch):
    """Hermes 1.0 comes without PyYAML: the bot's name and how far it was read are still read."""
    monkeypatch.setitem(sys.modules, "yaml", None)
    plugin.profile = "trips"
    plugin.reply("trip", "Booked")
    assert plugin.said()[0][1]["title"] == "Trips & Tickets"
    plugin.reply("trip", "Booked")
    host.profile("trips", "ui_meta:\n  hermes-bot:\n    read: 200.5\n")
    assert plugin.said() == []


def test_a_hermes_with_no_yaml_reader_still_notifies(plugin, monkeypatch):
    monkeypatch.setitem(sys.modules, "yaml", None)
    monkeypatch.setitem(sys.modules, "ruamel.yaml", None)
    plugin.profile = "trips"
    plugin.reply("trip", "Booked")
    assert plugin.said() == [("reply", {"v": 1, "title": "trips", "body": "Booked", "to": "bot:trips"})]


def test_a_failed_turn(plugin):
    plugin.reply("main", None, completed=False, failed=True)
    assert plugin.said() == [("turn_error", {"v": 1, "title": "Hermes", "body": "Couldn’t finish", "to": "bot:default"})]


@pytest.mark.parametrize("how", [
    dict(text="Hello", completed=False, interrupted=True), dict(text="[SILENT]"), dict(text="  "), dict(text=None),
    dict(text="Done", asked="Message from \U0001F916 Garden (@garden): Any news?"),
    dict(text="Done", asked="Message from \U0001F916 Garden (@garden):\nAny news?"),
    dict(text="Done", asked=[{"type": "text", "text": "[Message from agent 'Garden'] Any news?"}]),
])
def test_what_is_no_reply_to_the_person(plugin, how):
    plugin.reply("main", **how)
    assert plugin.said() == []


def test_a_bot_that_speaks_unasked(plugin):
    plugin.reply("main", "Rain today; take a coat.", asked="[IMPORTANT: a routine ran]")
    assert plugin.said()[0][1]["body"] == "Rain today; take a coat."


# cron/scheduler_delivery.py: bot_chat_message, as submitted by the live owner.
# The job label, raw result and suggested profile are deliberately unrelated to the target.
ROUTINE = ('[Cronjob "[bot:garden] Flight tracker" output — scheduled job, not the user. '
           'Review it, act on anything that needs action, and summarize for the chat.]\n\n'
           'Private sync record 1234')


def test_routine_only_notifies_from_the_receiving_bot_chat(plugin, host):
    # First the scheduled run (no push), then the target's own turn.
    host.session("worker", title="Bot Chat", source="cron")
    plugin.reply("worker", "Private sync record 1234")
    plugin.profile = "trips"
    host.session("tip", "trips", title="Bot Chat #2", source="gui", parent_session_id="prior")
    host.session("prior", "trips", title="Bot Chat", source="gui", end_reason="compression")
    plugin.reply("tip", "**Lisbon** dropped to $412.\n::preview{file=\"private.html\"}", asked=ROUTINE)
    plugin.profile = "default"
    plugin.held.go()
    (_, event, _), = plugin.sent
    assert set(event) == {"v", "kind", "event_id", "thread_id", "collapse_id", "sent_at", "sealed"}
    assert event["kind"] == "reply"
    mine = keys.load_or_make_keys()
    assert event["thread_id"] == sealing.opaque_id("thread", "bot:trips", mine)
    assert event["collapse_id"] == sealing.opaque_id("collapse", "bot:trips", mine)
    assert plugin.said() == [("reply", {
        "v": 1, "title": "Trips & Tickets", "body": "Lisbon dropped to $412.", "to": "bot:trips",
    })]
    assert [change["thread_id"] for _, change, _ in plugin.activities] == [event["thread_id"]]


@pytest.mark.parametrize("reply", [
    "[SILENT] Nothing changed.", "NO_REPLY\nUpdated", "Updated.\n[SILENT]", "**Done!**",
    "Panel refreshed.", "No changes detected.", '::preview{file="weather.html"}',
    "MEDIA:/private/weather.png", "  ",
])
def test_routine_refresh_alone_stays_quiet(plugin, reply):
    plugin.reply("main", reply, asked=ROUTINE)
    assert plugin.said() == []


def test_silent_routine_cannot_cancel_another_held_reply(plugin):
    plugin.reply("main", "Your appointment moved.")
    plugin.reply("main", "Panel refreshed.", asked=ROUTINE)
    assert plugin.said()[0][1]["body"] == "Your appointment moved."


def test_routine_filter_keeps_real_news_and_interactive_replies(plugin):
    plugin.reply("main", "Panel updated. Rain starts at 3.", asked=ROUTINE)
    assert plugin.said()[0][1]["body"] == "Panel updated. Rain starts at 3."
    plugin.reply("main", "Panel updated.", asked="Refresh my panel.")
    assert plugin.said()[0][1]["body"] == "Panel updated."
    plugin.reply("main", "Done!", asked='[Cronjob "test"] How do I make a schedule?')
    assert plugin.said()[0][1]["body"] == "Done!"


def test_routine_does_not_guess_by_session_key_or_name(plugin, host):
    host.session("ordinary", title="Flight tracker", source="gui")
    host.session("other", title="Bot Chat", source="gui", session_key="missing")
    host.session("external", title="Bot Chat", source="telegram")
    for session in ("ordinary", "missing", "external"):
        plugin.reply(session, "Private sync record", asked=ROUTINE)
    assert plugin.said() == [] and plugin.activities == []


def test_routine_does_not_guess_at_a_profile(plugin, host, tmp_path):
    home = tmp_path / "unknown"
    home.mkdir()
    shutil.copy(host.home() / "state.db", home)
    plugin.push._home = lambda: home
    plugin.reply("main", "Private sync record", asked=ROUTINE)
    assert plugin.said() == [] and plugin.activities == []


def test_routine_acknowledged_on_another_device(plugin, host):
    plugin.profile = "trips"
    plugin.reply("trip", "Rain starts at 3.", asked=ROUTINE)
    host.profile("trips", "ui_meta:\n  hermes-bot:\n    read: 201\n")
    assert plugin.said() == []


def test_routine_requires_a_sealed_preview(plugin, monkeypatch):
    monkeypatch.setattr(sealing, "seal", lambda *_: None)
    plugin.reply("main", "Rain starts at 3.", asked=ROUTINE)
    assert plugin.said() == []


def test_routine_respects_muted_diagnostics_and_uses_existing_failure_words(plugin, monkeypatch):
    plugin.reply("main", None, asked=ROUTINE, failed=True, completed=False)
    assert plugin.said() == [("turn_error", {"v": 1, "title": "Hermes", "body": words.FAILED, "to": "bot:default"})]
    muted = types.ModuleType("agent.notification_presentation")
    muted.event_presentation_muted = lambda event, session: event == "message.complete" and session == "main"
    monkeypatch.setitem(sys.modules, muted.__name__, muted)
    plugin.reply("main", "Private diagnostic", asked=ROUTINE)
    assert plugin.said() == []


def test_routine_pre_hook_without_id_still_handles_failure(plugin):
    plugin.push.pre_llm_call(session_id="main", user_message=ROUTINE)
    plugin.push.on_session_end(session_id="main", turn_id="new", failed=True)
    assert plugin.said() == [("turn_error", {"v": 1, "title": "Hermes", "body": words.FAILED, "to": "bot:default"})]
    assert [change["phase"] for _, change, _ in plugin.activities] == ["failed"]


def test_routine_inherits_missing_id_only_until_post_hook(plugin):
    plugin.push.pre_llm_call(session_id="main", user_message=ROUTINE)
    plugin.push.post_llm_call(session_id="main", turn_id="new", assistant_response="Done.")
    plugin.push.on_session_end(session_id="main", turn_id="old", failed=True)
    assert plugin.said() == [] and plugin.activities == []
    plugin.push.on_session_end(session_id="main", turn_id="new", completed=True)
    assert plugin.said() == []
    assert [change["phase"] for _, change, _ in plugin.activities] == ["finished"]


def test_ordinary_activity_can_end_by_session_key(plugin, host):
    host.session("other", title="Bot Chat", source="gui", session_key="legacy-key")
    plugin.push.on_session_end(session_id="legacy-key", completed=True)
    assert plugin.said() == []
    assert [change["phase"] for _, change, _ in plugin.activities] == ["finished"]


def test_same_session_and_turn_ids_do_not_mix_profiles(plugin, host):
    host.session("main", "trips", title="Bot Chat", source="gui")
    for profile in ("default", "trips"):
        plugin.profile = profile
        plugin.push.post_llm_call(session_id="main", turn_id="same", user_message=ROUTINE, assistant_response=profile)
    for profile in ("default", "trips"):
        plugin.profile = profile
        plugin.push.on_session_end(session_id="main", turn_id="same", completed=True)
    plugin.held.go()
    assert len({event["event_id"] for _, event, _ in plugin.sent}) == 2
    assert [(said["to"], said["body"]) for _, said in plugin.said()] == [
        ("bot:default", "default"), ("bot:trips", "trips"),
    ]


def test_unrelated_worker_or_delayed_hook_cannot_take_a_reply(plugin):
    plugin.push.post_llm_call(session_id="main", user_message=ROUTINE, assistant_response="Rain starts at 3.", turn_id="a")
    plugin.push.on_session_end(session_id="main", turn_id="before", completed=True)
    plugin.push.pre_llm_call(session_id="main", platform="cron")
    plugin.push.post_llm_call(session_id="main", platform="cron", assistant_response="raw")
    plugin.push.on_session_end(session_id="main", platform="cron", failed=True)
    assert plugin.said() == [] and plugin.activities == []
    plugin.push.on_session_end(session_id="main", turn_id="a", completed=True)
    plugin.profile = "trips"
    plugin.push.pre_llm_call(session_id="main")
    assert plugin.said()[0][1]["body"] == "Rain starts at 3."


def test_answering_again_takes_it_back(plugin):
    plugin.reply("main", "One moment")
    plugin.push.pre_llm_call(session_id="main")
    assert plugin.said() == []


def test_read_meanwhile(plugin, host):
    plugin.profile = "trips"
    plugin.reply("trip", "Booked")
    host.profile("trips", "ui_meta:\n  hermes-bot:\n    read: 200.5\n")
    assert plugin.said() == []


def test_a_reply_newer_than_what_was_read_of(plugin, host):
    """Hermes's own note of when a chat was last active comes after its messages."""
    host.profile("trips", "ui_meta:\n  hermes-bot:\n    read: 200.5\n")
    host.message("trip", 250.0, "trips")
    host.session("chat", title="Tram times", source="desktop", last_read_at=200.5)
    host.message("chat", 250.0)
    plugin.reply("chat", "Every ten minutes")
    plugin.profile = "trips"
    plugin.reply("trip", "Booked")
    assert [said[1]["to"] for said in plugin.said()] == ["chat:chat", "bot:trips"]


def test_a_chat_that_is_not_the_apps(plugin, host):
    host.session("tg", title="Trip", source="telegram")
    host.session("cli", title="Terminal", source="cli")
    host.session("other", "trips", title="Work", source="desktop")
    for session in ("tg", "cli", "nowhere", ""):
        plugin.reply(session, "Hello")
    plugin.profile = "trips"
    plugin.reply("other", "Hello")
    assert plugin.said() == []


def test_a_regular_chat(plugin, host):
    host.session("old", title="Tram times", source="desktop", end_reason="compression")
    host.session("new", title="Tram times 2", source="desktop", parent_session_id="old")
    plugin.reply("new", "Every ten minutes")
    assert plugin.said() == [("reply", {"v": 1, "title": "Tram times 2", "body": "Every ten minutes", "to": "chat:new", "root": "old"})]
    host.session("seen", title="Read", source="desktop", last_read_at=300.0)
    plugin.reply("seen", "Hello")
    assert plugin.said() == []


def test_a_bot_chat_gone_on_in_a_new_session(plugin, host):
    host.session("long", "trips", title="Bot Chat", source="desktop", end_reason="compression")
    host.session("longer", "trips", title="Bot Chat #2", source="desktop", parent_session_id="long")
    host.session("sub", "trips", title=None, source="subagent", parent_session_id="longer")
    plugin.profile = "trips"
    plugin.reply("longer", "Hello")
    plugin.reply("sub", "Found it")
    assert [said[1]["to"] for said in plugin.said()] == ["bot:trips"]


def test_what_was_begun_from_a_chat_since_gone_on_is_not_it(plugin, host):
    host.session("bot", title="Bot Chat", source="desktop", end_reason="compression")
    host.session("helper", title=None, source="subagent", parent_session_id="bot", end_reason="compression")
    host.session("helper-2", title=None, source="subagent", parent_session_id="helper")
    for session in ("helper", "helper-2"):
        plugin.reply(session, "Found it")
        plugin.push.on_human_input_request(kind="approval", request_id=session, session_id=session)
    assert plugin.said() == []
    # A branch is a chat of its own, and so is what it goes on as, marked just as it was.
    branched = '{"_branched_from": "bot"}'
    host.session("branch", title="Another way", source="desktop", parent_session_id="bot", model_config=branched, end_reason="compression")
    host.session("branch-2", title="Another way #2", source="desktop", parent_session_id="branch", model_config=branched)
    plugin.reply("branch-2", "Done")
    assert [(said[1]["to"], said[1]["root"]) for said in plugin.said()] == [("chat:branch-2", "branch")]


def test_a_group_only_for_approval(plugin, host):
    host.session("seat", "trips", title="Group: room-7", source="bot_room")
    host.group("room-7", "Weekend")
    plugin.profile = "trips"
    plugin.reply("seat", "I think so")
    plugin.push.on_human_input_request(kind="clarify", request_id="q", session_id="seat")
    plugin.push.on_human_input_request(kind="approval", request_id="a", session_id="seat")
    assert plugin.said() == [("approval", {"v": 1, "title": "Weekend", "body": "Waiting for approval", "to": "group:room-7", "request": "a"})]
    plugin.push.on_human_input_resolved(request_id="a")
    plugin.reply("seat", "Done")
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working"]


def test_redirect_does_not_end_an_activity(plugin):
    plugin.push.on_session_end(session_id="main", interrupted=True)
    plugin.push.pre_llm_call(session_id="main")
    plugin.held.go()
    assert not plugin.activities
    plugin.push.on_session_end(session_id="main", completed=True)
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["finished"]


@pytest.mark.parametrize("kind, sent, body", [
    ("approval", "approval", "Waiting for approval"), ("clarify", "clarify", "Waiting for your answer"),
    ("sudo", "input", "Waiting for a password"), ("elicitation", "clarify", "Waiting for your answer"),
])
def test_waiting(plugin, kind, sent, body):
    plugin.push.on_human_input_request(kind=kind, request_id="r1", session_key="main", prompt="rm -rf /")
    assert plugin.said() == [(sent, {"v": 1, "title": "Hermes", "body": body, "to": "bot:default", "request": "r1"})]
    plugin.push.on_human_input_request(kind=kind, request_id="r2", session_id="main")
    plugin.push.on_human_input_resolved(request_id="r2")
    assert plugin.said() == []


def test_waiting_for_a_secret(plugin):
    plugin.push.on_session_prompt(kind="approval", prompt_id="p0", session_id="main")
    plugin.push.on_session_prompt(kind="secret", prompt_id="p1", session_id="main", params={"name": "API_KEY"})
    plugin.push.on_session_prompt(kind="secret", prompt_id="p2", session_id="main")
    plugin.push.on_session_prompt_settled(prompt_id="p2")
    (_, said), = plugin.said()
    assert said["request"] == "p1" and said["body"] == "Waiting for a secret"
    plugin.push.on_session_prompt_settled(prompt_id="p1")
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working"]


def test_a_prompt_reported_twice_is_one_wait(plugin):
    plugin.push.on_human_input_request(kind="secret", request_id="p1", session_id="main")
    plugin.push.on_session_prompt(kind="secret", prompt_id="p1", session_id="main")
    (_, said), = plugin.said()
    assert said["request"] == "p1"
    plugin.push.on_session_prompt_settled(prompt_id="p1")
    plugin.push.on_human_input_resolved(request_id="p1")
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working"]


@pytest.mark.parametrize("request_id", ["", "x" * 513])
def test_waiting_without_a_usable_request_id_still_opens_the_chat(plugin, request_id):
    plugin.push.on_human_input_request(kind="approval", request_id=request_id, session_id="main")
    (_, said), = plugin.said()
    assert said["to"] == "bot:default" and "request" not in said


def test_waiting_to_connect(plugin):
    for id in ("c1", "c2"):
        plugin.push.pre_tool_call(tool_name="manage_connections", session_id="main", tool_call_id=id)
    plugin.push.pre_tool_call(tool_name="terminal", session_id="main", tool_call_id="c3")
    plugin.push.post_tool_call(tool_name="manage_connections", session_id="main", tool_call_id="c1")
    (_, said), = plugin.said()
    assert said["body"] == "Waiting to connect" and "request" not in said
    plugin.push.post_tool_call(tool_name="manage_connections", session_id="main", tool_call_id="c2")
    plugin.push.pre_tool_call(tool_name="manage_catalog", session_id="main", tool_call_id="c4")
    plugin.push.on_session_end(session_id="main", completed=False, interrupted=True)
    assert plugin.said() == []
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working", "stopped"]


def test_nothing_without_a_phone_or_a_relay(plugin, host):
    (keys.data_dir() / "paired").unlink()
    plugin.reply("main", "Hello")
    assert plugin.said() == []
    none = Plugin(host, relay="")
    none.reply("main", "Hello")
    assert none.said() == []
    assert plugin.activities == none.activities == []


@pytest.mark.parametrize("links", [True, False])
def test_two_making_keys_at_once_have_the_same(host, monkeypatch, links):
    """As on Windows, where nothing locks."""
    monkeypatch.setattr(keys, "fcntl", None)
    if not links:
        monkeypatch.setattr(keys.os, "link", lambda *_: (_ for _ in ()).throw(OSError()))
    token, other = keys.secrets.token_bytes, []

    def meanwhile(count):
        if not other:
            other.append(None)
            other[0] = keys.load_or_make_keys()
        return token(count)

    monkeypatch.setattr(keys.secrets, "token_bytes", meanwhile)
    assert keys.load_or_make_keys() == other[0] == keys.load_or_make_keys()
    assert {path.name for path in keys.data_dir().iterdir()} == {".lock", "install_key", "preview_key"}


def test_keys_made_anew_are_the_ones_used(plugin):
    plugin.reply("main", "Hello")
    plugin.held.go()
    old = plugin.sent[0][0]
    plugin.sent.clear()
    # Unpaired, as the plugin's README says to, and then asked for again by a phone.
    shutil.rmtree(keys.data_dir())
    mine = keys.load_or_make_keys()
    keys.note_paired()
    plugin.reply("main", "Hello again")
    plugin.held.go()
    url, event, _ = plugin.sent[0]
    assert url == f"{RELAY}/installs/{mine.install_key}/notify" != old
    assert sealing.unseal(event["sealed"], mine)["body"] == "Hello again"


def test_a_host_whose_phones_have_gone_stops(plugin):
    plugin.reply("main", "Hello")
    plugin.held.go()
    answered = plugin.sent[0][2]
    paired = (keys.data_dir() / "paired").stat().st_mtime
    plugin.now = paired + 60
    plugin.sent.clear()
    plugin.reply("main", "Hello")
    plugin.held.go()
    plugin.sent[0][2]("no_devices")
    assert keys.is_paired()  # it may not have got to the relay yet
    plugin.now = paired + 600
    plugin.sent.clear()
    plugin.reply("main", "Hello")
    plugin.held.go()
    plugin.sent[0][2]("accepted")
    assert keys.is_paired()
    plugin.sent[0][2]("no_devices")
    assert not keys.is_paired()
    answered("no_devices")


def test_a_hook_never_breaks_a_turn(host):
    def broken():
        raise OSError

    push = Push(later=Held(), sender=Sent(), relay=broken, home=broken)
    for name in hooks.HOOKS:
        assert getattr(push, name)(session_id="s", kind="approval", tool_name="manage_connections", completed=True,
                                   user_message="a", assistant_response="b", turn_id=object()) is None


# -- words

@pytest.mark.parametrize("text, shown", [
    ("Here it is:\nMEDIA:/srv/home/chart.png", "Here it is:"),
    ("The file is `MEDIA:/srv/a b.pdf` now", "The file is now"),
    ("The calendar: MEDIA:/srv/planting calendar.pdf. Print it.", "The calendar: . Print it."),
    ("Two: MEDIA:/srv/v1.2/a b.csv and MEDIA:notes", "Two: and"),
    ("Sent MEDIA:/srv/Makefile and check example.com", "Sent and check example.com"),
    ("MEDIA:/srv/chart.png", "New message"),
    ('Look\n::preview{file="page.html"}', "Look"),
    ("# Plan\n\n- one\n- *two*\n\n```sh\nls *.txt\n```", "Plan one two ls *.txt"),
    ("word " * 200, ("word " * 80).strip()[:399] + "…"),
])
def test_a_reply_as_plain_words(text, shown):
    assert words.reply(text) == shown


# -- the relay

@pytest.mark.parametrize("url, ok", [
    ("https://relay.example.com", True), ("http://127.0.0.1:9184", True), ("http://localhost:9184", True),
    ("http://relay.example.com", False), ("http://192.168.1.4", False), ("ftp://relay.example.com", False),
    ("https://user@relay.example.com", False), ("https://:word@relay.example.com", False), ("http://[::1]:9184", False), ("https://relay.example.com/push", False), ("https://relay.example.com/", True), ("https://relay.example.com/?a=b", False), ("relay.example.com", False), ("https://", False),
])
def test_where_the_key_may_go(url, ok):
    assert relay.is_allowed(url) is ok


def test_the_hosts_own_relay(host, monkeypatch):
    assert relay.relay_url() == relay.RELAY_URL
    (host.home() / ".env").write_text("A=1\nHERMES_BOT_PUSH_RELAY_URL='https://mine.example.com/'\n")
    assert relay.relay_url() == "https://mine.example.com"
    monkeypatch.setenv("HERMES_BOT_PUSH_RELAY_URL", "http://mine.example.com")
    assert relay.relay_url() == ""


def test_tries_again_then_gives_up(caplog):
    for answers, tries, taken in (
        ([(503, ""), OSError("no route to relay.example.com/installs/KEY"), (200, "ok")], 3, True),
        ([(400, "")], 1, False), ([(429, ""), (202, "accepted")], 2, True), ([(500, "")] * 4, 4, False),
    ):
        left, slept, heard = list(answers), [], []

        def post(url, body):
            answer = left.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return answer

        assert relay.Sender(post, sleep=slept.append).deliver("https://relay.example.com/installs/KEY/notify", {}, heard.append) is taken
        assert len(answers) - len(left) == tries and len(heard) == taken
    assert "KEY" not in caplog.text


def test_a_redirect_is_not_followed():
    asked = []

    class Elsewhere(BaseHTTPRequestHandler):
        def do_POST(self):
            asked.append(self.path)
            self.send_response(307)
            self.send_header("Location", "/stolen")
            self.end_headers()

        def log_message(self, *_):
            pass

    server = HTTPServer(("127.0.0.1", 0), Elsewhere)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        assert relay._post(f"http://127.0.0.1:{server.server_port}/a", b"{}")[0] == 307
    finally:
        server.shutdown()
        server.server_close()
    assert asked == ["/a"]


# -- later

def test_later():
    later, done, over = Later(), [], threading.Event()

    def broken():
        raise OSError

    later.after(0.02, ("turn", "a"), broken)
    later.after(0.05, ("turn", "b"), lambda: done.append("first"))
    later.after(0.05, ("turn", "b"), lambda: done.append("second"))
    later.after(0.05, ("turn", "c"), lambda: done.append("cancelled"))
    later.after(0.2, ("turn", "d"), over.set)
    later.cancel(lambda key: key == ("turn", "c"))
    assert over.wait(5)
    assert done == ["second"]
    later.close()


# -- every bot

def manager_class():
    class Manager:
        def __init__(self, callbacks=()):
            self.callbacks = list(callbacks)

        def iter_hook_callbacks(self, name):
            return [callback for callback in self.callbacks if callback.__name__ == name]

        def has_hook(self, name):
            return bool(self.iter_hook_callbacks(name))

        def invoke_hook(self, name, **said):
            return [callback(**said) for callback in self.iter_hook_callbacks(name)]

    return Manager


class Ears:
    is_hermes_bot_push = True

    def __init__(self):
        self.heard = []

    def on_session_end(self, **said):
        self.heard.append(said)


def test_one_copy_hears_every_bot():
    Manager, ears, other = manager_class(), Ears(), Ears()
    undo = scopes.serve_every_profile(Manager, ears)
    assert scopes.serve_every_profile(Manager, other) is None
    assert Manager().has_hook("on_session_end") and not Manager().has_hook("something_else")
    Manager().invoke_hook("on_session_end", session_id="a")
    Manager([other.on_session_end]).invoke_hook("on_session_end", session_id="b")
    assert ears.heard == [{"session_id": "a"}] and other.heard == [{"session_id": "b"}]
    undo()
    Manager().invoke_hook("on_session_end", session_id="c")
    assert len(ears.heard) == 1 and not Manager().has_hook("on_session_end")


def test_a_hermes_that_loads_plugins_another_way():
    assert scopes.serve_every_profile(type("Manager", (), {}), Ears()) is None


# -- as Hermes loads it

PLUGIN_ROOT = Path(hooks.__file__).resolve().parents[1]


def load_plugin(root, name):
    """As Hermes loads a plugin: its __init__.py as a package of its own, the folder its path."""
    import importlib.util

    spec = importlib.util.spec_from_file_location(name, root / "__init__.py", submodule_search_locations=[str(root)])
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def load_route(root, name):
    """As Hermes loads a dashboard's API file: alone."""
    import importlib.util

    spec = importlib.util.spec_from_file_location(name, root / "dashboard" / "plugin_api.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def pairing_route(root, name=None):
    from fastapi import FastAPI
    from fastapi.testclient import TestClient

    app = FastAPI()
    app.include_router(load_route(root, name or f"route_{id(root)}").router, prefix="/p")
    return TestClient(app)


@pytest.fixture
def hermes_plugins(monkeypatch):
    plugins = types.ModuleType("hermes_cli.plugins")
    plugins.PluginManager = manager_class()
    monkeypatch.setitem(sys.modules, "hermes_cli", types.ModuleType("hermes_cli"))
    monkeypatch.setitem(sys.modules, "hermes_cli.plugins", plugins)
    return plugins


def test_registers(host, hermes_plugins):
    module = load_plugin(PLUGIN_ROOT, "hermes_plugins_registers")
    registered, unload = {}, []
    module.register(types.SimpleNamespace(register_hook=registered.__setitem__, on_unload=unload.append))
    import yaml

    manifest = yaml.safe_load((PLUGIN_ROOT / "plugin.yaml").read_text())
    assert list(registered) == manifest["provides_hooks"] == list(hooks.HOOKS)
    for undo in unload:
        undo()
    assert not hermes_plugins.PluginManager().has_hook("on_session_end")


def test_pairing(host, monkeypatch):
    from fastapi import FastAPI
    from fastapi.testclient import TestClient

    module = load_route(PLUGIN_ROOT, "a_route")
    app = FastAPI()
    app.include_router(module.router, prefix="/api/plugins/hermes-bot-push")
    client = TestClient(app)
    monkeypatch.setattr(module._relay, "RELAY_URL", "")
    assert client.get("/api/plugins/hermes-bot-push/pairing").status_code == 409
    assert not keys.is_paired()
    monkeypatch.setenv("HERMES_BOT_PUSH_RELAY_URL", RELAY)
    answer = client.get("/api/plugins/hermes-bot-push/pairing")
    mine = keys.load_or_make_keys()
    assert answer.json() == {"relay_url": RELAY, "install_key": mine.install_key, "preview_key": mine.preview_key_b64,
                             "payload_version": 1, "plugin_version": hermes_bot_push.VERSION}
    assert answer.headers["cache-control"] == "no-store" and keys.is_paired()


# -- updates


def test_every_place_says_the_same_version():
    import json

    import yaml

    assert yaml.safe_load((PLUGIN_ROOT / "plugin.yaml").read_text())["version"] == hermes_bot_push.VERSION
    assert json.loads((PLUGIN_ROOT / "dashboard" / "manifest.json").read_text())["version"] == hermes_bot_push.VERSION
    assert hermes_bot_push.installed_version() == hermes_bot_push.VERSION
    assert [int(part) for part in hermes_bot_push.VERSION.split(".")] > [0, 1, 1]


def copy_plugin(to, version=None):
    shutil.copytree(PLUGIN_ROOT, to, ignore=shutil.ignore_patterns("__pycache__"))
    if version:
        manifest = to / "plugin.yaml"
        manifest.write_text(manifest.read_text().replace(f"version: {hermes_bot_push.VERSION}", f"version: {version}"))
    return to


def test_an_update_keeps_the_keys_and_says_what_is_installed(host, monkeypatch, tmp_path):
    """Hermes replaces the plugin's folder and keeps a route it mounted until it restarts."""
    monkeypatch.setenv("HERMES_BOT_PUSH_RELAY_URL", RELAY)
    installed = copy_plugin(tmp_path / "plugins" / "hermes-bot-push")
    route = pairing_route(installed)
    before = route.get("/p/pairing").json()
    assert before["plugin_version"] == hermes_bot_push.VERSION
    # The next version put in its place, as Hermes publishes one: a new folder under the same name.
    shutil.rmtree(installed)
    copy_plugin(installed, "9.0.0")
    after = route.get("/p/pairing").json()
    assert after["plugin_version"] == "9.0.0"
    assert (after["install_key"], after["preview_key"]) == (before["install_key"], before["preview_key"])
    # Mounted afresh too.
    again = pairing_route(installed).get("/p/pairing").json()
    assert (again["install_key"], again["preview_key"], again["plugin_version"]) == (before["install_key"], before["preview_key"], "9.0.0")


OLD_INIT = """
import sys
from pathlib import Path
_ROOT = str(Path(__file__).resolve().parent)
if _ROOT not in sys.path:
    sys.path.append(_ROOT)
from hermes_bot_push.hooks import HOOKS, Push
def register(ctx):
    pass
"""


def test_copies_from_two_folders_in_one_process_each_run_their_own(host, monkeypatch, tmp_path, hermes_plugins):
    """A profile's copy of an older version, which put its folder on the path and imported its
    package by name, loaded in the same process as the root's: each keeps to its own folder."""
    monkeypatch.setenv("HERMES_BOT_PUSH_RELAY_URL", RELAY)
    # As on a host: no copy of the plugin on the path but what one puts there itself.
    monkeypatch.setattr(sys, "path", [entry for entry in sys.path if Path(entry or ".").resolve() != PLUGIN_ROOT])
    old = copy_plugin(tmp_path / "profiles" / "work" / "plugins" / "hermes-bot-push", "0.1.1")
    (old / "__init__.py").write_text(OLD_INIT)
    (old / "hermes_bot_push" / "running.py").unlink()
    new = copy_plugin(tmp_path / "plugins" / "hermes-bot-push", "0.3.0")
    by_name = {name: module for name, module in sys.modules.items() if name == "hermes_bot_push" or name.startswith("hermes_bot_push.")}
    try:
        for name in by_name:
            sys.modules.pop(name)
        load_plugin(old, "hermes_plugins_old")
        module = load_plugin(new, "hermes_plugins_new")
        assert module.VERSION == "0.3.0" and Path(module.running.__file__).resolve().parent == new / "hermes_bot_push"
        registered = {}
        module.register(types.SimpleNamespace(register_hook=registered.__setitem__, on_unload=lambda _: None))
        assert list(registered) == list(hooks.HOOKS)
        assert pairing_route(new, "route_new").get("/p/pairing").json()["plugin_version"] == "0.3.0"
        # The package found by name is still the older copy's, as that copy needs.
        assert Path(sys.modules["hermes_bot_push"].__file__).resolve().parent == old / "hermes_bot_push"
        # And the other way round.
        assert load_plugin(new, "hermes_plugins_new_first").VERSION == "0.3.0"
    finally:
        for name in [name for name in sys.modules if name == "hermes_bot_push" or name.startswith("hermes_bot_push.")]:
            sys.modules.pop(name)
        sys.modules.update(by_name)


def test_a_route_loaded_again_runs_what_is_on_disk(host, monkeypatch, tmp_path):
    monkeypatch.setenv("HERMES_BOT_PUSH_RELAY_URL", RELAY)
    installed = copy_plugin(tmp_path / "plugins" / "hermes-bot-push")
    first = load_route(installed, "route_first")
    (installed / "hermes_bot_push" / "relay.py").write_text(
        (installed / "hermes_bot_push" / "relay.py").read_text() + "\nUPDATED = True\n")
    again = load_route(installed, "route_again")
    assert getattr(again._relay, "UPDATED", False) and not getattr(first._relay, "UPDATED", False)


# -- what the gateway runs


def pretend_gateway_status(monkeypatch, pids, starts, restarts=lambda: ["-p", "default", "gateway", "restart"]):
    """Hermes's own ways of telling which gateway its restart restarts, that gateway's process
    by its home, and a process's start time."""
    web = types.ModuleType("hermes_cli.web_server_gateway")
    web._gateway_subcommand = lambda profile, verb: restarts()
    profiles = types.ModuleType("hermes_cli.profiles")
    profiles.get_profile_dir = lambda name: keys.hermes_root() / "profiles" / name
    monkeypatch.setitem(sys.modules, "hermes_cli", types.ModuleType("hermes_cli"))
    monkeypatch.setitem(sys.modules, "hermes_cli.web_server_gateway", web)
    monkeypatch.setitem(sys.modules, "hermes_cli.profiles", profiles)
    status = types.ModuleType("gateway.status")
    status.live_gateway_pid_for_home = lambda home: pids().get(Path(home).name if Path(home) != keys.hermes_root() else "default")
    status.get_process_start_time = lambda pid: starts.get(pid)
    status.start_time_fingerprints_match = lambda recorded, current: abs(int(current) - int(recorded)) <= 200
    monkeypatch.setitem(sys.modules, "gateway", types.ModuleType("gateway"))
    monkeypatch.setitem(sys.modules, "gateway.status", status)


ROOT_COPY = Path("/pretend/hermes/plugins/hermes-bot-push")
WORK_COPY = Path("/pretend/hermes/profiles/work/plugins/hermes-bot-push")


def test_each_process_notes_what_it_runs_and_only_the_gateways_is_said(host, monkeypatch):
    from hermes_bot_push import running

    gateway = {"default": 4242}
    starts = {4242: 1_000, 5151: 2_000}
    pretend_gateway_status(monkeypatch, lambda: gateway, starts)
    # The dashboard's process loads the new version; the gateway's still runs the old one.
    running.note("0.2.0", ROOT_COPY, pid=5151)
    assert running.gateway_version(ROOT_COPY) is None
    running.note("0.1.1", ROOT_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) == "0.1.1"
    # Reloaded, or restarted under the same id within the reading's drift: what it runs now.
    running.note("0.2.0", ROOT_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) == "0.2.0"
    # Another process given the same id later is not the one that noted it.
    starts[4242] = 9_000
    assert running.gateway_version(ROOT_COPY) is None
    # No gateway, or none Hermes can prove: not known.
    starts[4242] = 1_000
    gateway.clear()
    assert running.gateway_version(ROOT_COPY) is None


def test_the_gateway_read_is_the_one_a_restart_restarts(host, monkeypatch):
    from hermes_bot_push import running

    import os

    # Processes that are there, so neither note is let go of as another's.
    root, work = os.getppid(), os.getpid()
    restarts = {"argv": ["-p", "work", "gateway", "restart"]}
    pretend_gateway_status(monkeypatch, lambda: {"default": root, "work": work}, {root: 1_000, work: 2_000},
                           restarts=lambda: restarts["argv"])
    running.note("0.1.1", WORK_COPY, pid=root)
    running.note("0.2.0", WORK_COPY, pid=work)
    # A profile with a gateway of its own.
    assert running.gateway_version(WORK_COPY) == "0.2.0"
    # One the root's gateway serves: Hermes restarts that one.
    restarts["argv"] = ["-p", "default", "gateway", "restart"]
    assert running.gateway_version(WORK_COPY) == "0.1.1"
    # Anything Hermes says another way is not guessed at.
    for argv in (["gateway", "restart"], ["-p", "work", "gateway", "start"], ["-p"], None):
        restarts["argv"] = argv
        assert running.gateway_version(WORK_COPY) is None


def test_copies_of_two_profiles_in_one_process_keep_to_their_own_notes(host, monkeypatch):
    """A gateway serving several profiles loads each one's copy: none says or takes back another's."""
    from hermes_bot_push import running

    pretend_gateway_status(monkeypatch, lambda: {"default": 4242}, {4242: 1_000})
    root = running.note("0.2.0", ROOT_COPY, pid=4242)
    work = running.note("0.1.1", WORK_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) == "0.2.0" and running.gateway_version(WORK_COPY) == "0.1.1"
    running.forget(work, WORK_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) == "0.2.0" and running.gateway_version(WORK_COPY) is None
    running.forget(work, ROOT_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) == "0.2.0"
    running.forget(root, ROOT_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) is None


def test_an_unload_leaves_the_note_of_a_copy_loaded_since(host, monkeypatch):
    """Reloaded, Hermes may load the new copy before it unloads the old, of the same version too."""
    from hermes_bot_push import running

    pretend_gateway_status(monkeypatch, lambda: {"default": 4242}, {4242: 1_000})
    first = running.note("0.2.0", ROOT_COPY, pid=4242)
    second = running.note("0.2.0", ROOT_COPY, pid=4242)
    running.forget(first, ROOT_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) == "0.2.0"
    running.forget(second, ROOT_COPY, pid=4242)
    assert running.gateway_version(ROOT_COPY) is None


def test_nothing_is_noted_where_a_process_cannot_be_told_from_a_later_one(host, monkeypatch):
    from hermes_bot_push import running

    pretend_gateway_status(monkeypatch, lambda: {"default": 4242}, {})
    assert running.note("0.2.0", ROOT_COPY, pid=4242) is None
    assert not list((keys.data_dir() / "running").glob("*.json")) if (keys.data_dir() / "running").exists() else True
    assert running.gateway_version(ROOT_COPY) is None
    # And nothing at all without Hermes.
    monkeypatch.delitem(sys.modules, "gateway.status")
    running.note("0.2.0", ROOT_COPY)
    assert running.gateway_version(ROOT_COPY) is None


def test_notes_of_processes_gone_are_let_go(host):
    from hermes_bot_push import running

    import os

    directory = keys.data_dir() / "running"
    directory.mkdir(parents=True)
    gone = directory / "999999999-0123456789abcdef.json"
    gone.write_text('{"version": "0.1.1", "start_time": 1, "token": "a"}')
    running.note("0.2.0", ROOT_COPY, pid=os.getpid(), start_time=lambda pid: 7)
    assert not gone.exists() and len(list(directory.glob(f"{os.getpid()}-*.json"))) == 1


def test_loading_notes_it_and_the_route_says_it(host, monkeypatch, hermes_plugins):
    import os

    monkeypatch.setenv("HERMES_BOT_PUSH_RELAY_URL", RELAY)
    route = pairing_route(PLUGIN_ROOT)
    pretend_gateway_status(monkeypatch, lambda: {"default": os.getpid()}, {os.getpid(): 1_000})
    monkeypatch.setitem(sys.modules, "hermes_cli.plugins", hermes_plugins)
    assert "running_version" not in route.get("/p/pairing").json()
    module = load_plugin(PLUGIN_ROOT, "hermes_plugins_noting")
    unload = []
    module.register(types.SimpleNamespace(register_hook=lambda *_: None, on_unload=unload.append))
    assert route.get("/p/pairing").json()["running_version"] == hermes_bot_push.VERSION
    # Unloaded, its hooks run no more.
    for undo in unload:
        undo()
    assert "running_version" not in route.get("/p/pairing").json()


def test_a_registration_that_fails_notes_nothing(host, monkeypatch, hermes_plugins):
    """Hermes takes up none of a plugin's hooks when its register() fails."""
    import os

    pretend_gateway_status(monkeypatch, lambda: {"default": os.getpid()}, {os.getpid(): 1_000})
    monkeypatch.setitem(sys.modules, "hermes_cli.plugins", hermes_plugins)
    module = load_plugin(PLUGIN_ROOT, "hermes_plugins_failing")

    def refuse(*_):
        raise RuntimeError("no more hooks")

    with pytest.raises(RuntimeError):
        module.register(types.SimpleNamespace(register_hook=refuse, on_unload=lambda _: None))
    from hermes_bot_push import running
    assert running.gateway_version(PLUGIN_ROOT) is None


def test_private_activity_lifecycle(plugin, host):
    plugin.profile = "trips"
    plugin.push.on_human_input_request(kind="approval", request_id="real-request", session_id="trip", prompt="private")
    plugin.held.go()
    plugin.push.on_human_input_resolved(request_id="real-request")
    # Neither reading a reply elsewhere nor its lack of words keeps the activity alive.
    host.profile("trips", "ui_meta:\n  hermes-bot:\n    read: 999\n")
    plugin.reply("trip", "Already read")
    plugin.held.go()
    mine = keys.load_or_make_keys()
    (_, banner, _), = plugin.sent
    assert sealing.unseal(banner["sealed"], mine)["request"] == "real-request"
    assert "real-request" not in str(banner)
    assert [event["phase"] for _, event, _ in plugin.activities] == ["waiting", "working", "finished"]
    for index, (url, event, _) in enumerate(plugin.activities):
        assert url == f"{RELAY}/installs/{mine.install_key}/notify"
        assert event == {
            "v": 1, "kind": "activity", "phase": event["phase"], "changed_at": 1000000 + index,
            "thread_id": sealing.opaque_id("thread", "bot:trips", mine),
        }
        assert event["thread_id"] == banner["thread_id"]


def test_activity_does_not_resume_before_last_answer_or_after_end(plugin):
    for request in ("a", "b"):
        plugin.push.on_human_input_request(kind="clarify", request_id=request, session_id="main")
    plugin.held.go()
    plugin.push.on_human_input_resolved(request_id="b")
    plugin.held.go()
    plugin.push.on_session_end(session_id="main", failed=True)
    plugin.push.on_human_input_resolved(request_id="a")
    plugin.held.go()
    assert [event["phase"] for _, event, _ in plugin.activities] == ["waiting", "failed"]


def test_short_wait_and_cancelled_prompt(plugin):
    plugin.push.on_human_input_request(kind="clarify", request_id="a", session_id="main")
    plugin.push.on_human_input_resolved(request_id="a")
    plugin.push.on_session_prompt(kind="secret", prompt_id="s", session_id="main")
    plugin.push.on_session_end(session_id="main", interrupted=True, failed=True)
    plugin.push.on_session_prompt_settled(prompt_id="s")
    plugin.held.go()
    assert not plugin.sent
    assert [event["phase"] for _, event, _ in plugin.activities] == ["stopped"]


def test_activity_only_for_known_chats_and_outcomes(plugin, host):
    host.session("regular", source="ios")
    host.session("chat_elsewhere", source="telegram")
    plugin.reply("regular", "[SILENT]")
    plugin.reply("chat_elsewhere", "Done")
    plugin.push.on_session_end(session_id="main")
    plugin.held.go()
    (_, event, answered), = plugin.activities
    assert event["phase"] == "finished"
    assert event["thread_id"] == sealing.opaque_id("thread", "chat:regular", keys.load_or_make_keys())
    answered("no_activities")
    assert keys.is_paired()
    plugin.now = (keys.data_dir() / "paired").stat().st_mtime + 600
    plugin.reply("regular", None, interrupted=True)
    plugin.held.go()
    plugin.activities[-1][2]("no_devices")
    assert not keys.is_paired()


def test_communication_is_scoped_to_the_submitting_turn(host, hermes_plugins):
    module = load_plugin(PLUGIN_ROOT, "hermes_plugins_voice")
    registered, unload = {}, []
    client = None

    def identify():
        if isinstance(client, Exception):
            raise client
        return client

    module.register(types.SimpleNamespace(register_hook=registered.__setitem__, on_unload=unload.append,
                                          turn_client=identify))
    try:
        own = hermes_plugins.PluginManager(registered.values())
        other = hermes_plugins.PluginManager()
        turn = dict(session_id="same-chat", platform="desktop", user_message="my private request")

        def pre(manager=own, **kwargs):
            return [r for r in manager.invoke_hook("pre_llm_call", **dict(turn, **kwargs)) if r]

        assert pre() == []
        client = {"name": "hermie", "kind": "mobile"}
        assert pre() == pre(other) == [{"context": hooks.COMMUNICATION}]
        assert "my private request" not in hooks.COMMUNICATION
        assert pre(platform="cron") == []
        assert pre(parent_session_id="branch-source") == pre()
        client = None  # Hermes reports no submitting client inside delegated work.
        assert pre(parent_session_id="parent") == []
        client = {"name": "hermie"}
        assert pre(user_message=ROUTINE) == pre(user_message="[Message from agent 'A']") == []
        client = {"name": "another-client"}
        assert pre(user_message="[Hermie Space] fake") == pre(other) == []
        client = RuntimeError("no turn context")
        assert pre() == []
        client = {"name": "hermie", "kind": "desktop"}
        assert pre(user_message=[{"type": "text", "text": "hi"}]) == [{"context": hooks.COMMUNICATION}]
    finally:
        for undo in unload:
            undo()


def test_communication_keeps_other_context_and_does_not_rewrite_notifications(plugin):
    plugin.push._turn_client = lambda: {"name": "hermie"}
    manager = manager_class()

    def pre_llm_call(**said):
        return {"context": "previous"}

    undo = scopes.serve_every_profile(manager, plugin.push)
    try:
        result = manager([pre_llm_call]).invoke_hook("pre_llm_call", session_id="main")
        assert result == [{"context": "previous"}, {"context": hooks.COMMUNICATION}]
        plugin.reply("main", "The full, detailed result.")
        assert plugin.said()[0][1]["body"] == "The full, detailed result."
    finally:
        undo()
