# The relay

A Cloudflare Worker with one small SQLite database for each host, named by the SHA-256 of that
host's install key. It holds registered phones' Apple tokens, short-lived Live Activity state
and the last ten minutes of banner ids for deduplication. No notification text is kept
or logged, and request logs are off because the address of a request holds an install key.

| | |
| --- | --- |
| `POST /installs/{key}/devices` | `{device_token, bundle_id, environment: "sandbox" \| "production"}`: a phone to notify |
| `DELETE /installs/{key}/devices/{token}` | a phone to notify no longer |
| `POST /installs/{key}/activities` | `{device_token, activity_token, thread_id, started_at}` for an existing phone |
| `DELETE /installs/{key}/activities/{activity_token}` | forget one activity, safe to repeat |
| `POST /installs/{key}/notify` | what the plugin sends: see [`src/contract.ts`](src/contract.ts) |
| `GET /health` | `{"result": "ok"}` |

The relay refuses readable chat fields (`session_id`, `source`, `is_subagent`) on events.
Only `no_devices` tells the host to stop sending. `no_activities` means no matching token
was ready. Phones can still receive ordinary banners.

One address may ask 120 times a minute. Per host, 500 banner sends and 500 activity
registrations or changes are allowed in separate ten-minute windows.

## Updating an activity

Use lowercase hex for both Apple tokens. `thread_id` is the 32 hex characters from
`sealing.opaque_id("thread", chat.to, mine)`. `started_at` is the original integer Unix
time in milliseconds when the activity began. Register token rotations in order with that same start.
For an equal start time the last registration wins. The relay accepts one token per
phone and thread, up to eight per phone, for eight hours from the start. The device's
registered bundle and environment determine delivery. Removing the phone or changing
that registration drops its activities. Existing installs get the tables on first use.

The plugin posts `{v: 1, kind: "activity", thread_id, changed_at, phase}` to `notify`.
`changed_at` is integer Unix milliseconds, unchanged on retry. The relay ignores changes
over a minute ahead or earlier than the activity start. Intermediate
updates expire after two minutes. An ending can still reach its original activity within its eight-hour lifetime. It
keeps the most recent phase and timing per opaque thread for two minutes so a quick turn
can end before registration reaches the relay. A registered token keeps its own last phase,
time and delivery status until removal. The relay ignores older updates and advances Apple's
timestamp even for changes in the same second.
A successful end or an invalid activity token removes only that activity.

APNs gets the activity token, the registered bundle's `.push-type.liveactivity` topic
and `liveactivity` push type. The only content is `aps.content-state = {phase}`.
`working` and `waiting` updates go stale in 30 minutes. `finished`, `failed` and `stopped`
end the activity with dismissal after 15 minutes. The plugin sends a quiet `working` keepalive
every 10 minutes while a long turn runs, so the stale date stays fresh.

## Deploying

In `wrangler.jsonc`, or in Cloudflare's dashboard:

- `APNS_KEY_ID`: the id of an Apple push (APNs) key
- `APNS_TEAM_ID`: the Apple developer team it belongs to
- `APNS_BUNDLE_IDS`: the bundle ids of the apps that may be pushed to, with commas between

The key itself is a secret, the text of the `.p8` file:

```sh
npm install
npx wrangler secret put APNS_PRIVATE_KEY < AuthKey_XXXXXXXXXX.p8
npx wrangler deploy
```

Then put the relay's address in the plugin (`RELAY_URL` in `plugin/hermes_bot_push/__init__.py`),
or in the host's `HERMES_BOT_PUSH_RELAY_URL`. Nothing has to be made in Cloudflare first.

## Trying it

The local stand-in checks and prints activity pushes. Only ordinary banners are
forwarded to a simulator. Use `npm run check` for the mocked APNs and Worker suites.

```sh
BUNDLE_ID=<the app's> SIMULATOR=<id of a booted simulator> node scripts/pretend-apple.mjs
npx wrangler dev --port 9184     # in another terminal
```
