import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';

export default defineConfig({
  plugins: [cloudflareTest({
    wrangler: { configPath: './wrangler.jsonc' },
    miniflare: { bindings: { APNS_BUNDLE_IDS: 'app.example.one, app.example.two', APNS_KEY_ID: 'KEY', APNS_TEAM_ID: 'TEAM', APNS_PRIVATE_KEY: '' } },
  })],
  test: { include: ['test/**/*.test.ts'] },
});
