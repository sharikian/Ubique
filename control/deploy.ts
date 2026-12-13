import { spawnSync } from 'node:child_process';
import { cp, mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { defaults, open, seal } from './manifest.ts';
import type { Envelope } from './manifest.ts';

const directory = resolve('control/.deploy');
const d1Id = 'd6107225-1632-485b-9c42-e4abd9f2c8a6';
const manifestKeys = ['MANIFEST_SIGNING_PRIVATE_KEY', 'MANIFEST_SIGNING_PUBLIC_KEY', 'MANIFEST_ENCRYPTION_KEY'];
const workerSecretKeys = [
  'TELEGRAM_BOT_TOKEN', 'TELEGRAM_ADMIN_IDS', 'TELEGRAM_CRASH_CHAT_ID', 'TELEGRAM_WEBHOOK_SECRET',
  'GITHUB_REPOSITORY', 'GITHUB_DEPLOY_TOKEN', ...manifestKeys,
  'ADIVERY_APP_ID', 'ADIVERY_BANNER_PLACEMENT_ID', 'ADIVERY_INTERSTITIAL_PLACEMENT_ID',
  'AADS_PUBLISHER_STATS_URL', 'AADS_PUBLISHER_AUTH',
];

function parseEnvFile(text: string) {
  const values: Record<string, string> = {};
  for (const line of text.split(/\r?\n/)) {
    const match = line.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$/);
    if (!match || match[1].startsWith('#')) continue;
    let value = match[2];
    if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))
      value = value.slice(1, -1);
    values[match[1]] = value;
  }
  return values;
}

const fileEnv = await readFile('.env', 'utf8').then(parseEnvFile).catch(() => ({}));
const env = { ...fileEnv, ...process.env };

function required(name: string) {
  const value = env[name];
  if (!value) throw new Error(`Missing configuration: ${name}`);
  return value;
}

function getEnv(name: string) {
  const value = env[name];
  if (!value) throw new Error(`Missing configuration: ${name}`);
  return value;
}

const account = required('CLOUDFLARE_ACCOUNT_ID');
const token = required('CLOUDFLARE_API_TOKEN');
const worker = required('CLOUDFLARE_WORKER_NAME');
const baseUrl = new URL(required('CONTROL_BASE_URL'));
const kvBinding = required('CLOUDFLARE_KV_BINDING');
const kvId = required('CLOUDFLARE_KV_NAMESPACE_ID');

async function api(path: string) {
  const response = await fetch(`https://api.cloudflare.com/client/v4${path}`, {
    headers: { authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(15000),
  });
  const body = await response.json() as { success?: boolean; result?: unknown };
  if (!response.ok || !body.success) throw new Error(`Cloudflare API HTTP ${response.status}`);
  return body.result;
}

async function telegram(method: string, body: unknown) {
  const response = await fetch(`https://api.telegram.org/bot${getEnv('TELEGRAM_BOT_TOKEN')}/${method}`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
    signal: AbortSignal.timeout(12000),
  });
  const result = await response.json() as { ok: boolean; result?: { url?: string } };
  if (!response.ok || !result.ok) throw new Error(`Telegram ${method} HTTP ${response.status}`);
  return result.result;
}

function wrangler(args: string[], label: string) {
  const result = spawnSync('wrangler', args, {
    stdio: 'inherit', env: { ...process.env, ...env, WRANGLER_SEND_METRICS: 'false' },
  });
  if (result.error || result.status !== 0) throw new Error(`Wrangler ${label} failed (${result.status ?? 'spawn error'})`);
}

async function validateEnvironment() {
  if (baseUrl.protocol !== 'https:' || baseUrl.href !== `${baseUrl.origin}/` || kvBinding !== 'UBIQUE_KV' ||
      !/^[a-f0-9]{32}$/.test(kvId)) throw new Error('Invalid Control Plane deployment configuration');
  const admins = JSON.parse(getEnv('TELEGRAM_ADMIN_IDS'));
  if (!Array.isArray(admins) || !admins.length || !admins.every(Number.isSafeInteger))
    throw new Error('Invalid Telegram admin allowlist');
  if (!/^[\w-]{1,256}$/.test(getEnv('TELEGRAM_WEBHOOK_SECRET'))) throw new Error('Invalid webhook secret');
  for (const name of manifestKeys) getEnv(name);
  for (const name of workerSecretKeys) if (!name.startsWith('AADS_')) getEnv(name);
  const wranglerSource = await readFile('wrangler.jsonc', 'utf8');
  const local = JSON.parse(wranglerSource.replace(/^\s*\/\/.*$/gm, '').replace(/,\s*([}\]])/g, '$1')) as {
    d1_databases?: { binding: string; database_id: string }[];
    kv_namespaces?: { binding: string; id: string }[];
  };
  if (!local.d1_databases?.some(item => item.binding === 'DB' && item.database_id === d1Id) ||
      !local.kv_namespaces?.some(item => item.binding === kvBinding && item.id === kvId))
    throw new Error('Configured Wrangler database or KV binding does not match the existing resources');
  const probe = { ...defaults(env), schemaVersion: 1 as const, revision: 1, publishedAt: new Date().toISOString() };
  const envelope = await seal(probe, getEnv('MANIFEST_SIGNING_PRIVATE_KEY'), getEnv('MANIFEST_ENCRYPTION_KEY'));
  await open(envelope, getEnv('MANIFEST_SIGNING_PUBLIC_KEY'), getEnv('MANIFEST_ENCRYPTION_KEY'));
}

async function prepareWranglerConfig() {
  const settings = await api(`/accounts/${account}/workers/scripts/${worker}/settings`) as {
    bindings: { name: string; type: string; namespace_id?: string; database_id?: string }[];
    compatibility_date: string; compatibility_flags?: string[]; logpush?: boolean;
  };
  const workerKv = settings.bindings.find(binding => binding.name === kvBinding && binding.type === 'kv_namespace');
  const workerD1 = settings.bindings.find(binding => binding.name === 'DB' && binding.type === 'd1');
  if (workerKv?.namespace_id !== kvId || workerD1?.database_id !== d1Id)
    throw new Error('Existing Worker bindings do not match wrangler.jsonc');

  const domains = await api(`/accounts/${account}/workers/domains`) as { hostname: string; service: string }[];
  if (!domains.some(domain => domain.hostname === baseUrl.hostname && domain.service === worker))
    throw new Error('Control Plane hostname is not attached to the existing Worker');
  const subdomain = await api(`/accounts/${account}/workers/scripts/${worker}/subdomain`) as {
    enabled: boolean; previews_enabled: boolean;
  };
  const databases = await api(`/accounts/${account}/d1/database`) as { uuid: string; name: string }[];
  const database = databases.find(item => item.uuid === d1Id);
  if (!database) throw new Error('Configured D1 database is unavailable');

  await rm(directory, { recursive: true, force: true });
  const assets = resolve(directory, 'assets');
  await mkdir(directory, { recursive: false, mode: 0o700 });
  await cp('control/assets', assets, { recursive: true });
  for (const entry of await readdir(assets)) {
    if (entry === 'manifest.json') await rm(resolve(assets, entry), { force: true, recursive: true });
  }
  const config = {
    name: worker,
    account_id: account,
    main: '../worker.ts',
    compatibility_date: settings.compatibility_date,
    compatibility_flags: settings.compatibility_flags ?? [],
    workers_dev: subdomain.enabled,
    preview_urls: subdomain.previews_enabled,
    routes: [{ pattern: baseUrl.hostname, custom_domain: true }],
    d1_databases: [{ binding: 'DB', database_name: database.name, database_id: d1Id }],
    kv_namespaces: [{ binding: kvBinding, id: kvId }],
    assets: {
      directory: './assets', binding: 'ASSETS', html_handling: 'drop-trailing-slash',
      run_worker_first: ['/manifest.json', '/health', '/telegram/webhook', '/api/*'],
    },
    keep_vars: true,
    vars: {
      ADS_INTERSTITIAL_COOLDOWN_SECONDS: env.ADS_INTERSTITIAL_COOLDOWN_SECONDS || '900',
      ADS_MAX_INTERSTITIAL_DAILY: env.ADS_MAX_INTERSTITIAL_DAILY || '3',
      AADS_ANDROID_BANNER_ID: env.AADS_ANDROID_BANNER_ID || '',
      AADS_ANDROID_BANNER_URL: env.AADS_ANDROID_BANNER_URL || '',
      AADS_DESKTOP_SIDEBAR_ID: env.AADS_DESKTOP_SIDEBAR_ID || '',
      AADS_DESKTOP_SIDEBAR_URL: env.AADS_DESKTOP_SIDEBAR_URL || '',
      AADS_DESKTOP_DASHBOARD_ID: env.AADS_DESKTOP_DASHBOARD_ID || '',
      AADS_DESKTOP_DASHBOARD_URL: env.AADS_DESKTOP_DASHBOARD_URL || '',
    },
    ...(settings.logpush ? { logpush: settings.logpush } : {}),
    triggers: { crons: ['17 3 * * *'] },
  };
  await writeFile(resolve(directory, 'wrangler.json'), JSON.stringify(config), { mode: 0o600 });
  const secrets = Object.fromEntries(workerSecretKeys.filter(name => env[name]).map(name => [name, env[name]]));
  await writeFile(resolve(directory, 'secrets.json'), JSON.stringify(secrets), { mode: 0o600 });
  return database.name;
}

async function deploy() {
  const workerOnly = process.argv.includes('--worker-only');
  await rm(directory, { recursive: true, force: true });
  await validateEnvironment();
  try {
    const databaseName = await prepareWranglerConfig();
    const configPath = resolve(directory, 'wrangler.json');
    if (!workerOnly || process.argv.includes('--migrate')) {
      for (const migration of (await readdir('control/migrations')).filter(name => /^\d{4}_.+\.sql$/.test(name)).sort()) {
        wrangler(['d1', 'execute', databaseName, '--remote', '--file', resolve('control/migrations', migration), '--config', configPath], 'D1 migration');
      }
    }
    if (!workerOnly) {
      wrangler(['secret', 'bulk', resolve(directory, 'secrets.json'), '--config', configPath], 'secret configuration');
    }
    wrangler(['deploy', '--config', configPath], 'deployment');
  } finally {
    await rm(directory, { recursive: true, force: true });
  }

  const publicKey = getEnv('MANIFEST_SIGNING_PUBLIC_KEY');
  const aesKey = getEnv('MANIFEST_ENCRYPTION_KEY');
  const healthUrl = new URL('/health', baseUrl);
  const manifestUrl = new URL('/manifest.json', baseUrl);
  let verified: { revision: number } | null = null;
  for (let attempt = 0; attempt < 8 && !verified; attempt++) {
    if (attempt) await new Promise(resolve => setTimeout(resolve, 2500));
    const health = await fetch(healthUrl, { headers: { 'cache-control': 'no-cache' }, signal: AbortSignal.timeout(12000) });
    if (!health.ok) continue;
    const healthBody = await health.json() as { status?: string; revision?: number };
    if (healthBody.status !== 'ok' || !Number.isSafeInteger(healthBody.revision)) continue;
    const response = await fetch(manifestUrl, { headers: { 'cache-control': 'no-cache' }, signal: AbortSignal.timeout(12000) });
    if (!response.ok) continue;
    const manifest = await open(await response.json() as Envelope, publicKey, aesKey);
    if (manifest.revision === healthBody.revision) verified = { revision: manifest.revision };
  }
  if (!verified) throw new Error('Worker health or signed Manifest verification failed');

  const webhook = new URL('/telegram/webhook', baseUrl).href;
  const probe = await fetch(webhook, {
    method: 'POST', headers: {
      'content-type': 'application/json',
      'x-telegram-bot-api-secret-token': getEnv('TELEGRAM_WEBHOOK_SECRET'),
    },
    body: '{}', signal: AbortSignal.timeout(12000),
  });
  if (!probe.ok) throw new Error(`Telegram webhook route returned HTTP ${probe.status}`);
  if (workerOnly) {
    console.log(`Worker deployed. Signed Manifest revision ${verified.revision} and webhook route verified.`);
    return;
  }
  await telegram('setWebhook', {
    url: webhook, secret_token: getEnv('TELEGRAM_WEBHOOK_SECRET'),
    allowed_updates: ['message', 'callback_query', 'inline_query'],
  });
  const info = await telegram('getWebhookInfo', {}) as { url?: string };
  if (info.url !== webhook) throw new Error('Telegram webhook verification failed');
  console.log(`Control Plane deployed. D1 migration applied; signed Manifest revision ${verified.revision} verified; Telegram webhook active.`);
}

try {
  await deploy();
} catch (error) {
  const message = error instanceof Error ? error.message : 'unknown failure';
  console.error(`Control Plane deployment failed: ${message}`);
  process.exitCode = 1;
}
