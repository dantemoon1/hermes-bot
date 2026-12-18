import sys
import threading
import types

import pytest

from hermes_bot_push import nearby


@pytest.mark.parametrize("value", ["", "localhost:9120", "100.64.1.2:9120", "0.0.0.0:9120",
                                   "127.0.0.1:9120", "1.2.3.4:9120", "10.0.0.1:0", "10.0.0.1:65536",
                                   "10.1.1.1:80?token=x", "192.168.001.2:80", "192.168.1.2:080"])
def test_no_implicit_or_unsafe_target(value, monkeypatch):
    monkeypatch.setenv("HERMIE_NEARBY", value)
    assert nearby.start() is None


def test_publish_only_while_available(monkeypatch):
    events = []
    class Lan:
        def __init__(self, **options):
            assert options == {"interfaces": ["192.168.1.20"], "ip_version": 4}

        def __enter__(self):
            return self

        def __exit__(self, *_):
            events.append("closed")

        def register_service(self, service, **kwargs):
            assert service.properties == {"v": "1", "kind": "server", "ip": "192.168.1.20", "port": "9120"}
            assert service.parsed_addresses == ["192.168.1.20"]
            events.append("up")

        def unregister_service(self, service):
            events.append("down")

    states = [False, True, True, False, True]
    stop = types.SimpleNamespace(is_set=lambda: not states, wait=lambda _: states.pop(0))
    fake = types.SimpleNamespace(Zeroconf=Lan, ServiceInfo=lambda *args, **kw: types.SimpleNamespace(**kw),
                                 IPVersion=types.SimpleNamespace(V4Only=4))
    monkeypatch.setattr(nearby, "_local", lambda host: host == "192.168.1.20")
    monkeypatch.setattr(nearby, "_ready", lambda *_: states[0])
    nearby._publish(nearby._endpoint("192.168.1.20:9120"), stop, fake)
    assert events == ["up", "down", "up", "down", "closed"]


def test_no_probe_of_another_machine(monkeypatch):
    monkeypatch.setattr(nearby, "_local", lambda host: False)
    monkeypatch.setattr(nearby, "_ready", lambda *_: pytest.fail("unexpected probe"))
    with pytest.raises(ValueError):
        nearby._publish(("192.168.1.20", 9120), threading.Event(), None)


def test_only_the_running_gateway_can_start_the_worker(monkeypatch):
    from hermes_bot_push import running
    endpoint = ("192.168.1.20", 9120)
    calls = []
    monkeypatch.setitem(sys.modules, "zeroconf", types.SimpleNamespace())
    monkeypatch.setattr(nearby, "_publish", lambda ep, *_: calls.append(ep))
    monkeypatch.setattr(running, "_restarted_gateway_pid", lambda: nearby.os.getpid() + 1)
    nearby._serve(endpoint, threading.Event(), True)
    assert not calls
    monkeypatch.setattr(running, "_restarted_gateway_pid", nearby.os.getpid)
    stopped = threading.Event()
    stopped.set()
    nearby._serve(endpoint, stopped, True)
    assert not calls
    nearby._serve(endpoint, threading.Event(), True)
    assert calls == [endpoint]


@pytest.mark.parametrize("code,body,expected", [
    (302, b'{"version":"1","auth_required":true}', False),
    (200, b'{"version":"1","auth_required":false}', False),
    (200, b'{"version":"1","auth_required":true,"gateway_running":false}', False),
    (200, b'{"version":"1","auth_required":true}', True),
    (200, b'not json', False),
])
def test_only_public_status_is_read(monkeypatch, code, body, expected):
    calls = []
    connection = types.SimpleNamespace(request=lambda *args: calls.append(args), close=lambda: calls.append("close"),
                                       getresponse=lambda: types.SimpleNamespace(status=code, read=lambda n: body[:n]))
    monkeypatch.setattr(nearby.http.client, "HTTPConnection", lambda *args, **kwargs: connection)
    assert nearby._ready("10.0.0.1", 9120) == expected
    assert calls == [("GET", "/api/status"), "close"]
