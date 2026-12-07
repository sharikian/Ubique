import { bot } from './bot.ts';
import { metrics, readLimited } from './metrics.ts';
import type { Manifest } from './manifest.ts';

export interface KV {
  get<T>(key: string, type: 'json'): Promise<T | null>;
  put(key: string, value: string, options?: { expirationTtl: number }): Promise<void>;
  list(options: { prefix: string; limit: number }): Promise<{ keys: { name: string }[] }>;
}
export type Env = {
  UBIQUE_KV: KV;
  TELEGRAM_BOT_TOKEN: string;
  TELEGRAM_ADMIN_IDS: string;
  TELEGRAM_CRASH_CHAT_ID: string;
  TELEGRAM_WEBHOOK_SECRET: string;
  GITHUB_REPOSITORY: string;
  GITHUB_DEPLOY_TOKEN: string;
  ADIVERY_APP_ID: string;
  ADIVERY_BANNER_PLACEMENT_ID: string;
  ADIVERY_INTERSTITIAL_PLACEMENT_ID: string;
  ADS_INTERSTITIAL_COOLDOWN_SECONDS: string;
  ADS_MAX_INTERSTITIAL_DAILY: string;
};
export type Publication = { manifest: Manifest; history: number[]; candidate: string };

export async function telegram(env: Env, method: string, body: unknown) {
  const response = await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/${method}`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body), signal: AbortSignal.timeout(8000),
  });
  const result = await response.json() as { ok: boolean; description?: string };
  if (!result.ok && !result.description?.includes('message is not modified')) {
    throw new Error(`Telegram ${method} failed (${response.status})`);
  }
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
  const x = new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(a)));
  const y = new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(b)));
  return x.reduce((acc, value, i) => acc | (value ^ y[i]), 0) === 0;
}

export default {
  async fetch(request: Request, env: Env, ctx: { waitUntil(task: Promise<unknown>): void }) {
    const path = new URL(request.url).pathname;
    if (path === '/' && ['GET', 'HEAD'].includes(request.method)) {
      return new Response(request.method === 'HEAD' ? null : 'Ubique Control Plane');
    }
    if (request.method !== 'POST') return new Response('Not Found', { status: 404 });
    if (path === '/telegram/webhook') {
      if (!await matches(request.headers.get('x-telegram-bot-api-secret-token') || '', env.TELEGRAM_WEBHOOK_SECRET)) {
        return new Response('Forbidden', { status: 403 });
      }
      try {
        const update = await readLimited(request, 32768);
        ctx.waitUntil(bot(env, update).catch(() => undefined));
        return new Response('OK');
      } catch {
        return new Response('Invalid update', { status: 400 });
      }
    }
    if (path === '/api/events' || path === '/api/feedback') {
      return metrics(request, env, ctx, path === '/api/feedback');
    }
    return new Response('Not Found', { status: 404 });
  },
};
