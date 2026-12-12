// From hermex-push (MIT, (c) 2026 Uzair Ansar), cut down to what Hermes Bot uses: see ../../LICENSE.
import { deviceSchema, eventSchema, kinds, sha256, tokenSchema, type Command } from './contract';
import type { Env } from './install';
export { Install } from './install';

const MOST_BYTES = 16384;

function response(status: number, result: string) {
  return Response.json({ result }, { status, headers: { 'cache-control': 'no-store' } });
}

async function readBody(request: Request): Promise<unknown> {
  if (request.headers.get('content-type')?.split(';')[0]?.trim() !== 'application/json') throw new Error('json_required');
  if (!request.body) throw new Error('invalid_json');
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    length += value.byteLength;
    if (length > MOST_BYTES) { await reader.cancel(); throw new Error('body_too_large'); }
    chunks.push(value);
  }
  const bytes = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
  return JSON.parse(new TextDecoder('utf-8', { fatal: true, ignoreBOM: false }).decode(bytes));
}

function mayPush(bundle: string, env: Env): boolean {
  return env.APNS_BUNDLE_IDS.split(',').map(id => id.trim()).includes(bundle);
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === '/health' && request.method === 'GET') return response(200, 'ok');
    if (url.protocol !== 'https:' && !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname)) return response(400, 'https_required');
    const match = /^\/installs\/([a-f0-9]{64})\/(notify|devices)(?:\/([^/]+))?$/.exec(url.pathname);
    const [, installKey, route, token] = match ?? [];
    if (!installKey) return response(404, 'not_found');
    const from = request.headers.get('cf-connecting-ip');
    if (from && env.ASKING && !(await env.ASKING.limit({ key: from })).success) return response(429, 'too_many_requests');
    let command: Command;
    try {
      if (route === 'notify' && !token && request.method === 'POST') {
        const body = await readBody(request);
        // A kind from a newer plugin is no mistake of the host's.
        if (body && typeof body === 'object' && 'kind' in body && typeof body.kind === 'string' && !(kinds as readonly string[]).includes(body.kind)) return response(200, 'ignored');
        command = { action: 'notify', event: eventSchema.parse(body) };
      } else if (route === 'devices' && !token && request.method === 'POST') {
        const device = deviceSchema.parse(await readBody(request));
        if (!mayPush(device.bundle_id, env)) return response(400, 'bundle_not_allowed');
        command = { action: 'register', device };
      } else if (route === 'devices' && token && request.method === 'DELETE') {
        command = { action: 'forget', token: tokenSchema.parse(token) };
      } else return response(405, 'method_not_allowed');
    } catch (error) {
      return response(error instanceof Error && error.message === 'body_too_large' ? 413 : 400, 'invalid_request');
    }
    try {
      const installHash = await sha256(installKey);
      const { status, result } = await env.INSTALLS.get(env.INSTALLS.idFromName(installHash)).handle(installHash, command);
      return response(status, result);
    } catch {
      return response(503, 'temporarily_unavailable');
    }
  },
} satisfies ExportedHandler<Env>;
