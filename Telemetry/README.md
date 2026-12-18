# Hermie Telemetry Worker

Privacy-first, strictly opt-in anonymous telemetry ingest for Hermie, backed by Cloudflare Workers + D1.

## Privacy guarantees

- **Strict enum allowlist:** [src/index.js](src/index.js) rejects unknown event names, unknown property keys, and non-enum values (matching `Packages/HermesKit/Sources/HermesKit/Telemetry.swift`). Free-form strings, chat text, URLs, server addresses, bot names, and `installID` cannot be ingested.
- **No request logs:** `observability.enabled` is `false` in [wrangler.jsonc](wrangler.jsonc).
- **IP-only rate limiting:** `cf-connecting-ip` is passed only to Cloudflare's `TELEMETRY_LIMIT` binding and never logged or written to D1.
- **90-day retention:** A daily Cron Trigger deletes rows older than 90 days.

## Test locally

```sh
node --test Telemetry/test/index.test.mjs
```

## First-time deploy (when authorized)

From `Telemetry/`, signed in to the Cloudflare account that owns `hermiebot.com`:

```sh
npx wrangler d1 create hermie-telemetry
# Copy the returned database_id into Telemetry/wrangler.jsonc
npx wrangler d1 execute hermie-telemetry --remote --file=schema.sql
npx wrangler deploy
```

## Querying data

Open **Cloudflare Dashboard → Storage & Databases → D1 → `hermie-telemetry` → Console**, or run any query from [queries.sql](queries.sql) with:

```sh
npx wrangler d1 execute hermie-telemetry --remote --command "SELECT event, COUNT(*) FROM events GROUP BY event;"
```
