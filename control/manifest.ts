export const placementNames = [
  'androidBanner', 'androidInterstitial', 'desktopSidebar',
  'desktopDashboard', 'desktopInterstitial',
] as const;
export type PlacementName = typeof placementNames[number];
type Provider = 'aads' | 'adivery' | 'direct' | 'none';
export type Placement = {
  enabled: boolean;
  priority: Provider[];
  cooldownSeconds: number;
  dailyLimit: number;
  campaign: string;
};
type Campaign = {
  title: string; description: string; imageUrl: string;
  targetUrl: string; buttonText: string; platform: 'android' | 'desktop';
  placement: PlacementName; startAt: string; endAt: string; enabled: boolean;
};
export type Draft = {
  ads: { enabled: boolean; placements: Record<PlacementName, Placement> };
  providers: {
    aads: { androidBanner: boolean; desktop: boolean };
    adivery: { appId: string; bannerId: string; interstitialId: string };
  };
  campaigns: Record<string, Campaign>;
  featureFlags: Record<string, boolean>;
  announcements: { id: string; title: string; message: string; endsAt: string }[];
  update: { recommended: string; minimum: string };
  maintenance: { enabled: boolean; message: string };
  feedback: { enabled: boolean };
  monitoring: { enabled: boolean; sampleRate: number };
  supportLinks: Record<string, string>;
};
export type Manifest = Draft & { schemaVersion: 1; revision: number; publishedAt: string };
export type Envelope = { v: 1; nonce: string; ciphertext: string; signature: string };

export const draftKey = 'control:draft';
export const publishedKey = 'control:published';
export const candidateKey = (id: string) => `control:candidate:${id}`;
export const revisionKey = (revision: number) => `control:revision:${revision}`;
export const allowedProviders: Record<PlacementName, Provider[]> = {
  androidBanner: ['aads', 'adivery', 'direct', 'none'],
  androidInterstitial: ['adivery', 'direct', 'none'],
  desktopSidebar: ['aads', 'direct', 'none'],
  desktopDashboard: ['aads', 'direct', 'none'],
  desktopInterstitial: ['direct', 'none'],
};

export function defaults(env: Record<string, string | undefined>): Draft {
  return {
    ads: {
      enabled: false,
      placements: Object.fromEntries(placementNames.map(name => {
        const interstitial = name.endsWith('Interstitial');
        return [name, {
          enabled: false, priority: allowedProviders[name].slice(0, -1), campaign: '',
          cooldownSeconds: interstitial ? Number(env.ADS_INTERSTITIAL_COOLDOWN_SECONDS || 900) : 0,
          dailyLimit: interstitial ? Number(env.ADS_MAX_INTERSTITIAL_DAILY || 3) : 0,
        }];
      })) as Record<PlacementName, Placement>,
    },
    providers: {
      aads: { androidBanner: false, desktop: false },
      adivery: {
        appId: env.ADIVERY_APP_ID || '', bannerId: env.ADIVERY_BANNER_PLACEMENT_ID || '',
        interstitialId: env.ADIVERY_INTERSTITIAL_PLACEMENT_ID || '',
      },
    },
    campaigns: {}, featureFlags: {}, announcements: [],
    update: { recommended: '', minimum: '' },
    maintenance: { enabled: false, message: '' },
    feedback: { enabled: false }, monitoring: { enabled: false, sampleRate: 0.25 },
    supportLinks: { GitHub: 'https://github.com/sharikian/Ubique' },
  };
}

export function record(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) invalid();
  return value as Record<string, unknown>;
}

function invalid(): never { throw new Error('Invalid manifest data'); }
const bool = (v: unknown) => typeof v === 'boolean' ? v : invalid();
export function str(v: unknown, max: number, min = 0): string {
  return typeof v === 'string' && v.length >= min && v.length <= max ? v : invalid();
}
function keys(v: unknown, ...expected: string[]) {
  const obj = record(v);
  if (Object.keys(obj).sort().join(',') !== expected.sort().join(',')) invalid();
  return obj;
}
function map(v: unknown, limit: number) {
  const obj = record(v);
  if (Object.keys(obj).length > limit ||
      Object.keys(obj).some(k => !/^[\w .-]{1,48}$/.test(k) || ['__proto__', 'constructor', 'prototype'].includes(k))) invalid();
  return obj;
}
function https(v: unknown, optional = false) {
  const text = str(v, 500);
  if (optional && !text) return;
  const url = new URL(text);
  if (url.protocol !== 'https:' || url.username || url.password) invalid();
}
function timestamp(v: unknown) {
  const text = str(v, 32, 20);
  if (!Number.isFinite(Date.parse(text)) || !text.endsWith('Z')) invalid();
  return Date.parse(text);
}
function range(v: unknown, low: number, high: number, integer = true) {
  if (typeof v !== 'number' || !Number.isFinite(v) || v < low || v > high ||
      (integer && !Number.isInteger(v))) invalid();
}
function id(v: unknown) {
  if (!/^[\w-]{0,80}$/.test(str(v, 80))) invalid();
}

export function validateDraft(v: unknown): Draft {
  const root = keys(v, 'ads', 'providers', 'campaigns', 'featureFlags', 'announcements', 'update',
    'maintenance', 'feedback', 'monitoring', 'supportLinks');
  const ads = keys(root.ads, 'enabled', 'placements');
  bool(ads.enabled);
  const placements = keys(ads.placements, ...placementNames);
  const campaigns = map(root.campaigns, 24);
  for (const name of placementNames) {
    const p = keys(placements[name], 'enabled', 'priority', 'cooldownSeconds', 'dailyLimit', 'campaign');
    bool(p.enabled);
    range(p.cooldownSeconds, name.endsWith('Interstitial') ? 60 : 0, 86400);
    range(p.dailyLimit, name.endsWith('Interstitial') ? 1 : 0, 100);
    const campaign = str(p.campaign, 48);
    if (campaign && (!Object.hasOwn(campaigns, campaign) || record(campaigns[campaign]).placement !== name)) invalid();
    const priority = p.priority;
    if (!Array.isArray(priority) || priority.length < 1 || priority.length > 3 ||
        new Set(priority).size !== priority.length ||
        (priority.includes('none') && priority.at(-1) !== 'none') ||
        priority.some(x => !allowedProviders[name].includes(x))) invalid();
  }
  const providers = keys(root.providers, 'aads', 'adivery');
  Object.values(keys(providers.aads, 'androidBanner', 'desktop')).forEach(bool);
  Object.values(keys(providers.adivery, 'appId', 'bannerId', 'interstitialId')).forEach(id);
  for (const raw of Object.values(campaigns)) {
    const c = keys(raw, 'title', 'description', 'imageUrl', 'targetUrl', 'buttonText', 'platform', 'placement', 'startAt', 'endAt', 'enabled');
    str(c.title, 80, 1); str(c.description, 240); str(c.buttonText, 32, 1);
    https(c.imageUrl, true); https(c.targetUrl); bool(c.enabled);
    const placement = c.placement as PlacementName;
    if (!placementNames.includes(placement) ||
        c.platform !== (placement.startsWith('android') ? 'android' : 'desktop') ||
        timestamp(c.startAt) >= timestamp(c.endAt)) invalid();
  }
  Object.values(map(root.featureFlags, 24)).forEach(bool);
  const announcements = root.announcements;
  if (!Array.isArray(announcements) || announcements.length > 8) invalid();
  const ids = new Set<string>();
  for (const raw of announcements) {
    const a = keys(raw, 'id', 'title', 'message', 'endsAt');
    const key = str(a.id, 80, 1);
    id(key); if (ids.has(key)) invalid();
    ids.add(key); str(a.title, 80, 1); str(a.message, 500, 1); timestamp(a.endsAt);
  }
  const update = keys(root.update, 'recommended', 'minimum');
  for (const value of Object.values(update)) {
    const version = str(value, 30);
    if (version && !/^\d+\.\d+\.\d+$/.test(version)) invalid();
  }
  const maintenance = keys(root.maintenance, 'enabled', 'message');
  bool(maintenance.enabled); str(maintenance.message, 500);
  bool(keys(root.feedback, 'enabled').enabled);
  const monitoring = keys(root.monitoring, 'enabled', 'sampleRate');
  bool(monitoring.enabled); range(monitoring.sampleRate, 0.01, 1, false);
  Object.values(map(root.supportLinks, 8)).forEach(value => https(value));
  return v as Draft;
}

export function validateManifest(v: unknown): Manifest {
  const { schemaVersion, revision, publishedAt, ...draft } = record(v);
  if (schemaVersion !== 1) invalid();
  range(revision, 1, Number.MAX_SAFE_INTEGER);
  timestamp(publishedAt);
  validateDraft(draft);
  return v as Manifest;
}

const bytes = (value: string) => Uint8Array.from(atob(value), char => char.charCodeAt(0));
const base64 = (value: ArrayBuffer | Uint8Array) =>
  btoa(Array.from((value instanceof Uint8Array ? value : new Uint8Array(value)), char => String.fromCharCode(char)).join(''));
const signed = ({ v, nonce, ciphertext }: Pick<Envelope, 'v' | 'nonce' | 'ciphertext'>) =>
  new TextEncoder().encode(`ubique-manifest\n${v}\n${nonce}\n${ciphertext}`);

export async function seal(manifest: Manifest, privateKey: string, aesKey: string): Promise<Envelope> {
  const key = await crypto.subtle.importKey('pkcs8', bytes(privateKey), 'Ed25519', false, ['sign']);
  const aes = await crypto.subtle.importKey('raw', bytes(aesKey), 'AES-GCM', false, ['encrypt']);
  if (bytes(aesKey).length !== 32) invalid();
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const clear = new TextEncoder().encode(JSON.stringify(validateManifest(manifest)));
  const ciphertext = await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, aes, clear);
  const envelope = { v: 1 as const, nonce: base64(nonce), ciphertext: base64(ciphertext) };
  return { ...envelope, signature: base64(await crypto.subtle.sign('Ed25519', key, signed(envelope))) };
}

export async function open(v: unknown, publicKey: string, aesKey: string): Promise<Manifest> {
  const { nonce, ciphertext, signature, v: version } = keys(v, 'v', 'nonce', 'ciphertext', 'signature');
  if (version !== 1) invalid();
  const envelope: Envelope = { v: 1, nonce: str(nonce, 16, 16), ciphertext: str(ciphertext, 128000), signature: str(signature, 88, 88) };
  const key = await crypto.subtle.importKey('spki', bytes(publicKey), 'Ed25519', false, ['verify']);
  if (!await crypto.subtle.verify('Ed25519', key, bytes(envelope.signature), signed(envelope))) invalid();
  if (bytes(aesKey).length !== 32) invalid();
  const aes = await crypto.subtle.importKey('raw', bytes(aesKey), 'AES-GCM', false, ['decrypt']);
  const clear = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: bytes(envelope.nonce) }, aes, bytes(envelope.ciphertext));
  return validateManifest(JSON.parse(new TextDecoder().decode(clear)));
}
