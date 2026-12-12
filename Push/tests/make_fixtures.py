"""Writes fixtures/sealed.json. The keys are made up; the file is checked in and rarely remade."""
import base64
import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
from hermes_bot_push.keys import Keys  # noqa: E402
from hermes_bot_push.sealing import seal  # noqa: E402


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


KEYS = Keys("0123456789abcdef" * 4, bytes(range(32)))
NONCE = bytes(range(100, 112))


def case(name, words, keys=KEYS, nonce=NONCE):
    return {"name": name, "install_key": keys.install_key, "preview_key": b64(keys.preview_key),
            "nonce": b64(nonce), "words": words, "sealed": seal(words, keys, nonce=nonce)}


BOT = {"v": 1, "title": "Trips", "body": "The 9:40 is cheaper, but it lands after the museum shuts.", "to": "bot:trips"}
opens = [
    case("a bot's reply", BOT),
    case("a bot waiting", {"v": 1, "title": "Garden", "body": "Waiting for approval", "to": "bot:garden"}, nonce=bytes(12)),
    case("a group waiting", {"v": 1, "title": "Weekend", "body": "Waiting for approval", "to": "group:room-7"}),
    case("a regular chat gone on in a new session",
         {"v": 1, "title": "Tram times", "body": "Every ten minutes.", "to": "chat:20261209_0915_b", "root": "20261201_1820_a"}),
    case("more than English", {"v": 1, "title": "Café 🌿", "body": "«Bonjour» — 你好, \"مرحبا\" 👩‍👩‍👧", "to": "bot:cafe"},
         Keys("f" * 64, bytes(range(200, 232)))),
]
whole = base64.b64decode(opens[0]["sealed"])


def spoiled(name, sealed, keys=KEYS):
    return {"name": name, "install_key": keys.install_key, "preview_key": b64(keys.preview_key), "sealed": sealed}


refuses = [
    spoiled("another phone's key", opens[0]["sealed"], Keys(KEYS.install_key, bytes(32))),
    spoiled("another host's words", opens[0]["sealed"], Keys("f" * 64, KEYS.preview_key)),
    spoiled("a changed byte", b64(whole[:20] + bytes([whole[20] ^ 1]) + whole[21:])),
    spoiled("cut short", b64(whole[:-1])),
    spoiled("nothing but a nonce", b64(whole[:12])),
    spoiled("empty", ""),
    spoiled("not base64", "!!!"),
]
path = Path(__file__).parent / "fixtures" / "sealed.json"
path.write_text(json.dumps({"opens": opens, "refuses": refuses}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
