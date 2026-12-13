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
  return {
    ?poolId,
    ...?catalog?.local,
    if (!system.isDesktop) ...?catalog?.managed,
  };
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
  String? _pendingNode;
  int _selectionIntent = 0;
  Future<void> _selectionWork = Future.value();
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
    final intent = ++_selectionIntent;
    setState(() => _pendingNode = node.id);
    final action = ref.read(profilesActionProvider.notifier);
    _selectionWork = _selectionWork.then((_) async {
      if (!mounted || intent != _selectionIntent) return;
      try {
        await globalState.safeRun(() async {
          await action.setConfigMode(true, node: node.id);
          if (mounted && intent == _selectionIntent) {
            await action.selectConfigPool();
          }
        });
      } finally {
        if (mounted && intent == _selectionIntent) {
          setState(() => _pendingNode = null);
        }
      }
    });
    await _selectionWork;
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
    final intent = ++_selectionIntent;
    setState(() => _pendingNode = null);
    final action = ref.read(profilesActionProvider.notifier);
    _selectionWork = _selectionWork.then((_) async {
      if (!mounted || intent != _selectionIntent) return;
      await globalState.safeRun(() async {
        await action.setConfigMode(false);
        if (mounted && intent == _selectionIntent) {
          await action.selectConfigPool();
        }
      });
    });
    await _selectionWork;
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
    final activeNode =
        _pendingNode ??
        (activeId == selection.poolId
            ? selection.manual
                  ? selection.node
                  : autoNode
            : null);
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
                                      child: DecoratedBox(
                                        position: DecorationPosition.foreground,
                                        decoration: ShapeDecoration(
                                          shape: AppShape.all(AppCorner.md)
                                              .copyWith(
                                                side: selected
                                                    ? BorderSide(
                                                        color: scheme.primary,
                                                        width: 2,
                                                      )
                                                    : BorderSide.none,
                                              ),
                                        ),
                                        child: flag == null
                                            ? item
                                            : _flagRowFill(context, flag, item),
                                      ),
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

const _flagColors = <String, (int, int, int)>{
  'AD': (0xFFFCDC04, 0xFFCC0C34, 0xFF041CAC),
  'AE': (0xFF040404, 0xFFFCFCFC, 0xFFFC0404),
  'AF': (0xFF040404, 0xFFFC0404, 0xFF046C04),
  'AG': (0xFF040404, 0xFFC40C1C, 0xFFFCFCFC),
  'AI': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'AL': (0xFFE41C1C, 0xFF040404, 0xFFAC1414),
  'AM': (0xFFDC0414, 0xFFEC9404, 0xFF043CA4),
  'AO': (0xFF1C1414, 0xFFDC2C24, 0xFFFCD41C),
  'AQ': (0xFFFCFCFC, 0xFF4C8CD4, 0xFF2C64C4),
  'AR': (0xFFFCFCFC, 0xFF74ACDC, 0xFF648CB4),
  'AS': (0xFFFCFCFC, 0xFF040474, 0xFFC4142C),
  'AT': (0xFFFCFCFC, 0xFFEC2434, 0xFFAC141C),
  'AU': (0xFF04048C, 0xFFFC0404, 0xFFFCFCFC),
  'AW': (0xFF448CDC, 0xFFFCD414, 0xFF346CB4),
  'AX': (0xFF0454A4, 0xFFFCCC04, 0xFFCC0C2C),
  'AZ': (0xFF04BCE4, 0xFFEC2434, 0xFF348C2C),
  'BA': (0xFF042494, 0xFFFCCC04, 0xFFFCFCFC),
  'BB': (0xFF04247C, 0xFFFCC424, 0xFF040404),
  'BD': (0xFF045C44, 0xFFF42C44, 0xFF048464),
  'BE': (0xFF040404, 0xFFFCDC3C, 0xFFEC2434),
  'BF': (0xFFF43434, 0xFF049444, 0xFFFCD414),
  'BG': (0xFFFCFCFC, 0xFFCC1C0C, 0xFF049C74),
  'BH': (0xFFFCFCFC, 0xFFCC0C24, 0xFFD4D4D4),
  'BI': (0xFFFCFCFC, 0xFF1CAC34, 0xFFC40C1C),
  'BJ': (0xFFE40C24, 0xFFFCD41C, 0xFF049464),
  'BL': (0xFFFCFCFC, 0xFFD4D4D4, 0xFFCC0C24),
  'BM': (0xFFCC142C, 0xFFFCFCFC, 0xFF9C0C1C),
  'BN': (0xFFFCFCFC, 0xFF040404, 0xFFF4DC14),
  'BO': (0xFFFCE404, 0xFF046C2C, 0xFFDC3C2C),
  'BQ': (0xFFFCFCFC, 0xFF04247C, 0xFFD4D4D4),
  'BR': (0xFF049C3C, 0xFFFCDC04, 0xFF042474),
  'BS': (0xFF040404, 0xFF04748C, 0xFFFCC42C),
  'BT': (0xFFFCDC2C, 0xFFFC440C, 0xFFE4E4E4),
  'BV': (0xFFFCFCFC, 0xFFEC2424, 0xFF042C6C),
  'BW': (0xFF040404, 0xFF7CACDC, 0xFFFCFCFC),
  'BY': (0xFFCC3444, 0xFF3C9444, 0xFF9C242C),
  'BZ': (0xFFFCFCFC, 0xFF043C84, 0xFFA40C1C),
  'CA': (0xFFFC0404, 0xFFFCFCFC, 0xFFD4D4D4),
  'CC': (0xFF048404, 0xFFFCE404, 0xFF044C04),
  'CD': (0xFF0474FC, 0xFFCC1424, 0xFFF4D414),
  'CF': (0xFFFCFCFC, 0xFFFCCC04, 0xFF2C9C2C),
  'CG': (0xFFFCDC4C, 0xFF049C4C, 0xFFD41C1C),
  'CH': (0xFFFC0404, 0xFFFCFCFC, 0xFFC40404),
  'CI': (0xFFFCFCFC, 0xFFFC8404, 0xFF049454),
  'CK': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C34),
  'CL': (0xFFFCFCFC, 0xFFD42C1C, 0xFF044CB4),
  'CM': (0xFFFCCC14, 0xFFCC0C24, 0xFF04846C),
  'CN': (0xFFDC240C, 0xFFFCE404, 0xFFA41404),
  'CO': (0xFFFCD41C, 0xFFC40C1C, 0xFF04348C),
  'CR': (0xFFFCFCFC, 0xFFD4142C, 0xFF042C7C),
  'CU': (0xFFFCFCFC, 0xFF042484, 0xFFD4142C),
  'CV': (0xFFFCFCFC, 0xFF043C94, 0xFFCC1C24),
  'CW': (0xFF042C7C, 0xFFFCE40C, 0xFF04144C),
  'CX': (0xFF1C8C44, 0xFF041CA4, 0xFFFCC434),
  'CY': (0xFFFCFCFC, 0xFFD47C04, 0xFFD4D4D4),
  'CZ': (0xFFFCFCFC, 0xFFD41414, 0xFF144C84),
  'DE': (0xFF040404, 0xFFDC0404, 0xFFFCCC04),
  'DJ': (0xFFFCFCFC, 0xFF0CA424, 0xFF6CB4EC),
  'DK': (0xFFFCFCFC, 0xFFC40C2C, 0xFF8C041C),
  'DM': (0xFF045C34, 0xFF040404, 0xFFFCFCFC),
  'DO': (0xFFFCFCFC, 0xFFCC1424, 0xFF042454),
  'DZ': (0xFFFCFCFC, 0xFF046C3C, 0xFFC4C4C4),
  'EC': (0xFFFCDC04, 0xFFEC141C, 0xFF044494),
  'EE': (0xFF040404, 0xFFFCFCFC, 0xFF0484D4),
  'EG': (0xFF040404, 0xFFFCFCFC, 0xFFD41C34),
  'EH': (0xFF040404, 0xFFFCFCFC, 0xFF046C34),
  'ER': (0xFFEC0434, 0xFF14AC2C, 0xFF347CD4),
  'ES': (0xFFFCC404, 0xFFC40C1C, 0xFF84040C),
  'ET': (0xFFD40C14, 0xFFFCE40C, 0xFF0C44AC),
  'FI': (0xFFFCFCFC, 0xFF04347C, 0xFFD4D4D4),
  'FJ': (0xFF64BCE4, 0xFFFCFCFC, 0xFFD41C34),
  'FK': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'FM': (0xFF74B4DC, 0xFF4C7CA4, 0xFFFCFCFC),
  'FO': (0xFFFCFCFC, 0xFFEC2434, 0xFFD4D4D4),
  'FR': (0xFFFCFCFC, 0xFFEC2434, 0xFF0434A4),
  'GA': (0xFFFCCC14, 0xFF04AC74, 0xFF3C74C4),
  'GB': (0xFFFCFCFC, 0xFFD41C34, 0xFF042C84),
  'GD': (0xFFFCCC14, 0xFF047C64, 0xFFC40C1C),
  'GE': (0xFFFCFCFC, 0xFFFC0404, 0xFFD4D4D4),
  'GF': (0xFFFCDC0C, 0xFF04842C, 0xFFDC141C),
  'GG': (0xFFFCFCFC, 0xFFE40C24, 0xFFFCDC14),
  'GH': (0xFFFCCC14, 0xFF045C34, 0xFFD41C34),
  'GI': (0xFFFCFCFC, 0xFFD4040C, 0xFFD4D4D4),
  'GL': (0xFFFCFCFC, 0xFFCC0C2C, 0xFFD4D4D4),
  'GM': (0xFFFCFCFC, 0xFFD41C34, 0xFF2C641C),
  'GN': (0xFFFCCC14, 0xFFD4142C, 0xFF048C54),
  'GP': (0xFF040404, 0xFFFCDC04, 0xFF043494),
  'GQ': (0xFFFCFCFC, 0xFFDC1C14, 0xFF4CA404),
  'GR': (0xFFFCFCFC, 0xFF0C5CAC, 0xFFD4D4D4),
  'GS': (0xFF04247C, 0xFFFCFCFC, 0xFF04144C),
  'GT': (0xFFFCFCFC, 0xFF4C9CD4, 0xFF2C6494),
  'GU': (0xFF042C7C, 0xFF941424, 0xFF94DCFC),
  'GW': (0xFFFCD41C, 0xFF048C3C, 0xFFD41C34),
  'GY': (0xFFD4142C, 0xFFFCCC14, 0xFF048C3C),
  'HK': (0xFFDC240C, 0xFFFCFCFC, 0xFFA41404),
  'HM': (0xFF04048C, 0xFFFC0404, 0xFFFCFCFC),
  'HN': (0xFFFCFCFC, 0xFF046CCC, 0xFF044494),
  'HR': (0xFFFCFCFC, 0xFFFC0404, 0xFF14148C),
  'HT': (0xFFCC0C2C, 0xFF0424A4, 0xFFFCFCFC),
  'HU': (0xFFFCFCFC, 0xFF345C3C, 0xFFCC2C3C),
  'ID': (0xFFFCFCFC, 0xFFFC0404, 0xFFC4C4C4),
  'IE': (0xFFFCFCFC, 0xFFFC7C34, 0xFF1CA46C),
  'IL': (0xFFFCFCFC, 0xFF0434B4, 0xFFD4D4D4),
  'IM': (0xFFCC142C, 0xFF9C0C1C, 0xFFFCFCFC),
  'IN': (0xFFFCFCFC, 0xFF0C7C04, 0xFFFCA444),
  'IO': (0xFFFCFCFC, 0xFF042C7C, 0xFFD41C3C),
  'IQ': (0xFF040404, 0xFFFCFCFC, 0xFFD41C34),
  'IR': (0xFFFCFCFC, 0xFFD40404, 0xFF34AC54),
  'IS': (0xFF04549C, 0xFFFCFCFC, 0xFFDC1C34),
  'IT': (0xFFFCFCFC, 0xFFC4242C, 0xFF049C54),
  'JE': (0xFFFCFCFC, 0xFFDC142C, 0xFFD4D4D4),
  'JM': (0xFF040404, 0xFFFCD404, 0xFF049434),
  'JO': (0xFF040404, 0xFFFCFCFC, 0xFFD4142C),
  'JP': (0xFFFCFCFC, 0xFFBC042C, 0xFFD4D4D4),
  'KE': (0xFF040404, 0xFFBC0404, 0xFF045404),
  'KG': (0xFFE40C24, 0xFFAC0C1C, 0xFFFCF404),
  'KH': (0xFFE4042C, 0xFF042C9C, 0xFF041464),
  'KI': (0xFFFCFCFC, 0xFFD41C34, 0xFF043C84),
  'KM': (0xFFFCFCFC, 0xFFCC0C24, 0xFFFCCC24),
  'KN': (0xFF040404, 0xFFC40C1C, 0xFF04A454),
  'KP': (0xFFEC1C24, 0xFFFCFCFC, 0xFF045CAC),
  'KR': (0xFFFCFCFC, 0xFFD4D4D4, 0xFF040404),
  'KW': (0xFFFCFCFC, 0xFF040404, 0xFFC40C1C),
  'KY': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'KZ': (0xFF04B4CC, 0xFFFCC40C, 0xFF048CA4),
  'LA': (0xFF04245C, 0xFFFCFCFC, 0xFFC40C1C),
  'LB': (0xFFFCFCFC, 0xFFEC1C24, 0xFF04A44C),
  'LC': (0xFF64CCFC, 0xFFFCCC14, 0xFF040404),
  'LI': (0xFFC40C1C, 0xFF042C7C, 0xFF8C0C14),
  'LK': (0xFF841434, 0xFFFCBC24, 0xFFEC7C04),
  'LR': (0xFFFCFCFC, 0xFFC40C34, 0xFF043C7C),
  'LS': (0xFFFCFCFC, 0xFF048434, 0xFF0424A4),
  'LT': (0xFFFCBC14, 0xFFB41C24, 0xFF046C44),
  'LU': (0xFFFCFCFC, 0xFFEC2C3C, 0xFF049CDC),
  'LV': (0xFFFCFCFC, 0xFFA4343C, 0xFF6C1C24),
  'LY': (0xFF040404, 0xFFEC041C, 0xFF1C943C),
  'MA': (0xFFC42C34, 0xFF841414, 0xFF046434),
  'MC': (0xFFFCFCFC, 0xFFD4142C, 0xFFC4C4C4),
  'MD': (0xFFFCD404, 0xFFC40424, 0xFF044CB4),
  'ME': (0xFFCC040C, 0xFF9C7C24, 0xFFCC9C34),
  'MF': (0xFFFCFCFC, 0xFFEC2434, 0xFF0434A4),
  'MG': (0xFFFCFCFC, 0xFF047434, 0xFFFC3C34),
  'MH': (0xFF043C94, 0xFFFCFCFC, 0xFFDC7404),
  'MK': (0xFFD40404, 0xFFFCE404, 0xFF940404),
  'ML': (0xFFFCCC14, 0xFFC40C1C, 0xFF1CBC44),
  'MM': (0xFFFCCC04, 0xFFFCFCFC, 0xFFE41C2C),
  'MN': (0xFFC4242C, 0xFF044C94, 0xFFFCD404),
  'MO': (0xFF047C64, 0xFFFCFCFC, 0xFF045444),
  'MP': (0xFF0474BC, 0xFFFCFCFC, 0xFF848484),
  'MQ': (0xFF141414, 0xFFE40414, 0xFF04943C),
  'MR': (0xFF046434, 0xFFFCC404, 0xFFCC2C3C),
  'MS': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'MT': (0xFFFCFCFC, 0xFFCC1424, 0xFFD4D4D4),
  'MU': (0xFFFCD404, 0xFF1C2474, 0xFFEC3444),
  'MV': (0xFFCC0C2C, 0xFF047C3C, 0xFF94041C),
  'MW': (0xFF040404, 0xFFD4142C, 0xFF2C942C),
  'MX': (0xFFFCFCFC, 0xFFC40C1C, 0xFF047454),
  'MY': (0xFFFCFCFC, 0xFFCC0404, 0xFF04046C),
  'MZ': (0xFF040404, 0xFFFCDC04, 0xFF04746C),
  'NA': (0xFF048C3C, 0xFFD40C34, 0xFF04448C),
  'NC': (0xFF048434, 0xFF0434AC, 0xFFFCE404),
  'NE': (0xFFFCFCFC, 0xFFE45404, 0xFF0CA424),
  'NF': (0xFFFCFCFC, 0xFF047C34, 0xFFD4D4D4),
  'NG': (0xFFFCFCFC, 0xFF048C54, 0xFF045C34),
  'NI': (0xFFFCFCFC, 0xFF0464C4, 0xFFC4C4C4),
  'NL': (0xFFFCFCFC, 0xFFBC2C3C, 0xFF1C3C7C),
  'NO': (0xFFFCFCFC, 0xFFEC2424, 0xFF042C6C),
  'NP': (0xFFDC143C, 0xFFFCFCFC, 0xFF04348C),
  'NR': (0xFF042C7C, 0xFFFCC41C, 0xFFFCFCFC),
  'NU': (0xFFFCCC14, 0xFFFCFCFC, 0xFFBC940C),
  'NZ': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'OM': (0xFFFCFCFC, 0xFFDC141C, 0xFF047404),
  'PA': (0xFFFCFCFC, 0xFF045494, 0xFFCC0C2C),
  'PE': (0xFFFCFCFC, 0xFFD40C1C, 0xFFD4D4D4),
  'PF': (0xFFFCFCFC, 0xFFC40C1C, 0xFFD4D4D4),
  'PG': (0xFF040404, 0xFFD4142C, 0xFFFCD414),
  'PH': (0xFFC40C1C, 0xFFFCFCFC, 0xFF043CAC),
  'PK': (0xFFFCFCFC, 0xFF043C1C, 0xFFD4D4D4),
  'PL': (0xFFFCFCFC, 0xFFDC143C, 0xFFD4D4D4),
  'PM': (0xFFFCFCFC, 0xFFFCCC04, 0xFF048CC4),
  'PN': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'PR': (0xFFEC0404, 0xFFFCFCFC, 0xFF0454F4),
  'PS': (0xFF040404, 0xFFFCFCFC, 0xFF046C34),
  'PT': (0xFFFC0404, 0xFF047404, 0xFFC40404),
  'PW': (0xFFFCDC04, 0xFF54B4DC, 0xFF4494B4),
  'PY': (0xFFFCFCFC, 0xFF0434A4, 0xFFDC3C2C),
  'QA': (0xFFFCFCFC, 0xFF8C1C3C, 0xFFD4D4D4),
  'RE': (0xFFFC0404, 0xFF3C6CFC, 0xFFFCFC04),
  'RO': (0xFFFCCC14, 0xFFC40C1C, 0xFF043C8C),
  'RS': (0xFFFCFCFC, 0xFFC4343C, 0xFF0C3C6C),
  'RU': (0xFFFCFCFC, 0xFFD42C1C, 0xFF0444AC),
  'RW': (0xFF04ACE4, 0xFFFCD404, 0xFF1C5434),
  'SA': (0xFF046C34, 0xFFFCFCFC, 0xFF043C1C),
  'SB': (0xFF1C542C, 0xFF0454BC, 0xFFFCD414),
  'SC': (0xFFD42424, 0xFFFCFCFC, 0xFFFCDC5C),
  'SD': (0xFF040404, 0xFFFCFCFC, 0xFFD4143C),
  'SE': (0xFFFCCC04, 0xFF046CAC, 0xFF044474),
  'SG': (0xFFFCFCFC, 0xFFEC2C3C, 0xFFC4C4C4),
  'SH': (0xFF04247C, 0xFFFCFCFC, 0xFF04144C),
  'SI': (0xFFFCFCFC, 0xFFEC141C, 0xFF045CA4),
  'SJ': (0xFFFCFCFC, 0xFFEC2424, 0xFF042C6C),
  'SK': (0xFFFCFCFC, 0xFFEC141C, 0xFF0C4C9C),
  'SL': (0xFFFCFCFC, 0xFF0464BC, 0xFF2CBC4C),
  'SM': (0xFFFCFCFC, 0xFF5CB4E4, 0xFFD4D4D4),
  'SN': (0xFFDC141C, 0xFFFCEC3C, 0xFF048C44),
  'SO': (0xFF448CDC, 0xFFFCFCFC, 0xFF24549C),
  'SR': (0xFFFCFCFC, 0xFFB40C2C, 0xFF347C3C),
  'SS': (0xFF040404, 0xFF144CB4, 0xFFD40C14),
  'ST': (0xFFFCCC04, 0xFF14AC2C, 0xFFD4143C),
  'SV': (0xFFFCFCFC, 0xFF0C44AC, 0xFFD4D4D4),
  'SX': (0xFFDC141C, 0xFF04247C, 0xFFFCFCFC),
  'SY': (0xFF040404, 0xFFFCFCFC, 0xFFD41C34),
  'SZ': (0xFFB40C0C, 0xFFFCDC04, 0xFFFCFCFC),
  'TC': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C34),
  'TD': (0xFFFCCC04, 0xFFC40C2C, 0xFF043474),
  'TF': (0xFF042494, 0xFFFCFCFC, 0xFFEC3444),
  'TG': (0xFFFCCC04, 0xFF045C44, 0xFFD4143C),
  'TH': (0xFFFCFCFC, 0xFF241C4C, 0xFFEC1C24),
  'TJ': (0xFFFCFCFC, 0xFFD40404, 0xFF045404),
  'TK': (0xFF042C84, 0xFFFCCC04, 0xFF04144C),
  'TL': (0xFFDC241C, 0xFF040404, 0xFFFCCC2C),
  'TM': (0xFF24AC64, 0xFF14743C, 0xFFCC4454),
  'TN': (0xFFE40414, 0xFFFCFCFC, 0xFFAC040C),
  'TO': (0xFFC40404, 0xFFFCFCFC, 0xFF8C0404),
  'TR': (0xFFE40C14, 0xFFFCFCFC, 0xFFAC040C),
  'TT': (0xFFDC1C34, 0xFF040404, 0xFFFCFCFC),
  'TV': (0xFF5C9CB4, 0xFFFCFCFC, 0xFFD41C3C),
  'TW': (0xFFFC0404, 0xFF04049C, 0xFFC40404),
  'TZ': (0xFF040404, 0xFF0494D4, 0xFF24BC44),
  'UA': (0xFFFCD404, 0xFF045CBC, 0xFFC49C04),
  'UG': (0xFF040404, 0xFFFCDC04, 0xFFD40404),
  'UM': (0xFFFCFCFC, 0xFFB42434, 0xFF4C4C7C),
  'US': (0xFFFCFCFC, 0xFFB42434, 0xFF4C4C7C),
  'UY': (0xFFFCFCFC, 0xFF0434A4, 0xFFD4D4D4),
  'UZ': (0xFFFCFCFC, 0xFF04A4BC, 0xFF14A42C),
  'VA': (0xFFFCE404, 0xFFFCFCFC, 0xFFC4C4C4),
  'VC': (0xFFFCCC14, 0xFF049C5C, 0xFF047CCC),
  'VE': (0xFFFCD404, 0xFF04247C, 0xFFCC1424),
  'VG': (0xFF04247C, 0xFFFCFCFC, 0xFFD41C3C),
  'VI': (0xFFFCFCFC, 0xFFD4D4D4, 0xFFF4C43C),
  'VN': (0xFFDC241C, 0xFFFCFC04, 0xFF9C140C),
  'VU': (0xFF040404, 0xFF048434, 0xFFD4143C),
  'WF': (0xFFEC2434, 0xFFFCFCFC, 0xFFAC141C),
  'WS': (0xFFCC1424, 0xFF043C8C, 0xFF940C14),
  'XK': (0xFF244CA4, 0xFFCCA44C, 0xFF142C74),
  'YE': (0xFF040404, 0xFFFCFCFC, 0xFFD41C34),
  'YT': (0xFFFCFCFC, 0xFFD4D4D4, 0xFF1C1C9C),
  'ZA': (0xFFFCFCFC, 0xFF041C84, 0xFF047C4C),
  'ZM': (0xFF1C8C04, 0xFF040404, 0xFFDC1C0C),
  'ZW': (0xFFD40404, 0xFFFCD404, 0xFF040404),
};

(int, int, int)? _configFlagColors(String? country) => _flagColors[country];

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

Widget _flagRowFill(BuildContext context, (int, int, int) flag, Widget child) {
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
          Color.alphaBlend(Color(flag.$3).withValues(alpha: 0.08), base),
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
