# The relay

A Cloudflare Worker with one small SQLite database for each host, named by the SHA-256 of that
host's install key. In it: the Apple device tokens of the phones registered, and for ten minutes the
ids of what was sent, so that nothing is sent twice. Nothing of what a notification says is kept
or logged, and request logs are off because the address of a request holds an install key.

| | |
| --- | --- |
| `POST /installs/{key}/devices` | `{device_token, bundle_id, environment: "sandbox" \| "production"}`: a phone to notify |
| `DELETE /installs/{key}/devices/{token}` | a phone to notify no longer |
| `POST /installs/{key}/notify` | what the plugin sends: see [`src/contract.ts`](src/contract.ts) |
| `GET /health` | `{"result": "ok"}` |

It answers as hermex-push's relay does, less Live Activities and preferences for each phone,
and less what anyone could read of a chat (`session_id`, `source`, `is_subagent`). Two
things are new: the kind `input`, and the answer `no_devices`, which tells a host to stop sending.

One address may ask 120 times a minute, and one host send 500 times in ten minutes.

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

```sh
BUNDLE_ID=<the app's> SIMULATOR=<id of a booted simulator> node scripts/pretend-apple.mjs
npx wrangler dev --port 9184     # in another terminal
```
