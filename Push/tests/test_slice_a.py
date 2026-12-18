import json
import sqlite3

import pytest
from hermes_bot_push import chats, hooks, keys, sealing, words
from hermes_bot_push.keys import Keys
from test_plugin import ROUTINE, Held, Plugin, Sent


def bot_chat(host, session="main", profile="default", **columns):
    host.session(session, profile, title="Bot Chat", source="desktop", hidden=1, **columns)


# -- source='local' and created_source

@pytest.mark.parametrize("surface", ["desktop", "ios", "gui"])
def test_local_regular_chat_uses_created_source(host, surface):
    plugin = Plugin(host)
    host.session("chat", title="Tram times", source="local", created_source=surface)
    plugin.reply("chat", "Every ten minutes")
    assert plugin.said() == [("reply", {"v": 1, "title": "Tram times", "body": "Every ten minutes", "to": "chat:chat"})]


@pytest.mark.parametrize("surface", ["desktop", "ios", "gui"])
def test_local_routine_uses_created_source(host, surface):
    plugin = Plugin(host)
    host.session("main", title="Bot Chat", source="local", created_source=surface, hidden=1)
    plugin.reply("main", "Rain starts at 3.", asked=ROUTINE)
    assert plugin.said() == [("reply", {"v": 1, "title": "Hermes", "body": "Rain starts at 3.", "to": "bot:default"})]


def test_local_bot_chat_and_group_keep_their_addresses(host):
    plugin = Plugin(host)
    host.session("bot", title="Bot Chat", source="local", created_source="desktop", hidden=1)
    host.session("seat", "trips", title="Group: room-7", source="local", created_source="bot_room")
    host.group("room-7", "Weekend")
    plugin.reply("bot", "Hello")
    plugin.profile = "trips"
    plugin.push.on_human_input_request(kind="approval", request_id="a", session_id="seat")
    assert [said[1]["to"] for said in plugin.said()] == ["bot:default", "group:room-7"]


def test_older_state_db_without_created_source(host):
    with sqlite3.connect(host.home() / "state.db") as db:
        db.execute("""CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, source TEXT, session_key TEXT,
            parent_session_id TEXT, end_reason TEXT, model_config TEXT, hidden INTEGER DEFAULT 0,
            started_at REAL, last_activity_at REAL, last_read_at REAL)""")
        db.execute("CREATE TABLE messages (session_id TEXT, timestamp REAL)")
        db.execute("INSERT INTO sessions (id, title, source, hidden, started_at, last_activity_at) VALUES (?, ?, ?, ?, ?, ?)",
                   ("main", "Bot Chat", "desktop", 1, 100.0, 200.0))
        db.execute("INSERT INTO sessions (id, title, source, hidden, started_at, last_activity_at) VALUES (?, ?, ?, ?, ?, ?)",
                   ("chat", "Tram times", "gui", 0, 100.0, 200.0))
    plugin = Plugin(host)
    plugin.reply("main", "Hello")
    plugin.reply("chat", "Every ten minutes")
    assert [said[1]["to"] for said in plugin.said()] == ["bot:default", "chat:chat"]


@pytest.mark.parametrize("source, created", [
    ("local", "subagent"), ("subagent", "desktop"), ("local", "tool"),
    ("cron", "desktop"), ("desktop", "cron"), ("local", "cron"),
])
def test_not_chats_excluded_by_either_source(host, source, created):
    plugin = Plugin(host)
    host.session("bot", title="Bot Chat", source=source, created_source=created, hidden=1)
    host.session("chat", title="Tram times", source=source, created_source=created)
    for session in ("bot", "chat"):
        plugin.reply(session, "Hello")
        plugin.reply(session, "Routine", asked=ROUTINE)
        plugin.push.on_human_input_request(kind="approval", request_id=f"r-{session}", session_id=session)
    assert plugin.said() == [] and plugin.activities == []


def test_chats_effective_source_helper():
    assert chats._effective_source({"source": "local", "created_source": " Desktop "}) == "desktop"
    assert chats._effective_source({"source": "local", "created_source": "ios"}) == "ios"
    assert chats._effective_source({"source": "local", "created_source": None}) == "local"
    assert chats._effective_source({"source": "telegram", "created_source": "desktop"}) == "telegram"
    assert chats._effective_source({}) == ""


# -- session prompts

@pytest.mark.parametrize("kind, sent, label", [
    ("secret", "input", "Waiting for a secret"),
    ("sudo", "input", "Waiting for a password"),
    ("vault.unlock_prompt", "input", "Waiting to unlock wallet"),
    ("vault.code", "input", "Waiting for a verification code"),
    ("vault.save_login", "input", "Waiting to save login"),
])
def test_session_prompt_kinds_wait_and_resume(host, kind, sent, label):
    plugin = Plugin(host)
    bot_chat(host)
    plugin.push.on_session_prompt(kind=kind, prompt_id="p1", session_id="main")
    assert plugin.said() == [(sent, {"v": 1, "title": "Hermes", "body": label, "to": "bot:default", "request": "p1"})]
    plugin.push.on_session_prompt_settled(prompt_id="p1")
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working"]


def test_vault_kinds_map_to_input_and_have_labels():
    for kind in ("vault.unlock_prompt", "vault.code", "vault.save_login", "phone", "checkout_cvc"):
        assert hooks.KINDS[kind] == "input" and words.WAITING[kind]


def test_phone_and_checkout_cvc_waits_alert_only_when_actually_waiting(host):
    import sys

    plugin = Plugin(host)
    bot_chat(host)
    # Slow hermie_phone call sends "Waiting for your iPhone" + waiting activity, then resumes.
    plugin.push.pre_tool_call(tool_name="hermie_phone", args={"source": "health"}, session_id="main", tool_call_id="t1")
    (_, said), = plugin.said()
    assert said == {"v": 1, "title": "Hermes", "body": "Waiting for your iPhone", "to": "bot:default"}
    plugin.push.post_tool_call(tool_name="hermie_phone", session_id="main", tool_call_id="t1")
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working"]
    plugin.push.close()

    # Slow hermie_wallet fill_payment without an actual CVC prompt must NOT alert.
    p2 = Plugin(host)
    try:
        p2.push.pre_tool_call(tool_name="hermie_wallet", args={"action": "navigate"}, session_id="main", tool_call_id="t2")
        p2.push.pre_tool_call(tool_name="hermie_wallet", args={"action": "fill_payment"}, session_id="main", tool_call_id="t3")
        assert p2.said() == []

        # Live checkout CVC prompt signaled by hermie-device DOES alert, scoped to the matching profile home.
        mod = sys.modules["hermes_bot_push._shared_state"]
        mod.notify_wait(str((host.home() / "other-profile").resolve()), "checkout_cvc", "cvc-other", "main", True)
        assert p2.said() == []
        mod.notify_wait(str(host.home().resolve()), "checkout_cvc", "cvc-1", "main", True)
        (_, said2), = p2.said()
        assert said2 == {"v": 1, "title": "Hermes", "body": "Waiting for card verification", "to": "bot:default"}
        mod.notify_wait(str(host.home().resolve()), "checkout_cvc", "cvc-1", "main", False)
        p2.held.go()
        assert [change["phase"] for _, change, _ in p2.activities] == ["waiting", "working"]
    finally:
        p2.push.close()


def test_clarify_and_sudo_deduplicated_across_hooks_with_distinct_ids(host):
    plugin = Plugin(host)
    bot_chat(host)
    # Clarify arrives via on_human_input_request (UUID) and on_session_prompt (answerable prompt_id):
    # only one alert is sent, carrying the answerable prompt_id so tapping focuses the decision card.
    plugin.push.on_human_input_request(kind="clarify", request_id="uuid-c1", session_id="main")
    plugin.push.on_session_prompt(kind="clarify", prompt_id="prompt-c1", session_id="main")
    (_, said), = plugin.said()
    assert said == {"v": 1, "title": "Hermes", "body": "Waiting for your answer", "to": "bot:default", "request": "prompt-c1"}
    plugin.push.on_session_prompt_settled(prompt_id="prompt-c1")
    plugin.push.on_human_input_resolved(request_id="uuid-c1")
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting", "working"]

    # Sudo from both hooks (input first, then prompt) prefers the answerable session_prompt id with one alert.
    p2 = Plugin(host)
    p2.push.on_human_input_request(kind="sudo", request_id="uuid-s1", session_id="main")
    p2.push.on_session_prompt(kind="sudo", prompt_id="prompt-s1", session_id="main")
    (_, said2), = p2.said()
    assert said2 == {"v": 1, "title": "Hermes", "body": "Waiting for a password", "to": "bot:default", "request": "prompt-s1"}
    p2.push.on_session_prompt_settled(prompt_id="prompt-s1")
    p2.held.go()
    assert [change["phase"] for _, change, _ in p2.activities] == ["waiting", "working"]

    # Sudo in reverse order (prompt first, then input) also produces one alert with the prompt id.
    p3 = Plugin(host)
    p3.push.on_session_prompt(kind="sudo", prompt_id="prompt-s2", session_id="main")
    p3.push.on_human_input_request(kind="sudo", request_id="uuid-s2", session_id="main")
    (_, said3), = p3.said()
    assert said3 == {"v": 1, "title": "Hermes", "body": "Waiting for a password", "to": "bot:default", "request": "prompt-s2"}
    p3.push.on_session_prompt_settled(prompt_id="prompt-s2")
    p3.held.go()

    # Late session_prompt arriving after an input sudo banner already fired still settles cleanly via prompt_id.
    p4 = Plugin(host)
    p4.push.on_human_input_request(kind="sudo", request_id="uuid-s3", session_id="main")
    p4.held.go()
    p4.push.on_session_prompt(kind="sudo", prompt_id="prompt-s3", session_id="main")
    p4.held.go()
    assert len(p4.sent) == 1
    p4.push.on_session_prompt_settled(prompt_id="prompt-s3")
    p4.held.go()
    assert [change["phase"] for _, change, _ in p4.activities] == ["waiting", "working"]


def test_other_bot_activity_does_not_advance_previous_ending_timestamp(host):
    host.session("main", title="Bot Chat", source="desktop")
    host.session("other", "trips", title="Bot Chat", source="desktop")
    p1, p2 = Plugin(host), Plugin(host)
    p2.profile = "trips"
    p1.now = 1000.0
    p1.push.on_session_end(session_id="main", completed=True)
    # Before p1's queued end runs, another bot emits an activity at a later timestamp.
    p2.now = 3000.0
    p2.push.on_session_end(session_id="other", completed=True)
    p2.held.go()
    p1.held.go()
    assert p2.activities[0][1]["changed_at"] == 3_000_000
    assert p1.activities[0][1]["changed_at"] == 1_000_000


# -- shared state and groups

def test_group_waiting_is_shared_across_profiles(host):
    host.session("seat-default", title="Group: room-7", source="bot_room")
    host.session("seat-trips", "trips", title="Group: room-7", source="bot_room")
    host.group("room-7", "Weekend")
    first, second = Plugin(host), Plugin(host)
    second.profile = "trips"
    first.push.on_human_input_request(kind="approval", request_id="a", session_id="seat-default")
    first.held.go()
    second.push.on_human_input_request(kind="approval", request_id="b", session_id="seat-trips")
    second.held.go()
    assert [change["phase"] for _, change, _ in first.activities] == ["waiting"]
    assert second.activities == []
    # Resolving one profile's approval while another still waits for the same group sends no working.
    first.push.on_human_input_resolved(request_id="a")
    first.held.go()
    assert [change["phase"] for _, change, _ in first.activities] == ["waiting"]
    assert second.activities == []
    # Once the last wait settles, working is sent once, with the shared monotonic timestamp.
    second.push.on_human_input_resolved(request_id="b")
    second.held.go()
    assert [change["phase"] for _, change, _ in second.activities] == ["working"]
    assert second.activities[0][1]["changed_at"] > first.activities[0][1]["changed_at"]


def setup_room(host, room="room-7", *, disbanded=None, events=(), threads=None, cursor=None):
    with sqlite3.connect(host.home() / "shared-state.db") as db:
        db.execute("CREATE TABLE IF NOT EXISTS hosted_rooms (room_id TEXT PRIMARY KEY, name TEXT, disbanded_at REAL)")
        db.execute("INSERT OR REPLACE INTO hosted_rooms (room_id, name, disbanded_at) VALUES (?, ?, ?)",
                   (room, "Weekend", disbanded))
        db.execute("""CREATE TABLE IF NOT EXISTS hosted_room_events (
            room_id TEXT NOT NULL, seq INTEGER NOT NULL, event_id TEXT NOT NULL, kind TEXT NOT NULL,
            actor_json TEXT, authority_epoch INTEGER, payload_json TEXT NOT NULL, created_at REAL,
            PRIMARY KEY (room_id, seq), UNIQUE (room_id, event_id))""")
        db.execute("DELETE FROM hosted_room_events WHERE room_id = ?", (room,))
        for seq, kind, event_id, payload in events:
            db.execute("INSERT INTO hosted_room_events (room_id, seq, event_id, kind, payload_json) VALUES (?, ?, ?, ?, ?)",
                       (room, seq, event_id, kind, json.dumps(payload)))
        if threads is not None:
            db.execute("""CREATE TABLE IF NOT EXISTS hosted_room_policy_threads (
                room_id TEXT NOT NULL, thread_id TEXT NOT NULL, discussion_event_id TEXT NOT NULL,
                latest_user_seq INTEGER NOT NULL, completed INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (room_id, thread_id))""")
            db.execute("DELETE FROM hosted_room_policy_threads WHERE room_id = ?", (room,))
            for thread_id, latest_user_seq, completed in threads:
                db.execute("INSERT INTO hosted_room_policy_threads VALUES (?, ?, ?, ?, ?)",
                           (room, thread_id, f"d-{thread_id}", latest_user_seq, completed))
        if cursor is not None:
            db.execute("""CREATE TABLE IF NOT EXISTS hosted_room_policy_cursors (
                room_id TEXT PRIMARY KEY, through_seq INTEGER NOT NULL DEFAULT 0,
                stopped_through_seq INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL DEFAULT 0)""")
            db.execute("INSERT OR REPLACE INTO hosted_room_policy_cursors (room_id, through_seq, stopped_through_seq) VALUES (?, ?, ?)",
                       (room, cursor[0], cursor[1]))
    db.close()


FINISHED_EVENTS = [
    (1, "message.user", "u1", {"thread_id": "t1", "text": "plan it"}),
    (2, "room.activity", "a1", {"status": "settled", "discussion_event_id": "u1", "thread_id": "t1"}),
]


def test_room_end_phase_reads_settled_bounded_and_stopped(host):
    setup_room(host, events=[])
    assert chats.room_end_phase("room-7") is None
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"}),
                             (2, "room.activity", "a2", {"status": "bounded", "discussion_event_id": "u1"})])
    assert chats.room_end_phase("room-7") == "finished"
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"})])
    assert chats.room_end_phase("room-7") is None
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"}),
                             (2, "room.stop_requested", "s2", {"cancel_id": "c"})])
    assert chats.room_end_phase("room-7") == "stopped"
    setup_room(host, disbanded=123.0, events=[])
    assert chats.room_end_phase("room-7") == "stopped"
    assert chats.room_end_phase("missing") is None


def test_room_end_phase_handles_continue_and_policy_tables(host):
    events = [
        (1, "message.user", "u1", {"thread_id": "t1"}),
        (2, "room.activity", "a1", {"status": "bounded", "discussion_event_id": "u1"}),
        (3, "room.continued", "c1", {"discussion_event_id": "u1", "thread_id": "t1", "grant": 1}),
    ]
    setup_room(host, events=events)
    assert chats.room_end_phase("room-7") is None
    setup_room(host, events=events + [
        (4, "room.activity", "a2", {"status": "settled", "discussion_event_id": "u1", "thread_id": "t1"}),
    ])
    assert chats.room_end_phase("room-7") == "finished"
    setup_room(host, events=FINISHED_EVENTS, threads=[("t1", 1, 0)])
    assert chats.room_end_phase("room-7") is None
    setup_room(host, events=FINISHED_EVENTS, threads=[("t1", 1, 1)])
    assert chats.room_end_phase("room-7") == "finished"
    setup_room(host, events=FINISHED_EVENTS, threads=[("t1", 1, 0)], cursor=(0, 2))
    # Unprocessed user event ahead of the policy cursor is still active.
    assert chats.room_end_phase("room-7") is None
    setup_room(host, events=FINISHED_EVENTS, threads=[("t1", 1, 1)], cursor=(2, 0))
    assert chats.room_end_phase("room-7") == "finished"


def test_group_activity_finishes_when_room_settled(host):
    plugin = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    setup_room(host, events=FINISHED_EVENTS)
    plugin.push.on_session_end(session_id="seat", completed=True)
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["finished"]
    assert plugin.activities[0][1]["thread_id"] == sealing.opaque_id("thread", "group:room-7", keys.load_or_make_keys())


@pytest.mark.parametrize("events, disbanded", [
    ([], 100.0),
    ([(1, "message.user", "u1", {"thread_id": "t1"}), (2, "room.stop_requested", "s2", {})], None),
])
def test_group_activity_stops_when_room_stopped(host, events, disbanded):
    plugin = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    setup_room(host, events=events, disbanded=disbanded)
    plugin.push.on_session_end(session_id="seat", completed=True)
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["stopped"]


def test_group_activity_does_not_end_while_work_is_open(host):
    plugin = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"})])
    plugin.push.on_session_end(session_id="seat", completed=True)
    plugin.held.go()
    assert plugin.activities == []


def test_group_end_waits_for_another_members_open_wait(host):
    host.session("seat-a", title="Group: room-7", source="bot_room")
    host.session("seat-b", "trips", title="Group: room-7", source="bot_room")
    setup_room(host, events=FINISHED_EVENTS)
    first, second = Plugin(host), Plugin(host)
    second.profile = "trips"
    second.push.on_human_input_request(kind="approval", request_id="rb", session_id="seat-b")
    second.held.go()
    assert [change["phase"] for _, change, _ in second.activities] == ["waiting"]
    first.push.on_session_end(session_id="seat-a", completed=True)
    first.held.go()
    assert first.activities == []
    # Resolving the last wait automatically re-checks and finishes the settled group without another session end.
    second.push.on_human_input_resolved(request_id="rb")
    second.held.go()
    second.held.go()
    assert [change["phase"] for _, change, _ in second.activities] == ["waiting", "working", "finished"]


def test_group_end_retries_when_room_settlement_lands_after_first_check(host):
    plugin = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"})])
    plugin.push.on_session_end(session_id="seat", completed=True)
    # First check sees room still open and schedules a follow-up check.
    plugin.held.go()
    assert plugin.activities == []
    assert ("group-end", "room-7") in plugin.held.jobs
    # Room settles before the second check runs.
    setup_room(host, events=FINISHED_EVENTS)
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["finished"]


def test_group_end_token_monotonic_across_profiles_and_keepalive_survives_other_member_wait(host):
    host.session("seat-a", title="Group: room-7", source="bot_room")
    host.session("seat-b", "trips", title="Group: room-7", source="bot_room")
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"})])
    first, second = Plugin(host), Plugin(host)
    second.profile = "trips"
    # Profile A schedules check token 1; Profile B starts a new turn (cancels room check), then finishes (token 2).
    first.push.on_session_end(session_id="seat-a", completed=True)
    second.push.pre_llm_call(session_id="seat-b")
    second.push.on_session_end(session_id="seat-b", completed=True)
    setup_room(host, events=FINISHED_EVENTS)
    # Profile A's stale job (token 1) cannot consume Profile B's check (token 2).
    first.held.go()
    assert first.activities == []
    second.held.go()
    assert [change["phase"] for _, change, _ in second.activities] == ["finished"]

    # Member A's keepalive stays armed while Member B waits, and resumes after B resolves.
    third, fourth = Plugin(host), Plugin(host)
    fourth.profile = "trips"
    third.push.pre_llm_call(session_id="seat-a")
    fourth.push.on_human_input_request(kind="approval", request_id="ap-b", session_id="seat-b")
    fourth.held.go()
    third.now += hooks.KEEPALIVE
    third.held.go()
    assert third.activities == []
    fourth.push.on_human_input_resolved(request_id="ap-b")
    fourth.held.go()
    third.now += hooks.KEEPALIVE
    third.held.go()
    assert [change["phase"] for _, change, _ in third.activities] == ["working"]

    # Overlapping approvals: both A and B wait, A resolves first, then B resolves and ends.
    # A's own keepalive must remain active after B clears.
    fifth, sixth = Plugin(host), Plugin(host)
    sixth.profile = "trips"
    fifth.push.pre_llm_call(session_id="seat-a")
    sixth.push.pre_llm_call(session_id="seat-b")
    fifth.push.on_human_input_request(kind="approval", request_id="ov-a", session_id="seat-a")
    sixth.push.on_human_input_request(kind="approval", request_id="ov-b", session_id="seat-b")
    fifth.held.go()
    sixth.held.go()
    fifth.push.on_human_input_resolved(request_id="ov-a")
    fifth.held.go()
    sixth.push.on_human_input_resolved(request_id="ov-b")
    sixth.held.go()
    sixth.push.on_session_end(session_id="seat-b", completed=True)
    fifth.now += hooks.KEEPALIVE
    fifth.held.go()
    assert [change["phase"] for _, change, _ in fifth.activities] == ["waiting", "working"]


def test_new_group_turn_cancels_pending_group_end(host):
    plugin = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    setup_room(host, events=FINISHED_EVENTS)
    plugin.push.on_session_end(session_id="seat", completed=True)
    assert ("group-end", "room-7") in plugin.held.jobs
    plugin.push.pre_llm_call(session_id="seat")
    assert ("group-end", "room-7") not in plugin.held.jobs
    plugin.held.go()
    assert plugin.activities == []


def test_group_member_end_clears_its_leaked_wait(host):
    plugin = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"})])
    plugin.push.pre_llm_call(session_id="seat")
    plugin.push.on_human_input_request(kind="approval", request_id="leaked", session_id="seat")
    plugin.held.go()
    assert "group:room-7" in plugin.push._waiting.values()
    plugin.push.on_session_end(session_id="seat", completed=False)
    assert "group:room-7" not in plugin.push._waiting.values()


def test_group_member_end_only_clears_its_own_profiles_waits_when_session_ids_collide(host):
    host.session("shared-id", title="Group: room-7", source="bot_room")
    host.session("shared-id", "trips", title="Bot Chat", source="desktop")
    setup_room(host, events=[(1, "message.user", "u1", {"thread_id": "t1"})])
    first, second = Plugin(host), Plugin(host)
    second.profile = "trips"
    second.push.pre_llm_call(session_id="shared-id")
    second.push.on_human_input_request(kind="approval", request_id="trips-wait", session_id="shared-id")
    second.held.go()
    assert [change["phase"] for _, change, _ in second.activities] == ["waiting"]
    # Ending a group session with the same profile-local session_id in default must not clear trips' wait.
    first.push.on_session_end(session_id="shared-id", completed=True)
    first.held.go()
    second.push.on_human_input_resolved(request_id="trips-wait")
    second.held.go()
    assert [change["phase"] for _, change, _ in second.activities] == ["waiting", "working"]


# -- long-turn keepalive

def test_long_turn_keepalive_and_cancel_on_end(host):
    plugin = Plugin(host)
    bot_chat(host)
    plugin.push.pre_llm_call(session_id="main")
    plugin.now += hooks.KEEPALIVE - 1
    plugin.held.go()
    assert plugin.activities == []
    plugin.now += 1
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["working"]
    plugin.now += hooks.KEEPALIVE
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["working", "working"]
    plugin.push.on_session_end(session_id="main", completed=False)
    plugin.now += hooks.KEEPALIVE
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["working", "working"]


def test_waiting_and_close_cancel_keepalive(host):
    plugin = Plugin(host)
    bot_chat(host)
    plugin.push.pre_llm_call(session_id="main")
    plugin.push.on_human_input_request(kind="approval", request_id="a", session_id="main")
    plugin.now += hooks.KEEPALIVE + 1
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting"]
    plugin.now += hooks.KEEPALIVE
    plugin.held.go()
    assert [change["phase"] for _, change, _ in plugin.activities] == ["waiting"]

    other = Plugin(host)
    other.push.pre_llm_call(session_id="main")
    other.push.close()
    other.now += hooks.KEEPALIVE
    other.held.go()
    assert other.activities == []

    # Long group turns also receive keepalives, and a suppressed non-approval wait does not break them.
    group = Plugin(host)
    host.session("seat", title="Group: room-7", source="bot_room")
    group.push.pre_llm_call(session_id="seat")
    group.push.on_human_input_request(kind="clarify", request_id="g-clarify", session_id="seat")
    group.held.go()
    group.now += hooks.KEEPALIVE
    group.held.go()
    assert [change["phase"] for _, change, _ in group.activities] == ["working"]


# -- UTF-8 byte cap and the APNs wrapper

def test_utf8_budget_keeps_apns_payload_under_4096(host):
    title = "😀" * 80
    body = "漢字🙂" * 200
    clipped_title = words.title(title)
    clipped_body = words.reply(body)
    assert len(clipped_title.encode("utf-8")) <= words.TITLE_BYTES == 200
    assert len(clipped_body.encode("utf-8")) <= words.BODY_BYTES == 1200
    mine = Keys("a" * 64, b"b" * 32)
    sealed = sealing.seal({"v": 1, "title": clipped_title, "body": clipped_body, "to": "bot:default",
                           "root": "r" * 128, "request": "q" * 512}, mine)
    payload = {
        "aps": {"alert": {"title": "Hermie", "body": "New message"}, "sound": "default",
                "mutable-content": 1, "thread-id": "a" * 32, "interruption-level": "time-sensitive"},
        "v": 1, "kind": "input", "event_id": "b" * 32, "install_hash": "c" * 64, "sealed": sealed,
    }
    assert len(json.dumps(payload, separators=(",", ":")).encode("utf-8")) <= 4096


def test_hook_payload_with_long_title_and_512_byte_request(host):
    plugin = Plugin(host)
    long_title = "😀" * 100
    host.profile("default", f"ui_meta:\n  hermes-bot:\n    title: \"{long_title}\"\n")
    bot_chat(host)
    request = "r" * 512
    plugin.push.on_human_input_request(kind="approval", request_id=request, session_id="main")
    plugin.held.go()
    (_, event, _), = plugin.sent
    payload = {
        "aps": {"alert": {"title": "Hermie", "body": "New message"}, "sound": "default",
                "mutable-content": 1, "thread-id": event["thread_id"], "interruption-level": "time-sensitive"},
        "v": 1, "kind": event["kind"], "event_id": event["event_id"], "install_hash": "c" * 64,
        "sealed": event["sealed"],
    }
    assert len(json.dumps(payload, separators=(",", ":")).encode("utf-8")) <= 4096
    said = sealing.unseal(event["sealed"], keys.load_or_make_keys())
    assert len(said["title"].encode("utf-8")) <= 200 and said["request"] == request


# -- routine marker with quotes and newlines

@pytest.mark.parametrize("message", [
    '[Cronjob "Flight tracker" output — scheduled job, not the user. Review it.]\n\nBody',
    '[Cronjob "fix \\"quotes\\" and [tags]" output — scheduled job, not the user. Review it.]\n\nBody',
    '[Cronjob "first line\nsecond line" output — scheduled job, not the user. Review it.]\n\nBody',
])
def test_routine_marker_accepts_quotes_and_newlines_in_job_name(message):
    assert words.is_routine(message)


@pytest.mark.parametrize("message", [
    '[Cronjob "test"] How do I make a schedule?',
    '  [Cronjob "name" output — scheduled job, not the user.]',
    '[Cronjob "name" output — scheduled job, not the user]',
    '[Cronjob "" output — something else.',
])
def test_routine_marker_requires_the_exact_prefix(message):
    assert not words.is_routine(message)


def test_room_end_phase_handles_user_messages_without_a_thread(host):
    setup_room(host, events=[(1, "message.user", "u1", {})])
    assert chats.room_end_phase("room-7") is None
    setup_room(host, events=[(1, "message.user", "u1", {}),
                             (2, "room.activity", "a1", {"status": "settled", "discussion_event_id": "u1"})])
    assert chats.room_end_phase("room-7") == "finished"
