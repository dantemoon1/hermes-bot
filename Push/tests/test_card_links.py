"""Orders, bookings, emails and events: fixed words on a locked phone, and the card a tap opens."""

import pytest
from hermes_bot_push import words
from test_plugin import Plugin

REF = "a1b2c3d4e5f6"
ORDER = (
    "Here is the order for review.\n\n::purchase{id=lamp}\n"
    "| Merchant | Items | Delivery | Payment | Terms | Total |\n|---|---|---|---|---|---|\n"
    "| Field Lamps | Desk lamp ×1 | 12 Orchard Lane, Springfield | Visa ••4242 | Final sale | USD 84.10 |"
)
TABLE = (
    "::reservation{id=dinner}\n| Place | Start | Guests |\n|---|---|---|\n"
    "| Olive & Ash, 4 Harbour St | 2026-12-18T19:30 | 2 |"
)
LEAKS = ("84.10", "Orchard", "4242", "Visa", "Harbour", "Olive", "A-1042", "|")


@pytest.fixture
def plugin(host):
    host.session("main", title="Bot Chat", source="desktop", hidden=1)
    return Plugin(host)


def sent(plugin):
    said = plugin.said()
    assert len(said) == 1
    return said[0][1]


def assert_private(body):
    for leak in LEAKS:
        assert leak not in body


# -- through the hooks

def test_a_proposed_order_shows_only_that_one_is_ready(plugin):
    plugin.reply("main", ORDER, asked="Order the desk lamp")
    said = sent(plugin)
    assert said["body"] == "Order ready to review" and "card" not in said
    assert_private(said["body"])


def test_a_proposed_reservation(plugin):
    plugin.reply("main", "Booked a table to review.\n\n" + TABLE, asked="Find dinner for two on Friday")
    said = sent(plugin)
    assert said["body"] == "Reservation ready to review"
    assert_private(said["body"])


@pytest.mark.parametrize("kind", ["action", "status"])
def test_an_action_turn_names_its_card(plugin, kind):
    asked = f"Hermie {kind} {REF}\nPlace this exact order once.\n{{\"total\": \"USD 84.10\"}}"
    plugin.reply("main", f"Order A-1042 placed, USD 84.10 to Visa ••4242.\n::outcome{{id={REF} result=page}}", asked=asked)
    said = sent(plugin)
    assert said["body"] == "Update on your request" and said["card"] == REF
    assert_private(said["body"])


def test_an_outcome_alone_names_its_card(plugin):
    plugin.reply("main", f"Done.\n::outcome{{id={REF} result=service}}", asked="Did it go through?")
    said = sent(plugin)
    assert said == {**said, "body": "Update on your request", "card": REF}


def test_a_checkout_change_shows_the_new_review(plugin):
    plugin.reply("main", ORDER, asked="Hermie checkout change 0123456789ab\nUse the card ending 1111")
    said = sent(plugin)
    assert said["body"] == "Order ready to review" and "card" not in said


def test_a_checkout_change_without_a_card_is_an_update(plugin):
    plugin.reply("main", "The address is updated. Total now USD 90.00.",
                 asked="Hermie checkout change selection\n{}")
    said = sent(plugin)
    assert said["body"] == "Update on your request" and "card" not in said


def test_a_failed_action_turn_names_its_card(plugin):
    plugin.reply("main", "", asked=f"Hermie action {REF}\nSend once.", completed=False, failed=True)
    said = sent(plugin)
    assert said["body"] == words.FAILED and said["card"] == REF


def test_a_turn_failing_before_post_llm_call_still_names_its_card(plugin):
    plugin.reply("main", None, asked=f"Hermie action {REF}\nSend once.", completed=False, failed=True)
    said = sent(plugin)
    assert said["body"] == words.FAILED and said["card"] == REF


def test_a_keep_card_space_turn_hides_receipt_details_and_links_its_card(plugin):
    asked = (
        f"[Hermie Space] Keep this confirmed order as a Space saved as hermie-card-{REF}.html "
        "in the workspace, replacing any earlier copy.\n"
        "- Merchant: Field Goods\n- Delivery: 12 Orchard Lane\n- Total: USD 84.10\n\n"
        "Keep “Field Goods” in Spaces"
    )
    plugin.reply(
        "main",
        "Saved your Field Goods order (#88412, USD 84.10, to 12 Orchard Lane).\n"
        f"::preview{{file=\"/tmp/hermie-card-{REF}.html\"}}",
        asked=asked,
    )
    said = sent(plugin)
    assert said["body"] == "Update on your request" and said["card"] == REF
    assert_private(said["body"])


def test_a_keep_card_space_failure_before_post_llm_call_keeps_its_card(plugin):
    asked = (
        f"[Hermie Space] Keep this confirmed reservation as a Space saved as hermie-card-{REF}.html "
        "in the workspace, replacing any earlier copy.\n\nKeep “Bistro Alma” in Spaces"
    )
    plugin.reply("main", None, asked=asked, completed=False, failed=True)
    said = sent(plugin)
    assert said["body"] == words.FAILED and said["card"] == REF


@pytest.mark.parametrize("ref", ["A1B2C3D4E5F6", "a1b2c3d4e5f", "a1b2c3d4e5f6a", "g1b2c3d4e5f6", "a1b2c3d4e5f_"])
def test_a_malformed_reference_is_never_a_card(plugin, ref):
    plugin.reply("main", f"Done.\n::outcome{{id={ref} result=page}}", asked=f"Hermie action {ref}\nSend once.")
    said = sent(plugin)
    assert said["body"] == "Update on your request" and "card" not in said


def test_a_card_after_a_long_reply_still_hides_it(plugin):
    plugin.reply("main", "Total USD 84.10. " + "More. " * 3000 + "\n\n" + ORDER, asked="Order it")
    said = sent(plugin)
    assert said["body"] == "Order ready to review"
    assert_private(said["body"])


def test_an_ordinary_reply_is_unchanged(plugin):
    plugin.reply("main", "**Rain** starts at 3. Total rainfall 4 mm.", asked="Weather?")
    assert sent(plugin) == {"v": 1, "title": "Hermes", "body": "Rain starts at 3. Total rainfall 4 mm.", "to": "bot:default"}


def test_a_message_that_only_mentions_hermie_is_unchanged(plugin):
    plugin.reply("main", "Sure, here it is.", asked=f"Tell me about Hermie action {REF}")
    assert sent(plugin)["body"] == "Sure, here it is."


# -- the words alone

def test_private_words():
    assert words.private("Hello", "Plain answer") is None
    assert words.private("", "") is None
    assert words.private("Plan my week", "::schedule{id=gym}\n| Event | Start | Minutes |") == ("Event ready to review", "")
    assert words.private("Write to Sam", "::email{id=sam}\n| To | Subject | Message |") == ("Email ready to review", "")
    assert words.private(f"Hermie status {REF}\nRead-only.", "Still pending.") == ("Update on your request", REF)
    assert words.private([{"type": "text", "text": f"Hermie action {REF}"}], "Sent.") == ("Update on your request", REF)
    # The turn's own card wins over one the reply quotes.
    assert words.private(f"Hermie action {REF}", "::outcome{id=0123456789ab result=page}")[1] == REF
    assert words.private("", f"::outcome{{result=page id={REF}}}") == ("Update on your request", REF)


def test_is_card():
    assert words.is_card(REF)
    for bad in ("", None, 12, REF.upper(), REF + "0", REF[:-1], "zzzzzzzzzzzz"):
        assert not words.is_card(bad)
