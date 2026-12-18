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

## How Hermie asks for progress

General chat guidance requires plugin 0.5.0 or later, a gateway that identifies
the client for each turn, and an app that sends the label. An app update alone
leaves general chat unchanged on a host running plugin 0.4.0.

The app announces `client.name = hermie` with `client.capabilities` on chat connections
using the session authority. Hermes stamps the submitting client onto each turn.
The plugin reads `ctx.turn_client()` in `pre_llm_call` and returns a short writing guide
only for a matching turn. That label grants no permissions. The guide works without a
paired phone. It never travels through the push relay.

Quick questions can go straight to the answer. For longer work the guide encourages
updates at meaningful milestones, then a verified result, with the detail the person
requested. The model still chooses what to say. No extra model call, output filtering
or stream buffering is involved. Hermes may replay model context in later turns,
so the guide explicitly limits itself to the current turn.

Without attribution, including on older gateways, the plugin leaves the prompt alone.
A chat created by Hermie can be used by another client immediately. Never infer the
sender from a profile, chat owner, past message or session creator. Space and routine
requests carry their own instructions so those actions also work without the plugin.
Scheduled deliveries and messages from other bots keep their existing handling.

To check a release, alternate clients in the same chat. Compare a quick question,
a longer task with progress, an explicit request for implementation details and an
unavailable source. Check the actual returned text, the stored user message and
the notification separately. The pretend gateway checks presentation and delivery
with scripted replies and cannot predict a particular model's wording.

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

From plugin 0.3.0 an approval, question or input notification can also carry `request` inside
those sealed words. It is the original nonempty request or prompt id (up to 512 UTF-8 bytes).
An inferred wait such as a slow connection tool has no prompt id. A phone can always fall back
to opening the chat.

A turn about an order, booking, email or event (a reply with a `::purchase`, `::reservation`,
`::schedule`, `::email` or `::outcome` card, or the app's own `Hermie action`, `Hermie status` or
`Hermie checkout change` request) never shows its reply: the body is fixed words such as
“Order ready to review” or “Update on your request”, so no total, address, order number or card
reaches a locked phone. When the turn names its card, the sealed words also carry `card`, the
app's 12 lowercase hex reference, so a tap can open on that card. A phone ignores any other value.

## Routine results

For a routine that should tell someone about a change, create the job on the owning
profile and set `deliver="bot-chat"`. Have the job return only `[SILENT]` when there is
nothing to report. For example, a tracker can refresh its panel on every run and report
only a fare below the requested price. The bot or routine decides which changes matter.

Hermes runs the job first. After applying its delivery rules, it may submit the result
as an inbound turn in the receiving profile's Bot Chat. Only that chat's reply can ring
the phone. `bot-chat:<name>` explicitly routes to a different profile. A tap opens the
receiving chat, even if the job name mentions another bot. A local file update alone,
a cron worker failure or a report sent only to an external destination produces no push.

The plugin recognises the scheduled input to **restrict** delivery. The hook's profile
home and exact session id must identify an app Bot Chat, including a continuation after
compression. Hermes 1.x stores gateway sessions as `source='local'` and records the original
surface in `created_source`; the plugin reads either, and older databases without that column. Job names, tags, and report contents never choose the destination. The
ordinary six-second read check applies. Silence markers, empty previews, bare acknowledgements
such as “Done” or “Panel refreshed”, and diagnostics Hermes mutes in the turn stay quiet.
Longer or differently worded acknowledgements can still ring, so use `[SILENT]` at the
source. A failed Bot Chat turn uses the existing failure message. The sealed envelope
and relay contract are unchanged. No job, panel or report fields are added.

Checked against hermes-agent `v0.21.6`, `v0.23.4`, `v1.0.2` and `e9bd3ce18`.
`cron/scheduler_delivery.py` constructs the input, `agent/turn_finalizer.py` emits
`post_llm_call` and `on_session_end`, and `gateway/response_filters.py` defines
autonomous silence. A host that changes the input format can lose the extra filtering.
No scheduled session is opened or polled by this plugin.

## Live Activities

The phone starts an activity locally after eight seconds, on a question or when leaving the app and registers its ActivityKit token
with the [relay](relay/README.md). It uses the same opaque thread id as a banner. While the
app is suspended, Apple can update the activity directly. Its entire content state is one
phase. The relay and Apple can see this phase and timing. No chat title, text, request id,
destination or sealed preview is in an activity push.

* A question still open after the ordinary six-second hold changes the activity to `waiting`.
  The existing ten-second check applies to tools that can ask for a connection or secret.
  Once all the outstanding requests settle, the plugin sends `working`. Session prompts for
  secrets, sudo passwords and the vault's unlock, code and save-login cards wait the same way.
* An explicit completed, failed or interrupted turn ends it as `finished`, `failed` or
  `stopped`, including replies already read elsewhere and turns without a banner. A new
  model call within six seconds of an interruption cancels the pending stop. While a
  non-group turn stays running, a quiet `working` keepalive refreshes it every 10 minutes.
* In a group the first approval pauses the activity and the last resolution resumes it, with
  waits shared across the profiles' plugin copies. When a member ends, the plugin checks the
  room's shared state after the ordinary hold and ends the activity once the room has
  finished or been stopped and no wait remains open. The app still reconciles on return.

Activities use the existing pairing and an independent send queue. An older relay ignores
the new event kind and an older plugin sends banners as before. Both updates are needed for
remote activity changes. The app still needs to reconcile on return. Delivery can be delayed
or missed, the host can restart mid-turn, and the plugin only sees hooks Hermes provides.
An activity follows one opaque chat address. A regular chat continuing under another session
id needs a new registration. The protocol cannot distinguish two turns in that conversation
that overlap or start and end in the same millisecond, or correct clocks that disagree about their order.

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
