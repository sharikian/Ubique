import { placementNames, publishedKey, record, str } from './manifest.ts';
import { telegram } from './worker.ts';
import type { Env, Publication } from './worker.ts';

export async function readLimited(request: Request, limit: number): Promise<unknown> {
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

const day = () => new Date().toISOString().slice(0, 10);
const events = ['session', 'adRequest', 'adLoaded', 'adImpression', 'adError', 'adClick', 'crash'];
const platforms = ['android', 'windows', 'linux', 'macos'];
const providerNames = ['aads', 'adivery', 'direct'];
const shards = 8;
const ttl = 7 * 86400;
const seen = new Map<string, number>();
const pending = new Map<number, Record<string, number>>();
const lastFlush = new Map<number, number>();
const flushing = new Set<number>();
let windowStart = 0;
let deliveries = 0;

export async function digest(text: string) {
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)));
  return Array.from(hash, b => b.toString(16).padStart(2, '0')).join('');
}

function once(id: string, seconds: number) {
  const now = Date.now();
  if ((seen.get(id) ?? 0) > now) return false;
  if (seen.size >= 300) {
    for (const [key, expires] of seen) if (expires < now) seen.delete(key);
    if (seen.size >= 300) return false;
  }
  seen.set(id, now + seconds * 1000);
  return true;
}

async function flush(env: Env, shard: number) {
  const now = Date.now();
  if (flushing.has(shard) || now - (lastFlush.get(shard) ?? 0) < 60_000) return;
  const counters = pending.get(shard);
  if (!counters) return;
  flushing.add(shard);
  pending.delete(shard);
  try {
    const key = `metric:${day()}:${shard}`;
    const total = await env.UBIQUE_KV.get<Record<string, number>>(key, 'json') ?? {};
    for (const [key, count] of Object.entries(counters)) total[key] = (total[key] ?? 0) + count;
    await env.UBIQUE_KV.put(key, JSON.stringify(total), { expirationTtl: ttl });
    lastFlush.set(shard, now);
  } catch {
    const next = pending.get(shard) ?? {};
    for (const [key, count] of Object.entries(counters)) next[key] = (next[key] ?? 0) + count;
    pending.set(shard, next);
  } finally { flushing.delete(shard); }
}

let policy: Publication | null;
let policyExpires = 0;

export async function metrics(
  request: Request, env: Env, ctx: { waitUntil(task: Promise<unknown>): void }, feedback: boolean,
) {
  try {
    if (request.headers.has('origin') || request.headers.get('sec-fetch-site')) return new Response(null, { status: 403 });
    const data = record(await readLimited(request, 12288));
    const platform = str(data.platform, 10);
    const version = str(data.version, 30, 1);
    if (!platforms.includes(platform) || !/^\d{1,6}(\.\d{1,6}){2}([+-][A-Za-z0-9.]{1,14})?$/.test(version)) throw new Error();
    const now = Date.now();
    if (now - windowStart >= 60_000) { windowStart = now; deliveries = 0; }
    if (++deliveries > 150) return new Response(null, { status: 429 });
    if (now >= policyExpires) {
      policy = await env.UBIQUE_KV.get<Publication>(publishedKey, 'json');
      policyExpires = now + 60_000;
    }
    if (feedback) {
      if (!policy?.manifest.feedback.enabled) return new Response(null, { status: 403 });
      const message = str(data.message, 500, 3).trim();
      if (message.length < 3 || /(?:\b[a-z][a-z0-9+.-]*:\/\/|\b[\w.+-]+@[\w.-]+\.\w{2,}|\b\d{1,3}(?:\.\d{1,3}){3}\b|\b[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}\b|[A-Za-z0-9+/=_-]{30,})/i.test(message)) throw new Error();
      const id = (await digest(message)).slice(0, 16);
      if (!once(`feedback:${id}`, 3600)) return new Response(null, { status: 204 });
      const key = `feedback:${id}`;
      if (!await env.UBIQUE_KV.get(key, 'json')) {
        await env.UBIQUE_KV.put(key, JSON.stringify({ platform, version, message }), { expirationTtl: ttl });
      }
      return new Response(null, { status: 204 });
    }
    if (!policy?.manifest.monitoring.enabled || data.consent !== true) return new Response(null, { status: 403 });
    const id = str(data.batch, 32, 32);
    if (!/^[0-9a-f]{32}$/.test(id) || !Array.isArray(data.events) || data.events.length > 20) throw new Error();
    if (!once(id, 600)) return new Response(null, { status: 204 });
    const shard = parseInt(id.slice(0, 2), 16) % shards;
    const counters = pending.get(shard) ?? {};
    for (const event of data.events) {
      const e = record(event);
      if (!events.includes(String(e.name))) continue;
      let key = String(e.name);
      if (key === 'session') key += `:${platform}:${version}`;
      if (key.startsWith('ad')) {
        if (!placementNames.some(p => p === e.placement) || !providerNames.some(p => p === e.provider)) continue;
        key += `:${e.placement}:${e.provider}`;
      }
      if (Object.hasOwn(counters, key) || Object.keys(counters).length < 160) counters[key] = (counters[key] ?? 0) + 1;
      if (e.name === 'crash') ctx.waitUntil(crash(env, platform, version, e).catch(() => undefined));
    }
    pending.set(shard, counters);
    ctx.waitUntil(flush(env, shard));
    return new Response(null, { status: 204 });
  } catch {
    return new Response(null, { status: 400 });
  }
}

async function crash(env: Env, platform: string, version: string, e: Record<string, unknown>) {
  const type = str(e.type, 50).replace(/[^a-zA-Z0-9_]/g, '');
  const stack = str(e.stack, 1800).split('\n').slice(0, 8)
    .filter(line => /^#\d+ [\w.<>]+ \(package:ubique\/[\w/.]+\.dart:\d+:\d+\)$/.test(line)).join('\n');
  if (!type || !stack) return;
  const id = (await digest(`${platform}:${version}:${type}:${stack}`)).slice(0, 24);
  if (!once(`crash:${id}`, 86400)) return;
  const key = `crash:${id}`;
  if (await env.UBIQUE_KV.get(key, 'json')) return;
  await env.UBIQUE_KV.put(key, JSON.stringify({ platform, version, type, stack }), { expirationTtl: ttl });
  if (env.TELEGRAM_CRASH_CHAT_ID) {
    await telegram(env, 'sendMessage', { chat_id: env.TELEGRAM_CRASH_CHAT_ID, text: `Ubique Crash\n${version} · ${platform}\n${type}\n${stack}` });
  }
}

export async function totals(env: Env) {
  const values = await Promise.all(Array.from({ length: shards }, (_, i) =>
    env.UBIQUE_KV.get<Record<string, number>>(`metric:${day()}:${i}`, 'json')));
  const result: Record<string, number> = {};
  for (const value of values) for (const [name, count] of Object.entries(value ?? {})) {
    result[name] = (result[name] ?? 0) + count;
  }
  return result;
}
