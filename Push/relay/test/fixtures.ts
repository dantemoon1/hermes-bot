import { deviceSchema, type PushEvent } from '../src/contract';

export const installKey = '1'.repeat(64);
export const device = deviceSchema.parse({ device_token: 'a'.repeat(64), bundle_id: 'app.example.one', environment: 'sandbox' });
export const event: PushEvent = {
  v: 1, kind: 'reply', event_id: 'b'.repeat(32), thread_id: 'c'.repeat(32), collapse_id: 'd'.repeat(32),
  sent_at: 1_800_000_000,
  sealed: btoa('nonce-and-ciphertext-test-fixture'),
};
