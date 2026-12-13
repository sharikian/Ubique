import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/outbound_ip.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';

import 'config_node_editor.dart';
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
  await showNestedSheet<void>(
    context,
    builder: (sheetContext) => ProfileContentsView(
      profile: profile,
      onSelect: () {
        Navigator.of(sheetContext).pop();
        onSelect();
      },
    ),
  );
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
  const ConfigPoolPanel({super.key, required this.batchActions});

  final ValueNotifier<Widget?> batchActions;

  @override
  ConsumerState<ConfigPoolPanel> createState() => _ConfigPoolPanelState();
}

class _ConfigPoolPanelState extends ConsumerState<ConfigPoolPanel> {
  bool _expanded = true;
  bool _showAll = true;
  bool _testing = false;
  final Set<String> _selected = {};
  final Set<String> _testingNodes = {};
  final Set<String> _dismissed = {};

  void _toggleSelection(ConfigNode node) {
    setState(() {
      if (!_selected.add(node.id)) _selected.remove(node.id);
    });
    _syncBatchActions();
  }

  void _syncBatchActions() {
    final nodes = ref.read(_catalog).value?.nodes ?? const <ConfigNode>[];
    widget.batchActions.value = _selected.isEmpty ? null : _batchActions(nodes);
  }

  Future<void> _test(List<ConfigNode> nodes) async {
    setState(() {
      _testing = true;
      _testingNodes.addAll(nodes.map((node) => node.id));
    });
    try {
      await globalState.safeRun(
        () => ref.read(profilesActionProvider.notifier).probeConfigNodes(nodes),
      );
    } finally {
      if (mounted) {
        setState(() {
          _testing = false;
          _testingNodes.removeAll(nodes.map((node) => node.id));
        });
      }
    }
  }

  Future<bool> _remove(List<ConfigNode> nodes, {bool all = false}) async {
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
    if (ok != true || !mounted) return false;
    final removed = await globalState.safeRun(() async {
      await ref
          .read(profilesActionProvider.notifier)
          .removePoolNodes(nodes.map((node) => node.id).toSet(), all: all);
      return true;
    });
    if (mounted) ref.invalidate(_catalog);
    return removed == true;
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

  Future<void> _showShare(ConfigNode node) async {
    await globalState.safeRun(() async {
      final links = await ref.read(coreHandlerProvider).encodeShareLinks([
        {...node.definition, 'name': node.name},
      ]);
      if (links.isNotEmpty && mounted) {
        await dialogs.showQrCode(
          title: node.name,
          data: links.first,
          message: context.appLocalizations.shareQrcodeTip,
        );
      }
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
    final definition = await showFormSheet<Map<String, dynamic>>(
      context: context,
      builder: (_) => ConfigNodeEditor(node: node),
    );
    if (definition == null || !mounted) return;
    await globalState.safeRun(
      () => ref
          .read(profilesActionProvider.notifier)
          .editConfigNode(node, definition),
    );
    if (mounted) ref.invalidate(_catalog);
  }

  Widget _batchActions(List<ConfigNode> nodes) {
    final l10n = context.appLocalizations;
    return Padding(
      padding: const EdgeInsets.all(8),
      child: LiquidGlass(
        style: LiquidGlassStyle.pill(context.colorScheme),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: l10n.qrcode,
              icon: const GlyphIcon(AppGlyphs.qrCode),
              onPressed: () async {
                final chosen = nodes.where(
                  (node) => _selected.contains(node.id),
                );
                await globalState.safeRun(() async {
                  final links = await ref
                      .read(coreHandlerProvider)
                      .encodeShareLinks([
                        for (final node in chosen)
                          {...node.definition, 'name': node.name},
                      ]);
                  if (links.isNotEmpty && mounted) {
                    await dialogs.showQrCode(
                      title: l10n.configs,
                      data: links.join('\n'),
                      message: l10n.shareQrcodeTip,
                    );
                  }
                });
              },
            ),
            IconButton(
              tooltip: l10n.copy,
              icon: const GlyphIcon(AppGlyphs.copy),
              onPressed: () async {
                final chosen = nodes.where(
                  (node) => _selected.contains(node.id),
                );
                await globalState.safeRun(() async {
                  final links = await ref
                      .read(coreHandlerProvider)
                      .encodeShareLinks([
                        for (final node in chosen)
                          {...node.definition, 'name': node.name},
                      ]);
                  await Clipboard.setData(
                    ClipboardData(text: links.join('\n')),
                  );
                  if (mounted) dialogs.showBanner(l10n.copySuccess);
                });
              },
            ),
            IconButton(
              tooltip: l10n.select,
              icon: const GlyphIcon(AppGlyphs.check),
              onPressed: _selected.length == 1
                  ? () async {
                      await _select(
                        nodes.firstWhere((node) => _selected.contains(node.id)),
                      );
                      if (mounted) {
                        setState(() => _selected.clear());
                        _syncBatchActions();
                      }
                    }
                  : null,
            ),
            IconButton(
              tooltip: l10n.delete,
              icon: GlyphIcon(
                AppGlyphs.delete,
                color: context.colorScheme.error,
              ),
              onPressed: () async {
                final chosen = nodes
                    .where((node) => _selected.contains(node.id) && node.local)
                    .toList();
                if (chosen.isEmpty) return;
                final removed = await _remove(chosen);
                if (removed && mounted) {
                  setState(() => _selected.clear());
                  _syncBatchActions();
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final catalog = ref.watch(_catalog).value;
    final nodes = (catalog?.nodes ?? const <ConfigNode>[])
        .where((node) => !_dismissed.contains(node.id))
        .toList();
    final l10n = context.appLocalizations;
    final selection = ref.watch(configSelectionProvider);
    final activeId = ref.watch(currentProfileIdProvider);
    final autoNode = activeId == selection.poolId && !selection.manual
        ? ref.watch(
            groupsProvider.select(
              (groups) => groups.getGroup(configPoolAutoGroup)?.realNow,
            ),
          )
        : null;
    final activeNode = activeId == selection.poolId
        ? selection.manual
              ? selection.node
              : autoNode
        : null;
    final url = configProbeUrlOf(ref.watch(realTestUrlProvider()));
    final delays =
        ref.watch(delayDataSourceProvider)[url] ?? const <String, int>{};
    final failed = nodes.where((node) => (delays[node.id] ?? 0) < 0).toList();
    final healthy = nodes.where((node) => (delays[node.id] ?? 0) > 0).toList()
      ..sort((a, b) => delays[a.id]!.compareTo(delays[b.id]!));
    final picked = nodes.where((node) => node.id == activeNode).firstOrNull;
    final preview = [
      if (picked != null) picked,
      ...(healthy.isEmpty ? nodes : healthy).where(
        (node) => node.id != activeNode,
      ),
    ].take(5).toList();
    final shown = _showAll ? nodes : preview;
    final canShowLess = preview.length < nodes.length;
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
                        height: _showAll && shown.length > 5
                            ? MediaQuery.sizeOf(context).height * .34
                            : null,
                        child: ListView.builder(
                          padding: EdgeInsets.zero,
                          primary: false,
                          shrinkWrap: !_showAll || shown.length <= 5,
                          physics: !_showAll || shown.length <= 5
                              ? const NeverScrollableScrollPhysics()
                              : null,
                          key: ValueKey(_showAll),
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
                                    ref
                                        .watch(
                                          configCountriesProvider.select(
                                            (countries) => countries[node.id],
                                          ),
                                        )
                                        ?.toUpperCase() ??
                                    _flagCountryIn(node.name);
                                return LayoutBuilder(
                                  builder: (context, _) {
                                    final batchSelected = _selected.contains(
                                      node.id,
                                    );
                                    final selected = activeNode == node.id;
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
                                      onPressed: _selected.isEmpty
                                          ? () => _select(node)
                                          : () => _toggleSelection(node),
                                      shape: selected
                                          ? AppShape.all(AppCorner.md).copyWith(
                                              side: BorderSide(
                                                color: scheme.primary,
                                                width: 2,
                                              ),
                                            )
                                          : null,
                                      isSelected: batchSelected,
                                      fillsSelection: batchSelected,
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
                                                    TextSpan(
                                                      text: country == null
                                                          ? '🌐 '
                                                          : '${country.countryFlagEmoji} ',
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
                                            if (batchSelected)
                                              const SelectionBadge(size: 18),
                                            if (_testingNodes.contains(node.id))
                                              const ActivityIndicator(size: 20),
                                            IconButton(
                                              tooltip: l10n.qrcode,
                                              onPressed: _testing
                                                  ? null
                                                  : () => _showShare(node),
                                              icon: const GlyphIcon(
                                                AppGlyphs.qrCode,
                                              ),
                                            ),
                                            PopupAnchor(
                                              targetBuilder: (open) =>
                                                  IconButton(
                                                    tooltip: l10n.more,
                                                    onPressed: _testing
                                                        ? null
                                                        : open,
                                                    icon: const GlyphIcon(
                                                      AppGlyphs.more,
                                                    ),
                                                  ),
                                              popupBuilder: (_) => PopupMenu(
                                                items: [
                                                  PopupMenuItem(
                                                    glyph: AppGlyphs.copy,
                                                    label: l10n.copyLink,
                                                    onPressed: () =>
                                                        _share(node),
                                                  ),
                                                  if (node.local)
                                                    PopupMenuItem(
                                                      glyph: AppGlyphs.edit,
                                                      label: l10n.edit,
                                                      onPressed: () =>
                                                          _edit(node),
                                                    ),
                                                  PopupMenuItem(
                                                    glyph: AppGlyphs.bolt,
                                                    label: l10n.configTestDelay,
                                                    onPressed: () =>
                                                        _test([node]),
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
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                    final menu = GestureDetector(
                                      onLongPress: () => _toggleSelection(node),
                                      child: flag == null
                                          ? item
                                          : _flagRowFill(context, flag, item),
                                    );
                                    if (!system.isAndroid) return menu;
                                    final rtl =
                                        Directionality.of(context) ==
                                        TextDirection.rtl;
                                    final testDirection = rtl
                                        ? DismissDirection.startToEnd
                                        : DismissDirection.endToStart;
                                    return Dismissible(
                                      key: ValueKey(node.id),
                                      direction: _testing
                                          ? DismissDirection.none
                                          : node.local
                                          ? DismissDirection.horizontal
                                          : testDirection,
                                      background: _swipeFeedback(
                                        context,
                                        ping: node.local ? rtl : true,
                                        atStart: node.local || rtl,
                                      ),
                                      secondaryBackground: node.local
                                          ? _swipeFeedback(
                                              context,
                                              ping: !rtl,
                                              atStart: false,
                                            )
                                          : null,
                                      confirmDismiss: (direction) async {
                                        if (direction == testDirection) {
                                          unawaited(_test([node]));
                                          return false;
                                        }
                                        return true;
                                      },
                                      onDismissed: (_) async {
                                        setState(() => _dismissed.add(node.id));
                                        await globalState.safeRun(() async {
                                          await ref
                                              .read(
                                                profilesActionProvider.notifier,
                                              )
                                              .removePoolNodes({node.id});
                                        });
                                        if (mounted) {
                                          await ref.refresh(_catalog.future);
                                          if (mounted)
                                            setState(
                                              () => _dismissed.remove(node.id),
                                            );
                                        }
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
  'KR' => (0xFFCD2E3A, 0xFF0047A0),
  'CN' || 'VN' => (0xFFDA251D, 0xFFFFDE00),
  'RO' || 'MD' => (0xFF002B7F, 0xFFFCD116),
  'BE' => (0xFFF1BE32, 0xFFDA2128),
  'PT' || 'MX' => (0xFF006847, 0xFFCE1126),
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

Widget _swipeFeedback(
  BuildContext context, {
  required bool ping,
  required bool atStart,
}) {
  final scheme = context.colorScheme;
  return ColoredBox(
    color: ping ? scheme.primaryContainer : scheme.errorContainer,
    child: Align(
      alignment: atStart
          ? AlignmentDirectional.centerStart
          : AlignmentDirectional.centerEnd,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: GlyphIcon(
          ping ? AppGlyphs.bolt : AppGlyphs.delete,
          color: ping ? scheme.onPrimaryContainer : scheme.onErrorContainer,
        ),
      ),
    ),
  );
}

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
