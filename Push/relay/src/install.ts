import { DurableObject } from 'cloudflare:workers';
import { bannerPush, senderFor, type ApnsSecrets } from './apns';
import type { Command, Device, PushEvent } from './contract';

export interface Env extends ApnsSecrets {
  /** The apps that may be pushed to, by bundle id, with commas between. */
  APNS_BUNDLE_IDS: string;
  INSTALLS: DurableObjectNamespace<Install>;
  /** How often one address may ask; without it, as often as it likes. */
  ASKING?: RateLimit;
}
export interface Outcome { status: number; result: string }
const ok = (result = 'ok'): Outcome => ({ status: 200, result });

const MOST_DEVICES = 32;
/** How long an event is remembered, so one sent again is not shown again. */
const REMEMBERED = 600_000;
/** How many times an install may have its phones told of something in that time. */
const MOST_SENDS = 500;

/**
 * One for each install, named by the hash of its key: the phones it notifies, and what was
 * sent to each in the last ten minutes. Nothing is kept for an install without phones.
 *
 * Reading and writing its storage never waits, so two requests cannot come between a check
 * and the write that follows it: only a send to Apple waits.
 */
export class Install extends DurableObject<Env> {
  private sql = this.ctx.storage.sql;
  /** What is being sent, so that the same asked again meanwhile is answered as it turns out. */
  private sending = new Map<string, Promise<Outcome>>();

  async handle(installHash: string, command: Command): Promise<Outcome> {
    try {
      switch (command.action) {
        case 'register': return this.register(command.device);
        case 'forget': return await this.forget(command.token);
        case 'notify': {
          const id = command.event.event_id;
          const sending = this.sending.get(id) ?? this.notify(installHash, command.event).finally(() => this.sending.delete(id));
          this.sending.set(id, sending);
          return await sending;
        }
      }
    } catch {
      // Not thrown on: what a log would keep of it could hold a device's token.
      return { status: 503, result: 'temporarily_unavailable' };
    }
  }

  /** Whether any phone was ever registered, without writing anything to find out. */
  private get isKept(): boolean {
    return this.sql.exec("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'devices'").toArray().length > 0;
  }

  private register(device: Device): Outcome {
    this.sql.exec('CREATE TABLE IF NOT EXISTS devices (token TEXT PRIMARY KEY, bundle TEXT NOT NULL, environment TEXT NOT NULL)');
    this.sql.exec('CREATE TABLE IF NOT EXISTS sent (event TEXT NOT NULL, token TEXT NOT NULL, until INTEGER NOT NULL, PRIMARY KEY (event, token))');
    this.sql.exec('CREATE TABLE IF NOT EXISTS sends (until INTEGER NOT NULL, count INTEGER NOT NULL)');
    const known = this.sql.exec('SELECT token, bundle, environment FROM devices').toArray();
    const before = known.find(row => row.token === device.device_token);
    if (!before && known.length >= MOST_DEVICES) return { status: 409, result: 'device_limit' };
    // The app registers again each time it opens: the same again writes nothing.
    if (before?.bundle === device.bundle_id && before?.environment === device.environment) return ok();
    this.sql.exec(
      'INSERT OR REPLACE INTO devices (token, bundle, environment) VALUES (?, ?, ?)',
      device.device_token, device.bundle_id, device.environment,
    );
    return ok();
  }

  private async forget(token: string): Promise<Outcome> {
    if (!this.isKept) return ok();
    this.sql.exec('DELETE FROM devices WHERE token = ?', token);
    if (!this.devices().length) await this.ctx.storage.deleteAll();
    return ok();
  }

  private devices(): Device[] {
    return this.sql.exec<{ token: string; bundle: string; environment: Device['environment'] }>('SELECT token, bundle, environment FROM devices')
      .toArray().map(row => ({ device_token: row.token, bundle_id: row.bundle, environment: row.environment }));
  }

  /** Counts one more, whether or not Apple will take it. */
  private maySend(now: number): boolean {
    this.sql.exec('DELETE FROM sends WHERE until <= ?', now);
    const [sends] = this.sql.exec<{ count: number }>('SELECT count FROM sends').toArray();
    if (!sends) this.sql.exec('INSERT INTO sends (until, count) VALUES (?, 1)', now + REMEMBERED);
    else if (sends.count >= MOST_SENDS) return false;
    else this.sql.exec('UPDATE sends SET count = count + 1');
    return true;
  }

  private async notify(installHash: string, event: PushEvent): Promise<Outcome> {
    const now = Date.now();
    // Said apart from `accepted`, so a host with no phone left stops sending.
    if (!this.isKept || !this.devices().length) return ok('no_devices');
    this.sql.exec('DELETE FROM sent WHERE until <= ?', now);
    const already = new Set(this.sql.exec<{ token: string }>('SELECT token FROM sent WHERE event = ?', event.event_id).toArray().map(row => row.token));
    const devices = this.devices().filter(device => !already.has(device.device_token));
    if (!devices.length) return ok('deduplicated');
    if (!this.maySend(now)) return { status: 429, result: 'event_limit' };
    // Noted before it is sent: the same event asked for meanwhile, or after a crash, does not
    // show twice.
    for (const device of devices) {
      this.sql.exec('INSERT OR REPLACE INTO sent (event, token, until) VALUES (?, ?, ?)', event.event_id, device.device_token, now + REMEMBERED);
    }
    if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(now + REMEMBERED);

    // All at once, so one slow send does not hold the rest past the host's patience.
    const sender = senderFor(this.env);
    const sends = await Promise.all(devices.map(async device => ({
      device, result: await sender.send(bannerPush(event, device, installHash, Math.floor(now / 1000))),
    })));
    let problem: Outcome | undefined;
    for (const { device, result } of sends) {
      // Apple no longer knows the phone (the app was removed), and not one registered since
      // for another app or environment.
      if (result === 'invalid-token') {
        this.sql.exec('DELETE FROM devices WHERE token = ? AND bundle = ? AND environment = ?', device.device_token, device.bundle_id, device.environment);
      }
      if (result === 'retry' || result === 'rejected') {
        // Asked again, it goes to this phone and to no other.
        this.sql.exec('DELETE FROM sent WHERE event = ? AND token = ?', event.event_id, device.device_token);
        if (problem?.result !== 'apns_rejected') problem = { status: 503, result: result === 'rejected' ? 'apns_rejected' : 'delivery_retry' };
      }
    }
    if (!this.devices().length) {
      await this.ctx.storage.deleteAll();
      return ok('no_devices');
    }
    return problem ?? ok('accepted');
  }

  /** Lets go of events old enough to be forgotten. */
  override async alarm(): Promise<void> {
    if (!this.isKept) return;
    const now = Date.now();
    this.sql.exec('DELETE FROM sent WHERE until <= ?', now);
    const [next] = this.sql.exec<{ until: number }>('SELECT until FROM sent ORDER BY until DESC LIMIT 1').toArray();
    if (next) await this.ctx.storage.setAlarm(next.until);
  }
}
