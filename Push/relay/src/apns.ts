// From hermex-push (MIT, (c) 2026 Uzair Ansar), cut down to what Hermes Bot uses: see ../../LICENSE.
import type { Change, Device, PushEvent } from './contract';

export interface ApnsSecrets {
  APNS_KEY_ID: string;
  APNS_TEAM_ID: string;
  APNS_PRIVATE_KEY: string;
  /** Somewhere on this machine to send to in place of Apple, for trying the relay. */
  APNS_ORIGIN?: string;
}
/** `expiration` is the UNIX second until which APNs stores the push for an offline phone; 0 tries once and never stores. */
export interface Push {
  token: string; topic: string; environment: Device['environment']; expiration: number; payload: object;
  type: 'alert' | 'liveactivity'; collapseId?: string;
}
export type SendResult = 'sent' | 'invalid-token' | 'retry' | 'rejected';
const encoder = new TextEncoder();

function base64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}

/** Cache one signing key/JWT per sender; renewal stays within Apple's one-hour window. */
export class ApnsSender {
  private jwt?: { value: Promise<string>; created: number };
  private key?: Promise<CryptoKey>;
  constructor(private secrets: ApnsSecrets) {}

  async authorization(now = Math.floor(Date.now() / 1000)): Promise<string> {
    if (this.jwt && now >= this.jwt.created && now - this.jwt.created < 3000) return this.jwt.value;
    const value = this.sign(now);
    this.jwt = { value, created: now };
    try { return await value; }
    catch (error) { this.jwt = undefined; throw error; }
  }

  private async sign(now: number): Promise<string> {
    this.key ??= crypto.subtle.importKey(
      'pkcs8', Uint8Array.from(atob(this.secrets.APNS_PRIVATE_KEY.replace(/-----[A-Z ]+-----/g, '').replace(/\s/g, '')), c => c.charCodeAt(0)),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign'],
    );
    const header = base64url(encoder.encode(JSON.stringify({ alg: 'ES256', kid: this.secrets.APNS_KEY_ID })));
    const claims = base64url(encoder.encode(JSON.stringify({ iss: this.secrets.APNS_TEAM_ID, iat: now })));
    const unsigned = `${header}.${claims}`;
    const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, await this.key, encoder.encode(unsigned));
    return `${unsigned}.${base64url(new Uint8Array(signature))}`;
  }

  private origin(environment: Device['environment']): string {
    // Only on this machine: what is sent holds phones' tokens and Apple's authorization.
    const pretend = this.secrets.APNS_ORIGIN;
    if (pretend && ['127.0.0.1', 'localhost'].includes(new URL(pretend).hostname)) return pretend;
    return environment === 'sandbox' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com';
  }

  async send(push: Push): Promise<SendResult> {
    // Not AbortSignal.timeout: workerd never cancels its timer, and a pending timer keeps the Durable Object billed for the full five seconds.
    const deadline = new AbortController();
    const timer = setTimeout(() => deadline.abort(), 5000);
    try {
      const response = await fetch(`${this.origin(push.environment)}/3/device/${push.token}`, {
        // workerd rejects redirect: 'error'; 'manual' never follows and a 3xx falls through to 'rejected'.
        method: 'POST', redirect: 'manual', signal: deadline.signal,
        headers: {
          authorization: `bearer ${await this.authorization()}`, 'content-type': 'application/json',
          'apns-topic': push.topic, 'apns-push-type': push.type, 'apns-priority': '10',
          'apns-expiration': String(push.expiration),
          ...(push.collapseId ? { 'apns-collapse-id': push.collapseId } : {}),
        },
        body: JSON.stringify(push.payload),
      });
      if (response.ok) { await response.body?.cancel(); return 'sent'; }
      const data: unknown = await response.json().catch(() => null);
      const reason = data && typeof data === 'object' && 'reason' in data ? data.reason : undefined;
      if (response.status === 410 || (response.status === 400 && (reason === 'BadDeviceToken' || reason === 'DeviceTokenNotForTopic'))) return 'invalid-token';
      if (response.status === 429 || response.status >= 500) return 'retry';
      // Apple's own word for why ("InvalidProviderToken", "TopicDisallowed"), which names no phone and holds no key.
      console.warn(`apns refused: ${response.status} ${typeof reason === 'string' ? reason.slice(0, 64) : ''} (${push.environment})`);
      return 'rejected';
    } catch {
      // Do not log exceptions: fetch errors may embed tokens or credential-bearing URLs.
      return 'retry';
    } finally {
      clearTimeout(timer);
    }
  }
}

let shared: { secrets: ApnsSecrets; sender: ApnsSender } | undefined;

/** One sender for every install in this isolate, so Apple is not given a new authorization for each. */
export function senderFor(env: ApnsSecrets): ApnsSender {
  const names = ['APNS_KEY_ID', 'APNS_TEAM_ID', 'APNS_PRIVATE_KEY', 'APNS_ORIGIN'] as const;
  if (!shared || names.some(name => shared?.secrets[name] !== env[name])) {
    const secrets: ApnsSecrets = { APNS_KEY_ID: env.APNS_KEY_ID, APNS_TEAM_ID: env.APNS_TEAM_ID, APNS_PRIVATE_KEY: env.APNS_PRIVATE_KEY, APNS_ORIGIN: env.APNS_ORIGIN };
    shared = { secrets, sender: new ApnsSender(secrets) };
  }
  return shared.sender;
}

/**
 * How long Apple keeps a notification for a phone that is off, in seconds. Leave to act and a
 * secret are not waited for longer than minutes; the rest is still news an hour later.
 */
const held: Record<PushEvent['kind'], number> = { approval: 300, input: 300, clarify: 3600, reply: 3600, turn_error: 3600 };

/**
 * What Apple is sent: words that say nothing, which the phone puts the sealed ones in place
 * of. `now` is in seconds.
 */
export function bannerPush(event: PushEvent, device: Device, installHash: string, now: number): Push {
  const waiting = event.kind === 'approval' || event.kind === 'clarify' || event.kind === 'input';
  const payload = {
    aps: {
      alert: { title: 'Hermie', body: 'New message' }, sound: 'default',
      'mutable-content': 1, 'thread-id': event.thread_id,
      // A bot stopped until the person answers may come through a Focus that allows it.
      'interruption-level': waiting ? 'time-sensitive' : 'active',
    },
    v: 1, kind: event.kind, event_id: event.event_id, install_hash: installHash,
    sealed: event.sealed,
  };
  // Apple takes 4 KiB: words too long to send are not sent.
  if (encoder.encode(JSON.stringify(payload)).length > 4096) payload.sealed = null;
  return { type: 'alert', token: device.device_token, topic: device.bundle_id, environment: device.environment, expiration: now + held[event.kind], collapseId: event.collapse_id, payload };
}

export function isEnd(phase: Change['phase']): boolean {
  return phase !== 'working' && phase !== 'waiting';
}

/** No banner, identifiers or sealed extras. Only the app can start an activity. */
export function activityPush(device: Device, token: string, phase: Change['phase'], timestamp: number): Push {
  const end = isEnd(phase);
  return {
    type: 'liveactivity', token, topic: device.bundle_id + '.push-type.liveactivity', environment: device.environment,
    expiration: timestamp + (end ? 3600 : 300),
    payload: { aps: {
      timestamp, event: end ? 'end' : 'update', 'content-state': { phase },
      ...(end ? { 'dismissal-date': timestamp + 900 } : { 'stale-date': timestamp + 1800 }),
    } },
  };
}
