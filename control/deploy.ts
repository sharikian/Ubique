import { spawnSync } from 'node:child_process';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import {
  candidateKey, defaults, draftKey, open, publishedKey, revisionKey, seal, validateDraft,
} from './manifest.ts';
import type { Draft, Manifest } from './manifest.ts';
import type { Publication } from './worker.ts';

const deployKeys = [
  'CLOUDFLARE_ACCOUNT_ID', 'CLOUDFLARE_API_TOKEN', 'CLOUDFLARE_WORKER_NAME', 'CLOUDFLARE_KV_NAMESPACE_ID',
  'CLOUDFLARE_KV_BINDING', 'CONTROL_BASE_URL', 'TELEGRAM_BOT_TOKEN', 'TELEGRAM_ADMIN_IDS',
  'TELEGRAM_CRASH_CHAT_ID', 'TELEGRAM_WEBHOOK_SECRET', 'GITHUB_REPOSITORY', 'GITHUB_DEPLOY_TOKEN',
  'ADIVERY_APP_ID', 'ADIVERY_BANNER_PLACEMENT_ID', 'ADIVERY_INTERSTITIAL_PLACEMENT_ID',
  'ADS_INTERSTITIAL_COOLDOWN_SECONDS', 'ADS_MAX_INTERSTITIAL_DAILY',
] as const;
const env = { ...process.env };
for (const name of deployKeys) {
  if (process.env.UBIQUE_WORKER_DEPLOY_CONFIG) env[name] = JSON.parse(process.env.UBIQUE_WORKER_DEPLOY_CONFIG)[name];
}
const bootstrap = process.argv[2] === '--webhook';
const skipWebhook = process.argv[2] === '--deploy-only';
const candidate = bootstrap || skipWebhook ? '' : (process.argv[2] ?? '');
let chat: number | undefined;
const directory = resolve('control/.deploy');

function required(name: string) {
  const value = env[name];
  if (!value) throw new Error(`Missing configuration: ${name}`);
  return value;
}
const headers = () => ({ authorization: `Bearer ${required('CLOUDFLARE_API_TOKEN')}` });

async function kv<T>(key: string, value?: unknown, ttl?: number): Promise<T | null> {
  const account = required('CLOUDFLARE_ACCOUNT_ID');
  const namespace = required('CLOUDFLARE_KV_NAMESPACE_ID');
  const url = `https://api.cloudflare.com/client/v4/accounts/${account}/storage/kv/namespaces/${namespace}/values/${encodeURIComponent(key)}${ttl ? `?expiration_ttl=${ttl}` : ''}`;
  const response = await fetch(url, {
    headers: headers(), method: value === undefined ? 'GET' : 'PUT',
    body: value === undefined ? undefined : JSON.stringify(value), signal: AbortSignal.timeout(15000),
  });
  if (response.status === 404 && value === undefined) return null;
  if (!response.ok) throw new Error(`Cloudflare KV ${value === undefined ? 'read' : 'write'} HTTP ${response.status}`);
  return value === undefined ? await response.json() as T : null;
}

async function telegram(method: string, body: unknown) {
  const response = await fetch(`https://api.telegram.org/bot${required('TELEGRAM_BOT_TOKEN')}/${method}`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body), signal: AbortSignal.timeout(12000),
  });
  const result = await response.json() as { ok: boolean; result?: { url?: string } };
  if (!response.ok || !result.ok) throw new Error(`Telegram ${method} HTTP ${response.status}`);
  return result.result;
}

async function registerWebhook(origin: URL) {
  const webhook = new URL('/telegram/webhook', origin).href;
  const auth = { 'x-telegram-bot-api-secret-token': required('TELEGRAM_WEBHOOK_SECRET') };
  const probe = await fetch(webhook, { method: 'POST', headers: auth, body: '{}', signal: AbortSignal.timeout(8000) });
  if (!probe.ok) throw new Error(`Webhook registration probe HTTP ${probe.status}`);
  await telegram('setWebhook', {
    url: webhook, secret_token: required('TELEGRAM_WEBHOOK_SECRET'), allowed_updates: ['message', 'callback_query'],
  });
  if ((await telegram('getWebhookInfo', {}))?.url !== webhook) throw new Error('Webhook registration could not be verified');
  console.log('Telegram webhook registered and verified');
}

async function deploy() {
  const origin = new URL(required('CONTROL_BASE_URL'));
  if (origin.protocol !== 'https:' || origin.href !== `${origin.origin}/`) throw new Error('Invalid public origin');
  const binding = required('CLOUDFLARE_KV_BINDING');
  const id = required('CLOUDFLARE_KV_NAMESPACE_ID');
  if (binding !== 'UBIQUE_KV' || !/^[a-f0-9]{32}$/.test(id)) throw new Error('Invalid KV binding');
  try {
    const local = JSON.parse((await readFile('wrangler.jsonc', 'utf8')).replace(/^\s*\/\/.*$/gm, '').replace(/,\s*([}\]])/g, '$1'));
    if (!local.kv_namespaces?.some((entry: { binding: string; id: string }) => entry.binding === binding && entry.id === id)) {
      throw new Error('Local Wrangler KV binding differs from deployment configuration');
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
  }
  const admins = JSON.parse(required('TELEGRAM_ADMIN_IDS'));
  if (!Array.isArray(admins) || !admins.length || !admins.every(Number.isSafeInteger)) throw new Error('Invalid Telegram admins');
  if (!/^[\w-]{1,256}$/.test(required('TELEGRAM_WEBHOOK_SECRET'))) throw new Error('Invalid webhook secret');
  if (bootstrap) return registerWebhook(origin);
  const name = required('CLOUDFLARE_WORKER_NAME');
  const workerSettings = await fetch(`https://api.cloudflare.com/client/v4/accounts/${required('CLOUDFLARE_ACCOUNT_ID')}/workers/scripts/${name}/settings`, {
    headers: headers(), signal: AbortSignal.timeout(15000),
  });
  if (!workerSettings.ok) throw new Error(`Existing Worker settings HTTP ${workerSettings.status}`);
  const settings = (await workerSettings.json()).result;
  if (!settings.bindings?.some((entry: { name: string; namespace_id: string }) => entry.name === binding && entry.namespace_id === id)) {
    throw new Error('Existing Worker has a different KV binding');
  }
  const domains = await fetch(`https://api.cloudflare.com/client/v4/accounts/${required('CLOUDFLARE_ACCOUNT_ID')}/workers/domains`, {
    headers: headers(), signal: AbortSignal.timeout(15000),
  });
  if (!domains.ok) throw new Error(`Existing Worker domains HTTP ${domains.status}`);
  const matchingDomains = (await domains.json()).result.filter((entry: { hostname: string; service: string }) => entry.service === name);
  if (!matchingDomains.some((entry: { hostname: string }) => entry.hostname === origin.hostname)) throw new Error('Public hostname is not bound to Worker');
  const subdomain = await fetch(`https://api.cloudflare.com/client/v4/accounts/${required('CLOUDFLARE_ACCOUNT_ID')}/workers/scripts/${name}/subdomain`, {
    headers: headers(), signal: AbortSignal.timeout(15000),
  });
  if (!subdomain.ok) throw new Error(`Existing Worker subdomain settings HTTP ${subdomain.status}`);
  const sub = (await subdomain.json()).result;
  const keys = [required('MANIFEST_SIGNING_PUBLIC_KEY'), required('MANIFEST_ENCRYPTION_KEY')] as const;
  const manifestUrl = new URL('/manifest.json', origin);
  const live = await fetch(manifestUrl, { headers: { 'cache-control': 'no-cache' }, signal: AbortSignal.timeout(12000) });
  if (live.status !== 404 && !live.ok) throw new Error(`Public Manifest HTTP ${live.status}`);
  const active = live.ok ? await open(await live.json(), ...keys) : null;
  const current = await kv<Publication>(publishedKey);
  let draft = await kv<Draft>(draftKey);
  if (!draft) {
    if (candidate) throw new Error('Draft is missing');
    draft = validateDraft(defaults(env));
    await kv(draftKey, draft);
  }
  if (candidate) {
    if (!/^[\da-f-]{36}$/.test(candidate)) throw new Error('Invalid publish candidate');
    const pending = await kv<{ draft: Draft; chat: number }>(candidateKey(candidate));
    if (!pending) throw new Error('Publish candidate expired or is missing');
    if (!admins.includes(pending.chat)) throw new Error('Publish requester no longer authorized');
    chat = pending.chat;
    draft = validateDraft(pending.draft);
  } else if (active) {
    const { schemaVersion: _schema, revision: _revision, publishedAt: _published, ...rest } = active;
    draft = rest;
  }
  const alreadyPublished = Boolean(candidate && current?.candidate === candidate && current.manifest.revision === active?.revision);
  const manifest: Manifest = (alreadyPublished || (!candidate && active)) ? active! : {
    ...validateDraft(draft), schemaVersion: 1,
    revision: Math.max(active?.revision ?? 0, current?.manifest.revision ?? 0) + 1,
    publishedAt: new Date().toISOString(),
  };
  if (!alreadyPublished) {
    const envelope = await seal(manifest, required('MANIFEST_SIGNING_PRIVATE_KEY'), keys[1]);
    await open(envelope, ...keys);
    await mkdir(directory, { recursive: false, mode: 0o700 });
    try {
      await cp('control/assets', `${directory}/assets`, { recursive: true });
      await writeFile(`${directory}/assets/manifest.json`, JSON.stringify(envelope));
      const config = {
        name, main: '../worker.ts', compatibility_date: settings.compatibility_date,
        compatibility_flags: settings.compatibility_flags,
        workers_dev: sub.enabled, preview_urls: sub.previews_enabled,
        routes: matchingDomains.map((entry: { hostname: string }) => ({ pattern: entry.hostname, custom_domain: true })),
        kv_namespaces: [{ binding, id }],
        assets: { directory: './assets', html_handling: 'drop-trailing-slash' },
        keep_vars: true,
        vars: {
          ADS_INTERSTITIAL_COOLDOWN_SECONDS: env.ADS_INTERSTITIAL_COOLDOWN_SECONDS || '900',
          ADS_MAX_INTERSTITIAL_DAILY: env.ADS_MAX_INTERSTITIAL_DAILY || '3',
        },
      };
      const privateBindings = Object.fromEntries(deployKeys.filter(key =>
        key.startsWith('TELEGRAM_') || key.startsWith('GITHUB_') || key.startsWith('ADIVERY_'))
        .map(key => [key, required(key)]));
      await writeFile(`${directory}/wrangler.json`, JSON.stringify(config), { mode: 0o600 });
      await writeFile(`${directory}/secrets.json`, JSON.stringify(privateBindings), { mode: 0o600 });
      const result = spawnSync('wrangler', ['deploy', '--config', `${directory}/wrangler.json`,
        '--secrets-file', `${directory}/secrets.json`], {
        stdio: 'inherit',
        env: {
          ...process.env, WRANGLER_SEND_METRICS: 'false', CLOUDFLARE_API_TOKEN: required('CLOUDFLARE_API_TOKEN'),
          CLOUDFLARE_ACCOUNT_ID: required('CLOUDFLARE_ACCOUNT_ID'),
        },
      });
      if (result.status !== 0) throw new Error('Wrangler deployment failed');
    } finally { await rm(directory, { recursive: true, force: true }); }
    let verified = false;
    for (let attempt = 0; attempt < 8 && !verified; attempt++) {
      if (attempt) await new Promise(resolve => setTimeout(resolve, 2500));
      const request = new URL(manifestUrl);
      request.searchParams.set('verify', crypto.randomUUID());
      try {
        const response = await fetch(request, { headers: { 'cache-control': 'no-cache' }, signal: AbortSignal.timeout(12000) });
        const observed = await open(await response.json(), ...keys);
        verified = response.ok && observed.revision === manifest.revision &&
          observed.publishedAt === manifest.publishedAt;
      } catch { verified = false; }
    }
    if (!verified) throw new Error('Deployment returned but public Manifest could not be verified');
    const history = [...new Set([manifest.revision, ...(current?.history ?? []), ...(active ? [active.revision] : [])])].slice(0, 5);
    if (active && active.revision !== manifest.revision) await kv(revisionKey(active.revision), active, 30 * 86400);
    await kv(revisionKey(manifest.revision), manifest, 30 * 86400);
    await kv(publishedKey, { manifest, history, candidate: candidate || current?.candidate || '' });
  }
  if (!candidate && !skipWebhook) await registerWebhook(origin);
  console.log(`Public Manifest verified. Revision ${manifest.revision}`);
  if (chat) await telegram('sendMessage', { chat_id: chat, text: `انتشار Revision ${manifest.revision} تأیید شد.` });
}

try {
  await deploy();
} catch (error) {
  if (chat) await telegram('sendMessage', { chat_id: chat, text: 'انتشار تأیید نشد. لاگ Workflow را بررسی کنید.' }).catch(() => undefined);
  const message = error instanceof Error ? error.message : '';
  console.error(/^(Missing configuration|Invalid |Cloudflare KV|Existing Worker|Public Manifest HTTP|Public hostname|Local Wrangler|Draft is missing|Publish candidate|Publish requester|Wrangler deployment|Deployment returned|Telegram |Webhook registration)/.test(message)
    ? message : `Control deployment failed (${error instanceof Error ? error.name : 'unknown'})`);
  process.exitCode = 1;
}
