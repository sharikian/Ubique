import 'dart:convert';

import 'package:ubique/common/common.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/providers/core.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:ubique/models/profile.dart';
import 'package:ubique/pages/editor.dart';
import 'package:ubique/providers/action.dart';
import 'package:ubique/providers/database.dart';
import 'package:ubique/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'edit.dart';

class PreviewProfileView extends ConsumerWidget {
  final Profile profile;

  const PreviewProfileView({super.key, required this.profile});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return EditorPage(
      title: profile.realLabel,
      load: () async => CodeForgeDocument.fromText(
        await ref
            .read(setupActionProvider.notifier)
            .getProfileWithId(profile.id),
      ),
    );
  }
}

class ProfileContentsView extends ConsumerStatefulWidget {
  const ProfileContentsView({
    super.key,
    required this.profile,
    required this.onSelect,
  });

  final Profile profile;
  final VoidCallback onSelect;

  @override
  ConsumerState<ProfileContentsView> createState() =>
      _ProfileContentsViewState();
}

class _ProfileContentsViewState extends ConsumerState<ProfileContentsView> {
  late Future<Map<String, dynamic>> _config = ref
      .read(coreHandlerProvider)
      .readConfig(widget.profile.id);

  Future<void> _editSection(
    BuildContext section,
    String title,
    List<String> keys,
  ) async {
    final profile = widget.profile;
    if (profile.ageSecretKey.isNotEmpty) {
      await showNestedExtend<void>(
        section,
        builder: (_) => EditProfileView(profile: profile),
      );
      return;
    }
    final l10n = section.appLocalizations;
    final actions = ref.read(profilesActionProvider.notifier);
    final core = ref.read(coreHandlerProvider);
    final file = await profile.file;
    final baseline = await globalState.safeRun(
      file.readAsString,
      silence: false,
    );
    if (baseline == null || !section.mounted) return;
    final raw = await globalState.safeRun(
      () => loadPlainYaml(baseline),
      silence: false,
    );
    if (raw is! Map<String, Object?> || !section.mounted) return;
    final changed = await pushNestedPage<bool>(
      section,
      EditorPage(
        title: title,
        language: Language.yaml,
        content: yaml.encode({
          for (final key in keys)
            key: raw[key] ?? (key.endsWith('-providers') ? {} : []),
        }),
        onSave: (context, _, content) async {
          final updated = await globalState.safeRun(() async {
            final patch = loadPlainYaml(await content.readText());
            if (patch is! Map<String, Object?> ||
                patch.keys.any((key) => !keys.contains(key))) {
              throw MessageException(l10n.importConfigInvalid);
            }
            var current = ref.read(profilesProvider).getProfile(profile.id);
            if (current == null || !context.mounted) return false;
            if (current.realAutoUpdate) {
              final disable = await dialogs.showMessage(
                context: context,
                message: TextSpan(text: l10n.profileHasUpdate),
              );
              if (disable != true) return false;
              current = current.copyWith(autoUpdate: false);
            }
            if (await file.readAsString() != baseline) {
              throw MessageException(l10n.hasCacheChange);
            }
            final next = {...raw, ...patch};
            final saved = await current.saveFile(
              utf8.encode(yaml.encode(next)),
              validate: core.validateProfile,
            );
            actions.putProfile(saved);
            return true;
          }, silence: false);
          if (updated == true && context.mounted)
            Navigator.of(context).pop(true);
        },
      ),
    );
    if (changed == true && mounted) {
      setState(() => _config = core.readConfig(profile.id));
      if (section.mounted) Navigator.of(section).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    return Scaffold(
      title: widget.profile.realLabel,
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.code,
          tooltip: 'YAML',
          onPressed: () => pushNestedPage<void>(
            context,
            PreviewProfileView(profile: widget.profile),
          ),
        ),
        IconButtonData(
          glyph: AppGlyphs.edit,
          tooltip: l10n.edit,
          onPressed: () => showNestedExtend<void>(
            context,
            builder: (_) => EditProfileView(profile: widget.profile),
          ),
        ),
      ],
      body: Builder(
        builder: (context) => FutureBuilder<Map<String, dynamic>>(
          future: _config,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(child: Text('${snapshot.error}'));
            }
            if (!snapshot.hasData) {
              return const NullStatusSwitcher(
                isLoading: true,
                child: SizedBox.shrink(),
              );
            }
            final data = snapshot.data!;
            final sections = <(String, List<String>, List<(String, String)>)>[
              (l10n.proxies, ['proxies'], _namedItems(data['proxies'])),
              (
                l10n.proxyGroup,
                ['proxy-groups'],
                _namedItems(data['proxy-groups']),
              ),
              (l10n.rules, ['rules'], _ruleItems(data['rules'])),
              (
                l10n.resources,
                ['proxy-providers', 'rule-providers'],
                [
                  ..._providerItems(
                    data['proxy-providers'],
                    l10n.proxyProviders,
                  ),
                  ..._providerItems(data['rule-providers'], l10n.ruleProviders),
                ],
              ),
            ];
            return ListView(
              padding: context.listInsets.page().copyWith(
                top: context.contentTopPadding,
                bottom: 20 + context.bottomInset,
              ),
              children: [
                generateGroup([
                  for (final (title, keys, items) in sections)
                    if (items.isNotEmpty)
                      ListItem(
                        title: Text(title),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('${items.length}'),
                            const GlyphIcon(AppGlyphs.chevronForward),
                          ],
                        ),
                        onTap: () => showNestedSheet<void>(
                          context,
                          builder: (section) => _ProfileSection(
                            title: title,
                            items: items,
                            onEdit: () => _editSection(section, title, keys),
                          ),
                        ),
                      ),
                ]),
                const ListSectionGap(),
                generateGroup([
                  ListItem(title: Text(l10n.select), onTap: widget.onSelect),
                ]),
              ],
            );
          },
        ),
      ),
    );
  }
}

List<(String, String)> _namedItems(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) ('${item['name'] ?? ''}', '${item['type'] ?? ''}'),
];

List<(String, String)> _ruleItems(Object? value) => [
  if (value is List)
    for (final item in value) (item.toString(), ''),
];

List<(String, String)> _providerItems(Object? value, String type) => [
  if (value is Map)
    for (final name in value.keys) (name.toString(), type),
];

class _ProfileSection extends StatelessWidget {
  const _ProfileSection({
    required this.title,
    required this.items,
    required this.onEdit,
  });

  final String title;
  final List<(String, String)> items;
  final Future<void> Function() onEdit;

  @override
  Widget build(BuildContext context) => Scaffold(
    title: title,
    iconActions: [
      IconButtonData(
        glyph: AppGlyphs.edit,
        tooltip: context.appLocalizations.edit,
        onPressed: onEdit,
      ),
    ],
    body: Builder(
      builder: (context) => items.isEmpty
          ? Center(child: Text(context.appLocalizations.noData))
          : ListView.builder(
              padding: context.listInsets.page().copyWith(
                top: context.contentTopPadding,
                bottom: 20 + context.bottomInset,
              ),
              itemCount: items.length,
              itemBuilder: (_, index) {
                final (name, detail) = items[index];
                return DecorationListItem(
                  title: Text(name),
                  subtitle: detail.isEmpty ? null : Text(detail),
                );
              },
            ),
    ),
  );
}
