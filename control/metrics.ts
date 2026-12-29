import { controlState } from './database.ts';
import type { D1Statement } from './database.ts';
import { placementNames, record, str } from './manifest.ts';
import { telegram } from './worker.ts';
import type { Env } from './worker.ts';

const platforms = ['android', 'windows', 'linux', 'macos'];
const providers = ['aads', 'adivery', 'direct'];
const eventNames = new Set(['appOpen', 'adRequest', 'adLoaded', 'adImpression', 'adError', 'adNoFill', 'adClick', 'crash', 'vpnSession']);
const tehranDate = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'Asia/Tehran', year: 'numeric', month: '2-digit', day: '2-digit',
});
const tehranClock = new Intl.DateTimeFormat('en-GB', {
  timeZone: 'Asia/Tehran', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
});
let rateWindowStart = 0;
let rateWindowCount = 0;

export async function readLimited(request: Request, limit: number): Promise<unknown> {
  const declared = Number(request.headers.get('content-length') ?? 0);
  if (declared > limit) throw new Error('Request too large');
  if (!request.headers.get('content-type')?.toLowerCase().startsWith('application/json'))
    throw new Error('Unsupported content type');
  const reader = request.body?.getReader();
  if (!reader) throw new Error('Empty request');
  const bytes = new Uint8Array(limit);
  let length = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (length + value.length > limit) {
        await reader.cancel();
        throw new Error('Request too large');
      }
      bytes.set(value, length);
      length += value.length;
    }
  } finally { reader.releaseLock(); }
  return JSON.parse(new TextDecoder().decode(bytes.subarray(0, length)));
}

export async function digest(text: string) {
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)));
  return Array.from(hash, b => b.toString(16).padStart(2, '0')).join('');
}

function limited(maximum: number) {
  const now = Date.now();
  if (now - rateWindowStart >= 60_000) { rateWindowStart = now; rateWindowCount = 0; }
  return ++rateWindowCount <= maximum;
}

function localDay(date = new Date()) {
  const parts = Object.fromEntries(tehranDate.formatToParts(date).map(part => [part.type, part.value]));
  return `${parts.year}-${parts.month}-${parts.day}`;
}
function previousDay(day: string, count: number) {
  const [year, month, date] = day.split('-').map(Number);
  return new Date(Date.UTC(year, month - 1, date - count)).toISOString().slice(0, 10);
}
function validVersion(value: unknown): value is string {
  return typeof value === 'string' && /^\d{1,6}(\.\d{1,6}){2}([+-][A-Za-z0-9.-]{1,14})?$/.test(value);
}
function validInstallId(value: unknown): value is string {
  return typeof value === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}
function response(status: number) { return new Response(null, { status, headers: { 'cache-control': 'no-store' } }); }

function androidDevice(raw: unknown) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const {manufacturer, model, release, sdk} = record(raw);
  const label = (v: unknown, max: number): v is string =>
    typeof v === 'string' && v.length <= max && /^[\p{L}\p{N} ._()+-]+$/u.test(v) && !!v.trim();
  if (!label(manufacturer, 32) || !label(model, 64) || !label(release, 16) ||
      typeof sdk !== 'number' || boundedInteger(sdk, 1, 200) === null) return null;
  return {manufacturer: manufacturer.trim(), model: model.trim(), release: release.trim(), sdk};
}

export async function registerPresence(request: Request, env: Env) {
  if (request.headers.has('origin') || request.headers.has('sec-fetch-site')) return response(403);
  if (!limited(300)) return response(429);
  try {
    const body = await readLimited(request, 1024);
    if (!body || typeof body !== 'object' || Array.isArray(body)) return response(400);
    const data = record(body);
    const { installId, platform, version, policyAccepted } = data;
    if (policyAccepted !== true || !validInstallId(installId) ||
        typeof platform !== 'string' || !platforms.includes(platform) || !validVersion(version))
      return response(400);
    const device = platform === 'android' && data.consent === true ? androidDevice(data.device) : null;
    const now = new Date();
    const stamp = now.toISOString();
    const cutoff = new Date(now.getTime() - 3 * 86400_000).toISOString();
    const presence = env.DB.prepare(`INSERT INTO installations (install_id, first_seen, last_seen, registered_day, platform, version)
      VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(install_id) DO UPDATE SET
      last_seen = excluded.last_seen, platform = excluded.platform, version = excluded.version
      WHERE installations.last_seen <= ? OR installations.version <> excluded.version`)
      .bind(installId, stamp, stamp, localDay(now), platform, version, cutoff);
    if (device && (await controlState(env)).manifest.monitoring.enabled) {
      await env.DB.batch([presence, env.DB.prepare(`INSERT INTO android_devices
        (install_id, manufacturer, model, android_release, sdk) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(install_id) DO UPDATE SET manufacturer=excluded.manufacturer,
          model=excluded.model, android_release=excluded.android_release, sdk=excluded.sdk`)
        .bind(installId, device.manufacturer, device.model, device.release, device.sdk)]);
    } else {
      await presence.run();
    }
    return response(204);
  } catch (error) {
    if (error instanceof SyntaxError || error instanceof TypeError ||
        (error instanceof Error && ['Request too large', 'Unsupported content type', 'Empty request'].includes(error.message)))
      return response(400);
    console.error('Installation registration failed');
    return response(503);
  }
}

export async function registerNoticeViews(request: Request, env: Env) {
  if (request.headers.has('origin') || request.headers.has('sec-fetch-site')) return response(403);
  if (!limited(300)) return response(429);
  let payload: Record<string, unknown>;
  try { payload = record(await readLimited(request, 4096)); }
  catch { return response(400); }
  const { installId, views } = payload;
  if (!validInstallId(installId) || !Array.isArray(views) || views.length < 1 || views.length > 32)
    return response(400);
  const registered = await env.DB.prepare('SELECT 1 FROM installations WHERE install_id=?').bind(installId).first();
  if (!registered) return response(409);
  const now = new Date().toISOString();
  const writes: D1Statement[] = [];
  for (const raw of views) {
    if (!raw || typeof raw !== 'object') continue;
    const { id, channel } = raw as Record<string, unknown>;
    if (typeof id !== 'string' || id.length < 1 || id.length > 80 ||
        typeof channel !== 'string' || !['popup', 'notification', 'opened'].includes(channel)) continue;
    writes.push(env.DB.prepare(`INSERT OR IGNORE INTO notice_views (notice_id,install_id,channel,seen_at)
      SELECT ?,?,?,? WHERE EXISTS (SELECT 1 FROM announcements WHERE id=?)`).bind(id,installId,channel,now,id));
  }
  if (writes.length) await env.DB.batch(writes);
  return response(204);
}

export async function noticeReach(env: Env, id: string) {
  const stats = await env.DB.prepare(`SELECT
    COUNT(DISTINCT CASE WHEN channel IN ('popup','opened') THEN install_id END) AS seen,
    COUNT(CASE WHEN channel='popup' THEN 1 END) AS popups,
    COUNT(CASE WHEN channel='notification' THEN 1 END) AS posted,
    COUNT(CASE WHEN channel='opened' THEN 1 END) AS opened
    FROM notice_views WHERE notice_id=?`).bind(id).first<{
      seen: number; popups: number; posted: number; opened: number;
    }>();
  return stats ?? {seen: 0, popups: 0, posted: 0, opened: 0};
}

export type ChartKind = 'total' | 'new' | 'users' | 'sessions' | 'traffic';

export async function growthSeries(env: Env, days: number, kind: ChartKind = 'total') {
  const today = localDay();
  const first = previousDay(today, days - 1);
  const dates = Array.from({length: days}, (_, i) => previousDay(today, days - 1 - i));
  if (kind === 'total' || kind === 'new') {
    const [base, rows] = await Promise.all([
      env.DB.prepare('SELECT COUNT(*) AS count FROM installations WHERE registered_day < ?')
        .bind(first).first<{count: number}>(),
      env.DB.prepare(`SELECT registered_day AS day, COUNT(*) AS count FROM installations
        WHERE registered_day BETWEEN ? AND ? GROUP BY registered_day`).bind(first, today).all<{day: string; count: number}>(),
    ]);
    const daily = new Map(rows.results.map(item => [item.day, item.count]));
    let total = base?.count ?? 0;
    const added = dates.reduce((sum, day) => sum + (daily.get(day) ?? 0), 0);
    const points = dates.map(day => {
      const count = daily.get(day) ?? 0;
      total += count;
      return kind === 'total' ? total : count;
    });
    return {first, today, points, added, total};
  }
  const expression = kind === 'users' ? 'COUNT(DISTINCT install_id)' :
    kind === 'sessions' ? 'COUNT(*)' : 'SUM(upload_bytes + download_bytes) / 1048576.0';
  const rows = await env.DB.prepare(`SELECT local_day AS day, ${expression} AS count FROM vpn_sessions
    WHERE local_day BETWEEN ? AND ? GROUP BY local_day`).bind(first, today).all<{day: string; count: number}>();
  const daily = new Map(rows.results.map(item => [item.day, item.count]));
  return {first, today, points: dates.map(day => daily.get(day) ?? 0), added: 0, total: 0};
}

function boundedInteger(value: unknown, min: number, max: number): number | null {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= min && value <= max ? value : null;
}

function sanitizedCrash(event: Record<string, unknown>) {
  const errorType = typeof event.type === 'string' ? event.type.slice(0, 50).replace(/[^a-zA-Z0-9_]/g, '') : '';
  const stack = typeof event.stack === 'string' ? event.stack.slice(0, 1800).split('\n').slice(0, 8)
    .filter(line => /^#\d+ [\w.<>]+ \(package:ubique\/[\w/.]+\.dart:\d+:\d+\)$/.test(line)).join('\n') : '';
  return errorType && stack ? { errorType, stack } : null;
}

const routeFields = [
  'probes', 'replies', 'totalDelayMs', 'maxDelayMs', 'realtime', 'failures', 'secondarySuccess', 'slow',
  'downloadDrop', 'protectedRounds', 'betterRoute', 'failover', 'userSkip', 'routeErrors', 'unreachable', 'networkChanges',
  'autoConnected', 'autoFailed', 'manualConnected', 'manualFailed', 'noCandidate', 'internetUnconfirmed',
  'profileFailure', 'coreFailure', 'liveSwitched', 'liveSwitchFailed', 'requestedSwitched', 'requestedSwitchFailed',
] as const;

type RouteCounts = Record<typeof routeFields[number], number>;

function unpackRoute(row: unknown, compact: boolean) {
  if (!Array.isArray(row) || !row.length || row.some(n => !Number.isSafeInteger(n) || n < 0) || row[0] >= 48)
    return null;
  if (!compact) {
    if (row.length !== 17 || row.some(n => n > 99999999)) return null;
    return [...row.slice(1), ...Array(routeFields.length - 16).fill(0)];
  }
  const mask = row[1];
  if (!mask || mask >= 2 ** routeFields.length) return null;
  const counts: number[] = [];
  let pos = 2;
  for (let index = 0; index < routeFields.length; index++) {
    if (!(mask & (1 << index))) {
      counts.push(0);
      continue;
    }
    const value = row[pos++];
    if (!value || value > (index < 16 ? 99999999 : 65535)) return null;
    counts.push(value);
  }
  return pos === row.length ? counts : null;
}

async function storeRouteDay(env: Env, raw: unknown, installId: string, platform: string, version: string) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return response(400);
  const {day, rows, v = 1} = record(raw);
  const today = localDay();
  if ((v !== 1 && v !== 2) || typeof day !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(day) || day >= today ||
      day < previousDay(today, 7) || previousDay(day, 0) !== day ||
      !Array.isArray(rows) || !rows.length || rows.length > 48) return response(400);
  const slots = new Set<number>();
  const totals = Object.fromEntries(routeFields.map(field => [field, 0])) as RouteCounts;
  for (const row of rows) {
    const values = unpackRoute(row, v === 2);
    if (!values || slots.has(row[0])) return response(400);
    slots.add(row[0]);
    routeFields.forEach((field, i) => {
      totals[field] = field === 'maxDelayMs' ? Math.max(totals[field], values[i]) : totals[field] + values[i];
    });
  }
  const key = await digest('route-v1:' + day + ':' + installId);
  const saved = await env.DB.prepare(`INSERT INTO route_reports (local_day, report_key, platform, version, totals, slots)
    SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM installations WHERE install_id = ?)
    ON CONFLICT(local_day, report_key) DO UPDATE SET totals=excluded.totals, slots=excluded.slots`)
    .bind(day, key, platform, version, JSON.stringify(totals), JSON.stringify({v, rows}), installId).run();
  return response(saved.meta.changes ? 204 : 409);
}

export async function routeStats(env: Env, days: 1 | 7, offset: number) {
  const today = localDay();
  const sums = routeFields.map(field =>
    `${field === 'maxDelayMs' ? 'MAX' : 'SUM'}(json_extract(totals, '$.${field}')) AS ${field}`).join(', ');
  const result = await env.DB.prepare(`SELECT version, platform, COUNT(*) AS reports, ${sums}
    FROM route_reports WHERE local_day BETWEEN ? AND ?
    GROUP BY version, platform ORDER BY MAX(local_day) DESC, reports DESC, version DESC, platform
    LIMIT 2 OFFSET ?`).bind(previousDay(today, days), previousDay(today, 1), offset)
    .all<RouteCounts & { version: string; platform: string; reports: number }>();
  return {data: result.results[0], more: result.results.length > 1};
}

export async function metrics(request: Request, env: Env, feedback: boolean, registration = false) {
  try {
    if (request.headers.has('origin') || request.headers.has('sec-fetch-site')) return response(403);
    if (!limited(feedback ? 80 : 300)) return response(429);
    const data = record(await readLimited(request, feedback ? 4096 : 12288));
    const { platform, version } = data;
    if (typeof platform !== 'string' || !platforms.includes(platform) ||
        !validVersion(version)) throw new Error('Invalid client metadata');
    if (feedback) {
      const state = await controlState(env);
      if (!state.manifest.feedback.enabled) return response(403);
      const message = str(data.message, 500, 3).trim();
      if (message.length < 3 || /(?:\b[a-z][a-z0-9+.-]*:\/\/|\b[\w.+-]+@[\w.-]+\.\w{2,}|\b\d{1,3}(?:\.\d{1,3}){3}\b|\b[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}\b|[A-Za-z0-9+/=_-]{30,})/i.test(message))
        throw new Error('Feedback contains private data or is too short');
      const id = (await digest(`${platform}:${version}:${message}`)).slice(0, 24);
      await env.DB.prepare(`INSERT OR IGNORE INTO feedback
        (id, message, platform, version, created_at, read_at) VALUES (?, ?, ?, ?, ?, NULL)`)
        .bind(id, message, platform, version, new Date().toISOString()).run();
      return response(204);
    }
    if (data.consent !== true || !validInstallId(data.installId)) return response(403);
    const manifest = registration ? null : (await controlState(env)).manifest;
    if (manifest && !manifest.monitoring.enabled) return response(403);
    if (!registration && data.routeDay !== undefined) {
      return await storeRouteDay(env, data.routeDay, data.installId, platform, version);
    }
    const batchId = data.batch;
    if (typeof batchId !== 'string' || !/^[0-9a-f]{32}$/.test(batchId) ||
        !Array.isArray(data.events) || data.events.length < 1 || data.events.length > 50)
      throw new Error('Invalid event batch');

    const now = new Date();
    const stamp = now.toISOString();
    const day = localDay(now);
    const claim = crypto.randomUUID();
    const gate = [batchId, claim] as const;
    const batch: D1Statement[] = [
      env.DB.prepare('INSERT OR IGNORE INTO event_batches (batch_id, claim_token, install_id, received_at) VALUES (?, ?, ?, ?)')
        .bind(batchId, claim, data.installId, now.getTime()),
      env.DB.prepare(`INSERT INTO analytics_counters (name, value)
        SELECT 'registered', 1 WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
          AND NOT EXISTS (SELECT 1 FROM installations WHERE install_id = ?)
        ON CONFLICT(name) DO UPDATE SET value = analytics_counters.value + excluded.value`)
        .bind(...gate, data.installId),
      env.DB.prepare(`INSERT INTO installation_distribution (dimension, value, count)
        SELECT 'platform', platform, -1 FROM installations WHERE install_id = ? AND platform <> ?
          AND EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
        ON CONFLICT(dimension, value) DO UPDATE SET count = installation_distribution.count + excluded.count`)
        .bind(data.installId, platform, ...gate),
      env.DB.prepare(`INSERT INTO installation_distribution (dimension, value, count)
        SELECT 'version', version, -1 FROM installations WHERE install_id = ? AND version <> ?
          AND EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
        ON CONFLICT(dimension, value) DO UPDATE SET count = installation_distribution.count + excluded.count`)
        .bind(data.installId, version, ...gate),
      env.DB.prepare(`INSERT INTO installation_distribution (dimension, value, count)
        SELECT 'platform', ?, 1 WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
          AND NOT EXISTS (SELECT 1 FROM installations WHERE install_id = ? AND platform = ?)
        ON CONFLICT(dimension, value) DO UPDATE SET count = installation_distribution.count + excluded.count`)
        .bind(platform, ...gate, data.installId, platform),
      env.DB.prepare(`INSERT INTO installation_distribution (dimension, value, count)
        SELECT 'version', ?, 1 WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
          AND NOT EXISTS (SELECT 1 FROM installations WHERE install_id = ? AND version = ?)
        ON CONFLICT(dimension, value) DO UPDATE SET count = installation_distribution.count + excluded.count`)
        .bind(version, ...gate, data.installId, version),
      env.DB.prepare(`INSERT INTO installations (install_id, first_seen, last_seen, registered_day, platform, version)
        SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
        ON CONFLICT(install_id) DO UPDATE SET last_seen = excluded.last_seen,
          platform = excluded.platform, version = excluded.version`)
        .bind(data.installId, stamp, stamp, day, platform, version, ...gate),
      env.DB.prepare(`INSERT INTO installation_activity (install_id, last_active_day)
        SELECT ?, ? WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
        ON CONFLICT(install_id) DO UPDATE SET last_active_day = MAX(installation_activity.last_active_day, excluded.last_active_day)`)
        .bind(data.installId, day, ...gate),
      env.DB.prepare(`INSERT INTO daily_activity_counts (local_day, count)
        SELECT ?, 1 WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
          AND NOT EXISTS (SELECT 1 FROM daily_activity WHERE install_id = ? AND local_day = ?)
        ON CONFLICT(local_day) DO UPDATE SET count = daily_activity_counts.count + excluded.count`)
        .bind(day, ...gate, data.installId, day),
      env.DB.prepare(`INSERT OR IGNORE INTO daily_activity (install_id, local_day, platform, version, created_at)
        SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)`)
        .bind(data.installId, day, platform, version, stamp, ...gate),
    ];
    const counts = new Map<string, number>();
    const crashRows = new Map<string, { id: string; errorType: string; stack: string }>();
    for (const raw of registration ? [] : data.events) {
      const event = record(raw);
      const name = str(event.name, 24);
      if (!eventNames.has(name)) continue;
      if (name === 'appOpen') continue;
      if (name === 'vpnSession') {
        const duration = boundedInteger(event.durationSeconds, 1, 31 * 86400);
        const up = boundedInteger(event.uploadBytes, 0, 2 ** 50);
        const down = boundedInteger(event.downloadBytes, 0, 2 ** 50);
        const delay = boundedInteger(event.delayMs, 1, 30000);
        if (!validInstallId(event.id) || duration === null || up === null || down === null) continue;
        const endedAt = boundedInteger(event.endedAt, now.getTime() - 30 * 86400_000, now.getTime());
        const sessionDay = endedAt === null ? day : localDay(new Date(endedAt));
        batch.push(env.DB.prepare(`INSERT OR IGNORE INTO vpn_sessions
          (session_id, install_id, local_day, duration_seconds, upload_bytes, download_bytes, delay_ms)
          SELECT ?, ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)`)
          .bind(event.id, data.installId, sessionDay, duration, up, down, delay, ...gate));
        continue;
      }
      if (name === 'crash') {
        if (!manifest?.crashReports.enabled) continue;
        const crash = sanitizedCrash(event);
        if (!crash) continue;
        const id = (await digest(`${platform}:${version}:${crash.errorType}:${crash.stack}`)).slice(0, 24);
        crashRows.set(id, { id, ...crash });
        continue;
      }
      const placement = str(event.placement, 40);
      const provider = str(event.provider, 16);
      if (!placementNames.includes(placement as typeof placementNames[number]) || !providers.includes(provider)) continue;
      const key = `${placement}:${provider}:${name}`;
      counts.set(key, (counts.get(key) ?? 0) + 1);
    }
    for (const [key, count] of counts) {
      const [placement, provider, name] = key.split(':');
      batch.push(env.DB.prepare(`INSERT INTO ad_metrics (local_day, placement, provider, event_name, count)
        SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
        ON CONFLICT(local_day, placement, provider, event_name)
        DO UPDATE SET count = ad_metrics.count + excluded.count`)
        .bind(day, placement, provider, name, count, ...gate));
    }
    const crashStart = batch.length;
    for (const crash of crashRows.values()) {
      batch.push(env.DB.prepare(`INSERT INTO crashes (id, error_type, stack, platform, version, first_seen, last_seen, occurrences)
        SELECT ?, ?, ?, ?, ?, ?, ?, 1 WHERE EXISTS
        (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)
        ON CONFLICT(id) DO UPDATE SET last_seen = excluded.last_seen,
          occurrences = crashes.occurrences + 1`)
        .bind(crash.id, crash.errorType, crash.stack, platform, version, stamp, stamp, ...gate));
      batch.push(env.DB.prepare(`INSERT OR IGNORE INTO crash_alerts (crash_id, sent_at)
        SELECT ?, ? WHERE EXISTS (SELECT 1 FROM event_batches WHERE batch_id = ? AND claim_token = ?)`)
        .bind(crash.id, stamp, ...gate));
    }
    const results = await env.DB.batch(batch);
    if (results[0]?.meta.changes !== 1) return response(204);
    let resultIndex = crashStart;
    for (const crash of crashRows.values()) {
      const alert = results[resultIndex + 1];
      if (alert?.meta.changes === 1 && env.TELEGRAM_CRASH_CHAT_ID) {
        await telegram(env, 'sendMessage', {
          chat_id: env.TELEGRAM_CRASH_CHAT_ID,
          text: `Ubique Crash\n${version} · ${platform}\n${crash.errorType}\n${crash.stack}`,
        }).catch(() => console.error('Crash alert delivery failed'));
      }
      resultIndex += 2;
    }
    return response(204);
  } catch (error) {
    if (error instanceof Error && ['Invalid client metadata', 'Invalid event batch', 'Feedback contains private data or is too short', 'Request too large', 'Unsupported content type'].includes(error.message))
      return response(400);
    console.error(`Control event processing failed (${error instanceof Error ? error.name : 'unknown'})`);
    return response(503);
  }
}

export async function userStats(env: Env, period: Period = 'today', versionPage = 0) {
  const today = localDay();
  const yesterday = previousDay(today, 1);
  const weekStart = previousDay(today, 6);
  const monthStart = previousDay(today, 29);
  const activeSince = previousDay(today, period === 'today' ? 0 : period === '7d' ? 6 : 29);
  const currentMinute = tehranClock.format(new Date());
  const midnight = (day: string) => new Date(Date.parse(`${day}T00:00:00+03:30`)).toISOString();
  const row = await env.DB.prepare(`SELECT
    (SELECT COUNT(*) FROM installations) AS total,
    (SELECT COUNT(*) FROM installations WHERE registered_day = ?) AS new_today,
    (SELECT COUNT(*) FROM installations WHERE registered_day = ?) AS new_yesterday,
    (SELECT COUNT(*) FROM installations WHERE registered_day = ? AND strftime('%H:%M', first_seen, '+3 hours', '+30 minutes') <= ?) AS new_yesterday_to_now,
    (SELECT COUNT(*) FROM installations WHERE last_seen >= ?) AS dau,
    (SELECT COUNT(*) FROM installations WHERE last_seen >= ?) AS wau,
    (SELECT COUNT(*) FROM installations WHERE last_seen >= ?) AS mau,
    (SELECT COUNT(*) FROM installations WHERE last_seen >= ?) AS active_in_period`)
    .bind(today, yesterday, yesterday, currentMinute, ...[today, weekStart, monthStart, activeSince].map(midnight)).first<{
      total: number; new_today: number; new_yesterday: number; new_yesterday_to_now: number; dau: number; wau: number; mau: number;
      active_in_period: number;
    }>();
  const [platformsResult, versionsResult, sessions, activity] = await Promise.all([
    env.DB.prepare(`SELECT platform, COUNT(*) AS count FROM installations
      GROUP BY platform ORDER BY count DESC`).all<{
      platform: string; count: number;
    }>(),
    env.DB.prepare(`SELECT version, COUNT(*) AS count FROM installations
      GROUP BY version ORDER BY count DESC, version LIMIT 11 OFFSET ?`).bind(versionPage * 10).all<{
      version: string; count: number;
    }>(),
    env.DB.prepare(`SELECT COUNT(DISTINCT install_id) AS users, COUNT(*) AS count,
      COALESCE(SUM(duration_seconds), 0) AS duration, COALESCE(SUM(upload_bytes), 0) AS up,
      COALESCE(SUM(download_bytes), 0) AS down, AVG(delay_ms) AS delay
      FROM vpn_sessions WHERE local_day BETWEEN ? AND ?`).bind(activeSince, today).first<{
        users: number; count: number; duration: number; up: number; down: number; delay: number | null;
      }>(),
    env.DB.prepare(`SELECT COUNT(DISTINCT install_id) AS users, COUNT(*) AS days FROM daily_activity
      WHERE local_day BETWEEN ? AND ?`).bind(activeSince, today).first<{users: number; days: number}>(),
  ]);
  const base = row?.new_yesterday_to_now ?? 0;
  return {
    today, yesterday, total: row?.total ?? 0, newToday: row?.new_today ?? 0,
    newYesterday: row?.new_yesterday ?? 0, newYesterdayToNow: base,
    dau: row?.dau ?? 0, wau: row?.wau ?? 0, mau: row?.mau ?? 0,
    growthPercent: base > 0 ? ((Number(row?.new_today ?? 0) - base) * 100 / base) : null,
    activeInPeriod: row?.active_in_period ?? 0, period, platforms: platformsResult.results, versions: versionsResult.results.slice(0, 10),
    moreVersions: versionsResult.results.length > 10, activityUsers: activity?.users ?? 0, activityDays: activity?.days ?? 0,
    sessionUsers: sessions?.users ?? 0, sessionCount: sessions?.count ?? 0,
    sessionSeconds: sessions?.duration ?? 0, uploadBytes: sessions?.up ?? 0,
    downloadBytes: sessions?.down ?? 0, averageDelayMs: sessions?.delay ?? null,
  };
}

export type Period = 'today' | '7d' | '30d';
export async function adStats(env: Env, period: Period = 'today') {
  const today = localDay();
  const since = previousDay(today, period === 'today' ? 0 : period === '7d' ? 6 : 29);
  const [metricRows, revenueRows] = await Promise.all([
    env.DB.prepare(`SELECT provider, placement, event_name, SUM(count) AS count FROM ad_metrics
      WHERE local_day >= ? AND local_day <= ? GROUP BY provider, placement, event_name`)
      .bind(since, today).all<{ provider: string; placement: string; event_name: string; count: number }>(),
    env.DB.prepare(`SELECT provider, currency, SUM(amount_minor) AS amount_minor FROM provider_revenue
      WHERE local_day >= ? AND local_day <= ? AND source = 'provider_api'
      GROUP BY provider, currency`).bind(since, today).all<{
        provider: string; currency: string; amount_minor: number;
      }>(),
  ]);
  return { since, today, metrics: metricRows.results, revenue: revenueRows.results };
}

export async function feedbackList(env: Env, offset = 0, search = '', limit = 8) {
  const term = search ? `%${search.slice(0, 64)}%` : '';
  const rows = await env.DB.prepare(`SELECT id, message, platform, version, created_at, read_at FROM feedback
    WHERE (? = '' OR message LIKE ? OR platform LIKE ? OR version LIKE ?)
    ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?`).bind(term, term, term, term, limit, Math.max(offset, 0)).all<{
      id: string; message: string; platform: string; version: string; created_at: string; read_at: string | null;
    }>();
  return rows.results;
}

export async function feedbackItem(env: Env, id: string) {
  return env.DB.prepare(`SELECT id, message, platform, version, created_at, read_at FROM feedback WHERE id = ?`)
    .bind(id).first<{
      id: string; message: string; platform: string; version: string; created_at: string; read_at: string | null;
    }>();
}

export async function crashList(env: Env, offset = 0, search = '', limit = 8) {
  const term = search ? `%${search.slice(0, 64)}%` : '';
  const rows = await env.DB.prepare(`SELECT id, error_type, stack, platform, version, first_seen, last_seen, occurrences, read_at
    FROM crashes WHERE (? = '' OR error_type LIKE ? OR stack LIKE ? OR platform LIKE ? OR version LIKE ?)
    ORDER BY last_seen DESC, id DESC LIMIT ? OFFSET ?`).bind(term, term, term, term, term, limit, Math.max(offset, 0)).all<{
      id: string; error_type: string; stack: string; platform: string; version: string;
      first_seen: string; last_seen: string; occurrences: number; read_at: string | null;
    }>();
  return rows.results;
}

export async function crashItem(env: Env, id: string) {
  return env.DB.prepare(`SELECT id, error_type, stack, platform, version, first_seen, last_seen, occurrences, read_at
    FROM crashes WHERE id = ?`).bind(id).first<{
    id: string; error_type: string; stack: string; platform: string; version: string;
    first_seen: string; last_seen: string; occurrences: number; read_at: string | null;
  }>();
}

export async function feedbackUnread(env: Env) {
  const row = await env.DB.prepare('SELECT COUNT(*) AS count FROM feedback WHERE read_at IS NULL')
    .first<{ count: number }>();
  return row?.count ?? 0;
}

export async function newCrashCount(env: Env) {
  const row = await env.DB.prepare('SELECT COUNT(*) AS count FROM crashes WHERE read_at IS NULL')
    .first<{ count: number }>();
  return row?.count ?? 0;
}

export async function setCrashRead(env: Env, id: string) {
  return env.DB.prepare('UPDATE crashes SET read_at = ? WHERE id = ?')
    .bind(new Date().toISOString(), id).run();
}

export async function setFeedbackRead(env: Env, id: string) {
  return env.DB.prepare('UPDATE feedback SET read_at = ? WHERE id = ?')
    .bind(new Date().toISOString(), id).run();
}

export async function deleteFeedback(env: Env, id: string) {
  return env.DB.prepare('DELETE FROM feedback WHERE id = ?').bind(id).run();
}

export async function pruneData(env: Env) {
  const cutoff = Date.now() - 30 * 86400_000;
  return env.DB.batch([
    env.DB.prepare('DELETE FROM event_batches WHERE received_at < ?').bind(cutoff),
    env.DB.prepare('DELETE FROM route_reports WHERE local_day < ?').bind(previousDay(localDay(), 7)),
    env.DB.prepare('DELETE FROM vpn_sessions WHERE local_day < ?').bind(previousDay(localDay(), 89)),
    env.DB.prepare('DELETE FROM notice_views WHERE seen_at < ? AND notice_id NOT IN (SELECT id FROM announcements)')
      .bind(new Date(Date.now() - 90 * 86400_000).toISOString()),
    env.DB.prepare(`DELETE FROM feedback WHERE created_at < ?`).bind(new Date(Date.now() - 90 * 86400_000).toISOString()),
    env.DB.prepare(`DELETE FROM crashes WHERE last_seen < ?`).bind(new Date(Date.now() - 90 * 86400_000).toISOString()),
    env.DB.prepare('DELETE FROM ad_metrics WHERE local_day < ?').bind(previousDay(localDay(), 179)),
    env.DB.prepare(`DELETE FROM provider_revenue WHERE local_day < ?`).bind(previousDay(localDay(), 179)),
    env.DB.prepare('DELETE FROM daily_activity WHERE local_day < ?').bind(previousDay(localDay(), 399)),
    env.DB.prepare('DELETE FROM daily_activity_counts WHERE local_day < ?').bind(previousDay(localDay(), 399)),
    env.DB.prepare(`DELETE FROM crash_alerts WHERE sent_at < ?`).bind(new Date(Date.now() - 90 * 86400_000).toISOString()),
    env.DB.prepare(`DELETE FROM telegram_updates WHERE processed_at < ?`).bind(Date.now() - 7 * 86400_000),
    env.DB.prepare(`DELETE FROM inline_actions WHERE expires_at < ?`).bind(Date.now()),
    env.DB.prepare(`DELETE FROM admin_states WHERE expires_at < ?`).bind(Date.now()),
  ]);
}

export async function installationList(env: Env, offset: number) {
  const rows = await env.DB.prepare(`SELECT i.install_id, i.first_seen, i.last_seen, i.platform, i.version,
    d.manufacturer, d.model, d.android_release, d.sdk FROM installations i
    LEFT JOIN android_devices d ON i.install_id = d.install_id AND i.platform = 'android'
    ORDER BY i.first_seen DESC, i.install_id DESC LIMIT 10 OFFSET ?`)
    .bind(offset).all<{ install_id: string; first_seen: string; last_seen: string; platform: string; version: string;
      manufacturer: string | null; model: string | null; android_release: string | null; sdk: number | null }>();
  return Promise.all(rows.results.map(async row => ({ ...row, install_id: (await digest(row.install_id)).slice(0, 10) })));
}
