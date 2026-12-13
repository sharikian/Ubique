import 'dart:async';

import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _otherContributors = FutureProvider<bool>((ref) async {
  final preferences = await SharedPreferences.getInstance();
  const cacheKey = 'about.otherContributors';
  final cached = preferences.getInt(cacheKey);
  final now = DateTime.now().millisecondsSinceEpoch;
  if (cached != null &&
      now - cached.abs() < const Duration(days: 1).inMilliseconds) {
    return cached > 0;
  }
  try {
    final response = await request.dio
        .get<List<dynamic>>(
          'https://api.github.com/repos/sharikian/Ubique/contributors?per_page=20',
        )
        .timeout(const Duration(seconds: 5));
    final found =
        response.data?.whereType<Map>().any(
          (item) => item['type'] == 'User' && item['login'] != 'sharikian',
        ) ??
        false;
    await preferences.setInt(cacheKey, found ? now : -now);
    return found;
  } on Exception {
    return (cached ?? 0) > 0;
  }
});

class AboutView extends ConsumerWidget {
  const AboutView({super.key});

  Future<void> _checkUpdate(BuildContext context, WidgetRef ref) async {
    if (ref.read(loadingProvider(LoadingTag.checkUpdate))) return;
    final commonAction = ref.read(commonActionProvider.notifier);
    final channel = ref.read(appSettingProvider).updateChannel;
    final result = await globalState.loadingRun(
      () async => (release: await request.checkForUpdate(channel)),
      title: context.appLocalizations.checkUpdate,
      tag: LoadingTag.checkUpdate,
    );
    if (result == null) return;
    unawaited(
      commonAction.checkUpdateResultHandle(data: result.release, isUser: true),
    );
  }

  Widget _buildLinkItem({
    required Glyph glyph,
    required String title,
    required String url,
    required String label,
  }) {
    return ListItem(
      leading: _GlyphBadge(glyph: glyph),
      title: Text(title),
      subtitle: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: const GlyphIcon(AppGlyphs.openExternal),
      onTap: () {
        dialogs.openUrl(url);
      },
    );
  }

  String _text(BuildContext context, String en, String fa) =>
      Localizations.localeOf(context).languageCode == 'fa' ? fa : en;

  Future<void> _sendFeedback(BuildContext context) async {
    final text = await dialogs.showCommonDialog<String>(
      child: InputDialog(
        title: _text(context, 'Feedback', 'بازخورد'),
        value: '',
        hintText: _text(
          context,
          'Describe the issue without links or private information.',
          'مشکل را بدون لینک یا اطلاعات خصوصی توضیح دهید.',
        ),
        maxLength: 500,
      ),
    );
    if (text == null || text.trim().length < 3 || !context.mounted) return;
    if (await control.feedback(text)) {
      if (!context.mounted) return;
      dialogs.showBanner(
        _text(context, 'Feedback sent.', 'بازخورد ارسال شد.'),
        level: BannerLevel.success,
      );
    } else {
      if (!context.mounted) return;
      dialogs.showBanner(
        _text(context, 'Could not send feedback.', 'ارسال بازخورد انجام نشد.'),
      );
    }
  }

  Widget _controlSettings(BuildContext context, WidgetRef ref) {
    return ListenableBuilder(
      listenable: control,
      builder: (context, _) {
        final manifest = control.manifest;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            generateSection(
              items: [
                ListItem(
                  leading: const _GlyphBadge(glyph: AppGlyphs.sync),
                  title: Text(context.appLocalizations.sync),
                  subtitle: control.lastSync == null
                      ? null
                      : LastUpdateTimeText(lastUpdateDate: control.lastSync),
                  onTap: control.refreshing
                      ? null
                      : () async {
                          final success = await control.refresh();
                          if (!context.mounted) return;
                          dialogs.showBanner(
                            success
                                ? context.appLocalizations.syncComplete
                                : context.appLocalizations.syncFailed,
                            level: success
                                ? BannerLevel.success
                                : BannerLevel.warning,
                          );
                        },
                ),
              ],
            ),
            if (manifest != null &&
                (manifest.maintenance.isNotEmpty ||
                    (manifest.flags['announcements'] != false &&
                        manifest.notices.any(
                          (notice) =>
                              notice.enabled &&
                              (notice.expires == null ||
                                  notice.expires!.isAfter(DateTime.now())),
                        ))))
              generateSection(
                title: _text(context, 'Announcements', 'اطلاعیه‌ها'),
                items: [
                  if (manifest.maintenance.isNotEmpty)
                    ListItem(
                      title: Text(_text(context, 'Maintenance', 'نگهداری')),
                      subtitle: Text(manifest.maintenance),
                    ),
                  for (final notice in manifest.notices)
                    if (manifest.flags['announcements'] != false &&
                        notice.enabled &&
                        (notice.expires == null ||
                            notice.expires!.isAfter(DateTime.now())))
                      ListItem(
                        title: Text(notice.title),
                        subtitle: Text(notice.message),
                      ),
                ],
              ),
            if (manifest != null &&
                (manifest.recommended.isNotEmpty ||
                    manifest.minimum.isNotEmpty))
              generateSection(
                title: _text(
                  context,
                  'Supported versions',
                  'نسخه‌های پشتیبانی‌شده',
                ),
                items: [
                  ListItem(
                    title: Text(
                      _text(context, 'Check for updates', 'بررسی به‌روزرسانی'),
                    ),
                    subtitle: Text(
                      [
                        if (manifest.recommended.isNotEmpty)
                          '${_text(context, 'Recommended', 'پیشنهادی')} ${manifest.recommended}',
                        if (manifest.minimum.isNotEmpty)
                          '${_text(context, 'Minimum', 'حداقل')} ${manifest.minimum}',
                      ].join(' · '),
                    ),
                    onTap: () => unawaited(_checkUpdate(context, ref)),
                  ),
                ],
              ),
            if (control.canChooseConsent || manifest != null)
              generateSection(
                title: _text(
                  context,
                  'Privacy & support',
                  'حریم خصوصی و پشتیبانی',
                ),
                items: [
                  if (control.canChooseConsent)
                    ListItem(
                      title: Text(
                        _text(
                          context,
                          'Share anonymous diagnostics',
                          'ارسال آمار ناشناس',
                        ),
                      ),
                      subtitle: Text(
                        _text(
                          context,
                          'Send VPN session totals, ad events, and sanitized crash reports.',
                          'خلاصهٔ مصرف اتصال، رویدادهای تبلیغ و گزارش پاک‌سازی‌شدهٔ خطا را ارسال می‌کند.',
                        ),
                      ),
                      trailing: Switch(
                        value: control.consent,
                        onChanged: (value) =>
                            unawaited(control.setConsent(value)),
                      ),
                    ),
                  if (control.canChooseConsent)
                    ListItem(
                      title: Text(
                        _text(
                          context,
                          'Installation registration',
                          'ثبت نصب برنامه',
                        ),
                      ),
                      subtitle: Text(
                        control.registrationConfirmed
                            ? _text(context, 'Registered', 'ثبت شده')
                            : _text(
                                context,
                                'Pending · Tap to sync',
                                'در انتظار · برای همگام‌سازی بزنید',
                              ),
                      ),
                      onTap: () => unawaited(control.refresh()),
                    ),
                  if (control.canChooseConsent)
                    ListItem(
                      title: Text(
                        _text(
                          context,
                          'Sync managed subscriptions',
                          'همگام‌سازی Subscriptionهای مدیریتی',
                        ),
                      ),
                      subtitle: Text(
                        _text(
                          context,
                          'Allow enabled Automatic sources to be added and updated. Existing personal profiles are kept.',
                          'اجازه می‌دهد منابع Automatic فعال اضافه و به‌روز شوند؛ پروفایل‌های شخصی حذف نمی‌شوند.',
                        ),
                      ),
                      trailing: Switch(
                        value: control.managedConsent,
                        onChanged: (value) =>
                            unawaited(control.setManagedConsent(value)),
                      ),
                    ),
                  if (manifest?.feedback == true)
                    ListItem(
                      title: Text(
                        _text(context, 'Send feedback', 'ارسال بازخورد'),
                      ),
                      onTap: () => unawaited(_sendFeedback(context)),
                    ),
                  for (final entry
                      in (manifest?.support ?? const <String, Uri>{}).entries)
                    if (entry.value.toString() !=
                        'https://github.com/sharikian/Ubique')
                      _buildLinkItem(
                        glyph: AppGlyphs.link,
                        title: entry.key,
                        url: entry.value.toString(),
                        label: entry.value.host,
                      ),
                ],
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final isLoading = ref.watch(loadingProvider(LoadingTag.checkUpdate));
    final badgeRowHeight = _GlyphBadge.rowHeightOf(context);
    return Scaffold(
      isLoading: isLoading,
      title: appLocalizations.about,
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.contentTopPadding,
          bottom: 32 + context.bottomInset,
        ),
        children: [
          _AboutHero(
            isCheckingUpdate: isLoading,
            onCheckUpdate: () {
              _checkUpdate(context, ref);
            },
            onEnterDeveloperMode: () {
              ref
                  .read(appSettingProvider.notifier)
                  .update((state) => state.copyWith(developerMode: true));
              dialogs.showBanner(
                appLocalizations.developerModeEnableTip,
                level: BannerLevel.success,
              );
            },
          ),
          const SizedBox(height: 8),
          generateSection(
            title: appLocalizations.update,
            items: [
              ConfigToggleItem(
                leading: const _GlyphBadge(glyph: AppGlyphs.autoCheckUpdate),
                minHeight: badgeRowHeight,
                title: (l) => l.autoCheckUpdate,
                selector: appSettingProvider.select(
                  (state) => state.autoCheckUpdate,
                ),
                onChanged: (ref, value) => ref
                    .read(appSettingProvider.notifier)
                    .update((state) => state.copyWith(autoCheckUpdate: value)),
              ),
              ConfigOptionsItem<UpdateChannel>(
                leading: const _GlyphBadge(glyph: AppGlyphs.updateChannel),
                minHeight: badgeRowHeight,
                title: (l) => l.updateChannel,
                options: UpdateChannel.values,
                textBuilder: (channel) => channel.label,
                selector: appSettingProvider.select(
                  (state) => state.updateChannel,
                ),
                onChanged: (ref, value) => ref
                    .read(appSettingProvider.notifier)
                    .update((state) => state.copyWith(updateChannel: value)),
              ),
            ],
          ),
          generateSection(
            title: appLocalizations.more,
            items: [
              _buildLinkItem(
                glyph: AppGlyphs.code,
                title: appLocalizations.project,
                url: 'https://github.com/sharikian/Ubique',
                label: 'github.com/sharikian/Ubique',
              ),
            ],
          ),
          _controlSettings(context, ref),
          if (ref.watch(_otherContributors).value == true)
            generateSection(
              title: appLocalizations.otherContributors,
              items: [
                _buildLinkItem(
                  glyph: AppGlyphs.code,
                  title: appLocalizations.otherContributors,
                  url:
                      'https://github.com/sharikian/Ubique/graphs/contributors',
                  label: 'github.com/sharikian/Ubique',
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _AboutHero extends StatelessWidget {
  final bool isCheckingUpdate;
  final VoidCallback onCheckUpdate;
  final VoidCallback onEnterDeveloperMode;

  const _AboutHero({
    required this.isCheckingUpdate,
    required this.onCheckUpdate,
    required this.onEnterDeveloperMode,
  });

  static const _logoSize = 96.0;
  static const _logoInset = 14.0;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final appLocalizations = context.appLocalizations;
    return Padding(
      padding: context.listInsets.page(top: infoSectionSpacing),
      child: Column(
        children: [
          _DeveloperModeDetector(
            onEnterDeveloperMode: onEnterDeveloperMode,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: context.raisedSurfaceLevel.colorOf(colorScheme),
                shape: AppShape.all(AppCorner.fit(_logoSize)),
              ),
              child: Padding(
                padding: const EdgeInsets.all(_logoInset),
                child: Image.asset(
                  'assets/ubique/logo.png',
                  width: _logoSize - _logoInset * 2,
                  height: _logoSize - _logoInset * 2,
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          Text(
            appDisplayName,
            style: AppTextStyle.title2.of(context, emphasized: true),
          ),
          const SizedBox(height: 6),
          Text(
            'Developed by sharik',
            style: AppTextStyle.subheadline
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
          Semantics(
            link: true,
            child: GestureDetector(
              onTap: () =>
                  dialogs.openUrl('https://github.com/concord-net/FlClash'),
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  'Based on FlClash',
                  style: AppTextStyle.caption1
                      .of(context)
                      .copyWith(
                        color: colorScheme.onSurfaceVariant.withValues(
                          alpha: 0.88,
                        ),
                        decoration: TextDecoration.underline,
                      ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              _Pill(
                label: installedVersionLabel(globalState.packageInfo.version),
                color: colorScheme.primary,
                foregroundColor: colorScheme.onPrimary,
              ),
              _Pill(
                label: 'GPL-3.0',
                color: context.raisedSurfaceLevel.colorOf(colorScheme),
                foregroundColor: colorScheme.onSurfaceVariant,
              ),
            ],
          ),
          const SizedBox(height: 16),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Text(
              appLocalizations.desc,
              textAlign: TextAlign.center,
              style: AppTextStyle.subheadline
                  .of(context)
                  .copyWith(color: colorScheme.onSurfaceVariant, height: 1.5),
            ),
          ),
          const SizedBox(height: 20),
          TonalButton(
            size: TonalButtonSize.bar,
            glyph: AppGlyphs.sync,
            label: appLocalizations.checkUpdate,
            onPressed: isCheckingUpdate ? null : onCheckUpdate,
          ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  final String label;
  final Color color;
  final Color foregroundColor;

  const _Pill({
    required this.label,
    required this.color,
    required this.foregroundColor,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: ShapeDecoration(color: color, shape: AppShape.full),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Text(
          label,
          style: AppTextStyle.caption1
              .of(context, emphasized: true)
              .copyWith(color: foregroundColor),
        ),
      ),
    );
  }
}

class _GlyphBadge extends StatelessWidget {
  final Glyph glyph;

  const _GlyphBadge({required this.glyph});

  /// A row with a subtitle stands this tall around the badge, so a row
  /// without one takes the height too to keep the same margins.
  static double rowHeightOf(BuildContext context) =>
      MeasureScope.of(context).listTwoLineRowHeight(ListTextScope.of(context));

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: context.raisedSurfaceLevel.colorOf(colorScheme),
        shape: AppShape.md,
      ),
      child: SizedBox.square(
        dimension: 40,
        child: Center(
          child: GlyphIcon(
            glyph,
            size: 20,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _DeveloperModeDetector extends StatefulWidget {
  final Widget child;
  final VoidCallback onEnterDeveloperMode;

  const _DeveloperModeDetector({
    required this.child,
    required this.onEnterDeveloperMode,
  });

  @override
  State<_DeveloperModeDetector> createState() => _DeveloperModeDetectorState();
}

class _DeveloperModeDetectorState extends State<_DeveloperModeDetector> {
  int _counter = 0;
  Timer? _timer;

  void _handleTap() {
    _counter++;
    if (_counter >= 5) {
      widget.onEnterDeveloperMode();
      _resetCounter();
    } else {
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 1), _resetCounter);
    }
  }

  void _resetCounter() {
    _counter = 0;
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(onTap: _handleTap, child: widget.child);
  }
}
