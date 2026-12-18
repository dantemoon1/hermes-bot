// Privacy-first telemetry ingest Worker for Hermie.
//
// Enforces a strict server-side allowlist matching `Packages/HermesKit/Sources/HermesKit/Telemetry.swift`:
// - Rejects unknown event names, extra top-level/event/property keys, unknown enum values,
//   invalid calendar timestamps, or oversized UTF-8 payloads.
// - Never logs or persists IP addresses (used only by the Cloudflare `TELEMETRY_LIMIT` binding).
// - Prunes rows older than 90 days on a daily Cron Trigger.

const MAX_BODY_BYTES = 16 * 1024;
const MAX_EVENTS_PER_BATCH = 20;

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const APP_VERSION_RE = /^(?:unknown|\d{1,3}(?:\.\d{1,3}){0,2})$/;
const GATEWAY_VERSION_RE = /^(?:unknown|\d{1,3}\.\d{1,3})$/;
const HOUR_UTC_RE = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):00:00Z$/;

const PLATFORMS = new Set(['macos', 'ios', 'ipados']);
const TOP_LEVEL_KEYS = new Set(['v', 'cid', 'app_version', 'platform', 'os_major', 'events']);
const EVENT_KEYS = new Set(['event', 'hour_utc', 'props']);
const TEXT_ENCODER = new TextEncoder();

// Ordered property keys mapped to (prop_a, prop_b, prop_c) in D1.
export const EVENT_SCHEMA = Object.freeze({
  app_open: [],
  setup_completed: [
    ['method', new Set(['icloud', 'local', 'install', 'nearby', 'qr', 'manual_token', 'manual_password'])],
    ['outcome', new Set(['success', 'auth_failed', 'unreachable', 'unsupported', 'install_failed', 'cancelled'])],
    ['gateway_version', GATEWAY_VERSION_RE],
  ],
  spaces_opened: [
    ['source', new Set(['sidebar', 'card', 'shortcut', 'other'])],
  ],
  spaces_created: [
    ['kind', new Set(['page', 'file', 'other'])],
  ],
  spaces_closed: [],
  browser_watch_started: [],
  browser_watch_ended: [
    ['duration', new Set(['lt_10s', '10s_60s', '1m_5m', 'gt_5m'])],
  ],
  catch_up_opened: [
    ['source', new Set(['banner', 'deep_link', 'other'])],
  ],
  catch_up_acted: [],
  group_send: [],
  voice_send: [
    ['mode', new Set(['transcribed', 'audio'])],
  ],
  mac_device_read: [
    ['outcome', new Set(['ok', 'denied', 'offline', 'error'])],
  ],
  reply_card_tap: [
    ['kind', new Set(['compare', 'trend', 'metrics', 'timeline', 'places', 'products', 'email', 'schedule', 'reservation', 'purchase', 'question', 'approval', 'other'])],
  ],
  push_paired: [
    ['outcome', new Set(['ok', 'denied', 'error'])],
  ],
  routine_managed: [
    ['action', new Set(['created', 'updated', 'toggled', 'deleted'])],
  ],
  goal_edited: [
    ['action', new Set(['created', 'updated', 'status_changed', 'deleted'])],
  ],
  turn_outcome: [
    ['outcome', new Set(['complete', 'stopped', 'failed'])],
  ],
  ws_disconnect: [
    ['reason', new Set(['network', 'auth', 'server_closed', 'timeout', 'background', 'other'])],
  ],
  plugin_status: [
    ['plugin', new Set(['push', 'device', 'other'])],
    ['status', new Set(['on', 'off', 'inactive', 'update_available'])],
  ],
});

function json(body, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
      ...extraHeaders,
    },
  });
}

function matchesRule(value, rule) {
  if (typeof value !== 'string') return false;
  if (rule instanceof Set) return rule.has(value);
  if (rule instanceof RegExp) return rule.test(value);
  return false;
}

function isValidHourUTC(value) {
  if (typeof value !== 'string') return false;
  const match = HOUR_UTC_RE.exec(value);
  if (!match) return false;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  if (year < 2024 || year > 2100 || month < 1 || month > 12 || day < 1 || day > 31 || hour < 0 || hour > 23) {
    return false;
  }
  const d = new Date(Date.UTC(year, month - 1, day, hour, 0, 0));
  return d.getUTCFullYear() === year
    && d.getUTCMonth() === month - 1
    && d.getUTCDate() === day
    && d.getUTCHours() === hour;
}

function hasExactKeys(obj, allowed) {
  const keys = Object.keys(obj);
  if (keys.length !== allowed.size) return false;
  for (const key of keys) {
    if (!allowed.has(key)) return false;
  }
  return true;
}

/**
 * Validates and normalizes an incoming batch into strict positional D1 rows.
 * Returns `{ ok: true, rows }` or `{ ok: false, error }`.
 */
export function validateBatch(payload) {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    return { ok: false, error: 'Invalid payload.' };
  }
  if (!hasExactKeys(payload, TOP_LEVEL_KEYS)) {
    return { ok: false, error: 'Unexpected payload keys.' };
  }
  if (payload.v !== 1) {
    return { ok: false, error: 'Unsupported schema version.' };
  }
  if (typeof payload.cid !== 'string' || !UUID_RE.test(payload.cid)) {
    return { ok: false, error: 'Invalid client ID.' };
  }
  if (typeof payload.app_version !== 'string' || !APP_VERSION_RE.test(payload.app_version)) {
    return { ok: false, error: 'Invalid app_version.' };
  }
  if (typeof payload.platform !== 'string' || !PLATFORMS.has(payload.platform)) {
    return { ok: false, error: 'Invalid platform.' };
  }
  if (!Number.isInteger(payload.os_major) || payload.os_major < 10 || payload.os_major > 99) {
    return { ok: false, error: 'Invalid os_major.' };
  }
  if (!Array.isArray(payload.events) || payload.events.length === 0 || payload.events.length > MAX_EVENTS_PER_BATCH) {
    return { ok: false, error: 'Invalid events array.' };
  }

  const cid = payload.cid.toLowerCase();
  const rows = [];

  for (const item of payload.events) {
    if (!item || typeof item !== 'object' || Array.isArray(item)) {
      return { ok: false, error: 'Invalid event entry.' };
    }
    if (!hasExactKeys(item, EVENT_KEYS)) {
      return { ok: false, error: 'Unexpected event keys.' };
    }
    const { event, hour_utc, props } = item;
    if (typeof event !== 'string' || !Object.prototype.hasOwnProperty.call(EVENT_SCHEMA, event)) {
      return { ok: false, error: 'Unknown event.' };
    }
    if (!isValidHourUTC(hour_utc)) {
      return { ok: false, error: 'Invalid hour_utc.' };
    }
    if (!props || typeof props !== 'object' || Array.isArray(props)) {
      return { ok: false, error: 'Invalid props.' };
    }

    const spec = EVENT_SCHEMA[event];
    const propKeys = Object.keys(props);
    if (propKeys.length !== spec.length) {
      return { ok: false, error: 'Unexpected property count.' };
    }

    const values = [null, null, null];
    for (let i = 0; i < spec.length; i++) {
      const [key, rule] = spec[i];
      if (!Object.prototype.hasOwnProperty.call(props, key) || !matchesRule(props[key], rule)) {
        return { ok: false, error: 'Invalid property value.' };
      }
      values[i] = props[key];
    }

    rows.push([
      hour_utc,
      cid,
      payload.platform,
      payload.app_version,
      payload.os_major,
      event,
      values[0],
      values[1],
      values[2],
    ]);
  }

  return { ok: true, rows };
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname !== '/v1/events') {
      return json({ error: 'Not found.' }, 404);
    }
    if (request.method !== 'POST') {
      return json({ error: 'Method not allowed.' }, 405, { allow: 'POST' });
    }

    const contentType = request.headers.get('content-type') || '';
    if (!contentType.toLowerCase().includes('application/json')) {
      return json({ error: 'Expected application/json.' }, 415);
    }

    const contentLengthHeader = request.headers.get('content-length');
    if (contentLengthHeader !== null) {
      const declared = Number(contentLengthHeader);
      if (!Number.isFinite(declared) || declared <= 0 || declared > MAX_BODY_BYTES) {
        return json({ error: 'Payload size out of bounds.' }, 413);
      }
    }

    if (env.TELEMETRY_LIMIT) {
      const ip = request.headers.get('cf-connecting-ip') || 'local';
      const { success } = await env.TELEMETRY_LIMIT.limit({ key: ip });
      if (!success) {
        return json({ error: 'Too many requests.' }, 429);
      }
    }

    const raw = await request.text();
    const byteLength = TEXT_ENCODER.encode(raw).byteLength;
    if (byteLength === 0 || byteLength > MAX_BODY_BYTES) {
      return json({ error: 'Payload size out of bounds.' }, 413);
    }

    let parsed;
    try {
      parsed = JSON.parse(raw);
    } catch {
      return json({ error: 'Invalid JSON.' }, 400);
    }

    const validated = validateBatch(parsed);
    if (!validated.ok) {
      return json({ error: validated.error }, 400);
    }

    try {
      const stmt = env.TELEMETRY.prepare(
        'INSERT INTO events (hour_utc, client_id, platform, app_version, os_major, event, prop_a, prop_b, prop_c) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)'
      );
      await env.TELEMETRY.batch(validated.rows.map((row) => stmt.bind(...row)));
      return json({ ok: true, accepted: validated.rows.length }, 202);
    } catch {
      return json({ error: 'Storage unavailable.' }, 503);
    }
  },

  async scheduled(_controller, env) {
    await env.TELEMETRY
      .prepare("DELETE FROM events WHERE received_at < strftime('%Y-%m-%dT%H:00:00Z', 'now', '-90 days')")
      .run();
  },
};
