import { activityPush, isEnd, senderFor, type ApnsSecrets } from './apns';
import type { Activity, Change, Device } from './contract';
import type { Outcome } from './install';

const lifetime = 8 * 3600_000;
const registrationWindow = 120_000;
const perPhone = 8;
const ok = (result = 'ok'): Outcome => ({ status: 200, result });

type Target = {
  token: string; device: string; thread: string; started: number;
  changed: number; phase: Change['phase'] | null; stamp: number; delivered: number;
};
type Update = { changed: number; phase: Change['phase'] };

/** One activity per phone and conversation. No token, install key or conversation name
 * travels in a push payload. All decisions are made synchronously before waiting on APNs. */
export class Activities {
  private sending = new Map<string, Promise<Outcome>>();

  constructor(private sql: SqlStorage, private env: ApnsSecrets) {}

  /** Create on first use, even for devices installed before activities existed. Replacing
   * a phone's app/environment and removing the phone both invalidate its activities. */
  prepare(now: number): void {
    this.sql.exec(`CREATE TABLE IF NOT EXISTS activities (
      token TEXT PRIMARY KEY, device TEXT NOT NULL REFERENCES devices(token) ON DELETE CASCADE,
      thread TEXT NOT NULL, started INTEGER NOT NULL, until INTEGER NOT NULL,
      changed INTEGER DEFAULT 0, phase TEXT, stamp INTEGER DEFAULT 0, delivered INTEGER DEFAULT 0,
      UNIQUE(device, thread))`);
    this.sql.exec(`CREATE TABLE IF NOT EXISTS phases (
      thread TEXT PRIMARY KEY, changed INTEGER NOT NULL, phase TEXT NOT NULL, until INTEGER NOT NULL)`);
    this.expire(now);
  }

  get exists(): boolean {
    return this.sql.exec("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'activities'").toArray().length > 0;
  }

  expire(now: number): void {
    this.sql.exec('DELETE FROM activities WHERE until <= ?', now);
    this.sql.exec('DELETE FROM phases WHERE until <= ?', now);
  }

  nextExpiry(): number {
    return this.sql.exec<{ until: number }>(
      'SELECT until FROM activities UNION ALL SELECT until FROM phases ORDER BY until LIMIT 1',
    ).toArray()[0]?.until ?? Infinity;
  }

  forget(token: string): Outcome {
    if (this.exists) this.sql.exec('DELETE FROM activities WHERE token = ?', token);
    return ok();
  }

  async track(now: number, activity: Activity, devices: Device[]): Promise<Outcome> {
    const { activity_token: token, device_token: phone, thread_id: thread, started_at } = activity;
    const device = devices.find(d => d.device_token === phone);
    if (!device) return { status: 404, result: 'unknown_device' };
    const started = started_at;
    if (started + lifetime <= now || started > now + 60_000) return { status: 400, result: 'invalid_start' };
    const [known] = this.sql.exec<Target>('SELECT * FROM activities WHERE token = ?', token).toArray();
    if (known && (known.device !== phone || known.thread !== thread || known.started !== started)) {
      return { status: 409, result: 'activity_conflict' };
    }
    if (!known) {
      const all = this.sql.exec<Target>('SELECT * FROM activities WHERE device = ?', phone).toArray();
      const previous = all.find(row => row.thread === thread);
      if (previous && previous.started > started) return { status: 409, result: 'older_activity' };
      if (!previous && all.length >= perPhone) return { status: 409, result: 'activity_limit' };
      this.sql.exec('INSERT OR REPLACE INTO activities (token, device, thread, started, until) VALUES (?, ?, ?, ?, ?)',
        token, phone, thread, started, started + lifetime);
    }
    // A quick turn can finish before ActivityKit has issued the token.
    const [recent] = this.sql.exec<Update>('SELECT changed, phase FROM phases WHERE thread = ? AND changed >= ?', thread, started).toArray();
    if (!recent) return ok();
    const row = known ?? this.sql.exec<Target>('SELECT * FROM activities WHERE token = ?', token).one();
    const result = await this.deliver(now, row, recent, device);
    return result.status === 200 ? ok() : result;
  }

  async change(now: number, event: Change, devices: Device[]): Promise<Outcome> {
    const { thread_id: thread, phase, changed_at: changed } = event;
    if (changed < now - (isEnd(phase) ? lifetime : registrationWindow) || changed > now + 60_000) return ok('ignored');
    this.sql.exec(`INSERT INTO phases (thread, changed, phase, until) VALUES (?, ?, ?, ?)
      ON CONFLICT(thread) DO UPDATE SET changed = excluded.changed, phase = excluded.phase, until = excluded.until
      WHERE excluded.changed > phases.changed`, thread, changed, phase, now + registrationWindow);
    const rows = this.sql.exec<Target>('SELECT * FROM activities WHERE thread = ? AND started <= ?', thread, changed).toArray();
    if (!rows.length) return ok('no_activities');
    const results = await Promise.all(rows.map(row =>
      this.deliver(now, row, { changed, phase }, devices.find(device => device.device_token === row.device)!)));
    return results.find(result => result.status !== 200) ?? ok('accepted');
  }

  private async deliver(now: number, row: Target, update: Update, device: Device): Promise<Outcome> {
    const { changed, phase } = update;
    if (changed < row.changed || (changed === row.changed && (row.delivered || phase !== row.phase))) return ok('deduplicated');
    // Even when Apple needs another try, nothing can resume an activity marked for ending.
    if (row.phase && isEnd(row.phase) && row.changed !== changed) return ok('ignored');
    const key = row.token + ':' + changed;
    const pending = this.sending.get(key);
    if (pending) return pending;
    // Two hooks can arrive in the same second. ActivityKit uses whole seconds for ordering.
    const stamp = changed === row.changed ? row.stamp : Math.max(row.stamp + 1, Math.floor(now / 1000));
    this.sql.exec('UPDATE activities SET changed = ?, phase = ?, stamp = ?, delivered = 0 WHERE token = ?',
      changed, phase, stamp, row.token);
    const sending = senderFor(this.env).send(activityPush(device, row.token, phase, stamp)).then(result => {
      // A token can be rotated, forgotten or advanced while the request is on the wire.
      if (!this.exists) return ok();
      const match = 'WHERE token = ? AND device = ? AND started = ? AND changed = ?';
      const args = [row.token, row.device, row.started, changed];
      if (result === 'invalid-token' || (result === 'sent' && isEnd(phase))) {
        this.sql.exec('DELETE FROM activities ' + match, ...args);
      } else if (result === 'sent') {
        this.sql.exec('UPDATE activities SET delivered = 1 ' + match, ...args);
      } else {
        return { status: 503, result: result === 'rejected' ? 'apns_rejected' : 'delivery_retry' };
      }
      return ok();
    }).finally(() => this.sending.delete(key));
    this.sending.set(key, sending);
    return sending;
  }
}
