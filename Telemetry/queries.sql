-- Ready-to-run SQL queries for the Cloudflare D1 Console or:
--   npx wrangler d1 execute hermie-telemetry --remote --command "..."

-- 1. Daily Active Opted-In Devices (last 14 days) by platform
SELECT substr(hour_utc, 1, 10) AS day, platform, COUNT(DISTINCT client_id) AS devices
FROM events
WHERE event = 'app_open' AND hour_utc >= strftime('%Y-%m-%dT00:00:00Z', 'now', '-14 days')
GROUP BY day, platform
ORDER BY day DESC, platform;

-- 2. Weekly Active Opted-In Devices (last 7 days)
SELECT platform, COUNT(DISTINCT client_id) AS wau
FROM events
WHERE event = 'app_open' AND hour_utc >= strftime('%Y-%m-%dT00:00:00Z', 'now', '-7 days')
GROUP BY platform;

-- 3. Setup funnel by method, outcome, and gateway version bucket (last 30 days)
SELECT platform, prop_a AS method, prop_b AS outcome, prop_c AS gateway_version, COUNT(*) AS count
FROM events
WHERE event = 'setup_completed' AND hour_utc >= strftime('%Y-%m-%dT00:00:00Z', 'now', '-30 days')
GROUP BY platform, method, outcome, gateway_version
ORDER BY count DESC;

-- 4. Feature usage (last 30 days)
SELECT event, prop_a, prop_b, COUNT(*) AS total, COUNT(DISTINCT client_id) AS unique_devices
FROM events
WHERE event NOT IN ('app_open', 'ws_disconnect', 'turn_outcome', 'setup_completed')
  AND hour_utc >= strftime('%Y-%m-%dT00:00:00Z', 'now', '-30 days')
GROUP BY event, prop_a, prop_b
ORDER BY total DESC;

-- 5. Agent turn outcomes & WebSocket disconnects (last 14 days)
SELECT event, platform, prop_a AS detail, COUNT(*) AS count
FROM events
WHERE event IN ('turn_outcome', 'ws_disconnect')
  AND hour_utc >= strftime('%Y-%m-%dT00:00:00Z', 'now', '-14 days')
GROUP BY event, platform, detail
ORDER BY event, count DESC;
