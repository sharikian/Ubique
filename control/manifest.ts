export const placementNames = [
  'androidBanner', 'androidInterstitial', 'desktopSidebar',
  'desktopDashboard', 'desktopInterstitial',
] as const;
export type PlacementName = typeof placementNames[number];
export type Provider = 'aads' | 'adivery' | 'direct' | 'none';
export type Placement = {
  enabled: boolean;
  priority: Provider[];
  cooldownSeconds: number;
  dailyLimit: number;
  campaign: string;
};
export type Campaign = {
  title: string; description: string; imageUrl: string;
  targetUrl: string; buttonText: string; platform: 'android' | 'desktop';
  placement: PlacementName; startAt: string; endAt: string; enabled: boolean;
};
export type Announcement = {
  id: string; title: string; message: string; endsAt: string; enabled: boolean;
  display: 'notification' | 'popup' | 'both'; restrictClose: boolean; waitSeconds: number;
  audience: 'all' | 'android' | 'windows' | 'linux' | 'macos';
  minimumVersion: string; maximumVersion: string;
  frequency: 'once' | 'everyLaunch'; link: string; createdAt: string;
  maxDisplays?: number;
};
export type ManagedSubscription = {
  id: string; name: string; url: string; enabled: boolean;
  mode: 'optional' | 'automatic'; audience: 'all' | 'android' | 'windows' | 'linux' | 'macos';
};
export type Draft = {
  ads: { enabled: boolean; placements: Record<PlacementName, Placement> };
  providers: {
    aads: { androidBanner: boolean; desktop: boolean };
    adivery: { appId: string; bannerId: string; interstitialId: string };
  };
  campaigns: Record<string, Campaign>;
  featureFlags: Record<string, boolean>;
  announcements: Announcement[];
  subscriptions: ManagedSubscription[];
  update: { recommended: string; minimum: string };
  maintenance: { enabled: boolean; message: string };
  feedback: { enabled: boolean };
  crashReports: { enabled: boolean };
  monitoring: { enabled: boolean; sampleRate: number };
  supportLinks: Record<string, string>;
  syncIntervalMinutes: number;
};
export type Manifest = Draft & { schemaVersion: 1; revision: number; publishedAt: string };
export type Envelope = { v: 1; nonce: string; ciphertext: string; signature: string };

export const draftKey = 'control:draft';
export const publishedKey = 'control:published';
export const candidateKey = (id: string) => `control:candidate:${id}`;
export const revisionKey = (revision: number) => `control:revision:${revision}`;
export const cachedEnvelopeKey = 'control:manifest:envelope';
export const allowedProviders: Record<PlacementName, Provider[]> = {
  androidBanner: ['aads', 'adivery', 'direct', 'none'],
  androidInterstitial: ['adivery', 'direct', 'none'],
  desktopSidebar: ['aads', 'direct', 'none'],
  desktopDashboard: ['aads', 'direct', 'none'],
  desktopInterstitial: ['direct', 'none'],
};
export const consumedFeatureFlags = ['announcements', 'aads', 'adivery', 'directAds'] as const;

type ManifestDefaults = Partial<Record<
  'ADS_INTERSTITIAL_COOLDOWN_SECONDS' | 'ADS_MAX_INTERSTITIAL_DAILY' |
  'AADS_ANDROID_BANNER_ID' | 'AADS_ANDROID_BANNER_URL' |
  'AADS_DESKTOP_SIDEBAR_ID' | 'AADS_DESKTOP_SIDEBAR_URL' |
  'AADS_DESKTOP_DASHBOARD_ID' | 'AADS_DESKTOP_DASHBOARD_URL' |
  'ADIVERY_APP_ID' | 'ADIVERY_BANNER_PLACEMENT_ID' | 'ADIVERY_INTERSTITIAL_PLACEMENT_ID', string>>;

export function configuredAdProviders(env: ManifestDefaults): Draft['providers'] {
  const ready = (id?: string, url?: string) => {
    try { return Boolean(id && /^\d+$/.test(id) && url && new URL(url).protocol === 'https:'); }
    catch { return false; }
  };
  return {
    aads: {
      androidBanner: ready(env.AADS_ANDROID_BANNER_ID, env.AADS_ANDROID_BANNER_URL),
      desktop: ready(env.AADS_DESKTOP_SIDEBAR_ID, env.AADS_DESKTOP_SIDEBAR_URL) ||
        ready(env.AADS_DESKTOP_DASHBOARD_ID, env.AADS_DESKTOP_DASHBOARD_URL),
    },
    adivery: {
      appId: env.ADIVERY_APP_ID || '', bannerId: env.ADIVERY_BANNER_PLACEMENT_ID || '',
      interstitialId: env.ADIVERY_INTERSTITIAL_PLACEMENT_ID || '',
    },
  };
}

export function defaults(env: ManifestDefaults): Draft {
  return {
    ads: {
      enabled: false,
      placements: Object.fromEntries(placementNames.map(name => {
        const interstitial = name.endsWith('Interstitial');
        return [name, {
          enabled: false, priority: allowedProviders[name].slice(0, 2), campaign: '',
          cooldownSeconds: interstitial ? Number(env.ADS_INTERSTITIAL_COOLDOWN_SECONDS || 900) : 0,
          dailyLimit: interstitial ? Number(env.ADS_MAX_INTERSTITIAL_DAILY || 3) : 0,
        }];
      })) as Record<PlacementName, Placement>,
    },
    providers: configuredAdProviders(env),
    campaigns: {},
    featureFlags: Object.fromEntries(consumedFeatureFlags.map(name => [name, true])),
    announcements: [], subscriptions: [],
    update: { recommended: '', minimum: '' },
    maintenance: { enabled: false, message: '' },
    feedback: { enabled: false }, crashReports: { enabled: false },
    monitoring: { enabled: false, sampleRate: 1 },
    supportLinks: { GitHub: 'https://github.com/sharikian/Ubique' }, syncIntervalMinutes: 30,
  };
}

export function record(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) invalid();
  return value as Record<string, unknown>;
}

function invalid(): never { throw new Error('Invalid manifest data'); }
const object = (value: unknown) => value && typeof value === 'object' && !Array.isArray(value)
  ? value as Record<string, unknown> : {};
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
  if (Object.keys(obj).length > limit || Object.keys(obj).some(k =>
    !/^[\w .-]{1,48}$/.test(k) || ['__proto__', 'constructor', 'prototype'].includes(k))) invalid();
  return obj;
}
function https(v: unknown, optional = false) {
  const text = str(v, 2000);
  if (optional && !text) return;
  const url = new URL(text);
  if (url.protocol !== 'https:' || url.username || url.password) invalid();
}
function timestamp(v: unknown, optional = false) {
  const text = str(v, 32);
  if (optional && !text) return;
  if (!Number.isFinite(Date.parse(text)) || !text.endsWith('Z')) invalid();
}
function range(v: unknown, low: number, high: number, integer = true) {
  if (typeof v !== 'number' || !Number.isFinite(v) || v < low || v > high ||
      (integer && !Number.isInteger(v))) invalid();
  return v;
}
function id(v: unknown) {
  if (!/^[\w-]{1,80}$/.test(str(v, 80, 1))) invalid();
}
function supportedVersion(value: unknown) {
  const version = str(value, 30);
  if (version && !/^\d+\.\d+\.\d+$/.test(version)) invalid();
}

export function normalizeDraft(value: unknown, env: ManifestDefaults): Draft {
  const source = object(value);
  const base = defaults(env);
  const ads = object(source.ads);
  const sourcePlacements = object(ads.placements);
  const placements = Object.fromEntries(placementNames.map(name => {
    const stored = object(sourcePlacements[name]);
    const priority = Array.isArray(stored.priority) ? stored.priority.slice(0, 2) : base.ads.placements[name].priority;
    return [name, { ...base.ads.placements[name], ...stored, priority }];
  })) as Record<PlacementName, Placement>;
  const providers = object(source.providers);
  const legacyAnnouncements = Array.isArray(source.announcements) ? source.announcements : [];
  const announcements: Announcement[] = legacyAnnouncements.map((raw, index) => {
    const item = object(raw);
    const createdAt = typeof item.createdAt === 'string' ? item.createdAt : new Date(0).toISOString();
    return {
      id: typeof item.id === 'string' ? item.id : `legacy-${index + 1}`,
      title: typeof item.title === 'string' ? item.title : '',
      message: typeof item.message === 'string' ? item.message : '',
      endsAt: typeof item.endsAt === 'string' ? item.endsAt : '',
      enabled: typeof item.enabled === 'boolean' ? item.enabled : true,
      display: item.display === 'notification' || item.display === 'popup' ? item.display : 'both',
      restrictClose: typeof item.restrictClose === 'boolean' ? item.restrictClose : true,
      waitSeconds: typeof item.waitSeconds === 'number' ? item.waitSeconds : 8,
      audience: ['android', 'windows', 'linux', 'macos'].includes(String(item.audience))
        ? item.audience as Announcement['audience'] : 'all',
      minimumVersion: typeof item.minimumVersion === 'string' ? item.minimumVersion : '',
      maximumVersion: typeof item.maximumVersion === 'string' ? item.maximumVersion : '',
      frequency: item.frequency === 'everyLaunch' ? 'everyLaunch' : 'once',
      maxDisplays: typeof item.maxDisplays === 'number' ? item.maxDisplays : item.frequency === 'everyLaunch' ? 0 : 1,
      link: typeof item.link === 'string' ? item.link : '', createdAt,
    };
  });
  const oldSubscriptions = Array.isArray(source.subscriptions) ? source.subscriptions : [];
  const subscriptions = oldSubscriptions.map((raw, index) => {
    const item = object(raw);
    return {
      id: typeof item.id === 'string' ? item.id : `legacy-sub-${index + 1}`,
      name: typeof item.name === 'string' ? item.name : '',
      url: typeof item.url === 'string' ? item.url : '',
      enabled: typeof item.enabled === 'boolean' ? item.enabled : true,
      mode: item.mode === 'automatic' ? 'automatic' as const : 'optional' as const,
      audience: ['android', 'windows', 'linux', 'macos'].includes(String(item.audience))
        ? item.audience as ManagedSubscription['audience'] : 'all' as const,
    };
  });
  const monitoring = object(source.monitoring);
  const draft: Draft = {
    ads: { enabled: typeof ads.enabled === 'boolean' ? ads.enabled : base.ads.enabled, placements },
    providers: {
      aads: { ...base.providers.aads, ...object(providers.aads) } as Draft['providers']['aads'],
      adivery: { ...base.providers.adivery, ...object(providers.adivery) } as Draft['providers']['adivery'],
    },
    campaigns: object(source.campaigns) as Record<string, Campaign>,
    featureFlags: { ...base.featureFlags, ...object(source.featureFlags) } as Record<string, boolean>,
    announcements, subscriptions,
    update: { ...base.update, ...object(source.update) } as Draft['update'],
    maintenance: { ...base.maintenance, ...object(source.maintenance) } as Draft['maintenance'],
    feedback: { ...base.feedback, ...object(source.feedback) } as Draft['feedback'],
    crashReports: { ...base.crashReports, ...object(source.crashReports) } as Draft['crashReports'],
    monitoring: {
      enabled: typeof monitoring.enabled === 'boolean' ? monitoring.enabled : base.monitoring.enabled,
      sampleRate: typeof monitoring.sampleRate === 'number' ? monitoring.sampleRate : 1,
    },
    supportLinks: { ...base.supportLinks, ...object(source.supportLinks) } as Record<string, string>,
    syncIntervalMinutes: typeof source.syncIntervalMinutes === 'number' ? source.syncIntervalMinutes : 30,
  };
  return validateDraft(draft);
}

export function validateDraft(v: unknown): Draft {
  const root = keys(v, 'ads', 'providers', 'campaigns', 'featureFlags', 'announcements', 'subscriptions',
    'update', 'maintenance', 'feedback', 'crashReports', 'monitoring', 'supportLinks', 'syncIntervalMinutes');
  range(root.syncIntervalMinutes, 5, 360);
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
    if (!Array.isArray(priority) || priority.length < 1 || priority.length > 2 ||
        new Set(priority).size !== priority.length ||
        (priority.includes('none') && priority.at(-1) !== 'none') ||
        priority.some(x => !allowedProviders[name].includes(x))) invalid();
  }
  const providers = keys(root.providers, 'aads', 'adivery');
  Object.values(keys(providers.aads, 'androidBanner', 'desktop')).forEach(bool);
  Object.values(keys(providers.adivery, 'appId', 'bannerId', 'interstitialId')).forEach(value => str(value, 80));
  for (const raw of Object.values(campaigns)) {
    const c = keys(raw, 'title', 'description', 'imageUrl', 'targetUrl', 'buttonText', 'platform', 'placement', 'startAt', 'endAt', 'enabled');
    str(c.title, 80, 1); str(c.description, 240); str(c.buttonText, 32, 1);
    https(c.imageUrl, true); https(c.targetUrl); bool(c.enabled);
    const placement = c.placement as PlacementName;
    if (!placementNames.includes(placement) ||
        c.platform !== (placement.startsWith('android') ? 'android' : 'desktop') ||
        Date.parse(str(c.startAt, 32, 20)) >= Date.parse(str(c.endAt, 32, 20))) invalid();
    timestamp(c.startAt); timestamp(c.endAt);
  }
  const flags = map(root.featureFlags, consumedFeatureFlags.length);
  if (Object.keys(flags).some(key => !consumedFeatureFlags.includes(key as typeof consumedFeatureFlags[number]))) invalid();
  Object.values(flags).forEach(bool);
  if (!Array.isArray(root.announcements) || root.announcements.length > 32) invalid();
  const announcementIds = new Set<string>();
  for (const raw of root.announcements) {
    const rawNotice = record(raw);
    const a = keys(raw, 'id', 'title', 'message', 'endsAt', 'enabled', 'display', 'restrictClose', 'waitSeconds',
      'audience', 'minimumVersion', 'maximumVersion', 'frequency', 'link', 'createdAt',
      ...('maxDisplays' in rawNotice ? ['maxDisplays'] : []));
    const key = str(a.id, 80, 1); id(key); if (announcementIds.has(key)) invalid(); announcementIds.add(key);
    str(a.title, 80, 1); str(a.message, 1000, 1); timestamp(a.endsAt, true); timestamp(a.createdAt);
    bool(a.enabled); bool(a.restrictClose); range(a.waitSeconds, 0, 60);
    if (!['notification', 'popup', 'both'].includes(String(a.display)) ||
        !['all', 'android', 'windows', 'linux', 'macos'].includes(String(a.audience)) ||
        !['once', 'everyLaunch'].includes(String(a.frequency))) invalid();
    supportedVersion(a.minimumVersion); supportedVersion(a.maximumVersion); https(a.link, true);
    if ('maxDisplays' in a) range(a.maxDisplays, 0, 10);
  }
  if (!Array.isArray(root.subscriptions) || root.subscriptions.length > 32) invalid();
  const subscriptionIds = new Set<string>();
  for (const raw of root.subscriptions) {
    const s = keys(raw, 'id', 'name', 'url', 'enabled', 'mode', 'audience');
    const key = str(s.id, 80, 1); id(key); if (subscriptionIds.has(key)) invalid(); subscriptionIds.add(key);
    str(s.name, 64, 1); https(s.url); bool(s.enabled);
    if (!['optional', 'automatic'].includes(String(s.mode)) ||
        !['all', 'android', 'windows', 'linux', 'macos'].includes(String(s.audience))) invalid();
  }
  const update = keys(root.update, 'recommended', 'minimum');
  for (const value of Object.values(update)) supportedVersion(value);
  const maintenance = keys(root.maintenance, 'enabled', 'message');
  bool(maintenance.enabled); str(maintenance.message, 500);
  bool(keys(root.feedback, 'enabled').enabled);
  bool(keys(root.crashReports, 'enabled').enabled);
  const monitoring = keys(root.monitoring, 'enabled', 'sampleRate');
  bool(monitoring.enabled); range(monitoring.sampleRate, 0.01, 1, false);
  Object.values(map(root.supportLinks, 8)).forEach(value => https(value));
  return v as Draft;
}

export function validateManifest(v: unknown): Manifest {
  const { schemaVersion, revision, publishedAt, ...draft } = record(v);
  if (schemaVersion !== 1) invalid();
  const validatedRevision = range(revision, 1, Number.MAX_SAFE_INTEGER);
  timestamp(publishedAt);
  return {
    ...normalizeDraft(draft, {}), schemaVersion: 1, revision: validatedRevision, publishedAt: str(publishedAt, 32, 20),
  };
}

const bytes = (value: string) => Uint8Array.from(atob(value), char => char.charCodeAt(0));
const base64 = (value: ArrayBuffer | Uint8Array) =>
  btoa(Array.from(value instanceof Uint8Array ? value : new Uint8Array(value), char => String.fromCharCode(char)).join(''));
const signed = ({ v, nonce, ciphertext }: Pick<Envelope, 'v' | 'nonce' | 'ciphertext'>) =>
  new TextEncoder().encode(`ubique-manifest\n${v}\n${nonce}\n${ciphertext}`);

export async function seal(manifest: Manifest, privateKey: string, aesKey: string): Promise<Envelope> {
  const key = await crypto.subtle.importKey('pkcs8', bytes(privateKey), 'Ed25519', false, ['sign']);
  const rawAes = bytes(aesKey);
  if (rawAes.length !== 32) invalid();
  const aes = await crypto.subtle.importKey('raw', rawAes, 'AES-GCM', false, ['encrypt']);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const clear = new TextEncoder().encode(JSON.stringify(validateManifest(manifest)));
  const ciphertext = await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, aes, clear);
  const envelope = { v: 1 as const, nonce: base64(nonce), ciphertext: base64(ciphertext) };
  return { ...envelope, signature: base64(await crypto.subtle.sign('Ed25519', key, signed(envelope))) };
}

export async function open(v: unknown, publicKey: string, aesKey: string): Promise<Manifest> {
  const { nonce, ciphertext, signature, v: version } = keys(v, 'v', 'nonce', 'ciphertext', 'signature');
  if (version !== 1) invalid();
  const envelope: Envelope = {
    v: 1, nonce: str(nonce, 16, 16), ciphertext: str(ciphertext, 128000),
    signature: str(signature, 88, 88),
  };
  const key = await crypto.subtle.importKey('spki', bytes(publicKey), 'Ed25519', false, ['verify']);
  if (!await crypto.subtle.verify('Ed25519', key, bytes(envelope.signature), signed(envelope))) invalid();
  const rawAes = bytes(aesKey);
  if (rawAes.length !== 32) invalid();
  const aes = await crypto.subtle.importKey('raw', rawAes, 'AES-GCM', false, ['decrypt']);
  const clear = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: bytes(envelope.nonce) }, aes,
    bytes(envelope.ciphertext));
  return validateManifest(JSON.parse(new TextDecoder().decode(clear)));
}
