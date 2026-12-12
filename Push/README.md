# Hermie notifications

How the Hermie iPhone app tells you that a bot has answered or is waiting for you, without
anyone on the way being able to read it. In two parts:

- [`plugin/`](plugin), a hermes-agent plugin. On the machine Hermes runs on, it seals the words
  of each notification with a key only your phone has, and sends them to a relay.
- [`relay/`](relay), a Cloudflare Worker. It knows which phones belong to which host, only by a
  hash, and passes what it is sent to Apple, which takes pushes only from the app's developer.

The phone opens the words when they arrive. Apple and the relay see when a notification went,
what kind it was (an answer, a question) and how long its words are; not which bot, nor what it said.

Both come from [hermex-push](https://github.com/uzairansaruzi/hermex-push) by Uzair Ansar, which
does the same for [Hermex](https://github.com/uzairansaruzi/hermex). MIT: see [LICENSE](LICENSE).

## What is sent

A host has two keys, made the first time its plugin is asked for them and given to a phone over
the gateway's own sign-in, at `GET /api/plugins/hermes-bot-push/pairing`:

- the **install key**, 64 hex characters, which names the host to the relay. Anyone who has it
  could register a phone or send to those registered, so it is as secret as a password. The
  relay keeps only its SHA-256.
- the **preview key**, 32 bytes, which seals the words. The relay is never given it.

The words are JSON: `{"v": 1, "title", "body", "to"}`, where `to` is the chat a tap opens:
`bot:<profile>`, `group:<room>` or `chat:<session>` (with `root`, the session that chat began
as, where it has gone on in another). Sealed, they are base64 of a 12-byte nonce, the
ciphertext and a 16-byte tag: AES-256-GCM, with `hermes-bot-preview-v1:<SHA-256 of the install
key in hex>` as associated data. [`tests/fixtures/sealed.json`](tests/fixtures/sealed.json)
has examples, which the plugin's tests and the phone's both read.

## Versions and updates

The plugin's version is in `plugin.yaml`, `dashboard/manifest.json` and nowhere else (the
package reads it from `plugin.yaml`); the tests check they agree. It goes up with every release.
From 0.2.0 the pairing route answers `plugin_version` from the files on disk, so a route the host
mounted before an update still says what is installed now. An app that needs a newer version
installs its commit again over the old one, as the host's own `install --force --ref` does, which
replaces the plugin's files and leaves `plugin-data/hermes-bot-push/`, and so the keys, as they
were. It does so only where what is there is known to be older: from that route, or for one from
before it, from the host's inventory of every plugin it has, turned off and hidden included
(`/api/dashboard/plugins/hub`). A copy that cannot be seen is left alone.

The host loads `__init__.py` as a package of its own, with a name for each profile that loads it,
and lets go of everything imported under it when it reloads plugins, so the package beside it is
imported relative to it. The dashboard loads `dashboard/plugin_api.py` alone, so that file imports
the package beside it under a name made from its folder. Either way a copy never runs another
folder's package, an older version's or another profile's, loaded in the same process.

Each copy, once its hooks are registered, notes the version it runs under its process id and
start time and the folder it was loaded from, in `plugin-data/hermes-bot-push/running/`, and takes
back only its own note when it is unloaded. The pairing route answers `running_version` with what
the copy from its own folder noted in the gateway the host's restart would restart (the host's own
`_gateway_subcommand`, then `gateway.status.live_gateway_pid_for_home`), so an app knows when
the gateway has taken an update up, however it came to restart. Where the host cannot say what
runs (the dashboard and the gateway in separate containers, hooks run in a process of their own,
a gateway the host cannot prove), it leaves `running_version` out. An app that has just updated
the plugin then goes by the host's own answer to that install (`gateway_reloaded`,
`restart_required`): a current host reloads the plugin's hooks in its running gateway as it
installs it, so a restart is rarely owed, and where the host says outright that it was not taken
up, of a gateway it says is running, the app offers one and takes it for done when the host says
it has restarted. That answer is the app's alone, for as long
as it runs; otherwise the update is taken up at the host's next restart.

Seen end to end on a real host (Hermes 1.0.2 in Docker, its dashboard and gateway two processes
in one container) on 2026-12-12: a phone updated 0.1.1 to 0.2.0 by itself, the host reloaded the
hooks in both processes without a restart, and after a restart the route said 0.2.0 on disk and
running.

## Trying it

```sh
cd relay && npm install && npm run check        # the relay's tests
python3 -m venv /tmp/push && /tmp/push/bin/pip install pytest pyyaml ruamel.yaml cryptography fastapi httpx
/tmp/push/bin/python -m pytest tests            # the plugin's
```

`relay/scripts/pretend-apple.mjs` stands in for Apple, so that the whole way from a bot to a
simulator can be tried with no account anywhere.
