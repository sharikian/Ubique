import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:onexray/l10n/localizations/app_localizations.dart';
import 'package:onexray/pages/settings/controller.dart';
import 'package:onexray/pages/shared/widgets/page_app_bar.dart';
import 'package:onexray/pages/theme/layout.dart';
import 'package:onexray/pages/shared/widgets/setting_row.dart';
import 'package:onexray/pages/shared/widgets/settings_page.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:onexray/pages/settings/widgets.dart';

class AboutOneXrayPage extends StatelessWidget {
  const AboutOneXrayPage({super.key});
  @override
  Widget build(BuildContext context) => BlocProvider(
    create: (_) => SettingsController(),
    child: BlocBuilder<SettingsController, SettingsPageState>(
      builder: (context, state) {
        final l10n = AppLocalizations.of(context)!;
        return Scaffold(
          appBar: PageAppBar(title: Text(l10n.prototypeAboutOneXray)),
          body: SafeArea(
            child: SettingsPageScroll(
              desktopMaxWidth: AppLayout.routingMaxWidth,
              padding: EdgeInsets.zero,
              child: Padding(
                padding: settingsContentPadding(context),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SettingSection(
                      title: 'Ubique',
                      padding: EdgeInsets.zero,
                      dividerIndent: 0,
                      children: [
                        SettingsVersionRow(
                          label: l10n.prototypeAppVersion,
                          value: state.appVersion,
                          compact: true,
                        ),
                        SettingsVersionRow(
                          label: 'Xray-core',
                          value: state.xrayVersion,
                          compact: true,
                        ),
                      ],
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          TextButton(
                            onPressed: () => launchUrl(
                              Uri.parse('https://github.com/sharikian'),
                              mode: LaunchMode.externalApplication,
                            ),
                            child: const Text('Sharik'),
                          ),
                          TextButton(
                            onPressed: () => launchUrl(
                              Uri.parse(
                                'https://github.com/YuanDevTeam/OneXray',
                              ),
                              mode: LaunchMode.externalApplication,
                            ),
                            child: const Text(
                              'Powered by OneXray',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),
                    SettingSection(
                      title: l10n.prototypeHelpCommunity,
                      headerInset: 0,
                      padding: EdgeInsets.zero,
                      dividerIndent: 0,
                      children: [
                        _LinkRow(
                          label: l10n.prototypeSourceCode,

                          link: SettingsLink.source,
                        ),
                        _LinkRow(
                          label: l10n.prototypeAcknowledgements,
                          link: SettingsLink.credits,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _LinkRow extends StatelessWidget {
  final String label;
  final SettingsLink link;
  const _LinkRow({required this.label, required this.link});
  @override
  Widget build(BuildContext context) {
    return SettingRow(
      title: label,
      leading: Icon(switch (link) {
        SettingsLink.source => LucideIcons.code,
        SettingsLink.credits => LucideIcons.heart,
      }),
      trailing: const Icon(LucideIcons.chevronRightDir, size: 17),
      onTap: () => context.read<SettingsController>().openLink(context, link),
    );
  }
}
