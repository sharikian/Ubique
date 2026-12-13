import { cachedEnvelope, controlState } from './database.ts';
import type { D1Database } from './database.ts';
import type { Envelope } from './manifest.ts';
import { metrics, pruneData, readLimited, digest, registerPresence, registerNoticeViews, userStats } from './metrics.ts';
import { bot } from './bot.ts';

export interface KV {
  get<T>(key: string, type: 'json'): Promise<T | null>;
  put(key: string, value: string, options?: { expirationTtl: number }): Promise<void>;
  list(options: { prefix: string; limit: number }): Promise<{ keys: { name: string }[] }>;
}
export type Env = {
  DB: D1Database;
  UBIQUE_KV: KV;
  ASSETS?: { fetch(request: Request): Promise<Response> };
  TELEGRAM_BOT_TOKEN: string;
  TELEGRAM_ADMIN_IDS: string;
  TELEGRAM_CRASH_CHAT_ID: string;
  TELEGRAM_WEBHOOK_SECRET: string;
  GITHUB_REPOSITORY: string;
  GITHUB_DEPLOY_TOKEN: string;
  MANIFEST_SIGNING_PRIVATE_KEY: string;
  MANIFEST_SIGNING_PUBLIC_KEY: string;
  MANIFEST_ENCRYPTION_KEY: string;
  ADIVERY_APP_ID: string;
  ADIVERY_BANNER_PLACEMENT_ID: string;
  ADIVERY_INTERSTITIAL_PLACEMENT_ID: string;
  ADS_INTERSTITIAL_COOLDOWN_SECONDS: string;
  ADS_MAX_INTERSTITIAL_DAILY: string;
  AADS_PUBLISHER_STATS_URL?: string;
  AADS_PUBLISHER_AUTH?: string;
  AADS_ANDROID_BANNER_ID?: string;
  AADS_ANDROID_BANNER_URL?: string;
  AADS_DESKTOP_SIDEBAR_ID?: string;
  AADS_DESKTOP_SIDEBAR_URL?: string;
  AADS_DESKTOP_DASHBOARD_ID?: string;
  AADS_DESKTOP_DASHBOARD_URL?: string;
};

export class TelegramApiError extends Error {
  readonly status: number;
  readonly description: string;

  constructor(status: number, description: string) {
    super(`Telegram request failed (${status})`);
    this.status = status;
    this.description = description;
  }
}

export async function telegram(env: Env, method: string, body: unknown) {
  const form = body instanceof FormData;
  const response = await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/${method}`, {
    method: 'POST', headers: form ? undefined : { 'content-type': 'application/json' },
    body: form ? body : JSON.stringify(body), signal: AbortSignal.timeout(8000),
  });
  const result = await response.json() as { ok: boolean; description?: string; result?: unknown };
  if ((!response.ok || !result.ok) && !result.description?.includes('message is not modified'))
    throw new TelegramApiError(response.status, result.description ?? '');
  return result.result;
}

export function github(env: Env, path: string, method = 'GET', body?: unknown) {
  if (!/^[\w.-]+\/[\w.-]+$/.test(env.GITHUB_REPOSITORY)) throw new Error('Invalid repository');
  return fetch(`https://api.github.com/repos/${env.GITHUB_REPOSITORY}${path}`, {
    method, headers: {
      authorization: `Bearer ${env.GITHUB_DEPLOY_TOKEN}`, accept: 'application/vnd.github+json',
      'content-type': 'application/json', 'user-agent': 'Ubique-Control',
      'x-github-api-version': '2022-11-28',
    },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(8000),
  });
}

async function matches(a: string, b: string) {
  if (!b || a.length > 256) return false;
  const encoder = new TextEncoder();
  const [x, y] = await Promise.all([a, b].map(value =>
    crypto.subtle.digest('SHA-256', encoder.encode(value))));
  const left = new Uint8Array(x);
  const right = new Uint8Array(y);
  return left.reduce((acc, value, index) => acc | (value ^ right[index]), 0) === 0;
}

async function manifest(request: Request, env: Env) {
  let envelope: Envelope;
  let revision = 0;
  try {
    const state = await controlState(env);
    envelope = state.envelope;
    revision = state.manifest.revision;
  } catch {
    const cached = await cachedEnvelope(env);
    if (!cached) return new Response('Control Plane unavailable', { status: 503, headers: { 'cache-control': 'no-store' } });
    envelope = cached;
  }
  const body = JSON.stringify(envelope);
  const etag = `"${await digest(body)}"`;
  const headers: Record<string, string> = {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'public, max-age=30, s-maxage=60, stale-while-revalidate=30',
    'etag': etag, 'x-content-type-options': 'nosniff',
  };
  if (request.headers.get('if-none-match')?.split(',').map(value => value.trim()).includes(etag))
    return new Response(null, { status: 304, headers });
  if (revision) headers['x-ubique-revision'] = String(revision);
  return new Response(request.method === 'HEAD' ? null : body, { headers });
}

function jsonResponse(status: number, body: unknown) {
  return Response.json(body, { status, headers: { 'cache-control': 'no-store' } });
}

export default {
  async fetch(request: Request, env: Env) {
    const url = new URL(request.url);
    if (url.pathname === '/' && ['GET', 'HEAD'].includes(request.method))
      return new Response(request.method === 'HEAD' ? null : 'Ubique Control Plane', {
        headers: { 'cache-control': 'no-store' },
      });
    if (url.pathname === '/health' && ['GET', 'HEAD'].includes(request.method)) {
      try {
        const state = await controlState(env);
        return jsonResponse(200, { status: 'ok', revision: state.manifest.revision });
      } catch { return jsonResponse(503, { status: 'degraded' }); }
    }
    if (url.pathname === '/manifest.json' && ['GET', 'HEAD'].includes(request.method))
      return manifest(request, env);
    if (url.pathname === '/telegram/webhook' && request.method === 'POST') {
      if (!await matches(request.headers.get('x-telegram-bot-api-secret-token') || '', env.TELEGRAM_WEBHOOK_SECRET))
        return new Response('Forbidden', { status: 403 });
      let update: unknown;
      try { update = await readLimited(request, 32768); }
      catch { return new Response('Invalid update', { status: 400 }); }
      try {
        await bot(env, update);
        return new Response('OK', { headers: { 'cache-control': 'no-store' } });
      } catch (error) {
        console.error(`Telegram update failed (${error instanceof Error ? error.name : 'unknown'})`);
        return new Response('Update processing failed', { status: 503, headers: { 'cache-control': 'no-store' } });
      }
    }
    if (url.pathname === '/api/diagnostics' && request.method === 'GET') {
      const credential = request.headers.get('authorization');
      if (!credential?.startsWith('Bearer ') ||
          !await matches(credential.slice(7), env.TELEGRAM_WEBHOOK_SECRET))
        return jsonResponse(403, { status: 'forbidden' });
      try {
        const [{ manifest }, stats] = await Promise.all([controlState(env), userStats(env)]);
        let webhook;
        if (url.searchParams.get('telegram') === '1') {
          const [info, account] = await Promise.all([
            telegram(env, 'getWebhookInfo', {}) as Promise<{url?: string; pending_update_count?: number; last_error_date?: number}>,
            telegram(env, 'getMe', {}) as Promise<{username?: string}>,
          ]);
          webhook = { configured: info.url === new URL('/telegram/webhook',url).href,
            pending: info.pending_update_count ?? 0, lastErrorAt: info.last_error_date ?? null,
            username: account.username };
        }
        return jsonResponse(200, {
          status: 'ok', revision: manifest.revision, installations: stats.total,
          recentVisits: stats.activeInPeriod, activeVpnInstallations: stats.sessionUsers,
          adsEnabled: manifest.ads.enabled, sessionStatsEnabled: manifest.monitoring.enabled,
          managedSubscriptions: manifest.subscriptions.filter(item => item.enabled).length,
          activeAnnouncements: manifest.announcements.filter(item =>
            item.enabled && (!item.endsAt || Date.parse(item.endsAt) > Date.now())).length,
          ...(webhook ? {webhook} : {}),
        });
      } catch {
        return jsonResponse(503, { status: 'degraded' });
      }
    }
    if (url.pathname === '/api/presence' && request.method === 'POST') return registerPresence(request, env);
    if (url.pathname === '/api/notice-reach' && request.method === 'POST') {
      try { return await registerNoticeViews(request, env); }
      catch { return jsonResponse(503, { status: 'degraded' }); }
    }
    if (url.pathname === '/api/join' && request.method === 'POST') return metrics(request, env, false, true);
    if (url.pathname === '/api/events' && request.method === 'POST') return metrics(request, env, false);
    if (url.pathname === '/api/feedback' && request.method === 'POST') return metrics(request, env, true);
    if (env.ASSETS && ['GET', 'HEAD'].includes(request.method)) return env.ASSETS.fetch(request);
    return new Response('Not Found', { status: 404 });
  },
  async scheduled(_event: unknown, env: Env, ctx: { waitUntil(task: Promise<unknown>): void }) {
    ctx.waitUntil(pruneData(env).catch(error => {
      console.error(`Control Plane cleanup failed (${error instanceof Error ? error.name : 'unknown'})`);
    }));
  },
};
