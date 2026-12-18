import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { validateBatch } from '../src/index.js';

function makeMockEnv({ allowRateLimit = true } = {}) {
  const inserted = [];
  const ranStatements = [];
  return {
    inserted,
    ranStatements,
    TELEMETRY_LIMIT: {
      async limit() {
        return { success: allowRateLimit };
      },
    },
    TELEMETRY: {
      prepare(sql) {
        return {
          bind(...params) {
            return { sql, params };
          },
          async run() {
            ranStatements.push(sql);
            return { success: true };
          },
        };
      },
      async batch(stmts) {
        for (const s of stmts) inserted.push(s.params);
        return stmts.map(() => ({ success: true }));
      },
    },
  };
}

const VALID_PAYLOAD = {
  v: 1,
  cid: '123e4567-e89b-12d3-a456-426614174000',
  app_version: '0.6.0',
  platform: 'macos',
  os_major: 15,
  events: [
    {
      event: 'setup_completed',
      hour_utc: '2026-12-18T20:00:00Z',
      props: { method: 'icloud', outcome: 'success', gateway_version: '0.21' },
    },
    {
      event: 'spaces_opened',
      hour_utc: '2026-12-18T20:00:00Z',
      props: { source: 'sidebar' },
    },
  ],
};

test('accepts valid batch and inserts positional D1 rows', async () => {
  const env = makeMockEnv();
  const req = new Request('https://telemetry.hermiebot.com/v1/events', {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'cf-connecting-ip': '203.0.113.10' },
    body: JSON.stringify(VALID_PAYLOAD),
  });
  const res = await worker.fetch(req, env);
  assert.equal(res.status, 202);
  const body = await res.json();
  assert.deepEqual(body, { ok: true, accepted: 2 });
  assert.equal(env.inserted.length, 2);
  assert.deepEqual(env.inserted[0], [
    '2026-12-18T20:00:00Z',
    '123e4567-e89b-12d3-a456-426614174000',
    'macos',
    '0.6.0',
    15,
    'setup_completed',
    'icloud',
    'success',
    '0.21',
  ]);
  assert.ok(!JSON.stringify(env.inserted).includes('203.0.113.10'));
});

test('rejects unknown events, extra top-level/event/prop keys, invalid calendar dates, and free text', () => {
  assert.equal(validateBatch({ ...VALID_PAYLOAD, extra: 'leak' }).ok, false);
  assert.equal(validateBatch({
    ...VALID_PAYLOAD,
    events: [{ event: 'app_open', hour_utc: '2026-12-18T20:00:00Z', props: {}, note: 'leak' }],
  }).ok, false);
  assert.equal(validateBatch({ ...VALID_PAYLOAD, events: [{ event: 'chat_message', hour_utc: '2026-12-18T20:00:00Z', props: {} }] }).ok, false);
  assert.equal(validateBatch({
    ...VALID_PAYLOAD,
    events: [{ event: 'spaces_opened', hour_utc: '2026-12-18T20:00:00Z', props: { source: 'sidebar', url: 'https://secret.local' } }],
  }).ok, false);
  assert.equal(validateBatch({
    ...VALID_PAYLOAD,
    events: [{ event: 'setup_completed', hour_utc: '2026-12-18T20:00:00Z', props: { method: 'icloud', outcome: 'success', gateway_version: 'https://evil.com' } }],
  }).ok, false);
  // Impossible calendar hours/dates
  assert.equal(validateBatch({
    ...VALID_PAYLOAD,
    events: [{ event: 'app_open', hour_utc: '2026-02-31T25:00:00Z', props: {} }],
  }).ok, false);
  assert.equal(validateBatch({
    ...VALID_PAYLOAD,
    events: [{ event: 'app_open', hour_utc: '2026-12-18T20:14:22Z', props: {} }],
  }).ok, false);
});

test('enforces Content-Length, UTF-8 byte cap, rate limit, and POST-only', async () => {
  const env = makeMockEnv();
  const oversizedHeaderReq = new Request('https://telemetry.hermiebot.com/v1/events', {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'content-length': '99999' },
    body: '{}',
  });
  assert.equal((await worker.fetch(oversizedHeaderReq, env)).status, 413);

  const oversizedUtf8Req = new Request('https://telemetry.hermiebot.com/v1/events', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ pad: '€'.repeat(6000) }), // >16KB in UTF-8 bytes, <16K UTF-16 code units
  });
  assert.equal((await worker.fetch(oversizedUtf8Req, env)).status, 413);

  const limitedEnv = makeMockEnv({ allowRateLimit: false });
  const req = new Request('https://telemetry.hermiebot.com/v1/events', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(VALID_PAYLOAD),
  });
  assert.equal((await worker.fetch(req, limitedEnv)).status, 429);

  const res405 = await worker.fetch(new Request('https://telemetry.hermiebot.com/v1/events', { method: 'GET' }), makeMockEnv());
  assert.equal(res405.status, 405);
});

test('scheduled cron prunes rows older than 90 days', async () => {
  const env = makeMockEnv();
  await worker.scheduled({}, env);
  assert.equal(env.ranStatements.length, 1);
  assert.ok(env.ranStatements[0].includes('-90 days'));
});
