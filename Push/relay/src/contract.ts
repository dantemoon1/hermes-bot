// From hermex-push (MIT, (c) 2026 Uzair Ansar), cut down to what Hermes Bot uses: see ../../LICENSE.
import { z } from 'zod';

export const tokenSchema = z.string().regex(/^(?:[a-f0-9]{2}){16,256}$/);

/** A field this relay does not know (hermex-push's `prefs`) is left out rather than refused. */
export const deviceSchema = z.object({
  device_token: tokenSchema,
  bundle_id: z.string().min(1).max(255).regex(/^[A-Za-z0-9.-]+$/),
  environment: z.enum(['sandbox', 'production']),
});
export type Device = z.infer<typeof deviceSchema>;

const id = z.string().regex(/^[a-f0-9]{32}$/);
/** Every kind of event this relay passes on. One it does not know is answered `ignored`. */
export const kinds = ['reply', 'approval', 'clarify', 'input', 'turn_error'] as const;

/** Strict: a field that is not here could be something readable, and is refused. */
export const eventSchema = z.object({
  v: z.literal(1),
  kind: z.enum(kinds),
  event_id: id,
  thread_id: id,
  collapse_id: id,
  sent_at: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
  sealed: z.string().min(40).max(12000).regex(/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/).nullable(),
}).strict();
export type PushEvent = z.infer<typeof eventSchema>;

export type Command =
  | { action: 'register'; device: Device }
  | { action: 'forget'; token: string }
  | { action: 'notify'; event: PushEvent };

export async function sha256(value: string): Promise<string> {
  const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value));
  return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
}
