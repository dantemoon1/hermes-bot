import { env, exports } from 'cloudflare:workers';
import { evictDurableObject, reset, runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { Env as RelayEnv } from '../src/install';
import { ApnsSender, type SendResult } from '../src/apns';
import { sha256 } from '../src/contract';
import { device, event, installKey } from './fixtures';

declare global { namespace Cloudflare { interface Env extends RelayEnv {} interface GlobalProps { mainModule: typeof import('../src/index'); durableNamespaces: 'Install' } } }

function request(path: string, method = 'POST', body?: unknown, key = installKey) {
  return exports.default.fetch(new Request(`https://relay.test/installs/${key}/${path}`, {
    method, headers: { 'content-type': 'application/json' }, body: body === undefined ? undefined : JSON.stringify(body),
  }));
}
async function answer(path: string, method = 'POST', body?: unknown, key = installKey): Promise<[number, string]> {
  const response = await request(path, method, body, key);
  return [response.status, (await response.json() as { result: string }).result];
}
async function install(key = installKey) {
  return env.INSTALLS.get(env.INSTALLS.idFromName(await sha256(key)));
}
async function stored(key = installKey): Promise<string> {
  return runInDurableObject(await install(key), (_object, state) => {
    const names = state.storage.sql.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'").toArray().map(row => row.name);
    return JSON.stringify(names.filter(name => ['devices', 'sent', 'sends', 'activities', 'phases', 'activity_sends'].includes(name)).map(name => state.storage.sql.exec(`SELECT * FROM ${name}`).toArray()));
  });
}
const other = { ...device, device_token: '2'.repeat(64) };
const sends = () => vi.mocked(ApnsSender.prototype.send).mock.calls.map(([push]) => push.token);
const nextSend = (result: SendResult) => vi.mocked(ApnsSender.prototype.send).mockResolvedValueOnce(result);

beforeEach(() => { vi.spyOn(ApnsSender.prototype, 'send').mockResolvedValue('sent'); });
afterEach(async () => { vi.restoreAllMocks(); await reset(); });

it('tells each registered phone, and keeps neither the install key nor anything sealed', async () => {
  expect(await answer('devices', 'POST', device)).toEqual([200, 'ok']);
  expect(await answer('devices', 'POST', other)).toEqual([200, 'ok']);
  expect(await answer('notify', 'POST', event)).toEqual([200, 'accepted']);
  expect(sends().sort()).toEqual([other.device_token, device.device_token]);
  const kept = await stored();
  expect(kept).toContain(device.device_token);
  expect(kept).not.toContain(installKey);
  expect(kept).not.toContain(event.sealed);
});

it('keeps nothing for an install with no phones, and says so', async () => {
  expect(await answer('notify', 'POST', event)).toEqual([200, 'no_devices']);
  expect(await answer(`devices/${device.device_token}`, 'DELETE')).toEqual([200, 'ok']);
  expect(await stored()).toBe('[]');
  await request('devices', 'POST', device);
  await request('notify', 'POST', event);
  expect(await answer(`devices/${device.device_token}`, 'DELETE')).toEqual([200, 'ok']);
  expect(await stored()).toBe('[]');
  expect(await answer('notify', 'POST', { ...event, event_id: '1'.repeat(32) })).toEqual([200, 'no_devices']);
  expect(sends()).toHaveLength(1);
  // And one can be registered again.
  expect(await answer('devices', 'POST', device)).toEqual([200, 'ok']);
  expect(await answer('notify', 'POST', { ...event, event_id: '2'.repeat(32) })).toEqual([200, 'accepted']);
});

it('registers the same phone once, and takes its new environment', async () => {
  await request('devices', 'POST', device);
  await request('devices', 'POST', device);
  await request('devices', 'POST', { ...device, environment: 'production' });
  await request('notify', 'POST', event);
  expect(vi.mocked(ApnsSender.prototype.send).mock.calls.map(([push]) => push.environment)).toEqual(['production']);
});

it('sends an event once, however often and from wherever it is asked', async () => {
  await request('devices', 'POST', device);
  const answers = await Promise.all(Array.from({ length: 5 }, () => answer('notify', 'POST', event)));
  expect(answers.map(([status]) => status)).toEqual([200, 200, 200, 200, 200]);
  await evictDurableObject(await install());
  expect(await answer('notify', 'POST', event)).toEqual([200, 'deduplicated']);
  expect(sends()).toHaveLength(1);
});

it('lets go of an event after ten minutes, also without being asked', async () => {
  await request('devices', 'POST', device);
  const clock = vi.spyOn(Date, 'now').mockReturnValue(1_800_000_000_000);
  await request('notify', 'POST', event);
  clock.mockReturnValue(1_800_000_599_999);
  await request('notify', 'POST', event);
  expect(sends()).toHaveLength(1);
  clock.mockReturnValue(1_800_000_600_000);
  expect(await runDurableObjectAlarm(await install())).toBe(true);
  expect(await stored()).not.toContain(event.event_id);
  await request('notify', 'POST', event);
  expect(sends()).toHaveLength(2);
});

it('keeps installs apart', async () => {
  await request('devices', 'POST', device);
  await request('devices', 'POST', device, '2'.repeat(64));
  await request('notify', 'POST', event);
  await request('notify', 'POST', event, '2'.repeat(64));
  expect(sends()).toHaveLength(2);
  expect(await answer('notify', 'POST', event, '3'.repeat(64))).toEqual([200, 'no_devices']);
});

it('tries again only the phones that were not reached', async () => {
  await request('devices', 'POST', device);
  await request('devices', 'POST', other);
  vi.mocked(ApnsSender.prototype.send).mockImplementationOnce(async () => 'sent').mockImplementationOnce(async () => 'retry');
  expect(await answer('notify', 'POST', event)).toEqual([503, 'delivery_retry']);
  expect(await answer('notify', 'POST', event)).toEqual([200, 'accepted']);
  const tokens = sends();
  expect(tokens).toHaveLength(3);
  expect(tokens[2]).toBe(tokens[1]);
  expect(await answer('notify', 'POST', event)).toEqual([200, 'deduplicated']);
});

it('says so when Apple refuses the key', async () => {
  await request('devices', 'POST', device);
  nextSend('rejected');
  expect(await answer('notify', 'POST', event)).toEqual([503, 'apns_rejected']);
});

it('lets go of a phone Apple no longer knows, and of no other', async () => {
  await request('devices', 'POST', device);
  await request('devices', 'POST', other);
  vi.mocked(ApnsSender.prototype.send).mockImplementation(async push => push.token === device.device_token ? 'invalid-token' : 'sent');
  expect(await answer('notify', 'POST', event)).toEqual([200, 'accepted']);
  expect(await answer('notify', 'POST', { ...event, event_id: '3'.repeat(32) })).toEqual([200, 'accepted']);
  expect(sends().filter(token => token === device.device_token)).toHaveLength(1);
});

it('keeps a phone that registered for another environment while Apple was being asked', async () => {
  await request('devices', 'POST', device);
  vi.mocked(ApnsSender.prototype.send).mockImplementationOnce(async () => {
    await request('devices', 'POST', { ...device, environment: 'production' });
    return 'invalid-token';
  });
  await request('notify', 'POST', event);
  expect(await answer('notify', 'POST', { ...event, event_id: '4'.repeat(32) })).toEqual([200, 'accepted']);
});

it('takes at most 32 phones', async () => {
  for (let n = 0; n < 32; n++) {
    expect(await answer('devices', 'POST', { ...device, device_token: n.toString(16).padStart(64, '0') })).toEqual([200, 'ok']);
  }
  expect(await answer('devices', 'POST', device)).toEqual([409, 'device_limit']);
  // One already registered may say so again.
  expect(await answer('devices', 'POST', { ...device, device_token: '0'.repeat(64), environment: 'production' })).toEqual([200, 'ok']);
});

it('sends only so often, whether or not Apple takes it', async () => {
  await request('devices', 'POST', device);
  await request('notify', 'POST', event);
  nextSend('retry');
  const failing = { ...event, event_id: 'e'.repeat(32) };
  expect(await answer('notify', 'POST', failing)).toEqual([503, 'delivery_retry']);
  const count = () => runInDurableObject(installed, (_object, state) => state.storage.sql.exec('SELECT count FROM sends').one().count);
  const installed = await install();
  expect(await count()).toBe(2);
  await runInDurableObject(installed, (_object, state) => { state.storage.sql.exec('UPDATE sends SET count = 500'); });
  expect(await answer('notify', 'POST', failing)).toEqual([429, 'event_limit']);
  expect(await answer('notify', 'POST', event)).toEqual([200, 'deduplicated']);
  await runInDurableObject(installed, (_object, state) => { state.storage.sql.exec('UPDATE sends SET until = 0'); });
  expect(await answer('notify', 'POST', failing)).toEqual([200, 'accepted']);
});

it('answers the same asked twice at once as it turns out', async () => {
  await request('devices', 'POST', device);
  let isSettled = false;
  vi.mocked(ApnsSender.prototype.send).mockImplementationOnce(async () => {
    while (!isSettled) await new Promise(done => setTimeout(done, 5));
    return 'retry';
  });
  const asked = [answer('notify', 'POST', event)];
  await vi.waitFor(() => expect(sends()).toHaveLength(1));
  asked.push(answer('notify', 'POST', event));
  await new Promise(done => setTimeout(done, 50));
  isSettled = true;
  const answers = await Promise.all(asked);
  expect(answers).toEqual([[503, 'delivery_retry'], [503, 'delivery_retry']]);
  expect(await answer('notify', 'POST', event)).toEqual([200, 'accepted']);
  expect(sends()).toHaveLength(2);
});

it('answers one address only so often', async () => {
  const ask = () => exports.default.fetch(new Request(`https://relay.test/installs/${installKey}/notify`, {
    method: 'POST', headers: { 'content-type': 'application/json', 'cf-connecting-ip': '192.0.2.1' }, body: JSON.stringify(event),
  }));
  const statuses: number[] = [];
  for (let n = 0; n < 130; n++) statuses.push((await ask()).status);
  expect(statuses[0]).toBe(200);
  expect(statuses.at(-1)).toBe(429);
  // Others are still answered.
  expect((await request('notify', 'POST', event)).status).toBe(200);
});

it('refuses an app it may not push to', async () => {
  expect(await answer('devices', 'POST', { ...device, bundle_id: 'app.example.other' })).toEqual([400, 'bundle_not_allowed']);
  expect(await answer('devices', 'POST', { ...device, bundle_id: 'app.example.two' })).toEqual([200, 'ok']);
});

it('refuses what is not in the contract', async () => {
  const bad: [string, string, unknown][] = [
    ['devices', 'POST', { ...device, device_token: 'xyz' }],
    ['devices', 'POST', { ...device, environment: 'staging' }],
    ['notify', 'POST', { ...event, v: 2 }],
    ['notify', 'POST', { ...event, body: 'words anyone could read' }],
    ['notify', 'POST', { ...event, sealed: 'words anyone could read, at length and in the clear' }],
    ['notify', 'POST', { ...event, event_id: 'short' }],
    ['devices/nothex', 'DELETE', undefined],
  ];
  for (const [path, method, body] of bad) expect((await answer(path, method, body))[0]).toBe(400);
  expect((await answer('notify', 'GET'))[0]).toBe(405);
  expect((await answer('notify', 'POST', { ...event, sealed: 'A'.repeat(20000) }))[0]).toBe(413);
  expect((await answer('notify', 'POST', event, 'not-a-key'))[0]).toBe(404);
  expect((await exports.default.fetch(new Request(`http://relay.test/installs/${installKey}/notify`, { method: 'POST' }))).status).toBe(400);
  expect((await exports.default.fetch(new Request('https://relay.test/health'))).status).toBe(200);
  expect(sends()).toHaveLength(0);
});

it('passes over a kind it does not know, and takes a Hermex phone', async () => {
  expect(await answer('notify', 'POST', { ...event, kind: 'progress', status: 'running' })).toEqual([200, 'ignored']);
  expect(await answer('devices', 'POST', { ...device, prefs: { replies: true } })).toEqual([200, 'ok']);
});

const now = 1_800_000_000_000;
const activity = {
  device_token: device.device_token, activity_token: 'e'.repeat(128),
  thread_id: event.thread_id, started_at: now - 5000,
};
const change = (phase: string, offset = 0) => ({
  v: 1, kind: 'activity', phase, thread_id: activity.thread_id, changed_at: now + offset,
});
const phases = () => vi.mocked(ApnsSender.prototype.send).mock.calls.map(([push]) =>
  (push.payload as { aps: { 'content-state': { phase: string } } }).aps['content-state'].phase);
async function tracking() {
  const clock = vi.spyOn(Date, 'now').mockReturnValue(now);
  await request('devices', 'POST', device);
  expect(await answer('activities', 'POST', activity)).toEqual([200, 'ok']);
  return clock;
}

it('only takes activities for a registered phone, even on older installs', async () => {
  vi.spyOn(Date, 'now').mockReturnValue(now);
  expect(await answer('notify', 'POST', change('waiting'))).toEqual([200, 'no_devices']);
  expect(await answer('activities', 'POST', activity)).toEqual([404, 'unknown_device']);
  expect(await answer('activities/' + activity.activity_token, 'DELETE')).toEqual([200, 'ok']);
  expect(await stored()).toBe('[]');
  // This device has only the original three tables.
  await request('devices', 'POST', { ...device, environment: 'production' });
  await evictDurableObject(await install());
  expect(await answer('activities', 'POST', activity)).toEqual([200, 'ok']);
  await request('devices', 'POST', other);
  expect(await answer('activities', 'POST', { ...activity, device_token: other.device_token })).toEqual([409, 'activity_conflict']);
  await request('notify', 'POST', { ...change('waiting'), thread_id: '7'.repeat(32) });
  await request('notify', 'POST', change('waiting'));
  expect(sends()).toEqual([activity.activity_token]);
  expect(vi.mocked(ApnsSender.prototype.send).mock.calls[0]?.[0]).toMatchObject({
    type: 'liveactivity', topic: device.bundle_id + '.push-type.liveactivity', environment: 'production',
  });
});

it('refuses arbitrary fields, clocks and malformed tokens', async () => {
  await tracking();
  for (const bad of [
    { ...activity, environment: 'production' }, { ...activity, bundle_id: device.bundle_id },
    { ...activity, started_at: now + 61000 }, { ...activity, started_at: now - 28800000 },
    { ...activity, started_at: 2.5 }, { ...activity, activity_token: 'xyz' }, { ...activity, thread_id: 'bot:default' },
  ]) expect((await answer('activities', 'POST', bad))[0]).toBe(400);
  expect((await answer('activities/not-a-token', 'DELETE'))[0]).toBe(400);
  for (const bad of [change('done'), { ...change('failed'), request: 'a' }, { ...change('failed'), body: 'private' }]) {
    expect((await answer('notify', 'POST', bad))[0]).toBe(400);
  }
  for (const offset of [-130000, 70000, -70000]) await request('notify', 'POST', change('stopped', offset));
  expect(sends()).toHaveLength(0);
});

it('orders and deduplicates across retries and restarts, and ends once', async () => {
  await tracking();
  await Promise.all([0, 1].map(() => request('notify', 'POST', change('waiting'))));
  await evictDurableObject(await install());
  await request('notify', 'POST', change('waiting'));
  await request('activities', 'POST', activity);
  await request('notify', 'POST', change('working', 2));
  await request('notify', 'POST', change('waiting', 1));
  await request('notify', 'POST', change('finished', 3));
  await request('notify', 'POST', change('finished', 3));
  await request('notify', 'POST', change('waiting', 4));
  expect(phases()).toEqual(['waiting', 'working', 'finished']);
  expect(vi.mocked(ApnsSender.prototype.send).mock.calls.map(([push]) =>
    (push.payload as { aps: { timestamp: number } }).aps.timestamp)).toEqual([now / 1000, now / 1000 + 1, now / 1000 + 2]);
  expect(await stored()).not.toContain(activity.activity_token);
});

it('does not lose an end while the phone waits for a token or apply it to later work', async () => {
  const clock = vi.spyOn(Date, 'now').mockReturnValue(now);
  await request('devices', 'POST', device);
  expect(await answer('notify', 'POST', change('failed'))).toEqual([200, 'no_activities']);
  await evictDurableObject(await install());
  await request('notify', 'POST', change('waiting', -1));
  expect(await answer('activities', 'POST', activity)).toEqual([200, 'ok']);
  expect(phases()).toEqual(['failed']);
  // A follow-up started right after an end must never inherit the previous turn's ending.
  clock.mockReturnValue(now + 1);
  await request('activities', 'POST', { ...activity, activity_token: '4'.repeat(64), started_at: now + 1 });
  expect(phases()).toEqual(['failed']);
});

it('keeps late endings for work that started before the outage', async () => {
  const clock = await tracking();
  clock.mockReturnValue(now + 180_000);
  await request('notify', 'POST', change('waiting'));
  await request('notify', 'POST', change('finished', 1));
  expect(phases()).toEqual(['finished']);
});

it('forgets only the intended activity, including on rotation and phone removal', async () => {
  await tracking();
  await request('devices', 'POST', other);
  const rotated = { ...activity, activity_token: '7'.repeat(64), started_at: now };
  await request('activities', 'POST', rotated);
  expect(await answer('activities', 'POST', activity)).toEqual([409, 'older_activity']);
  await request('activities/' + activity.activity_token, 'DELETE');
  await request('notify', 'POST', change('working'));
  expect(sends()).toEqual([rotated.activity_token]);
  await request('activities/' + rotated.activity_token, 'DELETE');
  expect(await stored()).not.toContain(rotated.activity_token);
  await request('activities', 'POST', activity);
  await request('devices/' + device.device_token, 'DELETE');
  expect(await stored()).not.toContain(activity.activity_token);
  await request('devices/' + other.device_token, 'DELETE');
  expect(await stored()).toBe('[]');
});

it('expires late registrations and tokens without traffic and keeps the banner alarm', async () => {
  const clock = await tracking();
  await request('notify', 'POST', event);
  await request('notify', 'POST', change('working'));
  clock.mockReturnValue(now + 120000);
  expect(await runDurableObjectAlarm(await install())).toBe(true);
  expect(await runInDurableObject(await install(), (_object, state) =>
    state.storage.sql.exec('SELECT * FROM phases').toArray())).toEqual([]);
  expect(await stored()).toContain(event.event_id);
  clock.mockReturnValue(now + 600000);
  expect(await runDurableObjectAlarm(await install())).toBe(true);
  expect(await stored()).not.toContain(event.event_id);
  expect(await stored()).toContain(activity.activity_token);
  clock.mockReturnValue(now + 28800000);
  expect(await runDurableObjectAlarm(await install())).toBe(true);
  expect(await stored()).not.toContain(activity.activity_token);
  expect(await stored()).toContain(device.device_token);
});

it('retries only failed targets, never removes a phone on a bad activity token', async () => {
  await tracking();
  await request('devices', 'POST', other);
  await request('activities', 'POST', { ...activity, device_token: other.device_token, activity_token: '8'.repeat(64) });
  nextSend('retry');
  expect(await answer('notify', 'POST', change('stopped'))).toEqual([503, 'delivery_retry']);
  await request('notify', 'POST', change('working', 1));
  expect(sends()).toHaveLength(2);
  nextSend('invalid-token');
  expect(await answer('notify', 'POST', change('stopped'))).toEqual([200, 'accepted']);
  expect(sends()).toHaveLength(3);
  expect(sends()[2]).toEqual(sends()[0]);
  await request('notify', 'POST', event);
  expect(sends().slice(-2).sort()).toEqual([other.device_token, device.device_token]);
});

it('keeps a newer registration while an old end is in flight', async () => {
  await tracking();
  const replacement = { ...activity, activity_token: '4'.repeat(64), started_at: now + 1 };
  vi.mocked(ApnsSender.prototype.send).mockImplementationOnce(async () => {
    await request('activities', 'POST', replacement);
    return 'sent';
  });
  await request('notify', 'POST', change('finished'));
  await request('notify', 'POST', change('waiting', 2000));
  expect(sends()).toEqual([activity.activity_token, replacement.activity_token]);
});

it('limits activities per phone and per install independently of banners', async () => {
  await tracking();
  for (let i = 0; i < 8; i++) {
    const more = { ...activity, activity_token: String(i).repeat(64), thread_id: String(i).repeat(32) };
    expect((await answer('activities', 'POST', more))[0]).toBe(i === 7 ? 409 : 200);
  }
  await runInDurableObject(await install(), (_object, state) => { state.storage.sql.exec('UPDATE activity_sends SET count = 500'); });
  expect(await answer('notify', 'POST', change('waiting'))).toEqual([429, 'event_limit']);
  expect(await answer('notify', 'POST', event)).toEqual([200, 'accepted']);
});

it('discards a replaced phone environment and all activities of a rejected phone', async () => {
  await tracking();
  await request('devices', 'POST', other);
  await request('devices', 'POST', device);
  expect(await stored()).toContain(activity.activity_token);
  await request('devices', 'POST', { ...device, environment: 'production' });
  expect(await stored()).not.toContain(activity.activity_token);
  await request('activities', 'POST', activity);
  vi.mocked(ApnsSender.prototype.send).mockImplementation(async push => push.token === device.device_token ? 'invalid-token' : 'sent');
  await request('notify', 'POST', event);
  expect(await stored()).not.toContain(activity.activity_token);
  expect(await stored()).toContain(other.device_token);
});

it('ignores an old rejection arriving after a new phase and a forget during a send', async () => {
  await tracking();
  vi.mocked(ApnsSender.prototype.send).mockImplementationOnce(async () => {
    await request('notify', 'POST', change('working', 1));
    return 'invalid-token';
  });
  await request('notify', 'POST', change('waiting'));
  expect(await stored()).toContain(activity.activity_token);
  vi.mocked(ApnsSender.prototype.send).mockImplementationOnce(async () => {
    await request('devices/' + device.device_token, 'DELETE');
    return 'sent';
  });
  expect((await answer('notify', 'POST', change('finished', 2)))[0]).toBe(200);
  expect(phases()).toEqual(['waiting', 'working', 'finished']);
  expect(await stored()).toBe('[]');
});

it('keeps strict start-time and change ordering per activity', async () => {
  vi.spyOn(Date, 'now').mockReturnValue(now);
  await request('devices', 'POST', device);
  await request('activities', 'POST', { ...activity, started_at: now });
  await request('notify', 'POST', change('waiting'));
  await request('notify', 'POST', change('working', -1000));
  expect(phases()).toEqual(['waiting']);
  // A delayed ending from a previous turn before started_at cannot end a newer activity.
  await request('notify', 'POST', change('finished', -500));
  expect(phases()).toEqual(['waiting']);
});
