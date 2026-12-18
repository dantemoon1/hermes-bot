import { afterEach, beforeAll, expect, it, vi } from 'vitest';
import { activityPush, ApnsSender, bannerPush, type ApnsSecrets } from '../src/apns';
import { device, event } from './fixtures';

const now = 1_800_000_000;
const hash = 'f'.repeat(64);
let secrets: ApnsSecrets;
let publicKey: CryptoKey;

beforeAll(async () => {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']) as CryptoKeyPair;
  publicKey = pair.publicKey;
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey('pkcs8', pair.privateKey) as ArrayBuffer);
  const pem = `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...pkcs8)).replace(/(.{64})/g, '$1\n')}\n-----END PRIVATE KEY-----\n`;
  secrets = { APNS_KEY_ID: 'KEYID', APNS_TEAM_ID: 'TEAMID', APNS_PRIVATE_KEY: pem };
});
afterEach(() => { vi.restoreAllMocks(); vi.useRealTimers(); });

const bytes = (text: string) => Uint8Array.from(atob(text.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0));
const push = () => bannerPush(event, device, hash, now);
function apple(...answers: (Response | Error)[]) {
  return vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
    // Made for real: workerd refuses what it does not support, which a stub would hide.
    new Request(input, init);
    const next = answers.shift() ?? new Response(null, { status: 200 });
    if (next instanceof Error) throw next;
    return next;
  });
}

it('signs what Apple can check, and signs once for a while', async () => {
  const sender = new ApnsSender(secrets);
  const token = await sender.authorization(now);
  const [header = '', claims = '', signature = ''] = token.split('.');
  expect(JSON.parse(new TextDecoder().decode(bytes(header)))).toEqual({ alg: 'ES256', kid: 'KEYID' });
  expect(JSON.parse(new TextDecoder().decode(bytes(claims)))).toEqual({ iss: 'TEAMID', iat: now });
  expect(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, publicKey, bytes(signature), new TextEncoder().encode(`${header}.${claims}`))).toBe(true);
  expect(await sender.authorization(now + 2999)).toBe(token);
  expect(await sender.authorization(now + 3000)).not.toBe(token);
});

it('asks Apple as Apple asks to be asked', async () => {
  const fetch = apple();
  expect(await new ApnsSender(secrets).send(push())).toBe('sent');
  const [url, init] = fetch.mock.calls[0] as [string, RequestInit];
  expect(url).toBe(`https://api.sandbox.push.apple.com/3/device/${device.device_token}`);
  expect(init.redirect).toBe('manual');
  expect(init.headers).toMatchObject({
    'apns-topic': 'app.example.one', 'apns-push-type': 'alert', 'apns-priority': '10',
    'apns-expiration': String(now + 3600), 'apns-collapse-id': event.collapse_id,
  });
  expect(await new ApnsSender(secrets).send(bannerPush(event, { ...device, environment: 'production' }, hash, now))).toBe('sent');
  expect(fetch.mock.calls[1]?.[0]).toBe(`https://api.push.apple.com/3/device/${device.device_token}`);
});

it('sends to a pretend Apple only on this machine', async () => {
  const fetch = apple();
  await new ApnsSender({ ...secrets, APNS_ORIGIN: 'http://127.0.0.1:9185' }).send(push());
  await new ApnsSender({ ...secrets, APNS_ORIGIN: 'https://elsewhere.example' }).send(push());
  expect(fetch.mock.calls.map(([url]) => new URL(String(url)).host)).toEqual(['127.0.0.1:9185', 'api.sandbox.push.apple.com']);
});

it('gives up on an answer that has not come in five seconds, and leaves no timer behind', async () => {
  const sender = new ApnsSender(secrets);
  await sender.authorization();
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
  vi.spyOn(globalThis, 'fetch').mockImplementationOnce(async () => new Response(null, { status: 200 }));
  expect(await sender.send(push())).toBe('sent');
  expect(vi.getTimerCount()).toBe(0);
  vi.spyOn(globalThis, 'fetch').mockImplementation((_input, init) => new Promise((_resolve, reject) => {
    init?.signal?.addEventListener('abort', () => reject(new Error('aborted')));
  }));
  const waiting = sender.send(push());
  await vi.advanceTimersByTimeAsync(5000);
  expect(await waiting).toBe('retry');
});

it('reads Apple’s answers', async () => {
  const says = (status: number, reason?: string) => new Response(reason ? JSON.stringify({ reason }) : null, { status });
  const cases: [Response | Error, string][] = [
    [says(410, 'Unregistered'), 'invalid-token'], [says(400, 'BadDeviceToken'), 'invalid-token'], [says(400, 'DeviceTokenNotForTopic'), 'invalid-token'],
    [says(429, 'TooManyRequests'), 'retry'], [says(500), 'retry'], [new Error('no line'), 'retry'],
    [says(403, 'InvalidProviderToken'), 'rejected'], [says(400, 'BadTopic'), 'rejected'], [says(302), 'rejected'],
  ];
  for (const [answer, result] of cases) {
    apple(answer);
    expect(await new ApnsSender(secrets).send(push())).toBe(result);
    vi.restoreAllMocks();
  }
});

it('says nothing Apple could read', () => {
  expect(push().payload).toEqual({
    aps: {
      alert: { title: 'Hermie', body: 'New message' }, sound: 'default', 'mutable-content': 1,
      'thread-id': event.thread_id, 'interruption-level': 'active',
    },
    v: 1, kind: 'reply', event_id: event.event_id, install_hash: hash, sealed: event.sealed,
  });
});

it('lets a bot that is stopped through a Focus, and does not keep its notification for long', () => {
  for (const kind of ['approval', 'clarify', 'input', 'turn_error'] as const) {
    const made = bannerPush({ ...event, kind }, device, hash, now);
    expect((made.payload as { aps: Record<string, unknown> }).aps['interruption-level']).toBe(kind === 'turn_error' ? 'active' : 'time-sensitive');
    expect(made.expiration).toBe(now + (kind === 'approval' || kind === 'input' ? 300 : 3600));
  }
});

it('leaves out words too long for Apple', () => {
  const fits = bannerPush({ ...event, sealed: 'A'.repeat(3200) }, device, hash, now).payload as { sealed: string | null };
  expect(fits.sealed).toHaveLength(3200);
  const long = bannerPush({ ...event, sealed: 'A'.repeat(4000) }, device, hash, now).payload as { sealed: string | null };
  expect(long.sealed).toBeNull();
  expect(new TextEncoder().encode(JSON.stringify(long)).length).toBeLessThanOrEqual(4096);
});

it('sends only the Live Activity phase to its token and topic', async () => {
  const fetch = apple();
  const sender = new ApnsSender(secrets);
  const token = '9'.repeat(128);
  for (const phase of ['working', 'waiting', 'finished', 'failed', 'stopped'] as const) {
    const made = activityPush(device, token, phase, now);
    expect(await sender.send(made)).toBe('sent');
    const [url, init] = fetch.mock.calls.at(-1) as [string, RequestInit];
    expect(url).toBe('https://api.sandbox.push.apple.com/3/device/' + token);
    expect(init.headers).toMatchObject({
      'apns-topic': device.bundle_id + '.push-type.liveactivity', 'apns-push-type': 'liveactivity', 'apns-priority': '10',
    });
    expect(init.headers).not.toHaveProperty('apns-collapse-id');
    const end = phase !== 'working' && phase !== 'waiting';
    expect(JSON.parse(String(init.body))).toEqual({
      aps: {
        timestamp: now, event: end ? 'end' : 'update', 'content-state': { phase },
        ...(end ? { 'dismissal-date': now + 900 } : { 'stale-date': now + 1800 }),
      },
    });
  }
});

it('uses Hermie in the fallback alert and keeps live updates and endings visible longer', () => {
  expect((push().payload as { aps: { alert: { title: string } } }).aps.alert.title).toBe('Hermie');
  expect((activityPush(device, '9'.repeat(128), 'working', now).payload as { aps: Record<string, unknown> }).aps)
    .toMatchObject({ 'stale-date': now + 1800 });
  expect((activityPush(device, '9'.repeat(128), 'finished', now).payload as { aps: Record<string, unknown> }).aps)
    .toMatchObject({ 'dismissal-date': now + 900, event: 'end' });
});
