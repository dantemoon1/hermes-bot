// Stands in for Apple, to try the relay on one machine with no account of Apple's or Cloudflare's.
//
//   node scripts/pretend-apple.mjs            (port 9185, or PORT)
//   npx wrangler dev --port 9184              in another terminal
//
// It makes a key of its own and writes what the relay needs to .dev.vars, checks each push as
// Apple would, and prints it. With SIMULATOR=<id of a booted simulator> it also hands it to that
// simulator, as a push for the app BUNDLE_ID names. A device token starting "dead" is answered as one that is no longer good.
import { createServer } from 'node:http';
import { execFile } from 'node:child_process';
import { generateKeyPairSync, verify } from 'node:crypto';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const port = Number(process.env.PORT ?? 9185);
const simulator = process.env.SIMULATOR;
const bundle = process.env.BUNDLE_ID ?? 'app.example.one';
const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });

writeFileSync(new URL('../.dev.vars', import.meta.url), [
  `APNS_ORIGIN=http://127.0.0.1:${port}`, 'APNS_KEY_ID=PRETENDKEY', 'APNS_TEAM_ID=PRETENDTEAM', `APNS_BUNDLE_IDS=${bundle}`,
  `APNS_PRIVATE_KEY="${privateKey.export({ type: 'pkcs8', format: 'pem' }).replaceAll('\n', '\\n')}"`, '',
].join('\n'), { mode: 0o600 });

/** What Apple would say is wrong with a request, or nothing. */
function refusal(request, body) {
  const token = /^\/3\/device\/([0-9a-f]+)$/.exec(request.url)?.[1];
  if (request.method !== 'POST' || !token) return [400, 'BadDeviceToken'];
  const [head, claims, signature] = (request.headers.authorization ?? '').replace(/^bearer /, '').split('.');
  const good = signature && verify('sha256', Buffer.from(`${head}.${claims}`), { key: publicKey, dsaEncoding: 'ieee-p1363' }, Buffer.from(signature, 'base64url'));
  if (!good) return [403, 'InvalidProviderToken'];
  if (Math.abs(JSON.parse(Buffer.from(claims, 'base64url')).iat - Date.now() / 1000) > 3600) return [403, 'ExpiredProviderToken'];
  const activity = request.headers['apns-push-type'] === 'liveactivity';
  if (request.headers['apns-topic'] !== (activity ? bundle + '.push-type.liveactivity' : bundle)) return [400, 'DeviceTokenNotForTopic'];
  if (Buffer.byteLength(body) > 4096) return [413, 'PayloadTooLarge'];
  if (token.startsWith('dead')) return [410, 'Unregistered'];
}

createServer(async (request, response) => {
  let body = '';
  for await (const chunk of request) body += chunk;
  const refused = refusal(request, body);
  console.log(refused ? `refused: ${refused.join(' ')}` : `pushed: ${body}`);
  if (refused) {
    response.writeHead(refused[0], { 'content-type': 'application/json' }).end(JSON.stringify({ reason: refused[1] }));
    return;
  }
  response.writeHead(200).end();
  if (simulator && request.headers['apns-push-type'] === 'alert') {
    const file = join(mkdtempSync(join(tmpdir(), 'push-')), 'push.json');
    writeFileSync(file, body);
    execFile('xcrun', ['simctl', 'push', simulator, bundle, file], (error, out, err) => console.log((error ? err : out).trim()));
  }
}).listen(port, '127.0.0.1', () => console.log(`pretending to be Apple at http://127.0.0.1:${port}`));
