import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/features/form/form.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/outbound_ip.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';

import 'edit.dart';
import 'preview.dart';

final _catalog = FutureProvider.autoDispose((ref) {
  ref.watch(profilesProvider);
  ref.watch(configSelectionProvider.select((state) => state.sources));
  ref.watch(configSelectionProvider.select((state) => state.excludedNodes));
  return ref.read(profilesActionProvider.notifier).readConfigPool();
});

final configPoolPresenceProvider = Provider.autoDispose((ref) {
  final pool = ref.watch(_catalog).value;
  return (
    nodes: pool?.nodes.isNotEmpty ?? false,
    subscriptions: pool?.subscriptions.isNotEmpty ?? false,
  );
});

final poolHiddenProfilesProvider = Provider.autoDispose<Set<int>>((ref) {
  final poolId = ref.watch(
    configSelectionProvider.select((state) => state.poolId),
  );
  final catalog = ref.watch(_catalog).value;
  return {?poolId, ...?catalog?.local, ...?catalog?.managed};
});

Future<void> showDefaultConfigRoute(
  BuildContext context,
  WidgetRef ref,
  bool manual,
) async {
  final action = ref.read(profilesActionProvider.notifier);
  if (!manual) {
    await globalState.safeRun(() => action.setConfigMode(false));
    return;
  }
  final pool = await action.readConfigPool();
  if (!context.mounted) return;
  final l10n = context.appLocalizations;
  final url = configProbeUrlOf(ref.read(realTestUrlProvider()));
  final delays =
      ref.read(delayDataSourceProvider)[url] ?? const <String, int>{};
  final chosen = ref.read(configSelectionProvider).node;
  final healthy =
      pool.nodes.where((node) => (delays[node.id] ?? 0) > 0).toList()
        ..sort((a, b) => delays[a.id]!.compareTo(delays[b.id]!));
  final nodes = healthy.isEmpty ? pool.nodes : healthy;
  if (nodes.isEmpty) {
    dialogs.showBanner(l10n.configNoWorking, level: BannerLevel.warning);
    return;
  }
  final picked = await dialogs.showCommonDialog<String>(
    context: context,
    child: _ChoiceDialog<String>(
      title: l10n.manual,
      single: true,
      selection: {chosen},
      items: [
        for (final node in nodes)
          (
            node.id,
            node.name,
            delays[node.id] == null || delays[node.id]! < 1
                ? ''
                : '${delays[node.id]} ms',
          ),
      ],
    ),
  );
  if (picked == null || !context.mounted) return;
  await globalState.safeRun(() async {
    await action.setConfigMode(true, node: picked);
    await action.selectConfigPool();
  });
}

Future<void> showProfileContents(
  BuildContext context,
  WidgetRef ref,
  Profile profile, {
  required VoidCallback onSelect,
}) async {
  final outlines = await globalState.safeRun(
    () => ref.read(coreHandlerProvider).getProfileOutbounds(profile.id),
  );
  if (!context.mounted || outlines == null) return;
  final l10n = context.appLocalizations;
  final proxies = outlines['proxies'] as List? ?? const [];
  final picked = await dialogs.showCommonDialog<String>(
    context: context,
    child: Builder(
      builder: (dialogContext) => AlertDialog(
        title: profile.realLabel,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('code'),
            child: const Text('YAML'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('form'),
            child: Text(l10n.edit),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('use'),
            child: Text(l10n.select),
          ),
        ],
        child: Builder(
          builder: (context) => SizedBox(
            width: 460,
            height: math.min(
              MediaQuery.sizeOf(context).height * .42,
              (proxies.length + (profile.url.isEmpty ? 0 : 1)) * 56.0,
            ),
            child: ListView(
              children: [
                if (profile.url.isNotEmpty)
                  DecorationListItem(
                    onPressed: () =>
                        Clipboard.setData(ClipboardData(text: profile.url)),
                    title: Text(l10n.copyLink),
                    subtitle: Text(
                      profile.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textDirection: TextDirection.ltr,
                    ),
                    trailing: const GlyphIcon(AppGlyphs.link),
                  ),
                for (final item in proxies.whereType<Map>())
                  DecorationListItem(
                    title: Text(
                      '${item['name']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text('${item['type']}'),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  if (!context.mounted) return;
  switch (picked) {
    case 'use':
      onSelect();
    case 'form':
      await showNestedExtend(
        context,
        builder: (_) => EditProfileView(profile: profile),
      );
    case 'code':
      await pushNestedPage<void>(context, PreviewProfileView(profile: profile));
    default:
      break;
  }
}

Future<void> showConfigSources(BuildContext context, WidgetRef ref) async {
  final profileAction = ref.read(profilesActionProvider.notifier);
  final notifier = ref.read(configSelectionProvider.notifier);
  final catalog = await profileAction.readConfigPool();
  if (!context.mounted) return;
  final state = ref.read(configSelectionProvider);
  final profiles = ref
      .read(profilesProvider)
      .where(
        (profile) =>
            profile.id != state.poolId &&
            !catalog.local.contains(profile.id) &&
            !catalog.managed.contains(profile.id) &&
            profile.type != ProfileType.custom,
      )
      .toList();
  if (profiles.isEmpty) return;
  final l10n = context.appLocalizations;
  final selected = await dialogs.showCommonDialog<Set<int>>(
    context: context,
    child: _ChoiceDialog<int>(
      title: l10n.configSources,
      items: [
        for (final profile in profiles) (profile.id, profile.realLabel, ''),
      ],
      selection: state.sources,
    ),
  );
  if (selected == null || !context.mounted) return;
  await globalState.safeRun(() async {
    await notifier.setSources(selected);
    await profileAction.refreshActiveConfigPool(
      stopIfUnavailable: !selected.containsAll(state.sources),
    );
  });
  if (context.mounted) ref.invalidate(_catalog);
}

Future<void> showAppConfigRoute(
  BuildContext context,
  WidgetRef ref,
  String package,
  String label,
) async {
  final action = ref.read(profilesActionProvider.notifier);
  final pool = await action.readConfigPool();
  if (!context.mounted) return;
  final selection = ref.read(configSelectionProvider);
  if (ref.read(currentProfileIdProvider) != selection.poolId) {
    await dialogs.showAlert(
      message: TextSpan(text: context.appLocalizations.configUseDefault),
    );
    return;
  }
  final l10n = context.appLocalizations;
  final url = configProbeUrlOf(ref.read(realTestUrlProvider()));
  final delays =
      ref.read(delayDataSourceProvider)[url] ?? const <String, int>{};
  final healthy =
      pool.nodes.where((node) => (delays[node.id] ?? 0) > 0).toList()
        ..sort((a, b) => delays[a.id]!.compareTo(delays[b.id]!));
  final existing = selection.appChoices[package];
  final picked = await dialogs.showCommonDialog<String>(
    context: context,
    child: _ChoiceDialog<String>(
      title: label,
      single: true,
      selection: {existing ?? 'default'},
      items: [
        ('default', l10n.configUseDefault, ''),
        ('', l10n.auto, ''),
        if (existing != null &&
            existing.isNotEmpty &&
            !healthy.any((node) => node.id == existing))
          (existing, l10n.configNoWorking, ''),
        for (final node in healthy.take(12))
          (node.id, node.name, '${delays[node.id]} ms'),
      ],
    ),
  );
  if (picked == null || !context.mounted) return;
  await globalState.safeRun(
    () => action.setConfigApp(package, picked == 'default' ? null : picked),
  );
}

class ConfigPoolPanel extends ConsumerStatefulWidget {
  const ConfigPoolPanel({super.key});

  @override
  ConsumerState<ConfigPoolPanel> createState() => _ConfigPoolPanelState();
}

class _ConfigPoolPanelState extends ConsumerState<ConfigPoolPanel> {
  bool _expanded = true;
  bool _showAll = true;
  bool _testing = false;

  Future<void> _test(List<ConfigNode> nodes) async {
    setState(() => _testing = true);
    try {
      await globalState.safeRun(
        () => ref.read(profilesActionProvider.notifier).probeConfigNodes(nodes),
      );
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _remove(List<ConfigNode> nodes, {bool all = false}) async {
    final l10n = context.appLocalizations;
    final count = nodes.length;
    final ok = await dialogs.showMessage(
      context: context,
      message: TextSpan(
        text: all
            ? l10n.configDeleteImports
            : l10n.deleteMultipTip('$count ${l10n.configs}'),
      ),
      confirmText: l10n.delete,
      destructive: true,
    );
    if (ok != true || !mounted) return;
    await globalState.safeRun(
      () => ref
          .read(profilesActionProvider.notifier)
          .removePoolNodes(nodes.map((node) => node.id).toSet(), all: all),
    );
    if (mounted) ref.invalidate(_catalog);
  }

  Future<void> _select(ConfigNode node) async {
    final action = ref.read(profilesActionProvider.notifier);
    await globalState.safeRun(() async {
      await action.setConfigMode(true, node: node.id);
      await action.selectConfigPool();
    });
  }

  Future<void> _share(ConfigNode node) async {
    await globalState.safeRun(() async {
      final links = await ref.read(coreHandlerProvider).encodeShareLinks([
        {...node.definition, 'name': node.name},
      ]);
      if (links.isEmpty) return;
      await Clipboard.setData(ClipboardData(text: links.first));
      if (mounted) dialogs.showBanner(context.appLocalizations.copySuccess);
    });
  }

  Future<void> _selectAuto() async {
    final action = ref.read(profilesActionProvider.notifier);
    await globalState.safeRun(() async {
      await action.setConfigMode(false);
      await action.selectConfigPool();
    });
  }

  Future<void> _edit(ConfigNode node) async {
    final definition = await dialogs.showCommonDialog<Map<String, dynamic>>(
      context: context,
      child: _ConfigNodeForm(node: node),
    );
    if (definition == null || !mounted) return;
    await globalState.safeRun(
      () => ref
          .read(profilesActionProvider.notifier)
          .editConfigNode(node, definition),
    );
    if (mounted) ref.invalidate(_catalog);
  }

  @override
  Widget build(BuildContext context) {
    final catalog = ref.watch(_catalog).value;
    final nodes = catalog?.nodes ?? const <ConfigNode>[];
    final l10n = context.appLocalizations;
    final selection = ref.watch(configSelectionProvider);
    final activeId = ref.watch(currentProfileIdProvider);
    final url = configProbeUrlOf(ref.watch(realTestUrlProvider()));
    final delays =
        ref.watch(delayDataSourceProvider)[url] ?? const <String, int>{};
    final failed = nodes.where((node) => (delays[node.id] ?? 0) < 0).toList();
    final healthy = nodes.where((node) => (delays[node.id] ?? 0) > 0).toList()
      ..sort((a, b) => delays[a.id]!.compareTo(delays[b.id]!));
    final shown = _showAll || healthy.isEmpty
        ? nodes
        : healthy.take(5).toList();
    final canShowLess =
        healthy.isNotEmpty &&
        (nodes.length > 5 || healthy.length < nodes.length);
    final imported = nodes.where((node) => node.local).toList();
    final card = Card(
      radius: AppCorner.xl,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DecorationListItem(
            onPressed: nodes.isEmpty ? null : _selectAuto,
            title: Text(l10n.defaultText),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (activeId != null &&
                    activeId == selection.poolId &&
                    !selection.manual)
                  const SelectionBadge(size: 24),
                if (catalog?.local.isNotEmpty == true)
                  IconButton(
                    tooltip: l10n.configDeleteImports,
                    onPressed: _testing
                        ? null
                        : () => _remove(imported, all: true),
                    icon: GlyphIcon(
                      AppGlyphs.delete,
                      color: context.colorScheme.error,
                    ),
                  ),
                IconButton(
                  tooltip: _expanded ? l10n.showLess : l10n.configShowAll,
                  onPressed: () => setState(() => _expanded = !_expanded),
                  icon: AnimatedRotation(
                    turns: _expanded ? .5 : 0,
                    duration: context.motionDuration(commonDuration),
                    curve: Easing.standard,
                    child: const GlyphIcon(AppGlyphs.chevronDown),
                  ),
                ),
              ],
            ),
          ),
          TweenAnimationBuilder<double>(
            tween: Tween<double>(end: _expanded ? 1 : 0),
            duration: context.motionDuration(commonDuration),
            curve: Easing.standard,
            builder: (_, progress, child) => ClipRect(
              child: Align(
                alignment: Alignment.topCenter,
                heightFactor: progress,
                child: child,
              ),
            ),
            child: IgnorePointer(
              ignoring: !_expanded,
              child: ExcludeSemantics(
                excluding: !_expanded,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (failed.isNotEmpty)
                      DecorationListItem(
                        title: Text(
                          '${l10n.delayFailed} · ${failed.length}',
                          style: TextStyle(color: context.colorScheme.error),
                        ),
                        trailing: failed.any((node) => node.local)
                            ? IconButton(
                                tooltip: l10n.delete,
                                onPressed: _testing
                                    ? null
                                    : () => _remove(
                                        failed
                                            .where((node) => node.local)
                                            .toList(),
                                      ),
                                icon: GlyphIcon(
                                  AppGlyphs.delete,
                                  color: context.colorScheme.error,
                                ),
                              )
                            : null,
                      ),
                    if (shown.isNotEmpty)
                      SizedBox(
                        height: math.min(
                          MediaQuery.sizeOf(context).height * .34,
                          shown.length * 52.0,
                        ),
                        child: ListView.builder(
                          padding: EdgeInsets.zero,
                          primary: false,
                          itemCount: shown.length,
                          itemBuilder: (_, index) {
                            final node = shown[index];
                            final delay = delays[node.id];
                            final type = '${node.definition['type'] ?? ''}';
                            final server = '${node.definition['server'] ?? ''}';
                            final port = '${node.definition['port'] ?? ''}';
                            final address =
                                server.contains(':') && port.isNotEmpty
                                ? '[$server]:$port'
                                : server.isEmpty || port.isEmpty
                                ? server
                                : '$server:$port';
                            return Consumer(
                              builder: (context, ref, _) {
                                final country =
                                    ref
                                        .watch(
                                          outboundIpProbeProvider.select(
                                            (state) => state
                                                .valueOf(node.id)
                                                ?.countryCode,
                                          ),
                                        )
                                        ?.toUpperCase() ??
                                    _flagCountryIn(node.name);
                                return LayoutBuilder(
                                  builder: (context, constraints) {
                                    final compact = constraints.maxWidth < 420;
                                    final selected =
                                        activeId == selection.poolId &&
                                        selection.manual &&
                                        selection.node == node.id;
                                    final flag = _configFlagColors(country);
                                    final scheme = context.colorScheme;
                                    final responsive =
                                        delay != null && delay > 0;
                                    final detail = [
                                      if (type.isNotEmpty)
                                        TextSpan(text: type.toUpperCase()),
                                      if (address.isNotEmpty)
                                        TextSpan(
                                          text: address,
                                          style: flag == null
                                              ? null
                                              : TextStyle(
                                                  color: Color.alphaBlend(
                                                    Color(
                                                      flag.$1,
                                                    ).withValues(alpha: 0.30),
                                                    scheme.onSurface,
                                                  ),
                                                ),
                                        ),
                                      if (delay != null)
                                        TextSpan(
                                          text: responsive
                                              ? '$delay ms'
                                              : delayFailureText(delay, l10n),
                                          style: TextStyle(
                                            color: responsive
                                                ? scheme.success
                                                : scheme.error,
                                          ),
                                        ),
                                    ];
                                    final item = Card(
                                      radius: AppCorner.md,
                                      fill: flag == null
                                          ? null
                                          : const Color(0x00000000),
                                      onPressed: () => _select(node),
                                      isSelected: selected,
                                      child: ListRow(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                        ),
                                        title: Text(
                                          node.name,
                                          style: responsive
                                              ? TextStyle(color: scheme.success)
                                              : null,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        subtitle: detail.isEmpty
                                            ? null
                                            : Text.rich(
                                                TextSpan(
                                                  children: [
                                                    if (country != null)
                                                      TextSpan(
                                                        text:
                                                            '${country.countryFlagEmoji} ',
                                                      ),
                                                    for (final (index, span)
                                                        in detail.indexed) ...[
                                                      if (index > 0)
                                                        const TextSpan(
                                                          text: ' · ',
                                                        ),
                                                      span,
                                                    ],
                                                  ],
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                textDirection:
                                                    TextDirection.ltr,
                                              ),
                                        trailing: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (selected)
                                              const SelectionBadge(size: 18),
                                            if (!compact)
                                              IconButton(
                                                tooltip: l10n.copyLink,
                                                onPressed: _testing
                                                    ? null
                                                    : () => _share(node),
                                                icon: const GlyphIcon(
                                                  AppGlyphs.link,
                                                ),
                                              ),
                                            if (!compact && node.local)
                                              IconButton(
                                                tooltip: l10n.edit,
                                                onPressed: _testing
                                                    ? null
                                                    : () => _edit(node),
                                                icon: const GlyphIcon(
                                                  AppGlyphs.edit,
                                                ),
                                              ),
                                            if (!compact && node.local)
                                              IconButton(
                                                tooltip: l10n.delete,
                                                onPressed: _testing
                                                    ? null
                                                    : () => _remove([node]),
                                                icon: GlyphIcon(
                                                  AppGlyphs.delete,
                                                  color:
                                                      context.colorScheme.error,
                                                ),
                                              ),
                                            IconButton(
                                              tooltip: l10n.configTestDelay,
                                              onPressed: _testing
                                                  ? null
                                                  : () => _test([node]),
                                              icon: const GlyphIcon(
                                                AppGlyphs.bolt,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                    final menu = ContextMenuRegion(
                                      menuItems: _testing
                                          ? null
                                          : [
                                              PopupMenuItem(
                                                glyph: AppGlyphs.link,
                                                label: l10n.copyLink,
                                                onPressed: () => _share(node),
                                              ),
                                              if (node.local)
                                                PopupMenuItem(
                                                  glyph: AppGlyphs.edit,
                                                  label: l10n.edit,
                                                  onPressed: () => _edit(node),
                                                ),
                                              PopupMenuItem(
                                                glyph: AppGlyphs.bolt,
                                                label: l10n.configTestDelay,
                                                onPressed: () => _test([node]),
                                              ),
                                              if (node.local)
                                                PopupMenuItem(
                                                  glyph: AppGlyphs.delete,
                                                  label: l10n.delete,
                                                  danger: true,
                                                  onPressed: () =>
                                                      _remove([node]),
                                                ),
                                            ],
                                      child: flag == null
                                          ? item
                                          : _flagRowFill(context, flag, item),
                                    );
                                    if (!system.isAndroid) return menu;
                                    return Dismissible(
                                      key: ValueKey(node.id),
                                      direction: _testing
                                          ? DismissDirection.none
                                          : node.local
                                          ? DismissDirection.horizontal
                                          : DismissDirection.startToEnd,
                                      background: ColoredBox(
                                        color: context
                                            .colorScheme
                                            .primaryContainer,
                                        child: Align(
                                          alignment:
                                              AlignmentDirectional.centerStart,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 20,
                                            ),
                                            child: GlyphIcon(
                                              AppGlyphs.bolt,
                                              color: context
                                                  .colorScheme
                                                  .onPrimaryContainer,
                                            ),
                                          ),
                                        ),
                                      ),
                                      secondaryBackground: node.local
                                          ? ColoredBox(
                                              color: context
                                                  .colorScheme
                                                  .errorContainer,
                                              child: Align(
                                                alignment: AlignmentDirectional
                                                    .centerEnd,
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 20,
                                                      ),
                                                  child: GlyphIcon(
                                                    AppGlyphs.delete,
                                                    color: context
                                                        .colorScheme
                                                        .onErrorContainer,
                                                  ),
                                                ),
                                              ),
                                            )
                                          : null,
                                      confirmDismiss: (direction) async {
                                        if (direction ==
                                            DismissDirection.startToEnd) {
                                          unawaited(_test([node]));
                                        } else {
                                          await _remove([node]);
                                        }
                                        return false;
                                      },
                                      child: menu,
                                    );
                                  },
                                );
                              },
                            );
                          },
                        ),
                      ),
                    if (canShowLess)
                      TextButton(
                        onPressed: () => setState(() => _showAll = !_showAll),
                        child: Text(
                          _showAll ? l10n.showLess : l10n.configShowAll,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
    return ClipRSuperellipse(borderRadius: AppRadius.xl, child: card);
  }
}

final _flagInConfigName = RegExp(r'[\u{1F1E6}-\u{1F1FF}]{2}', unicode: true);

String? _flagCountryIn(String name) {
  final emoji = _flagInConfigName.firstMatch(name)?.group(0);
  if (emoji == null) return null;
  return String.fromCharCodes(emoji.runes.map((rune) => rune - 0x1F1E6 + 65));
}

(int, int)? _configFlagColors(String? country) => switch (country) {
  'DE' => (0xFFD00000, 0xFFFFCE00),
  'IR' => (0xFF239F40, 0xFFDA0000),
  'BR' => (0xFF009739, 0xFFFFDF00),
  'IN' => (0xFFFF9933, 0xFF138808),
  'UA' => (0xFF0057B7, 0xFFFFD700),
  'SE' => (0xFF006AA7, 0xFFFECC00),
  'ES' => (0xFFAA151B, 0xFFF1BF00),
  'IT' => (0xFF009246, 0xFFCE2B37),
  'US' ||
  'GB' ||
  'AU' ||
  'FR' ||
  'NL' ||
  'RU' ||
  'CZ' => (0xFFBD1832, 0xFF25498A),
  'FI' || 'GR' || 'IL' => (0xFF184B9A, 0xFFE2ECFF),
  'TR' ||
  'PL' ||
  'CA' ||
  'JP' ||
  'CH' ||
  'AT' ||
  'SG' ||
  'HK' => (0xFFCE2435, 0xFFFFE7EC),
  _ => null,
};

Widget _flagRowFill(BuildContext context, (int, int) flag, Widget child) {
  final base = context.raisedSurfaceLevel.colorOf(context.colorScheme);
  return DecoratedBox(
    decoration: ShapeDecoration(
      shape: AppShape.all(AppCorner.md),
      gradient: LinearGradient(
        begin: AlignmentDirectional.centerStart,
        end: AlignmentDirectional.centerEnd,
        colors: [
          Color.alphaBlend(Color(flag.$1).withValues(alpha: 0.16), base),
          Color.alphaBlend(Color(flag.$2).withValues(alpha: 0.11), base),
          base,
        ],
      ),
    ),
    child: child,
  );
}

class _ConfigNodeForm extends StatefulWidget {
  const _ConfigNodeForm({required this.node});

  final ConfigNode node;

  @override
  State<_ConfigNodeForm> createState() => _ConfigNodeFormState();
}

class _ConfigNodeFormState extends State<_ConfigNodeForm> {
  late final _name = TextEditingController(text: widget.node.name);
  late final _server = TextEditingController(
    text: '${widget.node.definition['server'] ?? ''}',
  );
  late final _port = TextEditingController(
    text: '${widget.node.definition['port'] ?? ''}',
  );
  bool _invalid = false;

  @override
  void dispose() {
    _name.dispose();
    _server.dispose();
    _port.dispose();
    super.dispose();
  }

  void _save() {
    final port = int.tryParse(_port.text.trim());
    if (port == null ||
        port < 1 ||
        port > 65535 ||
        _server.text.trim().isEmpty ||
        _name.text.trim().isEmpty) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop({
      ...widget.node.definition,
      'name': _name.text.trim(),
      'server': _server.text.trim(),
      'port': port,
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    return AlertDialog(
      title: '${l10n.edit} · ${widget.node.definition['type']}',
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        TextButton(onPressed: _save, child: Text(l10n.save)),
      ],
      child: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FormRow(
              title: l10n.name,
              trailing: FormRowTextField(controller: _name),
            ),
            FormRow(
              title: l10n.server,
              trailing: FormRowTextField(
                controller: _server,
                autocorrect: false,
                enableSuggestions: false,
              ),
            ),
            FormRow(
              title: l10n.port,
              trailing: FormRowTextField(
                controller: _port,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              ),
            ),
            if (_invalid)
              Text(
                l10n.importConfigInvalid,
                style: TextStyle(color: context.colorScheme.error),
              ),
          ],
        ),
      ),
    );
  }
}

class _ChoiceDialog<T> extends StatefulWidget {
  const _ChoiceDialog({
    required this.title,
    required this.items,
    required this.selection,
    this.single = false,
  });

  final String title;
  final List<(T, String, String)> items;
  final Set<T> selection;
  final bool single;

  @override
  State<_ChoiceDialog<T>> createState() => _ChoiceDialogState<T>();
}

class _ChoiceDialogState<T> extends State<_ChoiceDialog<T>> {
  late final _selected = widget.selection.toSet();

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: widget.title,
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(context.appLocalizations.cancel),
      ),
      if (!widget.single)
        TextButton(
          onPressed: () => Navigator.of(context).pop(_selected),
          child: Text(context.appLocalizations.confirm),
        ),
    ],
    child: SizedBox(
      width: 440,
      height: math.min(
        MediaQuery.sizeOf(context).height * .45,
        widget.items.length * 56.0,
      ),
      child: ListView.builder(
        itemCount: widget.items.length,
        itemBuilder: (_, index) {
          final (id, label, detail) = widget.items[index];
          return DecorationListItem(
            isSelected: _selected.contains(id),
            title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: detail.isEmpty ? null : Text(detail),
            onPressed: widget.single
                ? () => Navigator.of(context).pop(id)
                : () => setState(() {
                    if (!_selected.add(id)) _selected.remove(id);
                  }),
            trailing: _selected.contains(id)
                ? const GlyphIcon(AppGlyphs.check)
                : null,
          );
        },
      ),
    ),
  );
}
