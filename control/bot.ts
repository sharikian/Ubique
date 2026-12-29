import {
  allowedProviders, consumedFeatureFlags, placementNames, record, str,
} from './manifest.ts';
import type { Announcement, Campaign, Draft, ManagedSubscription, PlacementName, Provider } from './manifest.ts';
import type { D1Statement } from './database.ts';
import {
  controlState, restoreRevision, revisionList, updateManifest,
} from './database.ts';
import { adStats, crashItem, crashList, feedbackItem, feedbackList, feedbackUnread, newCrashCount, setCrashRead,
  setFeedbackRead, deleteFeedback, userStats, installationList, growthSeries, noticeReach, routeStats } from './metrics.ts';
import type { ChartKind, Period } from './metrics.ts';
import { github, telegram, TelegramApiError } from './worker.ts';
import type { Env } from './worker.ts';
import { growthChart } from './growth_chart.ts';

type Button = { text: string; callback_data: string } | { text: string; url: string } |
  { text: string; switch_inline_query_current_chat: string };
type Menu = { text: string; rows: Button[][] };
type Message = { message_id: number; chat: { id: number; type: string }; from?: { id: number }; text?: string; reply_to_message?: { message_id: number } };
type Callback = { id: string; from: { id: number }; message?: Message; inline_message_id?: string; data?: string };
type InlineQuery = { id: string; from: { id: number }; query: string; offset?: string };
type Update = { update_id?: number; message?: Message; callback_query?: Callback; inline_query?: InlineQuery };
type AdminState = {
  admin_id: string; chat_id: string; menu_message_id: number; action: string; entity_id: string;
  expected_input: string; temporary_data: string; expires_at: number;
};
type ButtonData = { text: string; callback_data: string };
type AnnouncementDraft = Omit<Announcement, 'createdAt'> & { createdAt?: string };
type Release = { tag_name: string; name: string; html_url: string; body: string; draft: boolean; prerelease: boolean; published_at: string };
type WorkflowRun = { id: number; name: string; status: string; conclusion: string | null; html_url: string; run_number: number };
type WorkflowData = {
  workflows: { id: number; name: string; state: string; path: string }[];
  workflow_runs: WorkflowRun[];
};

const noData = 'داده در دسترس نیست';
const stateTtl = 15 * 60_000;
const menuPageSize = 8;
const callbackBytes = new TextEncoder();
const names: Record<PlacementName, string> = {
  androidBanner: 'Android Dashboard Banner', androidInterstitial: 'Android Interstitial',
  desktopSidebar: 'Desktop Compact Banner', desktopDashboard: 'Desktop Dashboard',
  desktopInterstitial: 'Desktop Interstitial',
};
const providerName: Record<Provider, string> = { aads: 'AADS', adivery: 'Adivery', direct: 'Direct', none: 'None' };
const b = (text: string, callback_data: string): ButtonData => ({ text, callback_data });
const urlButton = (text: string, url: string): Button => ({ text, url });
const inlineButton = (text: string, query: string): Button => ({ text, switch_inline_query_current_chat: query });
const page = (text: string, rows: Button[][], back: string, home = true): Menu => ({
  text, rows: [...rows, [b('‹ بازگشت', back), ...(home ? [b('⌂ خانه', 'home')] : [])]],
});
const readOffset = (value: string | undefined) => value && /^\d{1,6}$/.test(value) ? Number(value) : 0;
const nav = (action: string, offset: number, more: boolean): Button[][] => {
  const row = [
    ...(offset > 0 ? [b('‹ قبلی', `${action}:${Math.max(0, offset - menuPageSize)}`)] : []),
    ...(more ? [b('بعدی ›', `${action}:${offset + menuPageSize}`)] : []),
  ];
  return row.length ? [row] : [];
};
const formatNumber = (value: number) => new Intl.NumberFormat('en-US', { maximumFractionDigits: 0 }).format(value);
const percent = (value: number | null) => value === null ? noData : `${value >= 0 ? '+' : ''}${value.toFixed(1)}%`;
const dateText = (value: string) => value ? value.replace('T', ' ').replace(/\.\d+Z$/, ' UTC').replace(/Z$/, ' UTC') : noData;
const json = <T>(value: string, fallback: T): T => { try { return JSON.parse(value) as T; } catch { return fallback; } };

function admins(env: Env): number[] {
  const ids = JSON.parse(env.TELEGRAM_ADMIN_IDS);
  if (!Array.isArray(ids) || !ids.length || !ids.every(Number.isSafeInteger)) throw new Error('Invalid admin allowlist');
  return ids;
}

async function ensure<T>(request: Promise<Response>): Promise<T> {
  const response = await request;
  if (!response.ok) throw new Error(`GitHub API HTTP ${response.status}`);
  return await response.json() as T;
}

async function getState(env: Env, admin: number): Promise<AdminState | null> {
  const state = await env.DB.prepare('SELECT * FROM admin_states WHERE admin_id = ?')
    .bind(String(admin)).first<AdminState>();
  if (!state || state.expires_at <= Date.now()) {
    if (state) await clearState(env, admin);
    return null;
  }
  return state;
}

async function saveState(env: Env, state: AdminState) {
  await env.DB.prepare(`INSERT INTO admin_states
    (admin_id, chat_id, menu_message_id, action, entity_id, expected_input, temporary_data, expires_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(admin_id) DO UPDATE SET chat_id = excluded.chat_id, menu_message_id = excluded.menu_message_id,
      action = excluded.action, entity_id = excluded.entity_id, expected_input = excluded.expected_input,
      temporary_data = excluded.temporary_data, expires_at = excluded.expires_at, updated_at = excluded.updated_at`)
    .bind(state.admin_id, state.chat_id, state.menu_message_id, state.action, state.entity_id,
      state.expected_input, state.temporary_data, state.expires_at, new Date().toISOString()).run();
}

async function clearState(env: Env, admin: number) {
  await env.DB.prepare('DELETE FROM admin_states WHERE admin_id = ?').bind(String(admin)).run();
}

async function rememberPanel(env: Env, admin: number, chat: number, messageId: number) {
  await env.DB.prepare(`INSERT INTO telegram_panels (admin_id,message_id) VALUES (?,?)
    ON CONFLICT(admin_id) DO UPDATE SET message_id=excluded.message_id WHERE message_id<>excluded.message_id`)
    .bind(String(admin), messageId).run();
  const current = await env.DB.prepare('SELECT * FROM admin_states WHERE admin_id = ?')
    .bind(String(admin)).first<AdminState>();
  if (current && current.expires_at > Date.now() && current.action !== 'idle') {
    await saveState(env, {
      ...current, chat_id: String(chat), menu_message_id: messageId, expires_at: Date.now() + stateTtl,
    });
    return;
  }
  await saveState(env, {
    admin_id: String(admin), chat_id: String(chat), menu_message_id: messageId, action: 'idle',
    entity_id: '', expected_input: '', temporary_data: '{}', expires_at: Date.now() + stateTtl,
  });
}

async function deleteChatMessage(env: Env, chat: number, messageId?: number) {
  if (!messageId) return;
  await telegram(env, 'deleteMessage', { chat_id: chat, message_id: messageId }).catch(() => undefined);
}

async function show(env: Env, admin: number, chat: number, menu: Menu, messageId?: number) {
  const aliases: D1Statement[] = [];
  const keyboard = menu.rows.filter(row => row.length).map(row => row.map(button => {
    if (!('callback_data' in button) || callbackBytes.encode(button.callback_data).length <= 64) return button;
    const token = crypto.randomUUID();
    aliases.push(env.DB.prepare('INSERT INTO inline_actions (token, admin_id, item_type, item_id, expires_at) VALUES (?, ?, ?, ?, ?)')
      .bind(token, String(admin), 'menu', button.callback_data, Date.now() + 7 * 86400_000));
    return b(button.text, `menu:${token}`);
  }));
  if (aliases.length) await env.DB.batch(aliases);
  const payload = {
    chat_id: chat, text: menu.text.slice(0, 3900),
    reply_markup: { inline_keyboard: keyboard },
    disable_web_page_preview: true,
  };
  if (messageId) {
    try {
      await telegram(env, 'editMessageText', { ...payload, message_id: messageId });
      await rememberPanel(env, admin, chat, messageId);
      return messageId;
    } catch (error) {
      if (!(error instanceof TelegramApiError) || error.status !== 400 ||
          !/not found|can.t be edited|no text|message_id_invalid/i.test(error.description)) throw error;
    }
  }
  const sent = await telegram(env, 'sendMessage', payload) as { message_id: number };
  await rememberPanel(env, admin, chat, sent.message_id);
  await deleteChatMessage(env, chat, messageId);
  return sent.message_id;
}

function inputPrompt(state: AdminState | null): number | undefined {
  const value = state && draftFrom(state).promptMessageId;
  return typeof value === 'number' && Number.isSafeInteger(value) ? value : undefined;
}

async function showInput(env: Env, admin: number, chat: number, messageId: number, action: string,
  entity: string, expected: string, prompt: string, temporary: Record<string, unknown> = {}) {
  await saveState(env, {
    admin_id: String(admin), chat_id: String(chat), menu_message_id: messageId,
    action, entity_id: entity, expected_input: expected, temporary_data: JSON.stringify(temporary),
    expires_at: Date.now() + stateTtl,
  });
  const panel = await show(env, admin, chat, {
    text: prompt, rows: [[b('لغو', 'input:cancel')]],
  }, messageId);
  if (action.startsWith('notice:') || action.startsWith('notice-')) {
    const sent = await telegram(env, 'sendMessage', {
      chat_id: chat, text: 'پاسخ را اینجا بنویسید.',
      reply_markup: { force_reply: true, input_field_placeholder: expected === 'title' ? 'عنوان اطلاعیه' : 'پاسخ…' },
    }) as { message_id: number };
    await saveState(env, {
      admin_id: String(admin), chat_id: String(chat), menu_message_id: panel,
      action, entity_id: entity, expected_input: expected,
      temporary_data: JSON.stringify({ ...temporary, promptMessageId: sent.message_id }),
      expires_at: Date.now() + stateTtl,
    });
  }
}

function draftFrom(state: AdminState): Record<string, unknown> {
  return json(state.temporary_data, {});
}

async function sendError(env: Env, admin: number, chat: number, messageId: number | undefined, callbackId: string | undefined, error: unknown) {
  await clearState(env, admin).catch(() => undefined);
  console.error(`Control Plane action failed (${error instanceof Error ? error.name : 'unknown'})`);
  const menu = page('عملیات انجام نشد. مقدار را بررسی کنید یا صفحه را دوباره باز کنید؛ شاید مدیر دیگری تنظیمات را تغییر داده باشد.', [], 'home');
  if (messageId) await show(env, admin, chat, menu, messageId).catch(() => undefined);
  else await show(env, admin, chat, menu).catch(() => undefined);
  if (callbackId) await telegram(env, 'answerCallbackQuery', { callback_query_id: callbackId, text: 'عملیات انجام نشد.' }).catch(() => undefined);
}

export async function bot(env: Env, input: unknown) {
  if (!input || typeof input !== 'object') return;
  const update = input as Update;
  const callback = update.callback_query;
  const inline = update.inline_query;
  const sender = callback?.from.id ?? inline?.from.id ?? update.message?.from?.id;
  if (!sender || !admins(env).includes(sender)) {
    if (callback?.id) await telegram(env, 'answerCallbackQuery', { callback_query_id: callback.id }).catch(() => undefined);
    if (inline?.id) await telegram(env, 'answerInlineQuery', { inline_query_id: inline.id, results: [], cache_time: 1, is_personal: true }).catch(() => undefined);
    return;
  }
  if (update.update_id !== undefined) {
    const claimed = await env.DB.prepare('INSERT OR IGNORE INTO telegram_updates (update_id, admin_id, processed_at) VALUES (?, ?, ?)')
      .bind(update.update_id, String(sender), Date.now()).run();
    if (claimed.meta.changes !== 1) return;
  }
  try {
  if (inline) return await answerInline(env, sender, inline);
  if (callback) {
    if (!callback.message) {
      await inlineAction(env, sender, callback);
      return;
    }
    await telegram(env, 'answerCallbackQuery', { callback_query_id: callback.id }).catch(error => {
      console.error(`Telegram callback acknowledgement failed (${error instanceof Error ? error.name : 'unknown'})`);
    });
    const msg = callback.message;
    if (msg.chat.type !== 'private' || msg.chat.id !== sender) return;
    try {
      const state = await getState(env, sender);
      let action = callback.data || 'home';
      if (action.startsWith('menu:')) {
        const alias = await env.DB.prepare('SELECT item_id FROM inline_actions WHERE token = ? AND admin_id = ? AND item_type = ? AND expires_at > ?')
          .bind(action.slice(5), String(sender), 'menu', Date.now()).first<{ item_id: string }>();
        if (!alias) {
          await show(env, sender, msg.chat.id, page('این دکمه منقضی شده است.', [], 'home'), msg.message_id);
          return;
        }
        action = alias.item_id;
      }
      const campaignDraft = state?.action === 'campaign:open' &&
        (action.startsWith('campaign:input:') || action.startsWith('campaign:save:'));
      const preserved = action.startsWith('notice:draft:') || action.startsWith('subscription:draft:') ||
        action === 'notice:preview' || campaignDraft;
      if (!preserved && action !== 'input:cancel') {
        await clearState(env, sender);
        await deleteChatMessage(env, msg.chat.id, inputPrompt(state));
      }
      const menu = await route(env, sender, msg.chat.id, msg.message_id, action, preserved ? state : null);
      if (menu) await show(env, sender, msg.chat.id, menu, msg.message_id);
    } catch (error) { await sendError(env, sender, msg.chat.id, msg.message_id, callback.id, error); }
    return;
  }
  const message = update.message;
  if (!message || message.chat.type !== 'private' || message.chat.id !== sender || !message.text) return;
  try {
    const state = await getState(env, sender);
    if (message.text.trim() === '/start' || message.text.trim().startsWith('/start@')) {
      const saved = state?.menu_message_id ?? (await env.DB.prepare(
        'SELECT message_id FROM telegram_panels WHERE admin_id = ?',
      ).bind(String(sender)).first<{ message_id: number }>())?.message_id;
      await clearState(env, sender);
      const menu = await home(env);
      await show(env, sender, message.chat.id, menu, saved);
      await deleteChatMessage(env, message.chat.id, inputPrompt(state));
      await deleteChatMessage(env, message.chat.id, message.message_id);
      return;
    }
    if (state?.expected_input) {
      const prompt = inputPrompt(state);
      if (prompt && message.reply_to_message?.message_id !== prompt) return;
      try {
        await handleInput(env, sender, message.chat.id, state, message.text);
        if (prompt) {
          await deleteChatMessage(env, message.chat.id, message.message_id);
          await deleteChatMessage(env, message.chat.id, prompt);
        }
      } catch (error) {
        if (prompt) await deleteChatMessage(env,message.chat.id,message.message_id);
        console.error(`Control Plane input failed (${error instanceof Error ? error.name : 'unknown'})`);
        await show(env, sender, message.chat.id,
          page('مقدار پذیرفته نشد. آن را اصلاح کنید یا گفتگو را لغو کنید.', [[b('لغو', 'input:cancel')]], 'home'),
          state.menu_message_id);
      }
      return;
    }
    await show(env, sender, message.chat.id,
      page('برای باز کردن پنل مدیریتی /start را بفرستید.', [], 'home'));
  } catch (error) { await sendError(env, sender, message.chat.id, undefined, undefined, error); }
  } catch (error) {
    if (update.update_id !== undefined) {
      await env.DB.prepare('DELETE FROM telegram_updates WHERE update_id = ? AND admin_id = ?')
        .bind(update.update_id, String(sender)).run().catch(() => undefined);
    }
    throw error;
  }
}

async function route(env: Env, admin: number, chat: number, messageId: number, action: string,
  state: AdminState | null): Promise<Menu | null> {
  if (action === 'input:cancel') {
    await deleteChatMessage(env, chat, inputPrompt(state));
    if (state?.action === 'notice-draft') {
      const data = draftFrom(state);
      const item = data.announcement as AnnouncementDraft | undefined;
      if (item) {
        await saveState(env, {
          ...state, expected_input: '',
          temporary_data: JSON.stringify({ ...data, confirmPublish: false }),
          expires_at: Date.now() + stateTtl,
        });
        return noticeDraftPage(item, Number(data.expiresInHours ?? 0));
      }
    }
    if (state?.action === 'subscription-draft') {
      const item = draftFrom(state).subscription as ManagedSubscription | undefined;
      if (item) {
        await saveState(env, { ...state, expected_input: '', expires_at: Date.now() + stateTtl });
        return subscriptionDraftPage(item);
      }
    }
    if (state?.action === 'campaign:open') {
      const item = draftFrom(state).campaign as Campaign | undefined;
      if (item) {
        await saveState(env, { ...state, expected_input: '', expires_at: Date.now() + stateTtl });
        return campaignDraftPage(item);
      }
    }
    const prior = state?.action || 'home';
    await clearState(env, admin);
    return await route(env, admin, chat, messageId, prior.replace(/:(?:input|wait)$/g, ''), null) ?? home(env);
  }
  if (action === 'home') return home(env);
  if (action === 'ads') return adsPage(env);
  if (action === 'ads:toggle') {
    await updateManifest(env, d => { d.ads.enabled = !d.ads.enabled; return d; }, String(admin));
    return adsPage(env);
  }
  if (action.startsWith('placement:open:')) return placementPage(env, action.split(':')[2] as PlacementName);
  if (action.startsWith('placement:toggle:')) {
    const name = validPlacement(action.split(':')[2]);
    await updateManifest(env, d => { d.ads.placements[name].enabled = !d.ads.placements[name].enabled; return d; }, String(admin));
    return placementPage(env, name);
  }
  if (action.startsWith('placement:choose:')) {
    const [, , name, field] = action.split(':');
    const placement = validPlacement(name);
    if (field !== 'primary' && field !== 'fallback') throw new Error('Invalid provider field');
    const stateNow = await controlState(env);
    if (field === 'fallback' && stateNow.manifest.ads.placements[placement].priority[0] === 'none')
      return page('ابتدا یک Provider اصلی انتخاب کنید تا Fallback معنا داشته باشد.', [], `placement:open:${placement}`);
    const options = field === 'primary'
      ? allowedProviders[placement]
      : allowedProviders[placement].filter(value => value !== stateNow.manifest.ads.placements[placement].priority[0]);
    const rows = options.map(value => [b(
      `${stateNow.manifest.ads.placements[placement].priority[field === 'primary' ? 0 : 1] === value ? '✅ ' : ''}${providerName[value]}`,
      `placement:set:${placement}:${field}:${value}`,
    )]);
    return page(`${names[placement]}\nانتخاب ${field === 'primary' ? 'Provider اصلی' : 'Fallback'}:`, rows,
      `placement:open:${placement}`);
  }
  if (action.startsWith('placement:set:')) {
    const [, , name, field, rawProvider] = action.split(':');
    const placement = validPlacement(name);
    const provider = validProvider(rawProvider);
    await updateManifest(env, d => {
      const current = d.ads.placements[placement].priority;
      if (!allowedProviders[placement].includes(provider)) throw new Error('Provider is not supported by this placement');
      if (field === 'primary') {
        const fallback = current[1];
        d.ads.placements[placement].priority = provider === 'none' ? ['none'] :
          fallback && fallback !== provider && allowedProviders[placement].includes(fallback)
            ? [provider, fallback] : [provider];
      } else {
        if (provider === current[0]) throw new Error('Provider cannot fall back to itself');
        d.ads.placements[placement].priority = provider === 'none' ? [current[0]] : [current[0], provider];
      }
      return d;
    }, String(admin));
    return placementPage(env, placement);
  }
  if (action.startsWith('placement:input:')) {
    const [, , name, field] = action.split(':');
    const placement = validPlacement(name);
    if (!['cooldown', 'daily'].includes(field)) throw new Error('Invalid placement field');
    const interstitial = placement.endsWith('Interstitial');
    await showInput(env, admin, chat, messageId, `placement:open:${placement}`, `${placement}:${field}`,
      field === 'cooldown' ? `عدد ثانیه (${interstitial ? 60 : 0} تا 86400)` : `تعداد روزانه (${interstitial ? 1 : 0} تا 100)`,
      field === 'cooldown' ? `فاصله نمایش ${names[placement]} را به ثانیه بفرستید.` : `محدودیت روزانه ${names[placement]} را بفرستید.`);
    return null;
  }
  if (action.startsWith('campaign:open:')) return campaignPage(env, validPlacement(action.split(':')[2]));
  if (action.startsWith('campaign:input:')) {
    const [, , name, field] = action.split(':');
    const placement = validPlacement(name);
    if (!['title', 'description', 'imageUrl', 'targetUrl', 'buttonText', 'startAt', 'endAt'].includes(field))
      throw new Error('Invalid Direct campaign field');
    const stateNow = await controlState(env);
    const stored = state?.action === 'campaign:open' ? draftFrom(state) : {};
    const priorDraft = stored.placement === placement ? stored.campaign as Campaign | undefined : undefined;
    const id = stateNow.manifest.ads.placements[placement].campaign || campaignId(placement);
    const current = stateNow.manifest.campaigns[id];
    const draft: Campaign = priorDraft ?? current ?? {
      title: '', description: '', imageUrl: '', targetUrl: '', buttonText: 'باز کردن',
      platform: placement.startsWith('android') ? 'android' : 'desktop', placement,
      startAt: new Date().toISOString(), endAt: '2100-01-01T00:00:00.000Z', enabled: false,
    };
    await showInput(env, admin, chat, messageId, `campaign:open:${placement}`, `${id}:${field}`, 'campaign',
      `مقدار ${field} برای ${names[placement]} را ارسال کنید.`, { campaign: draft, placement });
    return null;
  }
  if (action.startsWith('campaign:toggle:')) {
    const placement = validPlacement(action.split(':')[2]);
    const stateNow = await controlState(env);
    const id = stateNow.manifest.ads.placements[placement].campaign;
    if (!id || !stateNow.manifest.campaigns[id]) throw new Error('Direct campaign is not configured');
    await updateManifest(env, d => {
      d.campaigns[id].enabled = !d.campaigns[id].enabled;
      return d;
    }, String(admin));
    return campaignPage(env, placement);
  }
  if (action.startsWith('campaign:save:')) {
    if (!state || state.action !== 'campaign:open') throw new Error('Direct campaign draft expired');
    const placement = validPlacement(action.split(':')[2]);
    const data = draftFrom(state);
    const campaign = data.campaign as Campaign | undefined;
    const id = campaignId(placement);
    if (!campaign || campaign.placement !== placement || !campaign.title || !campaign.targetUrl)
      throw new Error('A title and target URL are required');
    await updateManifest(env, d => {
      d.campaigns[id] = campaign;
      d.ads.placements[placement].campaign = id;
      return d;
    }, String(admin));
    await clearState(env, admin);
    return campaignPage(env, placement);
  }
  if (action.startsWith('notice:list')) return noticeList(env, Number(action.split(':')[2] || 0));
  if (action === 'notice:new') {
    const id = crypto.randomUUID();
    await showInput(env, admin, chat, messageId, 'notice:title', id, 'title', 'عنوان اطلاعیه را ارسال کنید.');
    return null;
  }
  if (action.startsWith('notice:edit:')) return noticePage(env, action.split(':')[2]);
  if (action.startsWith('notice:field:')) {
    const [, , id, field] = action.split(':');
    const stateNow = await controlState(env);
    if (!stateNow.manifest.announcements.some(item => item.id === id)) throw new Error('Announcement not found');
    const prompts: Record<string, string> = {
      title: 'عنوان جدید را ارسال کنید.', message: 'متن جدید را ارسال کنید.', link: 'لینک HTTPS را ارسال کنید؛ برای پاک کردن «خالی» بفرستید.',
      endsAt: 'زمان انقضا را با ISO UTC بفرستید؛ برای بدون انقضا «خالی» بفرستید.',
      wait: 'زمان انتظار بستن را بر حسب ثانیه (0 تا 60) ارسال کنید.',
      minimumVersion: 'حداقل نسخه را بفرستید؛ برای پاک کردن «خالی» بفرستید.',
      maximumVersion: 'حداکثر نسخه را بفرستید؛ برای پاک کردن «خالی» بفرستید.',
    };
    if (!prompts[field]) throw new Error('Invalid announcement field');
    await showInput(env, admin, chat, messageId, `notice:edit:${id}`, `${id}:${field}`, 'announcement', prompts[field]);
    return null;
  }
  if (action.startsWith('notice:toggle:')) {
    const [, , id, field] = action.split(':');
    await updateManifest(env, d => {
      const item = findNotice(d, id);
      if (field === 'enabled') item.enabled = !item.enabled;
      else if (field === 'restrictClose') item.restrictClose = !item.restrictClose;
      else if (field === 'display') item.display = item.display === 'both' ? 'popup' : item.display === 'popup' ? 'notification' : 'both';
      else if (field === 'frequency') nextNoticeLimit(item);
      else if (field === 'audience-cycle') {
        const audiences: Announcement['audience'][] = ['all', 'android', 'windows', 'linux', 'macos'];
        item.audience = audiences[(audiences.indexOf(item.audience) + 1) % audiences.length];
      }
      else throw new Error('Invalid announcement option');
      return d;
    }, String(admin));
    return noticePage(env, id);
  }
  if (action.startsWith('notice:draft:')) return noticeDraftAction(env, admin, action, state);
  if (action === 'notice:preview') {
    if (!state || state.action !== 'notice-draft') throw new Error('Announcement draft expired');
    const data = draftFrom(state);
    const item = data.announcement as AnnouncementDraft | undefined;
    if (!item) throw new Error('Announcement draft is missing');
    await saveState(env, {
      ...state, temporary_data: JSON.stringify({ ...data, confirmPublish: true }), expected_input: '',
      expires_at: Date.now() + stateTtl,
    });
    return page(noticeDraftPage(item, Number(data.expiresInHours ?? 0)).text,
      [[b('ارسال پیام', 'notice:draft:publish'), b('ویرایش', 'notice:draft:back')]], 'notices');
  }
  if (action.startsWith('notice:delete:')) {
    const id = action.split(':')[2];
    return page('حذف این اطلاعیه را تایید می‌کنید؟', [[b('تایید حذف', `notice:delete-confirm:${id}`)]], `notice:edit:${id}`);
  }
  if (action.startsWith('notice:delete-confirm:')) {
    const id = action.split(':')[2];
    await updateManifest(env, d => { d.announcements = d.announcements.filter(item => item.id !== id); return d; }, String(admin));
    return noticeList(env, 0);
  }
  if (action.startsWith('notice:resend:')) {
    const original = (await controlState(env)).manifest.announcements.find(item => item.id === action.split(':')[2]);
    if (!original) throw new Error('Announcement not found');
    const copy = { ...original, id: crypto.randomUUID(), createdAt: new Date().toISOString(), enabled: false };
    const stateDraft: AnnouncementDraft = copy;
    await saveState(env, {
      admin_id: String(admin), chat_id: String(chat), menu_message_id: messageId, action: 'notice-draft',
      entity_id: copy.id, expected_input: '', temporary_data: JSON.stringify({ announcement: stateDraft }), expires_at: Date.now() + stateTtl,
    });
    return noticeDraftPage(stateDraft);
  }
  if (action === 'subscriptions') return subscriptionList(env, 0);
  if (action.startsWith('subscription:list:')) return subscriptionList(env, Number(action.split(':')[2]));
  if (action === 'subscription:new') {
    const id = crypto.randomUUID();
    await showInput(env, admin, chat, messageId, 'subscription:name', id, 'name', 'نام Subscription را ارسال کنید.');
    return null;
  }
  if (action.startsWith('subscription:edit:')) return subscriptionPage(env, action.split(':')[2]);
  if (action.startsWith('subscription:toggle:')) {
    const id = action.split(':')[2];
    await updateManifest(env, d => { findSubscription(d, id).enabled = !findSubscription(d, id).enabled; return d; }, String(admin));
    return subscriptionPage(env, id);
  }
  if (action.startsWith('subscription:mode:')) {
    const [, , id, mode] = action.split(':');
    if (mode !== 'optional' && mode !== 'automatic') throw new Error('Invalid subscription mode');
    await updateManifest(env, d => { findSubscription(d, id).mode = mode; return d; }, String(admin));
    return subscriptionPage(env, id);
  }
  if (action.startsWith('subscription:audience:')) {
    const [, , id, audience] = action.split(':');
    const choices: ManagedSubscription['audience'][] = ['all', 'android', 'windows', 'linux', 'macos'];
    await updateManifest(env, d => {
      const item = findSubscription(d, id);
      if (audience === 'cycle') item.audience = choices[(choices.indexOf(item.audience) + 1) % choices.length];
      else if (choices.includes(audience as ManagedSubscription['audience'])) item.audience = audience as ManagedSubscription['audience'];
      else throw new Error('Invalid audience');
      return d;
    }, String(admin));
    return subscriptionPage(env, id);
  }
  if (action.startsWith('subscription:field:')) {
    const [, , id, field] = action.split(':');
    if (!['name', 'url'].includes(field)) throw new Error('Invalid subscription field');
    if (!(await controlState(env)).manifest.subscriptions.some(item => item.id === id)) throw new Error('Subscription not found');
    await showInput(env, admin, chat, messageId, `subscription:edit:${id}`, `${id}:${field}`, 'subscription',
      field === 'name' ? 'نام جدید Subscription را ارسال کنید.' : 'آدرس HTTPS جدید را ارسال کنید.');
    return null;
  }
  if (action.startsWith('subscription:delete:')) {
    const id = action.split(':')[2];
    return page('حذف منبع مدیریتی را تایید می‌کنید؟ این کار پروفایل شخصی کاربران را حذف نمی‌کند.',
      [[b('تایید حذف', `subscription:delete-confirm:${id}`)]], `subscription:edit:${id}`);
  }
  if (action.startsWith('subscription:delete-confirm:')) {
    const id = action.split(':')[2];
    await updateManifest(env, d => { d.subscriptions = d.subscriptions.filter(item => item.id !== id); return d; }, String(admin));
    return subscriptionList(env, 0);
  }
  if (action.startsWith('subscription:draft:')) return subscriptionDraftAction(env, admin, action, state);
  if (action === 'app') return appPage(env);
  if (action === 'settings') return settingsPage(env);
  if (action.startsWith('settings:toggle:')) {
    const field = action.split(':')[2];
    await updateManifest(env, d => {
      if (field === 'ads') d.ads.enabled = !d.ads.enabled;
      else if (field === 'analytics') d.monitoring.enabled = !d.monitoring.enabled;
      else if (field === 'feedback') d.feedback.enabled = !d.feedback.enabled;
      else if (field === 'crashReports') d.crashReports.enabled = !d.crashReports.enabled;
      else if (field === 'maintenance') d.maintenance.enabled = !d.maintenance.enabled;
      else if (field.startsWith('flag-')) {
        const name = field.slice(5);
        if (!consumedFeatureFlags.includes(name as typeof consumedFeatureFlags[number])) throw new Error('Unused feature flag');
        d.featureFlags[name] = !d.featureFlags[name];
      } else throw new Error('Invalid setting');
      return d;
    }, String(admin));
    return field.startsWith('flag-') ? flagsPage(env) : settingsPage(env);
  }
  if (action.startsWith('settings:input:')) {
    const field = action.split(':')[2];
    if (!['syncIntervalMinutes', 'supportUrl', 'maintenanceMessage', 'recommended', 'minimum'].includes(field))
      throw new Error('Invalid setting field');
    const prompts: Record<string, string> = {
      syncIntervalMinutes: 'فاصله Sync را بر حسب دقیقه (5 تا 360) ارسال کنید.',
      supportUrl: 'آدرس HTTPS پشتیبانی را ارسال کنید.',
      maintenanceMessage: 'متن اطلاعیه Maintenance را ارسال کنید.',
      recommended: 'نسخه پیشنهادی را از Releaseهای موجود انتخاب کنید.',
      minimum: 'حداقل نسخه را از Releaseهای موجود انتخاب کنید.',
    };
    if (field === 'recommended' || field === 'minimum') return releasePicker(env, field);
    await showInput(env, admin, chat, messageId, 'settings', field, 'setting', prompts[field]);
    return null;
  }
  if (action === 'flags') return flagsPage(env);
  if (action.startsWith('joins:')) return joinsPage(env, Number(action.split(':')[1]));
  if (action.startsWith('growth:')) {
    const [, rawKind, rawDays] = action.split(':');
    const kind = (rawKind === '7' || rawKind === '30' ? 'total' : rawKind) as ChartKind;
    const days = Number(rawDays || (rawKind === '7' ? 7 : 30));
    if (!['total', 'new', 'users', 'sessions', 'traffic'].includes(kind) || ![7, 30].includes(days))
      throw new Error('Invalid chart');
    await showGrowth(env, admin, chat, messageId, days as 7 | 30, kind);
    return null;
  }
  if (action.startsWith('routes:')) {
    const [, days, offset] = action.split(':');
    return routeReportPage(env, days === '1' ? 1 : 7, readOffset(offset));
  }
  if (action === 'stats' || action.startsWith('stats:')) {
    const [, period = 'today', rawPage = '0'] = action.split(':');
    const versionPage = Number(rawPage);
    return statsPage(env, period as Period, Number.isSafeInteger(versionPage) && versionPage >= 0 && versionPage <= 10000 ? versionPage : 0);
  }
  if (action === 'adstats' || action.startsWith('adstats:')) return adStatsPage(env, (action.split(':')[1] || 'today') as Period,
    action.split(':')[2] as Provider | undefined);
  if (action === 'notices') return noticeList(env, 0);
  if (action === 'feedback') return feedbackPage(env, 0);
  if (action.startsWith('feedback:page:')) return feedbackPage(env, Number(action.split(':')[2]));
  if (action.startsWith('feedback:open:')) {
    const item = await feedbackItem(env, action.split(':')[2]);
    return item ? page(`Feedback · ${item.platform} · ${item.version}\n${dateText(item.created_at)}\nوضعیت: ${item.read_at ? 'خوانده‌شده' : 'خوانده‌نشده'}\n\n${item.message}`,
      [[b('علامت‌گذاری خوانده‌شده', `feedback:read:${item.id}`), b('حذف', `feedback:delete:${item.id}`)]], 'feedback')
      : page('Feedback پیدا نشد.', [], 'feedback');
  }
  if (action.startsWith('feedback:read:')) {
    await setFeedbackRead(env, action.split(':')[2]);
    return feedbackPage(env, 0);
  }
  if (action.startsWith('feedback:delete:')) {
    const id = action.split(':')[2];
    return page('حذف این بازخورد را تایید می‌کنید؟', [[b('تایید حذف', `feedback:delete-confirm:${id}`)]], 'feedback');
  }
  if (action.startsWith('feedback:delete-confirm:')) {
    await deleteFeedback(env, action.split(':')[2]);
    return feedbackPage(env, 0);
  }
  if (action === 'crashes') return crashPage(env, 0);
  if (action.startsWith('crashes:page:')) return crashPage(env, Number(action.split(':')[2]));
  if (action.startsWith('crashes:open:')) {
    const item = await crashItem(env, action.split(':')[2]);
    return item ? page(`Crash · ${item.platform} · ${item.version} · ×${item.occurrences}\n${dateText(item.first_seen)} — ${dateText(item.last_seen)}\n${item.error_type}\n\n${item.stack}`,
      [[b('علامت‌گذاری خوانده‌شده', `crashes:read:${item.id}`)]], 'crashes')
      : page('Crash پیدا نشد.', [], 'crashes');
  }
  if (action.startsWith('crashes:read:')) {
    await setCrashRead(env, action.split(':')[2]);
    return crashPage(env, 0);
  }
  if (action === 'revisions') return revisionsPage(env);
  if (action.startsWith('revision:restore:')) {
    const revision = Number(action.split(':')[2]);
    return page(`بازگردانی Revision ${revision} با شماره جدید را تایید می‌کنید؟`,
      [[b('تایید Rollback', `revision:confirm:${revision}`)]], 'revisions');
  }
  if (action.startsWith('revision:confirm:')) {
    await restoreRevision(env, Number(action.split(':')[2]), String(admin));
    return revisionsPage(env);
  }
  if (action === 'releases') return releasePage(env);
  if (action === 'release:list' || action.startsWith('release:list:')) return releasePage(env, readOffset(action.split(':')[2]));
  if (/^release:(recommended|minimum)(:\d+)?$/.test(action)) {
    const [, field, offset] = action.split(':');
    return releasePicker(env, field, readOffset(offset));
  }
  if (action.startsWith('release:set:')) {
    const [, , field, encoded] = action.split(':');
    const tag = decodeURIComponent(encoded);
    const release = (await getReleases(env)).find(item => item.tag_name === tag && !item.draft && !item.prerelease);
    if (!release) throw new Error('Stable Release not found');
    const version = tag.replace(/^v/, '');
    await updateManifest(env, d => { d.update[field as 'recommended' | 'minimum'] = version; return d; }, String(admin));
    return releasePage(env);
  }
  if (action.startsWith('release:confirm-set:')) {
    const [, , field, encoded] = action.split(':');
    if (field !== 'recommended' && field !== 'minimum') throw new Error('Invalid release setting');
    const tag = decodeURIComponent(encoded);
    const release = (await getReleases(env)).find(item => item.tag_name === tag && !item.draft && !item.prerelease);
    if (!release) throw new Error('Stable Release not found');
    await updateManifest(env, d => { d.update[field] = tag.replace(/^v/, ''); return d; }, String(admin));
    return releasePage(env);
  }
  if (action === 'workflow' || action.startsWith('workflow:page:')) {
    return workflowPage(env, '', readOffset(action.split(':')[2]));
  }
  if (action === 'workflow:confirm') return buildConfirm(env);
  if (action.startsWith('workflow:run:')) {
    const tag = decodeURIComponent(action.slice('workflow:run:'.length));
    const release = (await getReleases(env)).find(item => item.tag_name === tag && !item.draft && !item.prerelease);
    if (!release) throw new Error('Stable Release not found');
    const response = await github(env, '/actions/workflows/release.yml/dispatches', 'POST', {
      ref: tag, inputs: { tag, publish_release: 'false' },
    });
    if (!response.ok) throw new Error(`GitHub Workflow HTTP ${response.status}`);
    releaseCache.expires = 0;
    return workflowPage(env, 'درخواست Build برای تگ موجود ثبت شد؛ هیچ Release یا Tag جدیدی ساخته نشد.');
  }
  if (action === 'monitor') return monitorPage(env);
  if (action === 'health') return healthPage(env);
  return home(env);
}

function validPlacement(value: string | undefined): PlacementName {
  if (!placementNames.includes(value as PlacementName)) throw new Error('Invalid ad placement');
  return value as PlacementName;
}
function validProvider(value: string | undefined): Provider {
  if (!['aads', 'adivery', 'direct', 'none'].includes(String(value))) throw new Error('Invalid ad provider');
  return value as Provider;
}
function findNotice(draft: Draft, id: string) {
  const item = draft.announcements.find(value => value.id === id);
  if (!item) throw new Error('Announcement not found');
  return item;
}
function findSubscription(draft: Draft, id: string) {
  const item = draft.subscriptions.find(value => value.id === id);
  if (!item) throw new Error('Subscription not found');
  return item;
}
function campaignId(placement: PlacementName) { return `direct-${placement}`; }
function maskedUrl(value: string) {
  try { const url = new URL(value); return `${url.origin}/…`; } catch { return 'آدرس ثبت‌شده'; }
}

async function home(env: Env): Promise<Menu> {
  const [state, installs] = await Promise.all([
    controlState(env).catch(() => null),
    env.DB.prepare('SELECT COUNT(*) AS count FROM installations').first<{count: number}>().catch(() => null),
  ]);
  return { text: [
    'پنل مدیریت Ubique',
    installs ? `نصب‌های ثبت‌شده: ${formatNumber(installs.count)}` : '',
    state ? `نسخهٔ تنظیمات: ${state.manifest.revision}` : '',
  ].filter(Boolean).join('\n'), rows: [
    [b('📢 تبلیغات و پیام', 'ads'), b('🔗 اشتراک‌ها', 'subscriptions')],
    [b('🚀 نسخه و انتشار', 'releases'), b('⚙️ تنظیمات', 'settings')],
    [b('👥 آمار کاربران', 'stats:today'), b('💰 درآمد و عملکرد', 'adstats:today')],
    [b('📨 اطلاعیه‌ها', 'notices'), b('💬 Feedback و Crash', 'monitor')],
    [b('🔄 بروزرسانی آمار', 'home')],
  ] };
}

function availableAdProviders(manifest: Draft, name: PlacementName): Provider[] {
  const placement = manifest.ads.placements[name];
  if (!manifest.ads.enabled || !placement.enabled) return [];
  const android = name.startsWith('android');
  const interstitial = name.endsWith('Interstitial');
  return placement.priority.filter(provider => {
    if (provider === 'aads') {
      return !interstitial && manifest.featureFlags.aads !== false &&
        (android ? manifest.providers.aads.androidBanner : manifest.providers.aads.desktop);
    }
    if (provider === 'adivery') {
      const { appId, bannerId, interstitialId } = manifest.providers.adivery;
      return android && manifest.featureFlags.adivery !== false &&
        Boolean(appId && (interstitial ? interstitialId : bannerId));
    }
    if (provider === 'direct') {
      const campaign = manifest.campaigns[placement.campaign];
      const now = Date.now();
      return manifest.featureFlags.directAds !== false && campaign?.enabled === true &&
        Date.parse(campaign.startAt) <= now && now < Date.parse(campaign.endAt);
    }
    return false;
  });
}

function adCoverage(name: PlacementName, providers: Provider[]) {
  if (!providers.length) return 'منبع آماده ندارد';
  if (name.startsWith('android')) return 'Android';
  return providers.includes('direct') ? 'Windows · Linux · macOS' : 'macOS';
}

async function adsPage(env: Env): Promise<Menu> {
  const { manifest } = await controlState(env);
  const stats = await adStats(env, 'today');
  const activeNotices = manifest.announcements.filter(item => item.enabled && (!item.endsAt || Date.parse(item.endsAt) > Date.now()));
  return page([
    '📢 تبلیغات و پیام', '', `وضعیت کلی تبلیغات: ${manifest.ads.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    ...placementNames.map(name => {
      const p = manifest.ads.placements[name];
      const available = availableAdProviders(manifest, name);
      const enabled = manifest.ads.enabled && p.enabled;
      return `${available.length ? '🟢' : enabled ? '🟠' : '🔴'} ${names[name]} — ${enabled ? adCoverage(name, available) : 'خاموش'}`;
    }), '', `📨 پیام فعال: ${activeNotices.length}`,
    `Impression امروز: ${(['aads', 'adivery', 'direct'] as Provider[]).map(provider =>
      `${providerName[provider]} ${provider !== 'aads' && manifest.monitoring.enabled
        ? formatNumber(sum(stats.metrics.filter(item => item.provider === provider), 'adImpression')) : noData}`).join(' · ')}`,
    `درآمد تاییدشده امروز: ${revenueText(stats.revenue)}`,
  ].join('\n'), [
    [b(`${manifest.ads.enabled ? '🟢' : '🔴'} تبلیغات کلی: ${manifest.ads.enabled ? 'فعال' : 'غیرفعال'}`, 'ads:toggle')],
    ...placementNames.map(name => [b(`${manifest.ads.placements[name].enabled ? '🟢' : '🔴'} ${names[name]}`, `placement:open:${name}`)]),
    [b('📨 ارسال پیام', 'notice:new'), b('📜 پیام‌ها', 'notices')],
    [b('💰 درآمد و عملکرد', 'adstats:today')],
  ], 'home');
}

async function placementPage(env: Env, name: PlacementName): Promise<Menu> {
  const { manifest } = await controlState(env);
  const placement = manifest.ads.placements[name];
  const available = availableAdProviders(manifest, name);
  const effective = available.length > 0;
  const stats = await adStats(env, 'today');
  const providerMetrics = placement.priority.map(provider => {
    if (provider === 'none') return '';
    const matching = stats.metrics.filter(row => row.placement === name && row.provider === provider);
    const count = (event: string) => sum(matching, event);
    const measured = manifest.monitoring.enabled ? formatNumber(count('adRequest')) : noData;
    const loaded = provider === 'aads' || !manifest.monitoring.enabled ? noData : formatNumber(count('adLoaded'));
    const shown = provider === 'aads' || !manifest.monitoring.enabled ? noData : formatNumber(count('adImpression'));
    const errors = manifest.monitoring.enabled ? formatNumber(count('adError')) : noData;
    return `${providerName[provider]}: request ${measured} · loaded ${loaded} · shown ${shown} · error ${errors}`;
  }).filter(Boolean);
  const interstitial = name.endsWith('Interstitial');
  const supported = placement.priority.includes('aads') && !name.startsWith('android')
    ? 'نمایش AADS روی macOS پشتیبانی می‌شود. در Windows و Linux محتوای Direct فعال لازم است.' : '';
  const rows: Button[][] = [
    [b(`${placement.enabled ? '🟢' : '🔴'} جایگاه ${placement.enabled ? 'فعال' : 'غیرفعال'}`, `placement:toggle:${name}`)],
    [b(`Provider: ${providerName[placement.priority[0]]}`, `placement:choose:${name}:primary`),
      b(`Fallback: ${providerName[placement.priority[1] || 'none']}`, `placement:choose:${name}:fallback`)],
  ];
  rows.push([b(`⏱ فاصله: ${placement.cooldownSeconds}s`, `placement:input:${name}:cooldown`),
    b(`حد روزانه: ${placement.dailyLimit || 'نامحدود'}`, `placement:input:${name}:daily`)]);
  rows.push([b('🎯 تنظیم محتوای Direct', `campaign:open:${name}`)]);
  return page([
    `📢 ${names[name]}`, '', `وضعیت تنظیم‌شده: ${placement.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `پوشش: ${effective ? adCoverage(name, available) : manifest.ads.enabled && placement.enabled ? 'منبع آماده ندارد' : 'خاموش'}`,
    ...(available.length ? [`مسیر قابل نمایش: ${available.map(provider => providerName[provider]).join(' → ')}`] : []),
    `Provider: ${providerName[placement.priority[0]]}`,
    `Fallback: ${providerName[placement.priority[1] || 'none']}`,
    `فاصله نمایش: ${placement.cooldownSeconds} ثانیه · محدودیت روزانه: ${placement.dailyLimit || 'نامحدود'}`,
    ...(interstitial ? [] : ['در نسخه جدید، بنر داشبورد یک بار در هر اجرای برنامه و حداکثر ۳۰ ثانیه نمایش داده می‌شود و قابل بستن است.']),
    `آمار امروز به تفکیک Provider:`, ...providerMetrics,
    manifest.monitoring.enabled
      ? 'این اعداد از callbackهای Client می‌آیند و مستقل از Provider تایید نشده‌اند.'
      : 'آمار Client در دسترس نیست؛ جمع‌آوری آن غیرفعال است.',
    ...(supported ? ['', supported] : []),
  ].join('\n'), rows, 'ads');
}

async function campaignPage(env: Env, placement: PlacementName): Promise<Menu> {
  const { manifest } = await controlState(env);
  const id = manifest.ads.placements[placement].campaign;
  const campaign = id ? manifest.campaigns[id] : undefined;
  if (!campaign) return page(`🎯 Direct Ad · ${names[placement]}\nبرای Direct این جایگاه هنوز محتوایی ثبت نشده است.`,
    [[b('ایجاد محتوای Direct', `campaign:input:${placement}:title`)]], `placement:open:${placement}`);
  const fields: [string, string][] = [
    ['title', 'عنوان'], ['description', 'توضیحات'], ['imageUrl', 'Image URL'],
    ['targetUrl', 'Target URL'], ['buttonText', 'متن دکمه'], ['startAt', 'زمان شروع'], ['endAt', 'تاریخ انقضا'],
  ];
  return page([
    `🎯 Direct Ad · ${names[placement]}`, '', `وضعیت: ${campaign.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `عنوان: ${campaign.title || noData}`, `توضیحات: ${campaign.description || noData}`,
    `Image URL: ${campaign.imageUrl ? maskedUrl(campaign.imageUrl) : noData}`,
    `Target URL: ${maskedUrl(campaign.targetUrl)}`, `متن دکمه: ${campaign.buttonText}`,
    `شروع: ${dateText(campaign.startAt)} · انقضا: ${dateText(campaign.endAt)}`,
  ].join('\n'), [
    [b(`${campaign.enabled ? '🟢' : '🔴'} Direct Ad`, `campaign:toggle:${placement}`)],
    ...fields.map(([field, label]) => [b(`✏️ ${label}`, `campaign:input:${placement}:${field}`)]),
  ], `placement:open:${placement}`);
}

function campaignDraftPage(campaign: Campaign): Menu {
  const fields: [string, string][] = [
    ['title', 'عنوان'], ['description', 'توضیحات'], ['imageUrl', 'Image URL'],
    ['targetUrl', 'Target URL'], ['buttonText', 'متن دکمه'], ['startAt', 'زمان شروع'], ['endAt', 'تاریخ انقضا'],
  ];
  const rows: Button[][] = fields.map(([field, label]) => [b(`✏️ ${label}`, `campaign:input:${campaign.placement}:${field}`)]);
  if (campaign.title && campaign.targetUrl) rows.push([b('✅ ذخیره Direct Ad', `campaign:save:${campaign.placement}`)]);
  return page(`🎯 پیش‌نویس Direct Ad · ${names[campaign.placement]}\n\nعنوان: ${campaign.title || noData}\nTarget URL: ${campaign.targetUrl ? maskedUrl(campaign.targetUrl) : noData}`,
    rows, `placement:open:${campaign.placement}`);
}

async function noticeList(env: Env, offset: number): Promise<Menu> {
  const { manifest } = await controlState(env);
  const items = manifest.announcements.slice(offset, offset + 8);
  const rows: Button[][] = items.map(item => [b(`${item.enabled ? '🟢' : '🔴'} ${item.title}`, `notice:edit:${item.id}`)]);
  rows.push([b('➕ اطلاعیه جدید', 'notice:new')]);
  rows.push([inlineButton('🔎 جستجوی اطلاعیه‌ها', 'notice ')]);
  if (offset > 0) rows.push([b('‹ قبلی', `notice:list:${Math.max(0, offset - 8)}`)]);
  if (offset + 8 < manifest.announcements.length) rows.push([b('بعدی ›', `notice:list:${offset + 8}`)]);
  return page(`📨 اطلاعیه‌ها\n\nفعال: ${manifest.announcements.filter(item => item.enabled).length} · کل: ${manifest.announcements.length}`,
    rows, 'ads');
}

async function noticePage(env: Env, id: string): Promise<Menu> {
  const [state, reach] = await Promise.all([controlState(env), noticeReach(env,id)]);
  const item = state.manifest.announcements.find(value => value.id === id);
  if (!item) throw new Error('Announcement not found');
  const rows: Button[][] = [
    [b(`${item.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`, `notice:toggle:${id}:enabled`)],
    [b(noticeDisplayLabel(item.display), `notice:toggle:${id}:display`), b(noticeLimitLabel(item), `notice:toggle:${id}:frequency`)],
  ];
  if (item.display !== 'notification') rows.push([b(`${item.restrictClose ? '🟢' : '🔴'} محدودیت بستن · ${item.waitSeconds}s`, `notice:toggle:${id}:restrictClose`)]);
  rows.push([b(`📱 مخاطبان: ${item.audience}`, `notice:toggle:${id}:audience-cycle`)]);
  rows.push(...[
    ['title', 'عنوان'], ['message', 'متن'], ['link', 'لینک'], ['endsAt', 'انقضا'], ['wait', 'زمان انتظار'],
    ['minimumVersion', 'حداقل نسخه'], ['maximumVersion', 'حداکثر نسخه'],
  ].map(([field, label]) => [b(`✏️ ${label}`, `notice:field:${id}:${field}`)]));
  rows.push([b('🗑 حذف', `notice:delete:${id}`), b('🔁 ارسال مجدد', `notice:resend:${id}`)]);
  return page([
    `📨 ${item.title}`, '', item.message, '', `وضعیت: ${item.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `نمایش: ${noticeDisplayLabel(item.display)} · ${noticeLimitLabel(item)}`,
    `مشاهدهٔ یکتا: ${formatNumber(reach.seen)} · پنجره: ${formatNumber(reach.popups)}`,
    `اعلان ثبت‌شده: ${formatNumber(reach.posted)} · بازشده: ${formatNumber(reach.opened)}`,
    `Restrict Close: ${item.restrictClose && item.display !== 'notification' ? `فعال · ${item.waitSeconds}s` : 'غیرفعال'}`,
    `مخاطب: ${item.audience}`, `نسخه: ${item.minimumVersion || 'بدون حداقل'} — ${item.maximumVersion || 'بدون حداکثر'}`,
    `انقضا: ${item.endsAt ? dateText(item.endsAt) : 'بدون انقضا'}`,
  ].join('\n'), rows, 'notices');
}

const noticeDisplayLabel = (display: Announcement['display']) =>
  ({popup:'پنجره',notification:'اعلان گوشی',both:'پنجره و اعلان'})[display];
const noticeLimit = (item: AnnouncementDraft) => item.maxDisplays ?? (item.frequency === 'once' ? 1 : 0);
const noticeLimitLabel = (item: AnnouncementDraft) =>
  noticeLimit(item) ? `${noticeLimit(item)} بار نمایش` : 'هر بار اجرا';

function nextNoticeLimit(item: AnnouncementDraft) {
  const limits = [1, 3, 5, 0];
  item.maxDisplays = limits[(limits.indexOf(noticeLimit(item)) + 1) % limits.length];
  item.frequency = item.maxDisplays === 1 ? 'once' : 'everyLaunch';
}

function noticeDraftPage(item: AnnouncementDraft, hours = 0): Menu {
  const display = item.display;
  const expiry = hours ? `انقضا: ${hours} ساعت پس از ارسال` : item.endsAt ? `انقضا: ${dateText(item.endsAt)}` : 'بدون انقضا';
  return page([
    `موضوع: ${item.title}`, '', item.message, '',
    `${noticeDisplayLabel(display)} · ${noticeLimitLabel(item)} · ${expiry}`,
    ...(display !== 'notification' && item.waitSeconds > 0 ? [`زمان بستن: ${item.waitSeconds} ثانیه`] : []),
  ].join('\n'), [
    [b(noticeDisplayLabel(display), 'notice:draft:display'), b(noticeLimitLabel(item), 'notice:draft:frequency')],
    [b(expiry, 'notice:draft:expiry'), ...(display === 'notification' ? [] : [b(`بستن: ${item.waitSeconds} ثانیه`, 'notice:draft:wait')])],
    [b('ویرایش موضوع', 'notice:draft:title'), b('ویرایش متن', 'notice:draft:message')],
    [b('ادامه برای ارسال', 'notice:preview')],
  ], 'notices');
}

async function noticeDraftAction(env: Env, admin: number, action: string, state: AdminState | null): Promise<Menu | null> {
  if (!state || state.action !== 'notice-draft') throw new Error('Announcement draft expired');
  const data = draftFrom(state);
  const item = data.announcement as AnnouncementDraft | undefined;
  if (!item) throw new Error('Announcement draft is missing');
  const field = action.slice('notice:draft:'.length);
  let expiresInHours = Number(data.expiresInHours ?? 0);
  if (field === 'back') {
    await saveState(env, {
      ...state, expected_input: '', temporary_data: JSON.stringify({ ...data, confirmPublish: false }),
      expires_at: Date.now() + stateTtl,
    });
    return noticeDraftPage(item, expiresInHours);
  }
  if (field === 'publish') {
    if (data.confirmPublish !== true) throw new Error('Announcement publish confirmation is required');
    const now = new Date();
    const announcement = { ...item, createdAt: now.toISOString(),
      endsAt: expiresInHours ? new Date(now.getTime() + expiresInHours * 3600000).toISOString() : item.endsAt };
    await updateManifest(env, d => {
      if (d.announcements.some(notice => notice.id === announcement.id)) return d;
      if (d.announcements.length >= 32) throw new Error('Announcement limit reached');
      d.announcements.push(announcement);
      return d;
    }, String(admin));
    await clearState(env, admin);
    return page('پیام شما با موفقیت ارسال شد.', [[b('مشاهدهٔ پیام و آمار', `notice:edit:${announcement.id}`)]], 'notices');
  }
  if (field === 'display') item.display = item.display === 'notification' ? 'popup' : item.display === 'popup' ? 'both' : 'notification';
  else if (field === 'enabled') item.enabled = !item.enabled;
  else if (field === 'restrict') item.restrictClose = !item.restrictClose;
  else if (field === 'frequency') nextNoticeLimit(item);
  else if (field === 'audience') {
    const options: Announcement['audience'][] = ['all', 'android', 'windows', 'linux', 'macos'];
    item.audience = options[(options.indexOf(item.audience || 'all') + 1) % options.length];
  } else if (field === 'expiry') {
    expiresInHours = expiresInHours === 0 ? 2 : expiresInHours === 2 ? 24 : 0;
  } else if (['wait', 'title', 'message'].includes(field)) {
    const prompts: Record<string,string> = {
      wait: 'زمان بستن را برحسب ثانیه، بین ۰ تا ۶۰، بفرستید.',
      title: 'موضوع جدید را بفرستید.', message: 'متن جدید را بفرستید.',
    };
    await showInput(env,admin,Number(state.chat_id),state.menu_message_id,'notice-draft',
      state.entity_id,`notice-draft-${field}`,prompts[field],{...data,confirmPublish:false});
    return null;
  } else throw new Error('Invalid announcement draft option');
  await saveState(env, { ...state, temporary_data: JSON.stringify({ ...data, announcement: item, expiresInHours, confirmPublish:false }), expected_input: '', expires_at: Date.now() + stateTtl });
  return noticeDraftPage(item, expiresInHours);
}

async function subscriptionList(env: Env, offset: number): Promise<Menu> {
  const { manifest } = await controlState(env);
  const items = manifest.subscriptions.slice(offset, offset + 8);
  const rows: Button[][] = items.map(item => [b(`${item.enabled ? '🟢' : '🔴'} ${item.name} — ${item.mode === 'automatic' ? 'خودکار' : 'اختیاری'}`,
    `subscription:edit:${item.id}`)]);
  rows.push([b('➕ افزودن Subscription URL', 'subscription:new')]);
  rows.push([inlineButton('🔎 جستجوی منابع', 'subscription ')]);
  if (offset > 0) rows.push([b('‹ قبلی', `subscription:list:${Math.max(0, offset - 8)}`)]);
  if (offset + 8 < manifest.subscriptions.length) rows.push([b('بعدی ›', `subscription:list:${offset + 8}`)]);
  return page(`🔗 مدیریت Subscription\n\nتعداد منابع: ${manifest.subscriptions.length}\nمنابع فعال: ${manifest.subscriptions.filter(item => item.enabled).length}`,
    rows, 'home');
}

async function subscriptionPage(env: Env, id: string): Promise<Menu> {
  const item = (await controlState(env)).manifest.subscriptions.find(value => value.id === id);
  if (!item) throw new Error('Subscription not found');
  return page([
    `🔗 ${item.name}`, '', `وضعیت: ${item.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `URL: ${maskedUrl(item.url)}`, `نحوه افزودن: ${item.mode === 'automatic' ? 'Automatic (رضایت کاربر لازم است)' : 'Optional'}`,
    `مخاطبان: ${item.audience}`,
  ].join('\n'), [
    [b(`${item.enabled ? '🟢' : '🔴'} فعال`, `subscription:toggle:${id}`)],
    [b(`افزودن: ${item.mode === 'optional' ? 'اختیاری' : 'خودکار'}`, `subscription:mode:${id}:${item.mode === 'optional' ? 'automatic' : 'optional'}`)],
    [b('✏️ نام', `subscription:field:${id}:name`), b('✏️ URL', `subscription:field:${id}:url`)],
    [b(`📱 مخاطب: ${item.audience}`, `subscription:audience:${id}:cycle`)],
    [b('🗑 حذف منبع مدیریتی', `subscription:delete:${id}`)],
  ], 'subscriptions');
}

async function subscriptionDraftAction(env: Env, admin: number, action: string, state: AdminState | null): Promise<Menu | null> {
  if (!state || state.action !== 'subscription-draft') throw new Error('Subscription draft expired');
  const data = draftFrom(state);
  const item = data.subscription as ManagedSubscription | undefined;
  if (!item) throw new Error('Subscription draft is missing');
  const field = action.slice('subscription:draft:'.length);
  if (field === 'mode') item.mode = item.mode === 'optional' ? 'automatic' : 'optional';
  else if (field === 'audience') {
    const choices: ManagedSubscription['audience'][] = ['all', 'android', 'windows', 'linux', 'macos'];
    item.audience = choices[(choices.indexOf(item.audience) + 1) % choices.length];
  } else if (field === 'publish') {
    await updateManifest(env, d => { d.subscriptions.push(item); return d; }, String(admin));
    await clearState(env, admin);
    return page('Subscription URL ذخیره و در Manifest منتشر شد.', [[b('مشاهده منبع', `subscription:edit:${item.id}`)]], 'subscriptions');
  } else if (field === 'name' || field === 'url') {
    await saveState(env, { ...state, expected_input: `subscription-draft-${field}`, expires_at: Date.now() + stateTtl });
    return page(`${field === 'name' ? 'نام' : 'URL'} جدید را ارسال کنید.`, [[b('لغو', 'input:cancel')]], 'subscriptions');
  } else throw new Error('Invalid subscription draft option');
  await saveState(env, { ...state, temporary_data: JSON.stringify({ ...data, subscription: item }), expected_input: '', expires_at: Date.now() + stateTtl });
  return subscriptionDraftPage(item);
}

function subscriptionDraftPage(item: ManagedSubscription): Menu {
  return page(`🔗 پیش‌نمایش Subscription\n\nنام: ${item.name}\nURL: ${maskedUrl(item.url)}\nنحوه افزودن: ${item.mode}\nمخاطبان: ${item.audience}`,
    [[b('✏️ نام', 'subscription:draft:name'), b('✏️ URL', 'subscription:draft:url')],
      [b(`حالت: ${item.mode}`, 'subscription:draft:mode')], [b(`مخاطب: ${item.audience}`, 'subscription:draft:audience')],
      [b('✅ تایید و انتشار', 'subscription:draft:publish')]], 'subscriptions');
}

async function appPage(env: Env): Promise<Menu> {
  const { manifest } = await controlState(env);
  const releases = await getReleases(env).catch(() => []);
  const latest = releases.find(item => !item.draft && !item.prerelease);
  return page([
    '📱 برنامه', '', `آخرین Release: ${latest?.tag_name || noData}`,
    `نسخه پیشنهادی: ${manifest.update.recommended || noData}`,
    `حداقل نسخه: ${manifest.update.minimum || noData}`,
    `اطلاعیه فعال: ${manifest.announcements.filter(item => item.enabled).length}`,
    `Managed Subscription: ${manifest.subscriptions.filter(item => item.enabled).length}`,
  ].join('\n'), [
    [b('🚀 نسخه و انتشار', 'releases'), b('📨 اطلاعیه‌ها', 'notices')],
    [b('🔗 اشتراک‌ها', 'subscriptions'), b('🚩 Feature Flags', 'flags')],
    [b('⚙️ تنظیمات', 'settings')],
  ], 'home');
}

async function settingsPage(env: Env): Promise<Menu> {
  const { manifest } = await controlState(env);
  const support = manifest.supportLinks.GitHub || noData;
  return page([
    '⚙️ تنظیمات Ubique', '', `آمار اختیاری مصرف: ${manifest.monitoring.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `Feedback: ${manifest.feedback.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `Crash Reports: ${manifest.crashReports.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `Maintenance: ${manifest.maintenance.enabled ? '🟢 فعال' : '🔴 غیرفعال'}`,
    `فاصله Sync: ${manifest.syncIntervalMinutes} دقیقه`, `لینک پشتیبانی: ${support}`,
    manifest.maintenance.message ? `متن Maintenance: ${manifest.maintenance.message}` : '',
  ].filter(Boolean).join('\n'), [
    [b(`${manifest.monitoring.enabled ? '🟢' : '🔴'} Analytics`, 'settings:toggle:analytics'),
      b(`${manifest.feedback.enabled ? '🟢' : '🔴'} Feedback`, 'settings:toggle:feedback')],
    [b(`${manifest.crashReports.enabled ? '🟢' : '🔴'} Crash Reports`, 'settings:toggle:crashReports'),
      b(`${manifest.maintenance.enabled ? '🟢' : '🔴'} Maintenance`, 'settings:toggle:maintenance')],
    [b(`⏱ Sync: ${manifest.syncIntervalMinutes} دقیقه`, 'settings:input:syncIntervalMinutes')],
    [b('🔗 لینک پشتیبانی', 'settings:input:supportUrl'), b('📝 متن Maintenance', 'settings:input:maintenanceMessage')],
    [b('🚩 Feature Flags', 'flags')], [b('💬 Feedback و Crash', 'monitor')],
    [b('↩️ تاریخچه تنظیمات', 'revisions')],
  ], 'home');
}

async function flagsPage(env: Env): Promise<Menu> {
  const { manifest } = await controlState(env);
  return page(`🚩 Feature Flags\n\n${consumedFeatureFlags.map(flag => `${manifest.featureFlags[flag] !== false ? '🟢' : '🔴'} ${flag}`).join('\n')}`,
    consumedFeatureFlags.map(flag => [b(`${manifest.featureFlags[flag] !== false ? '🟢' : '🔴'} ${flag}`, `settings:toggle:flag-${flag}`)]), 'settings');
}

async function routeReportPage(env: Env, days: 1 | 7, offset: number): Promise<Menu> {
  const {data: d, more} = await routeStats(env, days, offset);
  const lines = ['🩺 بررسی لاگ اتصال', days === 1 ? 'دیروز به وقت تهران' : '۷ روز کامل گذشته به وقت تهران'];
  if (!d) {
    lines.push('هنوز گزارشی در این بازه نرسیده. گزارش هر روز در اولین همگام‌سازی پس از نیمه‌شب ارسال می‌شود.');
  } else {
    lines.push(`${d.platform} · v${d.version} · ${formatNumber(d.reports)} گزارش روزانه`, '');
    const rate = (name: string, ok: number, failed: number) => {
      const total = ok + failed;
      if (!total) return;
      const warn = total >= 10 && failed / total >= 0.2;
      lines.push(`${warn ? '⚠️ ' : ''}${name}  ${(100 * ok / total).toFixed(1)}%  (${formatNumber(ok)} از ${formatNumber(total)})`);
    };
    rate('شروع خودکار', d.autoConnected, d.autoFailed);
    rate('شروع دستی', d.manualConnected, d.manualFailed);
    rate('تعویض خودکار زنده', d.liveSwitched, d.liveSwitchFailed);
    rate('تعویض درخواستی', d.requestedSwitched, d.requestedSwitchFailed);
    rate('پاسخ پینگ اصلی', d.replies, d.failures);
    if (d.replies) lines.push(`پینگ میانگین ${formatNumber(d.totalDelayMs / d.replies)} و بیشینه ${formatNumber(d.maxDelayMs)} میلی‌ثانیه`);
    const count = (name: string, n: number) => { if (n) lines.push(`${name}  ${formatNumber(n)}`); };
    if (d.autoFailed + d.manualFailed) lines.push('', 'علت‌های شروع ناموفق');
    count('اینترنت تأیید نشد', d.internetUnconfirmed);
    count('کانفیگ سالم پیدا نشد', d.noCandidate);
    count('خطای آماده‌سازی پروفایل', d.profileFailure);
    count('خطای اجرای هسته', d.coreFailure);
    lines.push('');
    count('پاسخ مقصد دوم پس از خطا', d.secondarySuccess);
    count('نشانه‌های افت دانلود', d.downloadDrop);
    count('بازیابی با سرور جایگزین', d.failover);
    count('تعویض برای مسیر بهتر', d.betterRoute);
    count('تغییر شبکه', d.networkChanges);
    if (lines.some(line => line.startsWith('⚠️'))) lines.push('⚠️ حداقل ۲۰٪ خطا در ۱۰ تلاش یا بیشتر');
  }
  const nav: Button[] = [];
  if (offset > 0) nav.push(b('قبلی', `routes:${days}:${offset - 1}`));
  if (more) nav.push(b('بعدی', `routes:${days}:${offset + 1}`));
  return page(lines.join('\n').trim(), [
    [b('دیروز', 'routes:1:0'), b('۷ روز', 'routes:7:0'), b('🔄', `routes:${days}:${offset}`)],
    ...(nav.length ? [nav] : []),
  ], 'stats:today');
}

async function statsPage(env: Env, period: Period, versionPage = 0): Promise<Menu> {
  if (!['today', '7d', '30d'].includes(period)) throw new Error('Invalid analytics period');
  const data = await userStats(env, period, versionPage);
  const platformLabels: Record<string, string> = { android: '📱 Android', windows: '🖥 Windows', linux: '🐧 Linux', macos: '🍎 macOS' };
  const lines = [
    '👥 آمار کاربران', '', `کل نصب‌های ثبت‌شده: ${formatNumber(data.total)}`,
    `نصب جدید امروز (تا این لحظه): ${formatNumber(data.newToday)}`,
    `نصب جدید دیروز (روز کامل): ${formatNumber(data.newYesterday)}`,
    `نصب دیروز تا همین ساعت: ${formatNumber(data.newYesterdayToNow)}`,
    `رشد تا همین ساعت: ${percent(data.growthPercent)}`,
    `آخرین حضور ثبت‌شده در بازه: ${formatNumber(data.activeInPeriod)}`,
    `نصب‌های دارای فعالیت گزارش‌شده: ${formatNumber(data.activityUsers)} · روزهای نصب-فعال: ${formatNumber(data.activityDays)}`,
    `آخرین حضور: امروز ${formatNumber(data.dau)} · ۷ روز ${formatNumber(data.wau)} · ۳۰ روز ${formatNumber(data.mau)}`,
    `نصب‌های دارای نشست VPN: ${formatNumber(data.sessionUsers)} · نشست‌ها: ${formatNumber(data.sessionCount)}`,
    ...(data.sessionCount ? [
      `زمان اتصال: ${formatNumber(data.sessionSeconds / 60)} دقیقه · میانگین هر نشست: ${formatNumber(data.sessionSeconds / data.sessionCount / 60)} دقیقه`,
      `میانگین نشست برای هر نصب گزارش‌دهنده: ${formatNumber(data.sessionCount / data.sessionUsers)}`,
      `دانلود: ${formatNumber(data.downloadBytes / 1048576)} MiB · آپلود: ${formatNumber(data.uploadBytes / 1048576)} MiB`,
      ...(data.averageDelayMs === null ? [] : [`میانگین پینگ اندازه‌گیری‌شده: ${formatNumber(data.averageDelayMs)} ms`]),
    ] : []),
    '', 'توزیع نصب‌های ثبت‌شده:',
    ...data.platforms.map(item => `${platformLabels[item.platform] || item.platform}: ${formatNumber(item.count)}`),
    '', `نسخه‌ها · صفحه ${formatNumber(versionPage + 1)}:`, ...data.versions.map(item => `${item.version}: ${formatNumber(item.count)}`),
    '', 'آخرین حضور حداکثر هر ۳ روز یا هنگام تغییر نسخه به‌روز می‌شود؛ معیار استفاده روزانه نیست.',
    'فعالیت و نشست VPN فقط بر پایه گزارش اختیاری هستند؛ نبود گزارش به معنی نبود استفاده نیست.',
  ];
  return page(lines.join('\n'), [
    [b(period === 'today' ? '✓ امروز' : 'امروز', 'stats:today'), b(period === '7d' ? '✓ ۷ روز' : '۷ روز', 'stats:7d'), b(period === '30d' ? '✓ ۳۰ روز' : '۳۰ روز', 'stats:30d')],
    ...(versionPage > 0 || data.moreVersions ? [[...(versionPage > 0 ? [b('نسخه‌های قبلی', `stats:${period}:${versionPage - 1}`)] : []), ...(data.moreVersions && versionPage < 10000 ? [b('نسخه‌های بعدی', `stats:${period}:${versionPage + 1}`)] : [])]] : []),
    [b('📋 فهرست نصب‌ها', 'joins:0'), b('🔄 بروزرسانی', `stats:${period}`)],
    [b('📈 نمودارها', 'growth:total:30'), b('🩺 بررسی لاگ اتصال', 'routes:7:0')],
  ], 'home');
}

async function showGrowth(env: Env, admin: number, chat: number, messageId: number, days: 7 | 30, kind: ChartKind) {
  const series = await growthSeries(env, days, kind);
  const photo = await growthChart(series.points);
  const caption = [
    `${{total: 'کل نصب‌ها', new: 'نصب‌های جدید روزانه', users: 'نصب‌های دارای نشست VPN در هر روز', sessions: 'نشست‌های VPN در هر روز', traffic: 'ترافیک VPN روزانه (MiB)'}[kind]} · ${days} روز`,
    `${series.first} تا ${series.today}`,
    ...(kind === 'total' || kind === 'new' ? [`نصب جدید: ${formatNumber(series.added)} · جمع نصب‌ها: ${formatNumber(series.total)}`] : ['بر اساس نشست‌های اختیاری گزارش‌شده؛ داده موجود ممکن است کامل نباشد.']),
  ].join('\n');
  const keyboard = JSON.stringify({ inline_keyboard: [
    [b(days === 7 ? '✓ ۷ روز' : '۷ روز', `growth:${kind}:7`), b(days === 30 ? '✓ ۳۰ روز' : '۳۰ روز', `growth:${kind}:30`)],
    [b(kind === 'total' ? '✓ کل نصب' : 'کل نصب', `growth:total:${days}`), b(kind === 'new' ? '✓ نصب جدید' : 'نصب جدید', `growth:new:${days}`)],
    [b(kind === 'users' ? '✓ کاربران VPN' : 'کاربران VPN', `growth:users:${days}`), b(kind === 'sessions' ? '✓ نشست‌ها' : 'نشست‌ها', `growth:sessions:${days}`), b(kind === 'traffic' ? '✓ ترافیک' : 'ترافیک', `growth:traffic:${days}`)],
    [b('‹ آمار کاربران','stats:today')],
  ] });
  const edit = new FormData();
  edit.set('chat_id',String(chat));
  edit.set('message_id',String(messageId));
  edit.set('media',JSON.stringify({type:'photo',media:'attach://chart',caption}));
  edit.set('chart',photo,'growth.png');
  edit.set('reply_markup',keyboard);
  try {
    await telegram(env,'editMessageMedia',edit);
    await rememberPanel(env,admin,chat,messageId);
  } catch (error) {
    if (!(error instanceof TelegramApiError) || error.status !== 400) throw error;
    const form = new FormData();
    form.set('chat_id',String(chat));
    form.set('photo',photo,'growth.png');
    form.set('caption',caption);
    form.set('reply_markup',keyboard);
    const sent = await telegram(env,'sendPhoto',form) as {message_id: number};
    await rememberPanel(env,admin,chat,sent.message_id);
    await deleteChatMessage(env,chat,messageId);
  }
}

async function joinsPage(env: Env, pageNumber: number): Promise<Menu> {
  const pageIndex = Number.isSafeInteger(pageNumber) && pageNumber >= 0 && pageNumber <= 10000 ? pageNumber : 0;
  const rows = await installationList(env, pageIndex * 10);
  const lines = rows.map(row => [
    `${row.install_id} · ${row.platform} · ${row.version}`,
    ...(row.model ? [`${row.manufacturer} ${row.model} · Android ${row.android_release} (API ${row.sdk})`] : []),
    `عضویت: ${row.first_seen.slice(0, 10)} · آخرین حضور ثبت‌شده: ${row.last_seen.slice(0, 10)}`,
  ].join('\n'));
  const navigation: Button[] = [];
  if (pageIndex > 0) navigation.push(b('⬅️ قبلی', `joins:${pageIndex - 1}`));
  if (rows.length === 10) navigation.push(b('بعدی ➡️', `joins:${pageIndex + 1}`));
  return page(['📋 نصب‌های ناشناس', '', ...lines, ...(rows.length ? [] : ['موردی وجود ندارد.'])].join('\n'), [navigation], 'stats:today');
}

async function adStatsPage(env: Env, period: Period, selectedProvider?: Provider): Promise<Menu> {
  if (!['today', '7d', '30d'].includes(period)) throw new Error('Invalid analytics period');
  const [{ manifest }, data] = await Promise.all([controlState(env), adStats(env, period)]);
  const providers = selectedProvider ? [selectedProvider] : ['aads', 'adivery', 'direct'] as Provider[];
  const pct = (numerator: number, denominator: number) => denominator ? `${(numerator * 100 / denominator).toFixed(1)}%` : noData;
  const details = providers.map(provider => {
    const sourceRows = data.metrics.filter(item => item.provider === provider);
    const count = (event: string) => sum(sourceRows, event);
    const requests = count('adRequest');
    const loaded = count('adLoaded');
    const impressions = count('adImpression');
    const revenue = revenueText(data.revenue.filter(item => item.provider === provider));
    const requestsText = manifest.monitoring.enabled ? formatNumber(requests) : noData;
    const loadedText = provider === 'aads' || !manifest.monitoring.enabled ? noData : formatNumber(loaded);
    const impressionsText = provider === 'aads' || !manifest.monitoring.enabled ? noData : formatNumber(impressions);
    const errorsText = manifest.monitoring.enabled ? formatNumber(count('adError')) : noData;
    const clicksText = provider === 'aads' || !manifest.monitoring.enabled ? noData : formatNumber(count('adClick'));
    return [
      `━━ ${providerName[provider]} ━━`,
      `درآمد تاییدشده: ${revenue}`,
      `Requests: ${requestsText} · Loaded: ${loadedText}`,
      `Impressions: ${impressionsText}`,
      `Errors: ${errorsText} · No Fill: داده قابل اتکا در SDK موجود نیست · Clicks: ${clicksText}`,
      provider === 'aads' ? 'Fill/Show Rate: unavailable؛ بارگذاری WebView معادل نمایش تبلیغ نیست.'
        : `Fill Rate: ${pct(loaded, requests)} · Show Rate: ${pct(impressions, loaded)}`,
      ...placementNames.map(name => {
        const part = sourceRows.filter(item => item.placement === name);
        return `${names[name]}: request ${manifest.monitoring.enabled ? sum(part, 'adRequest') : noData} · loaded ${provider === 'aads' || !manifest.monitoring.enabled ? noData : sum(part, 'adLoaded')} · shown ${provider === 'aads' || !manifest.monitoring.enabled ? noData : sum(part, 'adImpression')}`;
      }),
    ].join('\n');
  });
  return page([
    '💰 درآمد و عملکرد', '', `بازه: ${period === 'today' ? 'امروز' : period === '7d' ? '7 روز' : '30 روز'}`,
    manifest.monitoring.enabled
      ? 'Performance از Client callbackهاست و تایید مستقل Provider محسوب نمی‌شود.'
      : 'Performance unavailable است؛ جمع‌آوری آمار Client در تنظیمات غیرفعال است.',
    data.revenue.length ? 'Revenue از گزارش تاییدشده Provider نمایش داده می‌شود.' : 'هنوز هیچ گزارش درآمد تاییدشده‌ای از Provider دریافت نشده است.',
    '', ...details,
  ].join('\n'), [
    [b(`${period === 'today' ? '✅ ' : ''}امروز`, 'adstats:today'), b(`${period === '7d' ? '✅ ' : ''}7 روز`, 'adstats:7d'), b(`${period === '30d' ? '✅ ' : ''}30 روز`, 'adstats:30d')],
    [b('همه', `adstats:${period}`), ...(['aads', 'adivery', 'direct'] as Provider[]).map(provider => b(providerName[provider], `adstats:${period}:${provider}`))],
    [b('🔄 بروزرسانی', `adstats:${period}${selectedProvider ? `:${selectedProvider}` : ''}`)],
  ], 'ads');
}
function sum(rows: { event_name: string; count: number }[], event: string) { return rows.filter(row => row.event_name === event).reduce((total, row) => total + row.count, 0); }
function revenueText(rows: { provider: string; currency: string; amount_minor: number }[]) {
  return rows.length ? rows.map(item => `${providerName[item.provider as Provider] || item.provider}: ${(item.amount_minor / 100).toFixed(2)} ${item.currency}`).join(' · ') : noData;
}

async function feedbackPage(env: Env, offset: number): Promise<Menu> {
  const rows = await feedbackList(env, offset);
  const buttons: Button[][] = rows.map(item => [b(`${item.read_at ? '⚪' : '🟢'} ${item.platform} · ${item.version} · ${dateText(item.created_at)}`,
    `feedback:open:${item.id}`)]);
  if (offset > 0) buttons.push([b('‹ قبلی', `feedback:page:${Math.max(0, offset - 8)}`)]);
  if (rows.length === 8) buttons.push([b('بعدی ›', `feedback:page:${offset + 8}`)]);
  buttons.push([inlineButton('🔎 جستجوی Feedback', 'feedback ')]);
  return page(`💬 Feedback\nخوانده‌نشده: ${await feedbackUnread(env)}\n\nبرای جزئیات یک مورد را انتخاب کنید.`, buttons, 'monitor');
}

async function crashPage(env: Env, offset: number): Promise<Menu> {
  const rows = await crashList(env, offset);
  const buttons: Button[][] = rows.map(item => [b(`${item.read_at ? '⚪' : '🟠'} ${item.platform} · ${item.version} · ${item.error_type} ×${item.occurrences}`,
    `crashes:open:${item.id}`)]);
  if (offset > 0) buttons.push([b('‹ قبلی', `crashes:page:${Math.max(0, offset - 8)}`)]);
  if (rows.length === 8) buttons.push([b('بعدی ›', `crashes:page:${offset + 8}`)]);
  buttons.push([inlineButton('🔎 جستجوی Crash', 'crash ')]);
  return page(`🐞 Crash Reports\nخوانده‌نشده: ${await newCrashCount(env)}\n\nStack traceها پیش از ذخیره پاکسازی می‌شوند.`, buttons, 'monitor');
}

async function monitorPage(env: Env): Promise<Menu> {
  const [unread, crashes] = await Promise.all([feedbackUnread(env), newCrashCount(env)]);
  return page(`💬 بازخورد و گزارش خطا\n\nبازخورد خوانده‌نشده: ${unread}\nCrash خوانده‌نشده: ${crashes}`,
    [[b('💬 Feedbackها', 'feedback'), b('🐞 Crash Reports', 'crashes')], [b('🔄 بروزرسانی', 'monitor')]], 'home');
}

async function revisionsPage(env: Env): Promise<Menu> {
  const revisions = await revisionList(env, 12);
  return page('↩️ تاریخچه تنظیمات\n\nRollback یک Snapshot را با Revision جدید منتشر می‌کند.',
    [...revisions.map(item => [b(`Revision ${item.revision} · ${dateText(item.created_at)} · ${item.changed_by}`, `revision:restore:${item.revision}`)]),
      [inlineButton('🔎 جستجوی Revision', 'revision ')]], 'settings');
}

async function releasePage(env: Env, offset = 0): Promise<Menu> {
  const [releases, { manifest }] = await Promise.all([getReleases(env), controlState(env)]);
  const stable = releases.filter(item => !item.draft && !item.prerelease);
  const items = releases.slice(offset, offset + menuPageSize);
  return page([
    '🚀 نسخه و انتشار', '', `آخرین نسخه پایدار: ${stable[0]?.tag_name || noData}`,
    `نسخه پیشنهادی: ${manifest.update.recommended || noData}`,
    `حداقل نسخه: ${manifest.update.minimum || noData}`,
    '', ...items.map(item => `${item.draft ? 'Draft' : item.prerelease ? 'Prerelease' : 'Stable'} · ${item.tag_name} · ${dateText(item.published_at)}`),
  ].join('\n'), [
    [b('🔎 Releaseهای GitHub', 'release:list'), b('نسخه پیشنهادی', 'release:recommended')],
    [b('حداقل نسخه', 'release:minimum')],
    [b('🚀 اجرای Build', 'workflow:confirm')], [b('📋 تاریخچه Workflow', 'workflow')],
    [inlineButton('🔎 جستجوی Release', 'release ')],
    ...nav('release:list', offset, offset + menuPageSize < releases.length),
  ], 'home');
}

async function releasePicker(env: Env, field: string, offset = 0): Promise<Menu> {
  if (field !== 'recommended' && field !== 'minimum') throw new Error('Invalid version selector');
  const releases = await getReleases(env);
  const stable = releases.filter(item => !item.draft && !item.prerelease);
  const items = stable.slice(offset, offset + menuPageSize);
  return page(`انتخاب ${field === 'recommended' ? 'نسخه پیشنهادی' : 'حداقل نسخه'} از Stable Releaseها:`,
    [...items.map(item => [b(item.tag_name, `release:set:${field}:${encodeURIComponent(item.tag_name)}`)]),
      [inlineButton('🔎 جستجوی نسخه', `${field} `)],
      ...nav(`release:${field}`, offset, offset + menuPageSize < stable.length)], 'releases');
}

async function getReleases(env: Env) {
  if (releaseCache.expires > Date.now()) return releaseCache.value;
  const data = await ensure<Release[]>(github(env, '/releases?per_page=100'));
  releaseCache = { expires: Date.now() + 5 * 60_000, value: data };
  return data;
}
let releaseCache: { expires: number; value: Release[] } = { expires: 0, value: [] };

async function workflowPage(env: Env, notice = '', offset = 0): Promise<Menu> {
  const { workflows, workflow_runs } = await workflowData(env);
  const items = workflow_runs.slice(offset, offset + menuPageSize);
  const rows: Button[][] = items.map(run => [urlButton(`${run.name} · ${run.conclusion || run.status} · #${run.run_number}`, run.html_url)]);
  rows.push([inlineButton('🔎 جستجوی اجراها', 'workflow ')]);
  rows.push(...nav('workflow:page', offset, offset + menuPageSize < workflow_runs.length));
  return page([
    '🐙 GitHub Actions', '', notice,
    ...workflows.filter(flow => flow.state === 'active').map(flow => `Workflow فعال: ${flow.name}`),
    '', 'برای Build فقط Workflow release.yml با یک Tag موجود اجرا می‌شود؛ Publish، Tag و Release جدید ساخته نمی‌شوند.',
  ].filter(Boolean).join('\n'), rows, 'releases');
}

let workflowCache: { expires: number; value: WorkflowData } = { expires: 0, value: { workflows: [], workflow_runs: [] } };
async function workflowData(env: Env): Promise<WorkflowData> {
  if (workflowCache.expires > Date.now()) return workflowCache.value;
  const [workflows, runs] = await Promise.all([
    ensure<{ workflows: WorkflowData['workflows'] }>(github(env, '/actions/workflows?per_page=20')),
    ensure<{ workflow_runs: WorkflowRun[] }>(github(env, '/actions/runs?per_page=100')),
  ]);
  workflowCache = { expires: Date.now() + 60_000, value: { workflows: workflows.workflows, workflow_runs: runs.workflow_runs } };
  return workflowCache.value;
}

async function buildConfirm(env: Env): Promise<Menu> {
  const latest = (await getReleases(env)).find(item => !item.draft && !item.prerelease);
  if (!latest) return page('Stable Release موجودی برای Build پیدا نشد. ابتدا یک تگ/Release معتبر لازم است.', [], 'releases');
  return page(`🚀 تایید اجرای Build\n\nWorkflow: release.yml\nTag موجود: ${latest.tag_name}\nPublish Release: خاموش\n\nپس از تایید فقط Artifactهای همین Tag ساخته می‌شوند.`,
    [[b('✅ اجرای Build', `workflow:run:${encodeURIComponent(latest.tag_name)}`)]], 'releases');
}

async function healthPage(env: Env): Promise<Menu> {
  const state = await controlState(env);
  return page(`🟢 Worker و D1 پاسخ‌گو هستند.\nRevision ${state.manifest.revision}\nآخرین تغییر: ${dateText(state.manifest.publishedAt)}`,
    [[b('🔄 بروزرسانی', 'health')]], 'home');
}

async function handleInput(env: Env, admin: number, chat: number, state: AdminState, rawText: string) {
  const text = rawText.trim();
  if (!text || text.length > 2000) throw new Error('Input must contain 1..2000 characters');
  if (state.chat_id !== String(chat) || state.expires_at <= Date.now()) throw new Error('Conversation expired');
  const messageId = state.menu_message_id;
  const data = draftFrom(state);
  const integer = (value: string) => {
    const normalized = value.replace(/[۰-۹]/g, digit => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(digit)))
      .replace(/[٠-٩]/g, digit => String('٠١٢٣٤٥٦٧٨٩'.indexOf(digit)));
    const parsed = Number(normalized);
    if (!Number.isSafeInteger(parsed)) throw new Error('Expected integer');
    return parsed;
  };
  const optionalText = (value: string) => value.toLowerCase() === 'خالی' ? '' : value;
  const isoUtc = (value: string) => {
    if (!value.endsWith('Z') || !Number.isFinite(Date.parse(value))) throw new Error('Expected ISO UTC date');
    return new Date(value).toISOString();
  };

  if (state.action === 'placement:open') {
    const [placementName, field] = state.entity_id.split(':');
    const placement = validPlacement(placementName);
    const value = integer(text);
    const interstitial = placement.endsWith('Interstitial');
    await updateManifest(env, d => {
      if (field === 'cooldown' && value >= (interstitial ? 60 : 0) && value <= 86400)
        d.ads.placements[placement].cooldownSeconds = value;
      else if (field === 'daily' && value >= (interstitial ? 1 : 0) && value <= 100)
        d.ads.placements[placement].dailyLimit = value;
      else throw new Error('Value is outside the allowed range');
      return d;
    }, String(admin));
    await clearState(env, admin);
    await show(env, admin, chat, await placementPage(env, placement), messageId);
    return;
  }
  if (state.action === 'campaign:open') {
    const [id, field] = state.entity_id.split(':');
    const placement = validPlacement(String(data.placement));
    const campaign = data.campaign as Campaign | undefined;
    if (!campaign || id !== campaignId(placement)) throw new Error('Direct campaign draft is invalid');
    const value = field === 'imageUrl' || field === 'targetUrl' ? optionalText(text) : text;
    if (field === 'title') campaign.title = value;
    else if (field === 'description') campaign.description = value;
    else if (field === 'buttonText') campaign.buttonText = value;
    else if (field === 'imageUrl' || field === 'targetUrl') {
      if (value) validHttps(value);
      if (field === 'imageUrl') campaign.imageUrl = value; else campaign.targetUrl = value;
    } else if (field === 'startAt' || field === 'endAt') {
      const parsed = isoUtc(text);
      if (field === 'startAt') campaign.startAt = parsed; else campaign.endAt = parsed;
    } else throw new Error('Invalid Direct campaign field');
    await saveState(env, { ...state, temporary_data: JSON.stringify({ ...data, campaign }), expected_input: '', expires_at: Date.now() + stateTtl });
    await show(env, admin, chat, campaignDraftPage(campaign), messageId);
    return;
  }
  if (state.action === 'notice:title') {
    if (!text || text.length > 80) throw new Error('Invalid notice title');
    await showInput(env, admin, chat, messageId, 'notice:message', state.entity_id, 'message',
      `موضوع: ${text}\n\nمتن اطلاعیه را ارسال کنید.`, { title: text });
    return;
  }
  if (state.action === 'notice:message') {
    if (!text || text.length > 1000) throw new Error('Invalid notice text');
    const announcement: AnnouncementDraft = {
      id: state.entity_id, title: String(data.title || ''), message: text, endsAt: '', enabled: true,
      display: 'popup', restrictClose: false, waitSeconds: 0, audience: 'all',
      minimumVersion: '', maximumVersion: '', frequency: 'once', link: '', createdAt: new Date().toISOString(),
    };
    await saveState(env, { ...state, action: 'notice-draft', expected_input: '', temporary_data: JSON.stringify({ announcement }), expires_at: Date.now() + stateTtl });
    await show(env, admin, chat, noticeDraftPage(announcement), messageId);
    return;
  }
  if (state.action === 'notice-edit') {
    const [id, field] = state.entity_id.split(':');
    if (field === 'wait') {
      const waitSeconds = integer(text);
      if (!Number.isInteger(waitSeconds) || waitSeconds < 0 || waitSeconds > 60) throw new Error('Wait must be 0..60');
      await updateManifest(env, d => {
        const notice = findNotice(d, id);
        notice.waitSeconds = waitSeconds;
        notice.restrictClose = waitSeconds > 0;
        if (waitSeconds > 0 && notice.display === 'notification') notice.display = 'both';
        return d;
      }, String(admin));
    } else {
      await updateManifest(env, d => {
        const item = findNotice(d, id);
        if (field === 'title') item.title = text;
        else if (field === 'message') item.message = text;
        else if (field === 'link') { item.link = text.toLowerCase() === 'خالی' ? '' : text; if (item.link) validHttps(item.link); }
        else if (field === 'endsAt') {
          item.endsAt = optionalText(text);
          if (item.endsAt) item.endsAt = isoUtc(item.endsAt);
        } else if (field === 'minimumVersion' || field === 'maximumVersion') {
          const version = optionalText(text);
          if (version && !/^\d+\.\d+\.\d+$/.test(version)) throw new Error('Invalid version');
          item[field] = version;
        } else throw new Error('Invalid announcement field');
        return d;
      }, String(admin));
    }
    await clearState(env, admin);
    await show(env, admin, chat, await noticePage(env, id), messageId);
    return;
  }
  if (state.action === 'notice-draft') {
    const item = data.announcement as AnnouncementDraft;
    const field = state.expected_input.replace('notice-draft-', '');
    if (field === 'wait') {
      const value = integer(text);
      if (!Number.isInteger(value) || value < 0 || value > 60) throw new Error('Wait must be 0..60');
      item.waitSeconds = value;
      item.restrictClose = value > 0;
      if (value > 0 && item.display === 'notification') item.display = 'both';
    } else if (field === 'title') item.title = str(text,80,1);
    else if (field === 'message') item.message = str(text,1000,1);
    else if (field === 'link') { item.link = text.toLowerCase() === 'خالی' ? '' : text; if (item.link) validHttps(item.link); }
    else if (field === 'endsAt') {
      item.endsAt = optionalText(text);
      if (item.endsAt) item.endsAt = isoUtc(item.endsAt);
    } else if (field === 'minimumVersion' || field === 'maximumVersion') {
      item[field] = optionalText(text);
      if (item[field] && !/^\d+\.\d+\.\d+$/.test(item[field]!)) throw new Error('Invalid version');
    } else throw new Error('Invalid announcement field');
    await saveState(env, { ...state, expected_input: '', temporary_data: JSON.stringify({ ...data, announcement: item }), expires_at: Date.now() + stateTtl });
    await show(env, admin, chat, noticeDraftPage(item, Number(data.expiresInHours ?? 0)), messageId);
    return;
  }
  if (state.action === 'subscription:name') {
    if (!text) throw new Error('Name cannot be empty');
    await showInput(env, admin, chat, messageId, 'subscription:url', state.entity_id, 'url',
      'Subscription URL با HTTPS را ارسال کنید.', { name: text });
    return;
  }
  if (state.action === 'subscription:url') {
    validHttps(text);
    const item: ManagedSubscription = {
      id: state.entity_id, name: String(data.name || ''), url: text, enabled: true,
      mode: 'optional', audience: 'all',
    };
    await saveState(env, { ...state, action: 'subscription-draft', expected_input: '', temporary_data: JSON.stringify({ subscription: item }), expires_at: Date.now() + stateTtl });
    await show(env, admin, chat, subscriptionDraftPage(item), messageId);
    return;
  }
  if (state.action === 'subscription:edit') {
    const [id, field] = state.entity_id.split(':');
    await updateManifest(env, d => {
      const item = findSubscription(d, id);
      if (field === 'name') item.name = text;
      else if (field === 'url') { validHttps(text); item.url = text; }
      return d;
    }, String(admin));
    await clearState(env, admin);
    await show(env, admin, chat, await subscriptionPage(env, id), messageId);
    return;
  }
  if (state.action === 'subscription-draft') {
    const item = data.subscription as ManagedSubscription;
    const field = state.expected_input.replace('subscription-draft-', '');
    if (field === 'name') item.name = text;
    else if (field === 'url') { validHttps(text); item.url = text; }
    await saveState(env, { ...state, expected_input: '', temporary_data: JSON.stringify({ ...data, subscription: item }), expires_at: Date.now() + stateTtl });
    await show(env, admin, chat, subscriptionDraftPage(item), messageId);
    return;
  }
  if (state.action === 'settings') {
    const field = state.entity_id;
    await updateManifest(env, d => {
      if (field === 'syncIntervalMinutes') {
      const value = integer(text);
        if (!Number.isInteger(value) || value < 5 || value > 360) throw new Error('Sync interval must be 5..360');
        d.syncIntervalMinutes = value;
      } else if (field === 'supportUrl') { validHttps(text); d.supportLinks.GitHub = text; }
      else if (field === 'maintenanceMessage') d.maintenance.message = text;
      else throw new Error('Invalid setting field');
      return d;
    }, String(admin));
    await clearState(env, admin);
    await show(env, admin, chat, await settingsPage(env), messageId);
    return;
  }
  throw new Error('Conversation expired or input is not expected');
}

function validHttps(value: string) {
  if (value.length > 2000) throw new Error('URL too long');
  const url = new URL(value);
  if (url.protocol !== 'https:' || !url.hostname || url.username || url.password) throw new Error('HTTPS URL required');
}


async function answerInline(env: Env, admin: number, query: InlineQuery) {
  const [prefix, ...searchParts] = query.query.trim().split(/\s+/);
  const search = searchParts.join(' ').toLowerCase();
  const offset = readOffset(query.offset);
  const end = offset + menuPageSize + 1;
  const results: ReturnType<typeof inlineResult>[] = [];
  if (['release', 'recommended', 'minimum'].includes(prefix)) {
    const releases = (await getReleases(env)).filter(item => !item.draft && !item.prerelease &&
      `${item.tag_name} ${item.name} ${item.body}`.toLowerCase().includes(search)).slice(offset, end);
    const kind = prefix === 'release' ? 'release' : prefix;
    for (const [index, item] of releases.entries()) results.push(inlineResult(env, admin, kind,
      prefix === 'release' ? item.tag_name : `${prefix}:${item.tag_name}`,
      item.tag_name, item.name || item.tag_name, `Stable Release · ${dateText(item.published_at)}`, index + offset));
  } else if (['subscription', 'notice'].includes(prefix)) {
    const { manifest } = await controlState(env);
    const items = prefix === 'subscription' ? manifest.subscriptions : manifest.announcements;
    for (const [index, item] of items.filter(value => `${value.id} ${'name' in value ? value.name : value.title}`.toLowerCase().includes(search))
      .slice(offset, end).entries()) {
      const title = 'name' in item ? item.name : item.title;
      results.push(inlineResult(env, admin, prefix, item.id, title, prefix === 'notice' ? 'اطلاعیه' : 'Subscription',
        'جزئیات فقط در پنل خصوصی مدیر نمایش داده می‌شود.', index + offset));
    }
  } else if (['feedback', 'crash'].includes(prefix)) {
    const items = prefix === 'feedback'
      ? await feedbackList(env, offset, search, menuPageSize + 1)
      : await crashList(env, offset, search, menuPageSize + 1);
    for (const [index, item] of items.entries()) {
      const id = item.id;
      const title = 'message' in item ? `Feedback ${id.slice(0, 8)}` : `Crash ${item.error_type} ${id.slice(0, 8)}`;
      results.push(inlineResult(env, admin, prefix, id, title, 'گزارش خصوصی', 'برای مشاهده جزئیات، مورد را باز کنید.', index + offset));
    }
  } else if (prefix === 'revision') {
    const items = await revisionList(env, 50);
    for (const [index, item] of items.filter(value => String(value.revision).includes(search)).slice(offset, end).entries())
      results.push(inlineResult(env, admin, 'revision', String(item.revision), `Revision ${item.revision}`, dateText(item.created_at),
        'برای Rollback به تایید در پنل خصوصی نیاز است.', index + offset));
  } else if (prefix === 'workflow') {
    const data = await workflowData(env);
    for (const [index, item] of data.workflow_runs.filter(value => `${value.name} ${value.run_number} ${value.conclusion || value.status}`.toLowerCase().includes(search)).slice(offset, end).entries())
      results.push(inlineResult(env, admin, 'workflow', String(item.id), `${item.name} · #${item.run_number}`,
        item.conclusion || item.status, item.html_url, index + offset));
  }
  const visible = results.slice(0, menuPageSize);
  if (visible.length) await env.DB.batch(visible.map(item => item.statement));
  await telegram(env, 'answerInlineQuery', {
    inline_query_id: query.id, results: visible.map(item => item.result), is_personal: true, cache_time: 15,
    next_offset: results.length > menuPageSize ? String(offset + menuPageSize) : '',
  });
}

function inlineResult(env: Env, admin: number, kind: string, id: string, title: string,
  description: string, extra: string, suffix: number) {
  const token = crypto.randomUUID().replaceAll('-', '').slice(0, 20);
  const statement = env.DB.prepare('INSERT INTO inline_actions (token, admin_id, item_type, item_id, expires_at) VALUES (?, ?, ?, ?, ?)')
    .bind(token, String(admin), kind, id, Date.now() + 180_000);
  return {
    statement,
    result: {
      type: 'article', id: `${kind}-${suffix}-${token}`, title: title.slice(0, 128), description: description.slice(0, 180),
      input_message_content: { message_text: `${title}\n${extra}`.slice(0, 900) },
      reply_markup: { inline_keyboard: [[b('بازکردن در پنل خصوصی', `open:${token}`)]] },
    },
  };
}

async function inlineAction(env: Env, admin: number, callback: Callback) {
  const token = (callback.data || '').startsWith('open:') ? callback.data!.slice(5) : '';
  const action = await env.DB.prepare('SELECT item_type, item_id FROM inline_actions WHERE token = ? AND admin_id = ? AND expires_at > ?')
    .bind(token, String(admin), Date.now()).first<{ item_type: string; item_id: string }>();
  if (!action) {
    await telegram(env, 'answerCallbackQuery', { callback_query_id: callback.id, text: 'پیوند منقضی شده است.' }).catch(() => undefined);
    return;
  }
  await telegram(env, 'answerCallbackQuery', { callback_query_id: callback.id }).catch(() => undefined);
  let menu: Menu;
  if (action.item_type === 'release') {
    const release = (await getReleases(env)).find(item => item.tag_name === action.item_id);
    menu = release ? page(`${release.tag_name}\n${release.name}\n\n${release.body.slice(0, 2400)}`,
      [[urlButton('باز کردن Release', release.html_url)]], 'releases') : page('Release پیدا نشد.', [], 'releases');
  } else if (action.item_type === 'recommended' || action.item_type === 'minimum') {
    const [field, tag] = action.item_id.split(':', 2);
    const release = (await getReleases(env)).find(item => item.tag_name === tag && !item.draft && !item.prerelease);
    menu = release ? page(`نسخه ${tag} را به‌عنوان ${field === 'recommended' ? 'نسخه پیشنهادی' : 'حداقل نسخه'} ثبت کنید؟`,
      [[b('✅ تایید', `release:confirm-set:${field}:${encodeURIComponent(tag)}`), urlButton('مشاهده Release', release.html_url)]], 'releases')
      : page('Release پیدا نشد.', [], 'releases');
  } else if (action.item_type === 'subscription') menu = await subscriptionPage(env, action.item_id);
  else if (action.item_type === 'notice') menu = await noticePage(env, action.item_id);
  else if (action.item_type === 'feedback') {
    const item = await feedbackItem(env, action.item_id);
    menu = item ? page(`Feedback · ${item.platform} · ${item.version}\n${dateText(item.created_at)}\n\n${item.message}`,
      [[b('علامت‌گذاری خوانده‌شده', `feedback:read:${item.id}`), b('حذف', `feedback:delete:${item.id}`)]], 'feedback') : page('Feedback پیدا نشد.', [], 'feedback');
  } else if (action.item_type === 'crash') {
    const item = await crashItem(env, action.item_id);
    menu = item ? page(`Crash · ${item.platform} · ${item.version} · ×${item.occurrences}\n${dateText(item.first_seen)} — ${dateText(item.last_seen)}\n${item.error_type}\n\n${item.stack}`,
      [[b('علامت‌گذاری خوانده‌شده', `crashes:read:${item.id}`)]], 'crashes') : page('Crash پیدا نشد.', [], 'crashes');
  } else if (action.item_type === 'revision') menu = page(`بازگردانی Revision ${action.item_id} را تایید کنید.`,
    [[b('ادامه', `revision:restore:${action.item_id}`)]], 'revisions');
  else if (action.item_type === 'workflow') {
    const response = await github(env, `/actions/runs/${encodeURIComponent(action.item_id)}`);
    const run = await ensure<{ html_url: string; name: string; status: string; conclusion: string | null; run_number: number }>(Promise.resolve(response));
    menu = page(`${run.name} · #${run.run_number}\n${run.conclusion || run.status}`,
      [[urlButton('بازکردن اجرا', run.html_url)]], 'workflow');
  } else menu = page('مورد پشتیبانی نمی‌شود.', [], 'home');
  await show(env, admin, admin, menu);
}
