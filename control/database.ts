import {
  cachedEnvelopeKey, configuredAdProviders, defaults, draftKey, normalizeDraft, open, publishedKey, seal,
  validateDraft, validateManifest,
} from './manifest.ts';
import type { Draft, Envelope, Manifest } from './manifest.ts';
import type { Env } from './worker.ts';

export type D1Result = { success: boolean; meta: { changes: number }; results?: unknown[] };
export type D1Statement = {
  bind(...values: unknown[]): D1Statement;
  first<T = Record<string, unknown>>(): Promise<T | null>;
  all<T = Record<string, unknown>>(): Promise<{ results: T[] }>;
  run(): Promise<D1Result>;
};
export type D1Database = {
  prepare(query: string): D1Statement;
  batch(statements: D1Statement[]): Promise<D1Result[]>;
};
export type ControlState = { manifest: Manifest; envelope: Envelope };

const stateKey = 'published_manifest';
const nowIso = () => new Date().toISOString();
const object = (value: unknown) => value && typeof value === 'object' && !Array.isArray(value)
  ? value as Record<string, unknown> : {};

function manifestKeys(env: Env) {
  if (!env.MANIFEST_SIGNING_PRIVATE_KEY || !env.MANIFEST_SIGNING_PUBLIC_KEY || !env.MANIFEST_ENCRYPTION_KEY)
    throw new Error('Manifest signing is not configured');
  return [env.MANIFEST_SIGNING_PRIVATE_KEY, env.MANIFEST_SIGNING_PUBLIC_KEY, env.MANIFEST_ENCRYPTION_KEY] as const;
}

function parseLegacyManifest(value: unknown, env: Env): Manifest | null {
  const raw = object(object(value).manifest);
  if (!Object.keys(raw).length) return null;
  const revision = typeof raw.revision === 'number' && raw.revision > 0 ? Math.floor(raw.revision) : 1;
  const publishedAt = typeof raw.publishedAt === 'string' && Number.isFinite(Date.parse(raw.publishedAt))
    ? new Date(raw.publishedAt).toISOString() : nowIso();
  return { ...normalizeDraft(raw, env), schemaVersion: 1, revision, publishedAt };
}

async function loadLegacy(env: Env): Promise<ControlState> {
  const existing = await env.UBIQUE_KV.get<unknown>(publishedKey, 'json');
  let manifest = parseLegacyManifest(existing, env);
  if (!manifest) {
    const oldDraft = await env.UBIQUE_KV.get<unknown>(draftKey, 'json');
    manifest = {
      ...normalizeDraft(oldDraft ?? defaults(env), env), schemaVersion: 1, revision: 1, publishedAt: nowIso(),
    };
  }
  const [privateKey, publicKey, aesKey] = manifestKeys(env);
  const envelope = await seal(manifest, privateKey, aesKey);
  await open(envelope, publicKey, aesKey);
  return { manifest, envelope };
}

function decodeState(value: string): ControlState {
  const raw = JSON.parse(value) as { manifest: unknown; envelope: Envelope };
  const manifest = validateManifest(raw.manifest);
  if (!raw.envelope || raw.envelope.v !== 1) throw new Error('Stored manifest envelope is invalid');
  return { manifest, envelope: raw.envelope };
}

async function storedControlState(env: Env): Promise<ControlState> {
  const row = await env.DB.prepare('SELECT value FROM settings WHERE key = ?')
    .bind(stateKey).first<{ value: string }>();
  if (row) return decodeState(row.value);

  const legacy = await loadLegacy(env);
  const value = JSON.stringify(legacy);
  await env.DB.batch([
    env.DB.prepare('INSERT OR IGNORE INTO settings (key, value, revision, updated_at) VALUES (?, ?, ?, ?)')
      .bind(stateKey, value, legacy.manifest.revision, nowIso()),
    env.DB.prepare(`INSERT OR IGNORE INTO config_revisions (revision, manifest, envelope, changed_by, created_at)
      SELECT ?, ?, ?, 'legacy-kv', ? WHERE EXISTS (SELECT 1 FROM settings WHERE key = ? AND revision = ?)`)
      .bind(legacy.manifest.revision, JSON.stringify(legacy.manifest), JSON.stringify(legacy.envelope),
        legacy.manifest.publishedAt, stateKey, legacy.manifest.revision),
    ...legacy.manifest.announcements.map(item => env.DB.prepare(`INSERT OR IGNORE INTO announcements
      (id, title, enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?)`)
      .bind(item.id, item.title, item.enabled ? 1 : 0, item.createdAt, nowIso())),
    ...legacy.manifest.subscriptions.map(item => env.DB.prepare(`INSERT OR IGNORE INTO subscriptions
      (id, name, url, enabled, mode, audience_platform, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`)
      .bind(item.id, item.name, item.url, item.enabled ? 1 : 0, item.mode, item.audience, nowIso())),
  ]);
  const seeded = await env.DB.prepare('SELECT value FROM settings WHERE key = ?')
    .bind(stateKey).first<{ value: string }>();
  if (!seeded) throw new Error('Control Plane settings could not be initialized');
  await importLegacyRevisions(env, legacy.manifest.revision);
  const state = decodeState(seeded.value);
  await cacheState(env, state);
  return state;
}

export async function controlState(env: Env): Promise<ControlState> {
  const state = await storedControlState(env);
  const configured = configuredAdProviders(env);
  const existing = state.manifest.providers;
  const providers = {
    aads: env.AADS_ANDROID_BANNER_ID !== undefined ||
        env.AADS_DESKTOP_SIDEBAR_ID !== undefined ||
        env.AADS_DESKTOP_DASHBOARD_ID !== undefined ? configured.aads : existing.aads,
    adivery: env.ADIVERY_APP_ID !== undefined ? configured.adivery : existing.adivery,
  };
  if (existing.aads.androidBanner === providers.aads.androidBanner &&
      existing.aads.desktop === providers.aads.desktop &&
      existing.adivery.appId === providers.adivery.appId &&
      existing.adivery.bannerId === providers.adivery.bannerId &&
      existing.adivery.interstitialId === providers.adivery.interstitialId) return state;
  try {
    return await writeManifest(env, state, draft => ({ ...draft, providers }), 'provider-bindings');
  } catch (error) {
    if (error instanceof Error && error.message === 'REVISION_CONFLICT') return storedControlState(env);
    throw error;
  }
}

async function importLegacyRevisions(env: Env, currentRevision: number) {
  const keys = await env.UBIQUE_KV.list({ prefix: 'control:revision:', limit: 32 });
  if (!keys.keys.length) return;
  const [privateKey] = manifestKeys(env);
  for (const key of keys.keys) {
    const raw = await env.UBIQUE_KV.get<unknown>(key.name, 'json');
    const revision = Number(key.name.slice('control:revision:'.length));
    if (!Number.isSafeInteger(revision) || revision < 1 || revision === currentRevision) continue;
    try {
      const old = object(raw);
      const manifest: Manifest = {
        ...normalizeDraft(old, env), schemaVersion: 1, revision,
        publishedAt: typeof old.publishedAt === 'string' && Number.isFinite(Date.parse(old.publishedAt))
          ? new Date(old.publishedAt).toISOString() : nowIso(),
      };
      const envelope = await seal(manifest, privateKey, env.MANIFEST_ENCRYPTION_KEY);
      await env.DB.prepare(`INSERT OR IGNORE INTO config_revisions
        (revision, manifest, envelope, changed_by, created_at) VALUES (?, ?, ?, 'legacy-kv', ?)`)
        .bind(revision, JSON.stringify(manifest), JSON.stringify(envelope), manifest.publishedAt).run();
    } catch { /* Invalid legacy revisions are not imported as trusted configuration. */ }
  }
}

async function cacheState(env: Env, state: ControlState) {
  const value = JSON.stringify(state.envelope);
  await env.UBIQUE_KV.put(cachedEnvelopeKey, value, { expirationTtl: 600 }).catch(() => undefined);
  await env.UBIQUE_KV.put(publishedKey, JSON.stringify({
    manifest: state.manifest, envelope: state.envelope, history: [], candidate: '',
  }), { expirationTtl: 30 * 86400 }).catch(() => undefined);
}

export async function cachedEnvelope(env: Env): Promise<Envelope | null> {
  try { return await env.UBIQUE_KV.get<Envelope>(cachedEnvelopeKey, 'json'); }
  catch { return null; }
}

export async function updateManifest(
  env: Env, mutate: (draft: Draft) => Draft, actor: string,
): Promise<ControlState> {
  return writeManifest(env, await controlState(env), mutate, actor);
}

async function writeManifest(
  env: Env, current: ControlState, mutate: (draft: Draft) => Draft, actor: string,
): Promise<ControlState> {
  const { schemaVersion: _schema, revision, publishedAt: _published, ...rawDraft } = current.manifest;
  const draft = validateDraft(mutate(structuredClone(rawDraft)));
  const manifest: Manifest = {
    ...draft, schemaVersion: 1, revision: revision + 1, publishedAt: nowIso(),
  };
  const [privateKey, publicKey, aesKey] = manifestKeys(env);
  const envelope = await seal(manifest, privateKey, aesKey);
  await open(envelope, publicKey, aesKey);
  const state: ControlState = { manifest, envelope };
  const serialized = JSON.stringify(state);
  const manifestJson = JSON.stringify(manifest);
  const stamp = nowIso();
  const condition = [stateKey, manifest.revision, serialized] as const;
  const statements: D1Statement[] = [
    env.DB.prepare('UPDATE settings SET value = ?, revision = ?, updated_at = ? WHERE key = ? AND revision = ?')
      .bind(serialized, manifest.revision, stamp, stateKey, revision),
    env.DB.prepare(`INSERT INTO config_revisions (revision, manifest, envelope, changed_by, created_at)
      SELECT ?, ?, ?, ?, ? WHERE EXISTS
      (SELECT 1 FROM settings WHERE key = ? AND revision = ? AND value = ?)`)
      .bind(manifest.revision, manifestJson, JSON.stringify(envelope), actor, stamp, ...condition),
    env.DB.prepare(`DELETE FROM announcements WHERE EXISTS
      (SELECT 1 FROM settings WHERE key = ? AND revision = ? AND value = ?)`)
      .bind(...condition),
    env.DB.prepare(`DELETE FROM subscriptions WHERE EXISTS
      (SELECT 1 FROM settings WHERE key = ? AND revision = ? AND value = ?)`)
      .bind(...condition),
    ...manifest.announcements.map(item => env.DB.prepare(`INSERT INTO announcements
      (id, title, enabled, created_at, updated_at) SELECT ?, ?, ?, ?, ? WHERE EXISTS
      (SELECT 1 FROM settings WHERE key = ? AND revision = ? AND value = ?)`)
      .bind(item.id, item.title, item.enabled ? 1 : 0, item.createdAt, stamp, ...condition)),
    ...manifest.subscriptions.map(item => env.DB.prepare(`INSERT INTO subscriptions
      (id, name, url, enabled, mode, audience_platform, updated_at) SELECT ?, ?, ?, ?, ?, ?, ? WHERE EXISTS
      (SELECT 1 FROM settings WHERE key = ? AND revision = ? AND value = ?)`)
      .bind(item.id, item.name, item.url, item.enabled ? 1 : 0, item.mode, item.audience, stamp, ...condition)),
    env.DB.prepare(`DELETE FROM config_revisions WHERE revision <= ? AND EXISTS
      (SELECT 1 FROM settings WHERE key = ? AND revision = ? AND value = ?)`)
      .bind(manifest.revision - 100, ...condition),
  ];
  const results = await env.DB.batch(statements);
  if (results[0]?.meta.changes !== 1) throw new Error('REVISION_CONFLICT');
  await cacheState(env, state);
  return state;
}

export async function revisionList(env: Env, limit = 20) {
  const result = await env.DB.prepare(`SELECT revision, changed_by, created_at FROM config_revisions
    ORDER BY revision DESC LIMIT ?`).bind(Math.min(Math.max(limit, 1), 50)).all<{
      revision: number; changed_by: string; created_at: string;
    }>();
  return result.results;
}

export async function restoreRevision(env: Env, revision: number, actor: string) {
  const row = await env.DB.prepare('SELECT manifest FROM config_revisions WHERE revision = ?')
    .bind(revision).first<{ manifest: string }>();
  if (!row) throw new Error('REVISION_NOT_FOUND');
  const old = validateManifest(JSON.parse(row.manifest));
  const { schemaVersion: _schema, revision: _revision, publishedAt: _published, ...draft } = old;
  return updateManifest(env, () => draft, actor);
}
