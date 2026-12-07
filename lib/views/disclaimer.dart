import 'package:ubique/common/common.dart';
import 'package:ubique/l10n/l10n.dart';
import 'package:ubique/providers/app.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// True only after "Agree" and the restatement; any other way out declines.
Future<bool> requestDisclaimerConsent() async {
  return await BaseNavigator.push<bool>(
        rootNavigatorKey.currentContext!,
        const DisclaimerView(requireConsent: true),
      ) ??
      false;
}

class DisclaimerView extends StatelessWidget {
  final bool requireConsent;

  const DisclaimerView({super.key, this.requireConsent = false});

  static const _maxContentWidth = 720.0;

  _DisclaimerCopy _copy() {
    final isIranTimeZone =
        DateTime.now().timeZoneOffset == const Duration(minutes: 210);
    if (isIranTimeZone) {
      return _persianDisclaimer;
    }
    final l = lookupAppLocalizations(const Locale('en'));
    return _DisclaimerCopy(
      title: l.disclaimer,
      description: l.disclaimerDesc,
      agree: l.agree,
      exit: l.exit,
      terms: [
        (
          title: l.disclaimerSoftwareTitle,
          content:
              '${l.disclaimerSoftwareContent}\n\n${l.disclaimerNoServiceStatement}',
        ),
        (title: l.disclaimerUsageTitle, content: l.disclaimerUsageContent),
        (
          title: l.disclaimerResponsibilityTitle,
          content: l.disclaimerResponsibilityContent,
        ),
        (
          title: l.disclaimerThirdPartyTitle,
          content: l.disclaimerThirdPartyContent,
        ),
        (
          title: l.disclaimerAdvertisingTitle,
          content: l.disclaimerAdvertisingContent,
        ),
        (title: l.disclaimerWarrantyTitle, content: l.disclaimerWarrantyContent),
        (
          title: l.disclaimerLiabilityTitle,
          content: l.disclaimerLiabilityContent,
        ),
        (title: l.disclaimerPrivacyTitle, content: l.disclaimerPrivacyContent),
        (title: l.disclaimerLicenseTitle, content: l.disclaimerLicenseContent),
        (title: l.disclaimerChangesTitle, content: l.disclaimerChangesContent),
        (title: l.disclaimerAcceptTitle, content: l.disclaimerAcceptContent),
      ],
    );
  }

  static const _mobileGutter = 16.0;
  static const _desktopGutter = 24.0;
  static const _desktopTopPadding = 48.0;

  ListView _buildBody({
    required EdgeInsets padding,
    required List<Widget> children,
  }) {
    return ListView(
      padding: padding,
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _maxContentWidth),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final copy = _copy();
    final terms = _buildTerms(copy);
    final body = _buildBody(
      padding: const EdgeInsets.symmetric(horizontal: _mobileGutter).copyWith(
        top: context.contentTopPadding,
        // Below the terms the consent bar takes the system bar itself.
        bottom: 32 + (requireConsent ? 0 : context.bottomInset),
      ),
      children: terms,
    );
    if (!requireConsent) {
      return Scaffold(title: copy.title, body: body);
    }
    return Consumer(
      builder: (context, ref, _) {
        if (ref.watch(isMobileViewProvider)) {
          return Scaffold(
            title: copy.title,
            body: _ConsentLayout(
              maxWidth: _maxContentWidth,
              gutter: _mobileGutter,
              compact: true,
              agreeLabel: copy.agree,
              exitLabel: copy.exit,
              child: body,
            ),
          );
        }
        return Surface(
          color: Theme.of(context).scaffoldBackgroundColor,
          child: SafeArea(
            child: _ConsentLayout(
              maxWidth: _maxContentWidth,
              gutter: _desktopGutter,
              compact: false,
              child: _buildBody(
                padding: const EdgeInsets.fromLTRB(
                  _desktopGutter,
                  _desktopTopPadding,
                  _desktopGutter,
                  32,
                ),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Text(
                      copy.title,
                      style: AppTextStyle.title2.of(context, emphasized: true),
                    ),
                  ),
                  ...terms,
                ],
              ),
              agreeLabel: copy.agree,
              exitLabel: copy.exit,
            ),
          ),
        );
      },
    );
  }

  List<Widget> _buildTerms(_DisclaimerCopy copy) {
    return [
      _DisclaimerIntro(text: copy.description),
      for (final (index, term) in copy.terms.indexed)
        _DisclaimerTerm(
          index: index + 1,
          title: term.title,
          content: term.content,
        ),
    ];
  }
}

class _DisclaimerIntro extends StatelessWidget {
  final String text;

  const _DisclaimerIntro({required this.text});

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: context.raisedSurfaceLevel.colorOf(colorScheme),
        shape: AppShape.xl,
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GlyphIcon(AppGlyphs.gavel, size: 28, color: colorScheme.primary),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                text,
                style: AppTextStyle.subheadline
                    .of(context)
                    .copyWith(color: colorScheme.onSurfaceVariant, height: 1.6),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DisclaimerTerm extends StatelessWidget {
  final int index;
  final String title;
  final String content;

  const _DisclaimerTerm({
    required this.index,
    required this.title,
    required this.content,
  });

  static const _badgeSize = 28.0;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              DecoratedBox(
                decoration: ShapeDecoration(
                  color: context.raisedSurfaceLevel.colorOf(colorScheme),
                  shape: AppShape.full,
                ),
                child: SizedBox.square(
                  dimension: _badgeSize,
                  child: Center(
                    child: Text(
                      '$index',
                      style: AppTextStyle.caption1
                          .of(context, emphasized: true)
                          .copyWith(color: colorScheme.onSurfaceVariant),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(title, style: AppTextStyle.headline.of(context)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _TermParagraphs(content),
        ],
      ),
    );
  }
}

class _TermParagraphs extends StatelessWidget {
  final String text;

  const _TermParagraphs(this.text);

  @override
  Widget build(BuildContext context) {
    final style = AppTextStyle.subheadline
        .of(context)
        .copyWith(color: context.colorScheme.onSurfaceVariant, height: 1.6);
    final paragraphs = text.split('\n\n');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, paragraph) in paragraphs.indexed)
          Padding(
            padding: EdgeInsets.only(top: index == 0 ? 0 : 10),
            child: Text(paragraph, style: style),
          ),
      ],
    );
  }
}

class _ConsentLayout extends StatelessWidget {
  final double maxWidth;
  final double gutter;
  final bool compact;
  final String agreeLabel;
  final String exitLabel;
  final Widget child;

  const _ConsentLayout({
    required this.maxWidth,
    required this.gutter,
    required this.compact,
    required this.agreeLabel,
    required this.exitLabel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(child: child),
        _ConsentBar(
          maxWidth: maxWidth,
          gutter: gutter,
          compact: compact,
          agreeLabel: agreeLabel,
          exitLabel: exitLabel,
        ),
      ],
    );
  }
}

class _ConsentBar extends StatelessWidget {
  final double maxWidth;
  final double gutter;
  final bool compact;
  final String agreeLabel;
  final String exitLabel;

  const _ConsentBar({
    required this.maxWidth,
    required this.gutter,
    required this.compact,
    required this.agreeLabel,
    required this.exitLabel,
  });

  Widget _buildExitButton(BuildContext context) {
    return ElasticButton(
      child: OutlinedButton(
        onPressed: () {
          Navigator.of(context).pop(false);
        },
        child: Text(exitLabel),
      ),
    );
  }

  Widget _buildAgreeButton(BuildContext context) {
    return ElasticButton(
      child: FilledButton(
        onPressed: () => Navigator.of(context).pop(true),
        child: Text(agreeLabel),
      ),
    );
  }

  Widget _buildCompactActions(BuildContext context) {
    return Row(
      children: [
        Expanded(child: _buildExitButton(context)),
        const SizedBox(width: 12),
        Expanded(child: _buildAgreeButton(context)),
      ],
    );
  }

  Widget _buildActions(BuildContext context) {
    return Row(
      children: [
        const Spacer(),
        _buildExitButton(context),
        const SizedBox(width: 12),
        _buildAgreeButton(context),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: SurfaceLevel.page.colorOf(context.colorScheme),
      ),
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth + gutter * 2),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: gutter, vertical: 12),
              child: compact
                  ? _buildCompactActions(context)
                  : _buildActions(context),
            ),
          ),
        ),
      ),
    );
  }
}

class _DisclaimerCopy {
  final String title;
  final String description;
  final String agree;
  final String exit;
  final List<({String title, String content})> terms;

  const _DisclaimerCopy({
    required this.title,
    required this.description,
    required this.agree,
    required this.exit,
    required this.terms,
  });
}

const _persianDisclaimer = _DisclaimerCopy(
  title: 'بیانیه مسئولیت',
  description:
      'پیش از استفاده از Ubique («نرم‌افزار»)، این بیانیه را با دقت بخوانید. '
      'با زدن «می‌پذیرم» تأیید می‌کنید که آن را خوانده‌اید و درک کرده‌اید. '
      'برای ادامه ندادن، «خروج» را بزنید.',
  agree: 'می‌پذیرم',
  exit: 'خروج',
  terms: [
    (
      title: 'ماهیت نرم‌افزار',
      content:
          'این نرم‌افزار یک کارخواه متن‌باز پروکسی شبکه است که بر هسته '
          'Clash.Meta (mihomo) ساخته شده و ابزارهای محلی مانند مدیریت '
          'پیکربندی، مسیریابی مبتنی بر قانون و انتقال ترافیک را فراهم می‌کند.\n\n'
          'خود نرم‌افزار هیچ سرور پروکسی، گره، اشتراک یا سرویس دسترسی به شبکه '
          'ارائه نمی‌کند و با هیچ ارائه‌دهنده چنین خدماتی رابطه شراکت، '
          'نمایندگی یا تضمین ندارد.',
    ),
    (
      title: 'نحوه استفاده',
      content:
          'هرگونه فعالیت تجاری با این نرم‌افزار، از جمله توزیع پولی، فروش '
          'بسته‌ای یا استفاده در قالب سرویس تجاری، ارتباطی با توسعه‌دهندگان '
          'ندارد و مورد تأیید، پشتیبانی یا تضمین آنان نیست. مسئولیت رعایت '
          'قوانین محل زندگی و پیامدهای استفاده غیرقانونی بر عهده شماست.',
    ),
    (
      title: 'مسئولیت شما',
      content:
          'مسئولیت اطمینان از قانونی بودن استفاده از نرم‌افزار در محل زندگی‌تان '
          'بر عهده شماست و مسئولیت قانونی کارهایی که انجام می‌دهید و پیامدهای '
          'آن‌ها را خودتان می‌پذیرید. اشتراک‌ها، گره‌ها و پیکربندی‌هایی که '
          'وارد می‌کنید انتخاب خود شما هستند. قانونی بودن منبع، امن بودن محتوا '
          'و قابل اتکا بودن سرویس، موضوعی میان شما و ارائه‌دهنده آن است.',
    ),
    (
      title: 'محتوای اشخاص ثالث',
      content:
          'پیوندهای اشتراک، فایل‌های پیکربندی، مجموعه قوانین، اسکریپت‌ها، '
          'منابع و پیوندهای خارجی همگی از طرف اشخاص ثالث ارائه می‌شوند. '
          'توسعه‌دهندگان نمی‌توانند و تضمین نمی‌کنند که این محتوا قانونی، '
          'دقیق، امن یا در دسترس باشد. خسارت ناشی از محتوای اشخاص ثالث باید '
          'میان شما و ارائه‌دهنده مربوط پیگیری شود.',
    ),
    (
      title: 'تبلیغات',
      content:
          'ما هیچ مسئولیتی در قبال دریافت یا محتوای تبلیغات نمی‌پذیریم. '
          'هرگونه تعامل با تبلیغات و ارائه‌دهنده آن بر عهده خود کاربر است.',
    ),
    (
      title: 'نبود ضمانت',
      content:
          'نرم‌افزار «همان‌گونه که هست» و «بر پایه دسترس‌پذیری موجود» ارائه '
          'می‌شود و هیچ ضمانت صریح یا ضمنی، از جمله درباره فروش‌پذیری، تناسب '
          'برای هدفی خاص، نبود نقض حقوق، دسترس‌پذیری بی‌وقفه، نبود خطا یا '
          'نبود آسیب‌پذیری امنیتی ندارد. توسعه‌دهندگان تضمین نمی‌کنند که '
          'نرم‌افزار نیازهای شما را برآورده کند یا بی‌وقفه و بدون خطا اجرا شود.',
    ),
    (
      title: 'محدودیت مسئولیت',
      content:
          'تا بیشترین حد مجاز قانونی، توسعه‌دهندگان و مشارکت‌کنندگان در برابر '
          'خسارت مستقیم، غیرمستقیم، اتفاقی، ویژه یا تبعی ناشی از استفاده یا '
          'ناتوانی در استفاده از نرم‌افزار مسئول نیستند؛ از جمله از دست رفتن '
          'داده، آسیب دستگاه، خرابی شبکه، وقفه کسب‌وکار، سود ازدست‌رفته یا '
          'پیامدهای حقوقی.',
    ),
    (
      title: 'حریم خصوصی و گردآوری داده',
      content:
          'نرم‌افزار نشانی اشتراک، جزئیات گره، محتوای پیکربندی، وب‌سایت‌های '
          'بازدیدشده، سوابق اتصال، محتوای ترافیک یا گزارش‌ها را جمع‌آوری یا '
          'بارگذاری نمی‌کند؛ این داده‌ها روی دستگاه شما می‌مانند. نرم‌افزار '
          'فقط هنگام استفاده از قابلیتی که به شبکه نیاز دارد، مانند دریافت '
          'اشتراکی که خودتان وارد کرده‌اید یا بررسی به‌روزرسانی در GitHub، '
          'به شبکه متصل می‌شود. هیچ سرویس تحلیل یا گزارش خرابی در برنامه وجود ندارد.',
    ),
    (
      title: 'مجوز متن‌باز',
      content:
          'این نرم‌افزار با مجوز GPL-3.0 متن‌باز است. طبق این مجوز می‌توانید '
          'آن را اجرا، بررسی، تغییر و توزیع کنید. هنگام توزیع نرم‌افزار یا '
          'نسخه تغییریافته باید کد منبع آن را نیز تحت GPL-3.0 ارائه دهید و '
          'اعلان‌های حق‌نشر اصلی را نگه دارید. اجزای شخص ثالث، از جمله هسته '
          'Clash.Meta، از مجوزهای خود پیروی می‌کنند.',
    ),
    (
      title: 'تغییرات این بیانیه',
      content: 'نسخه‌های بعدی ممکن است این بیانیه را به‌روزرسانی کنند.',
    ),
    (
      title: 'ارتباط با مجوز متن‌باز',
      content:
          'این بیانیه ماهیت نرم‌افزار، خطرها و مسئولیت‌های استفاده از آن را '
          'توضیح می‌دهد. این متن شرطی فراتر از GPL-3.0 نیست و هیچ‌یک از '
          'حقوقی را که آن مجوز برای اجرا، کپی، تغییر و توزیع نرم‌افزار '
          'می‌دهد محدود نمی‌کند. در صورت تفاوت، GPL-3.0 ملاک است.',
    ),
  ],
);
