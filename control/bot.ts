import {
  allowedProviders, candidateKey, defaults, draftKey, placementNames, publishedKey,
  record, revisionKey, validateDraft,
} from './manifest.ts';
import type { Draft, Manifest, PlacementName } from './manifest.ts';
import { digest, totals } from './metrics.ts';
import { github, telegram } from './worker.ts';
import type { Env, Publication } from './worker.ts';

type Button = { text: string; callback_data: string } | { text: string; url: string };
type Menu = { text: string; rows: Button[][] };
type Message = { message_id: number; chat: { id: number; type: string }; from?: { id: number }; text?: string };
type Update = { message?: Message; callback_query?: { id: string; from: { id: number }; message?: Message; data?: string } };
const noData = 'داده در دسترس نیست';
const branch = 'master';
const labels: Record<PlacementName, string> = {
  androidBanner: 'Global Banner', androidInterstitial: 'Interstitial',
  desktopSidebar: 'Sidebar', desktopDashboard: 'Dashboard', desktopInterstitial: 'Interstitial',
};
const button = (text: string, callback_data: string): Button => ({ text, callback_data });
const link = (text: string, url: string): Button => ({ text, url });
const back = (to: string) => [button('‹ بازگشت', to)];
const page = (text: string, rows: Button[][], to = 'home'): Menu => ({ text, rows: [...rows, back(to)] });

function admins(env: Env): number[] {
  const ids = JSON.parse(env.TELEGRAM_ADMIN_IDS);
  if (!Array.isArray(ids) || !ids.length || !ids.every(Number.isSafeInteger)) throw new Error('Invalid admins');
  return ids;
}

async function ensure<T>(request: Promise<Response>): Promise<T> {
  const response = await request;
  if (!response.ok) throw new Error(`GitHub HTTP ${response.status}`);
  return await response.json() as T;
}

function draftDefaults(env: Env) {
  return defaults({
    ADIVERY_APP_ID: env.ADIVERY_APP_ID,
    ADIVERY_BANNER_PLACEMENT_ID: env.ADIVERY_BANNER_PLACEMENT_ID,
    ADIVERY_INTERSTITIAL_PLACEMENT_ID: env.ADIVERY_INTERSTITIAL_PLACEMENT_ID,
    ADS_INTERSTITIAL_COOLDOWN_SECONDS: env.ADS_INTERSTITIAL_COOLDOWN_SECONDS,
    ADS_MAX_INTERSTITIAL_DAILY: env.ADS_MAX_INTERSTITIAL_DAILY,
  });
}

function removeMeta(manifest: Manifest): Draft {
  const { schemaVersion: _schema, revision: _revision, publishedAt: _published, ...draft } = manifest;
  return draft;
}

async function queuePublish(env: Env, draft: Draft, chat: number, rollback?: number) {
  const candidate = crypto.randomUUID();
  await env.UBIQUE_KV.put(candidateKey(candidate), JSON.stringify({ draft: validateDraft(draft), chat, rollback }),
    { expirationTtl: 86400 });
  const result = await github(env, '/actions/workflows/control-manifest.yml/dispatches', 'POST', {
    ref: branch, inputs: { candidate },
  });
  if (!result.ok) throw new Error(`Publish dispatch HTTP ${result.status}`);
}

function setValue(draft: Draft, path: string, raw: string) {
  const parts = path.split('.');
  if (parts.some(key => !/^[\w -]{1,48}$/.test(key) || ['__proto__', 'prototype', 'constructor'].includes(key))) throw new Error();
  let object = record(draft);
  for (const part of parts.slice(0, -1)) {
    if (!Object.hasOwn(object, part)) throw new Error();
    object = record(object[part]);
  }
  object[parts.at(-1)!] = JSON.parse(raw);
  return validateDraft(draft);
}

function adsStats(data: Record<string, number>, placement?: PlacementName) {
  const count = (type: string) => Object.entries(data)
    .filter(([name]) => name.startsWith(`${type}:${placement ? `${placement}:` : ''}`))
    .reduce((sum, [, value]) => sum + value, 0);
  const measurable = Object.fromEntries(Object.entries(data).filter(([key]) => !key.endsWith(':aads')));
  const qualified = (type: string) => Object.entries(measurable)
    .filter(([name]) => name.startsWith(`${type}:${placement ? `${placement}:` : ''}`))
    .reduce((sum, [, value]) => sum + value, 0);
  const requests = qualified('adRequest');
  const ratio = (x: number) => requests ? `${(x * 100 / requests).toFixed(1)}% (نمونه‌گیری‌شده)` : noData;
  return `Impression: ${count('adImpression') || noData}\nFill Rate: ${ratio(qualified('adLoaded'))}\nError Rate: ${ratio(qualified('adError'))}\nRevenue: ${noData}`;
}

export async function bot(env: Env, input: unknown) {
  if (!input || typeof input !== 'object') return;
  const update = input as Update;
  const callback = update.callback_query;
  const message = callback?.message ?? update.message;
  const sender = callback?.from?.id ?? update.message?.from?.id;
  if (!message || !sender || message.chat.type !== 'private' || message.chat.id !== sender || !admins(env).includes(sender)) {
    if (callback?.id) await telegram(env, 'answerCallbackQuery', { callback_query_id: callback.id });
    return;
  }
  if (callback) {
    await telegram(env, 'answerCallbackQuery', { callback_query_id: callback.id }).catch(() => undefined);
    if (/^(publish|restore):/.test(callback.data || '')) {
      await telegram(env, 'editMessageReplyMarkup', {
        chat_id: message.chat.id, message_id: message.message_id,
        reply_markup: { inline_keyboard: [] },
      }).catch(() => undefined);
    }
  }
  let menu: Menu;
  try {
    menu = await route(env, message.chat.id, callback?.data || message.text || 'home');
  } catch {
    menu = page('عملیات انجام نشد. مقدار، دسترسی سرویس یا وضعیت Workflow را بررسی کنید.', []);
  }
  const payload = {
    chat_id: message.chat.id, text: menu.text.slice(0, 3900),
    reply_markup: { inline_keyboard: menu.rows },
  };
  if (callback) {
    await telegram(env, 'editMessageText', { ...payload, message_id: message.message_id });
  } else {
    await telegram(env, 'sendMessage', payload);
  }
}

async function route(env: Env, chat: number, action: string): Promise<Menu> {
  if (action === '/start' || action === '/panel' || action === 'home') {
    return { text: '🖥 Ubique Control Panel', rows: [
      [button('📢 تبلیغات', 'ads'), button('📱 برنامه', 'app')],
      [button('📊 مانیتورینگ', 'monitor'), button('⚙️ سیستم', 'system')],
    ] };
  }
  if (action === 'ads') return page('📢 Advertising', [
    [button('📱 Android', 'ads:android'), button('🖥 Desktop', 'ads:desktop')],
    [button('🎯 تبلیغات اختصاصی', 'campaigns'), button('📊 درآمد و عملکرد', 'adstats')],
    [button('⚙️ تنظیمات عمومی', 'ads:general')],
  ]);
  if (action === 'app') return page('📱 Application', [
    [button('🔄 نسخه‌ها و آپدیت', 'releases'), button('📣 اطلاعیه‌ها', 'announcements')],
    [button('🚩 Feature Flags', 'flags'), button('🔗 لینک‌های پشتیبانی', 'links')],
    [button('💬 Feedback', 'feedback'), button('🛠 Maintenance', 'maintenance')],
  ]);
  if (action === 'monitor') return page('📊 Monitoring', [
    [button('👥 نشست‌های فعال', 'sessions'), button('📱 پلتفرم‌ها و نسخه‌ها', 'versions')],
    [button('📢 عملکرد تبلیغات', 'adstats'), button('🐞 Crash Reports', 'crashes')],
    [button('⚠️ خطاها', 'errors'), button('⚙️ تنظیمات', 'monitorSettings')],
  ]);
  if (action === 'system') return page('⚙️ System', [
    [button('📦 Manifest', 'manifest'), button('📝 Draft', 'draft')],
    [button('🚀 Publish', 'publish'), button('↩️ Rollback', 'rollback')],
    [button('🐙 GitHub Actions', 'actions'), button('☁️ وضعیت سرویس', 'health')],
  ]);
  if (action === 'ads:android' || action === 'ads:desktop') return page('📢 Advertising',
    placementNames.filter(name => name.startsWith(action.split(':')[1]))
      .map(name => [button(labels[name], `placement:${name}`)]), 'ads');
  if (action === 'adstats') return page(adsStats(await totals(env)), [[link('گزارش رسمی AADS',
    'https://help.aads.com/en/article/how-to-download-daily-ad-unit-stats-in-xlsx-format-1xh9rx5/')]], 'ads');
  if (['sessions', 'versions', 'errors'].includes(action)) {
    const data = Object.entries(await totals(env));
    const sessions = data.filter(([name]) => name.startsWith('session:'));
    const errors = data.filter(([name]) => name.startsWith('adError:') || name === 'crash');
    const count = sessions.reduce((sum, [, count]) => sum + count, 0);
    const rows = action === 'errors' ? errors : sessions;
    return page(action === 'sessions' ?
      `نشست‌های مشاهده‌شده امروز (نمونه‌گیری‌شده): ${count || noData}\nآمار کاربران یکتا: ${noData}` :
      rows.map(([k, v]) => `${k}: ${v}`).join('\n') || noData, [], 'monitor');
  }
  if (['feedback', 'crashes'].includes(action)) {
    const prefix = action === 'feedback' ? 'feedback:' : 'crash:';
    const list = await env.UBIQUE_KV.list({ prefix, limit: 6 });
    const data = await Promise.all(list.keys.map(key => env.UBIQUE_KV.get<Record<string, string>>(key.name, 'json')));
    const summary = data.flatMap(item => item ? [
      `${item.platform} · ${item.version}\n${item.message ?? `${item.type}\n${item.stack}`}`,
    ] : []).join('\n\n');
    return page(`${summary || noData}${action === 'feedback' ? '\n/set feedback.enabled true' : ''}`, action == 'feedback' ? [[button('تغییر وضعیت', 'toggle:feedback')]] : [],
      action === 'feedback' ? 'app' : 'monitor');
  }
  if (action === 'actions') {
    const [flows, runs] = await Promise.all([
      ensure<{ workflows: { id: number; name: string; state: string }[] }>(github(env, '/actions/workflows?per_page=20')),
      ensure<{ workflow_runs: { id: number; name: string; status: string; conclusion: string | null }[] }>(
        github(env, '/actions/runs?per_page=6')),
    ]);
    return page([
      ...flows.workflows.filter(w => w.state === 'active').map(w => `${w.name} — ${w.id}`), '',
      ...runs.workflow_runs.map(r => `${r.name}: ${r.conclusion || r.status}`), '',
      '/run WORKFLOW_ID {"input":"value"}',
    ].join('\n'), runs.workflow_runs.slice(0, 4).map(r =>
      [link(`${r.name} · ${r.conclusion || r.status}`, `https://github.com/${env.GITHUB_REPOSITORY}/actions/runs/${r.id}`)]), 'system');
  }
  if (action.startsWith('/run ')) {
    const match = action.match(/^\/run (\d{1,15})(?: (.{2,2000}))?$/s);
    if (!match) throw new Error();
    const flow = await ensure<{ path: string; state: string }>(github(env, `/actions/workflows/${match[1]}`));
    const runs = record(JSON.parse(match[2] || '{}'));
    if (flow.state !== 'active' || flow.path.endsWith('/control-manifest.yml')) throw new Error();
    if (flow.path.endsWith('/release.yml')) runs.publish_release = false;
    const response = await github(env, `/actions/workflows/${match[1]}/dispatches`, 'POST', { ref: branch, inputs: runs });
    if (!response.ok) throw new Error();
    return page('درخواست Workflow دریافت شد.', [], 'actions');
  }
  const draft = validateDraft(await env.UBIQUE_KV.get<Draft>(draftKey, 'json') ?? draftDefaults(env));
  if (action.startsWith('/set ')) {
    const match = action.match(/^\/set ([\w. -]{1,100}?) (.+)$/s);
    if (!match || match[2].length > 4000) throw new Error();
    const path = match[1];
    await env.UBIQUE_KV.put(draftKey, JSON.stringify(setValue(draft, path, match[2])));
    return page('Draft ذخیره شد.', [[button('📝 پیش‌نمایش', 'draft')]], 'system');
  }
  if (action === 'manifest' || action === 'draft' || action === 'health' || action === 'rollback' || action === 'publish' ||
      action.startsWith('publish:') || action.startsWith('rollback:') || action.startsWith('restore:')) {
    const published = await env.UBIQUE_KV.get<Publication>(publishedKey, 'json');
    const info = published ? `Revision ${published.manifest.revision}\n${published.manifest.publishedAt}` : noData;
    const hash = (await digest(JSON.stringify(draft))).slice(0, 16);
    const changed = !published || JSON.stringify(draft) !== JSON.stringify(removeMeta(published.manifest));
    if (action === 'manifest' || action === 'health') return page(
      `Worker و KV پاسخ می‌دهند.\n${info}\nDraft: ${changed ? 'منتشر نشده' : 'همگام'}`, [], 'system');
    if (action === 'draft') return page(`📝 Draft · ${hash}\n${JSON.stringify(draft, null, 2).slice(0, 3520)}`,
      [[button('🚀 Publish', 'publish')]], 'system');
    if (action === 'publish') return page('انتشار همین Draft را تأیید می‌کنید؟',
      [[button('تأیید انتشار', `publish:${hash}`)]], 'system');
    if (action.startsWith('publish:')) {
      if (action !== `publish:${hash}` || !changed) throw new Error();
      await queuePublish(env, draft, chat);
      return page('درخواست پذیرفته شد. نتیجه پس از Deploy و بررسی نسخهٔ عمومی ارسال می‌شود.',
        [[button('🐙 وضعیت Workflow', 'actions')]], 'system');
    }
    const revisions = published?.history ?? [];
    if (action === 'rollback') return page('Revision برای بازیابی', revisions.map(rev => [button(String(rev), `rollback:${rev}`)]), 'system');
    const rev = Number(action.split(':')[1]);
    if (!revisions.includes(rev)) throw new Error();
    if (action.startsWith('rollback:')) return page(`بازگشت به Revision ${rev} با شمارهٔ انتشار جدید؟`,
      [[button('تأیید Rollback', `restore:${rev}`)]], 'rollback');
    const old = await env.UBIQUE_KV.get<Manifest>(revisionKey(rev), 'json');
    if (!old) throw new Error();
    await queuePublish(env, removeMeta(old), chat, rev);
    return page('درخواست Rollback ثبت شد. نتیجهٔ انتشار جداگانه ارسال می‌شود.', [], 'system');
  }
  if (action.startsWith('toggle:') || action.startsWith('rotate:')) {
    const [operation, target] = action.split(':');
    if (target === 'ads') draft.ads.enabled = !draft.ads.enabled;
    else if (target === 'feedback') draft.feedback.enabled = !draft.feedback.enabled;
    else if (target === 'monitoring') draft.monitoring.enabled = !draft.monitoring.enabled;
    else if (target === 'maintenance') draft.maintenance.enabled = !draft.maintenance.enabled;
    else if (target === 'aads-android') draft.providers.aads.androidBanner = !draft.providers.aads.androidBanner;
    else if (target === 'aads-desktop') draft.providers.aads.desktop = !draft.providers.aads.desktop;
    else {
      const name = target as PlacementName;
      if (!placementNames.includes(name)) throw new Error();
      const p = draft.ads.placements[name];
      if (operation === 'rotate') {
        const choices = allowedProviders[name];
        const provider = choices[(choices.indexOf(p.priority[0]) + 1) % choices.length];
        p.priority = provider === 'none' ? ['none'] : [provider, ...p.priority.filter(x => x !== provider)].slice(0, 3);
      } else p.enabled = !p.enabled;
    }
    await env.UBIQUE_KV.put(draftKey, JSON.stringify(validateDraft(draft)));
    if (target === 'ads' || target.startsWith('aads-')) return adsGeneral(draft);
    if (target === 'feedback') return page(`Feedback: ${draft.feedback.enabled}`, [[button('تغییر وضعیت', 'toggle:feedback')]], 'app');
    if (target === 'maintenance') return maintenance(draft);
    if (target === 'monitoring') return monitoring(draft);
    return placement(env, draft, target as PlacementName);
  }
  if (action === 'ads:general') return adsGeneral(draft);
  if (action === 'maintenance') return maintenance(draft);
  if (action === 'monitorSettings') return monitoring(draft);
  if (action.startsWith('placement:') && placementNames.includes(action.split(':')[1] as PlacementName)) {
    return placement(env, draft, action.split(':')[1] as PlacementName);
  }
  if (action === 'releases') {
    const releases = await ensure<{ tag_name: string; html_url: string }[]>(github(env, '/releases?per_page=5'));
    return page(`آخرین Release: ${releases[0]?.tag_name ?? noData}\nپیشنهادی: ${draft.update.recommended || noData}\nحداقل: ${draft.update.minimum || noData}\n/set update.recommended "26.11.9"\n/set update.minimum "26.11.9"`,
      releases.slice(0, 3).map(r => [link(r.tag_name, r.html_url)]), 'app');
  }
  if (action === 'announcements') return page(`${JSON.stringify(draft.announcements)}\n/set announcements [{"id":"news","title":"Title","message":"Text","endsAt":"2027-01-01T00:00:00Z"}]`, [], 'app');
  if (action === 'flags') return page(`${JSON.stringify(draft.featureFlags)}\n/set featureFlags {"announcements":true,"directAds":true,"aads":true,"adivery":true}`, [], 'app');
  if (action === 'links') return page(`${JSON.stringify(draft.supportLinks)}\n/set supportLinks {"Support":"https://example.com"}`, [], 'app');
  if (action === 'campaigns') return page(`${Object.keys(draft.campaigns).join(', ') || noData}\n/set campaigns.my-ad {"title":"Title","description":"Text","imageUrl":"","targetUrl":"https://example.com","buttonText":"Open","platform":"android","placement":"androidBanner","startAt":"2026-01-01T00:00:00Z","endAt":"2027-01-01T00:00:00Z","enabled":true}`, [], 'ads');
  return page('برای شروع /panel را بزنید.', []);
}

function adsGeneral(draft: Draft) {
  return page(`تبلیغات: ${draft.ads.enabled}\nAADS Android: ${draft.providers.aads.androidBanner}\nAADS Desktop: ${draft.providers.aads.desktop}`, [
    [button('تغییر وضعیت تبلیغات', 'toggle:ads')],
    [button('AADS Android', 'toggle:aads-android'), button('AADS Desktop', 'toggle:aads-desktop')],
  ], 'ads');
}

function maintenance(draft: Draft) {
  return page(`Maintenance: ${draft.maintenance.enabled}\n${draft.maintenance.message}\n/set maintenance.message "متن اطلاعیه"`,
    [[button('تغییر وضعیت', 'toggle:maintenance')]], 'app');
}

function monitoring(draft: Draft) {
  return page(`Monitoring: ${draft.monitoring.enabled}\nSample rate: ${draft.monitoring.sampleRate}\n/set monitoring.sampleRate 0.25`,
    [[button('تغییر وضعیت', 'toggle:monitoring')]], 'monitor');
}

async function placement(env: Env, draft: Draft, name: PlacementName) {
  const p = draft.ads.placements[name];
  const prefix = `ads.placements.${name}`;
  return page(`${labels[name]} · ${p.enabled ? 'فعال' : 'غیرفعال'}\nProvider: ${p.priority[0]}\nFallback: ${p.priority.slice(1).join(', ') || 'none'}\nCooldown: ${p.cooldownSeconds}s · Daily Limit: ${p.dailyLimit}\nCampaign: ${p.campaign || 'none'}\n${adsStats(await totals(env), name)}\n\n/set ${prefix}.priority ${JSON.stringify(p.priority)}\n/set ${prefix}.cooldownSeconds ${p.cooldownSeconds}\n/set ${prefix}.dailyLimit ${p.dailyLimit}\n/set ${prefix}.campaign "${p.campaign}"`, [
    [button('تغییر وضعیت', `toggle:${name}`), button('تغییر Provider', `rotate:${name}`)],
  ], name.startsWith('android') ? 'ads:android' : 'ads:desktop');
}
