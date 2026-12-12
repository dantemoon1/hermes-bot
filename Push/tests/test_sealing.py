"""The words are sealed as the phone opens them: the same file is read by the phone's own tests."""
import base64
import json
from pathlib import Path

import pytest
from hermes_bot_push import sealing
from hermes_bot_push.keys import Keys

FIXTURES = json.loads((Path(__file__).parent / "fixtures" / "sealed.json").read_text(encoding="utf-8"))


@pytest.mark.parametrize("case", FIXTURES["opens"], ids=lambda case: case["name"])
def test_seals_exactly_so(case):
    keys = Keys(case["install_key"], base64.b64decode(case["preview_key"]))
    assert sealing.seal(case["words"], keys, nonce=base64.b64decode(case["nonce"])) == case["sealed"]
    assert sealing.unseal(case["sealed"], keys) == case["words"]


@pytest.mark.parametrize("case", FIXTURES["refuses"], ids=lambda case: case["name"])
def test_opens_nothing_else(case):
    keys = Keys(case["install_key"], base64.b64decode(case["preview_key"]))
    with pytest.raises(Exception):
        sealing.unseal(case["sealed"], keys)


def test_never_the_same_twice():
    case = FIXTURES["opens"][0]
    keys = Keys(case["install_key"], base64.b64decode(case["preview_key"]))
    assert sealing.seal(case["words"], keys) != sealing.seal(case["words"], keys)


def test_what_cannot_be_sealed_is_not_sent():
    assert sealing.seal({"title": object()}, Keys("a" * 64, b"k" * 32)) is None
    assert sealing.seal({"title": "Trips"}, Keys("a" * 64, b"short")) is None


def test_ids_say_nothing_and_stay():
    keys = Keys("a" * 64, b"k" * 32)
    one = sealing.opaque_id("thread", "bot:trips", keys)
    assert one == sealing.opaque_id("thread", "bot:trips", keys) and len(one) == 32
    assert one != sealing.opaque_id("collapse", "bot:trips", keys)
    assert one != sealing.opaque_id("thread", "bot:trips", Keys("b" * 64, b"k" * 32))
