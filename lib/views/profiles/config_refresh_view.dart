import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/common/config_probe_target.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';

class ConfigRefreshButton extends ConsumerStatefulWidget {
  const ConfigRefreshButton({super.key});

  @override
  ConsumerState<ConfigRefreshButton> createState() =>
      _ConfigRefreshButtonState();
}

enum _RefreshChoice {
  added,
  removed,
  unchanged;

  bool includes({required bool originallyIncluded}) => switch (this) {
    added => true,
    removed => false,
    unchanged => originallyIncluded,
  };
}

class _ConfigRefreshButtonState extends ConsumerState<ConfigRefreshButton> {
  bool _running = false;
  Completer<void>? _cancelConfirmation;
  StateSetter? _dialogUpdate;
  BuildContext? _dialogContext;
  bool _cancelled = false;
  bool _finished = false;
  bool _reviewing = false;
  bool _applying = false;
  late final _action = ref.read(profilesActionProvider.notifier);
  final _stages = <StagedConfigSource>[];
  final _choices = <String, _RefreshChoice>{};
  Set<String> _excluded = const {};
  int _defaultRemaining = 0;
  int _subscriptionRemaining = 0;
  int _defaultTotal = 0;
  int _subscriptionTotal = 0;
  bool _loaded = false;
  final _cachedDelays = <String, int?>{};
  final _delays = <String, int?>{};
  final _errors = <String>[];
  List<ConfigNode> _before = [];
  List<ConfigNode> _after = [];
  final _recentSubscriptionDelays = <String, int>{};
  int _target = 8;
  int _networkEpoch = 0;

  @override
  void dispose() {
    _cancelled = true;
    if (!_applying) {
      unawaited(_discard(_stages.toList()));
    }
    super.dispose();
  }

  void _update(VoidCallback update) {
    if (!mounted) return;
    setState(update);
    _dialogUpdate?.call(() {});
  }

  Future<void> _discard(List<StagedConfigSource> stages) async {
    await globalState.safeRun(
      () => _action.discardStagedConfigSources(stages),
      silence: true,
    );
  }

  Future<void> _run() async {
    if (!mounted || _running) return;
    setState(() {
      _running = true;
      _finished = false;
      _cancelled = false;
      _loaded = false;
      _applying = false;
      _choices.clear();
      _cachedDelays.clear();
      _delays.clear();
      _recentSubscriptionDelays.clear();
      _errors.clear();
      _before = [];
      _after = [];
      _defaultRemaining = 0;
      _subscriptionRemaining = 0;
      _defaultTotal = 0;
      _subscriptionTotal = 0;
    });
    final action = _action;
    _networkEpoch = action.configNetworkEpoch;
    final l10n = context.appLocalizations;
    try {
      _target = await readConfigProbeTarget();
      final before = await action.readConfigPool();
      if (!mounted) return;
      _before = before.nodes;
      _after = before.nodes;
      _excluded = ref.read(configSelectionProvider).excludedNodes;
      final url = configProbeUrlOf(ref.read(realTestUrlProvider()));
      _cachedDelays.addAll(
        ref.read(delayDataSourceProvider)[url] ?? const <String, int>{},
      );
      final refreshBefore = DateTime.now().subtract(
        const Duration(minutes: 20),
      );
      final sources = before.subscriptions
          .where(
            (source) => source.lastUpdateDate?.isAfter(refreshBefore) != true,
          )
          .take(2);
      for (final source in sources) {
        if (_cancelled) break;
        try {
          final stage = await action.stageConfigSource(source);
          if (!mounted) {
            await _discard([stage]);
            return;
          }
          _stages.add(stage);
        } catch (error) {
          _errors.add(
            '${source.realLabel}: ${userFacingErrorMessage(error, l10n)}',
          );
        }
      }
      if (!mounted) return;
      _after = (await action.readConfigPool(
        includeExcluded: true,
        includePersonalSubscriptions: true,
        replacements: {
          for (final stage in _stages) stage.original.id: stage.staged,
        },
      )).nodes;
      if (!mounted) return;
      _recentSubscriptionDelays.addAll(
        await action.recentSubscriptionDelays(_after),
      );
      if (!mounted) return;
      _cachedDelays.addAll(_recentSubscriptionDelays);
      final local = _after.where((node) => node.source.type != ProfileType.url);
      final remote =
          _after.where((node) => node.source.type == ProfileType.url).toList()
            ..sort(
              (a, b) => (_recentSubscriptionDelays[a.id] ?? 100000).compareTo(
                _recentSubscriptionDelays[b.id] ?? 100000,
              ),
            );
      final candidates = [
        ...local.take(_target),
        ...remote.take(_target),
        ...local.skip(_target).take(_target * 2),
        ...remote.skip(_target).take(_target * 2),
      ].take(_target * 3).toList();
      _update(() {
        _loaded = true;
        _defaultRemaining = candidates
            .where((node) => node.source.type != ProfileType.url)
            .length;
        _subscriptionRemaining = candidates.length - _defaultRemaining;
        _defaultTotal = _defaultRemaining;
        _subscriptionTotal = _subscriptionRemaining;
      });
      if (!_cancelled) {
        await action.probeConfigNodes(
          candidates,
          stopAfterSuccesses: _target,
          stillCurrent: () => mounted && !_cancelled,
          onResult: (node, result) {
            _update(() {
              _delays[node.id] = result.value;
              if (node.source.type != ProfileType.url) {
                _defaultRemaining--;
              } else {
                _subscriptionRemaining--;
              }
            });
          },
        );
      }
    } catch (error) {
      _errors.add(userFacingErrorMessage(error, l10n));
    } finally {
      await _cancelConfirmation?.future;
      if (_networkEpoch != action.configNetworkEpoch) {
        await _discard(_stages.toList());
        _stages.clear();
        _cancelled = true;
        _after = _before;
        _cachedDelays.clear();
        _delays.clear();
        _recentSubscriptionDelays.clear();
        _errors.add(l10n.networkCancelledError);
      }
      _update(() => _finished = true);
      if (mounted) {
        action.queueSubscriptionProbes();
        await _review();
      }
    }
  }

  Future<void> _review() async {
    if (_reviewing || !mounted) return;
    setState(() => _reviewing = true);
    try {
      await dialogs.showCommonDialog<void>(
        context: context,
        dismissible: false,
        child: StatefulBuilder(
          builder: (context, update) {
            _dialogContext = context;
            _dialogUpdate = update;
            return _buildReview(context);
          },
        ),
      );
    } finally {
      _dialogUpdate = null;
      _dialogContext = null;
      await _discard(_stages.toList());
      _stages.clear();
      _update(() {
        _running = false;
        _reviewing = false;
      });
    }
  }

  Future<void> _apply() async {
    if (_applying) return;
    if (_networkEpoch != _action.configNetworkEpoch) {
      await _discard(_stages.toList());
      if (!mounted) return;
      _update(() {
        _stages.clear();
        _choices.clear();
        _cancelled = true;
        _after = _before;
        _recentSubscriptionDelays.clear();
        _delays.clear();
        _cachedDelays.clear();
        _errors.add(context.appLocalizations.networkCancelledError);
      });
      return;
    }
    _update(() => _applying = true);
    final oldIds = _before.map((node) => node.id).toSet();
    final proposedIds = _after.map((node) => node.id).toSet();
    final chosen = ref.read(configSelectionProvider).node;
    final inclusions = {
      for (final entry in _choices.entries)
        entry.key: entry.value.includes(
          originallyIncluded: oldIds.contains(entry.key),
        ),
      if (oldIds.contains(chosen) &&
          !proposedIds.contains(chosen) &&
          !_choices.containsKey(chosen))
        chosen: false,
    };
    final retained = [
      for (final node in _before)
        if (!proposedIds.contains(node.id) && inclusions[node.id] == true) node,
    ];
    final saved = await globalState.safeRun<bool>(() async {
      await _action.applyStagedConfigSources(
        _stages,
        inclusions: inclusions,
        retained: retained,
      );
      return true;
    });
    if (!mounted || saved == true) {
      await _discard(_stages);
    }
    if (!mounted) return;
    if (saved == true) {
      _stages.clear();
      final dialogContext = _dialogContext;
      if (dialogContext != null) Navigator.of(dialogContext).pop();
    } else {
      _update(() => _applying = false);
    }
  }

  Future<void> _requestCancel() async {
    if (_cancelConfirmation != null) return;
    final pending = Completer<void>();
    _cancelConfirmation = pending;
    try {
      final confirmed = await dialogs.showMessage(
        context: context,
        message: TextSpan(
          text: context.appLocalizations.configRefreshCancelConfirm,
        ),
        confirmText: context.appLocalizations.confirm,
      );
      if (confirmed == true && mounted) setState(() => _cancelled = true);
    } finally {
      _cancelConfirmation = null;
      pending.complete();
    }
  }

  Widget _buildReview(BuildContext context) {
    final l10n = context.appLocalizations;
    final oldIds = _finished
        ? _before.map((node) => node.id).toSet()
        : <String>{};
    final newIds = _finished
        ? _after.map((node) => node.id).toSet()
        : <String>{};
    final recentIds =
        (_recentSubscriptionDelays.entries.toList()
              ..sort((a, b) => a.value.compareTo(b.value)))
            .where((entry) => (_delays[entry.key] ?? entry.value) > 0)
            .take(_target)
            .map((entry) => entry.key)
            .toSet();
    final additions = [
      if (_finished)
        for (final node in [
          ..._after.where((node) => recentIds.contains(node.id)),
          ..._after.where((node) => !recentIds.contains(node.id)),
        ])
          if (!oldIds.contains(node.id) &&
              (node.source.type == ProfileType.url ||
                  !_excluded.contains(node.id)) &&
              (node.source.type != ProfileType.url ||
                  (_delays[node.id] ?? 0) > 0 ||
                  recentIds.contains(node.id)))
            (
              node,
              node.source.type == ProfileType.url
                  ? _RefreshChoice.unchanged
                  : _RefreshChoice.added,
            ),
    ];
    final removals = [
      if (_finished)
        for (final node in _before)
          if (!newIds.contains(node.id)) (node, _RefreshChoice.removed),
    ];
    final rows = [...additions, ...removals];
    final selected = {...oldIds};
    for (final (node, suggested) in rows) {
      if ((_choices[node.id] ?? suggested).includes(
        originallyIncluded: oldIds.contains(node.id),
      )) {
        selected.add(node.id);
      } else {
        selected.remove(node.id);
      }
    }
    final added = selected.difference(oldIds).length;
    final removed = oldIds.difference(selected).length;
    final rowCount = math.max(additions.length, removals.length);
    final canSave = _finished && (_stages.isNotEmpty || _choices.isNotEmpty);
    final succeeded = _finished && !_cancelled && _errors.isEmpty;
    Widget buildRow((ConfigNode, _RefreshChoice) row) {
      final (node, suggested) = row;
      final choice = _choices[node.id] ?? suggested;
      final status = switch (choice) {
        _RefreshChoice.added => l10n.configRefreshAdded,
        _RefreshChoice.removed => l10n.configRefreshRemoved,
        _RefreshChoice.unchanged =>
          oldIds.contains(node.id) ? l10n.restore : l10n.add,
      };
      final delay = _delays[node.id] ?? _cachedDelays[node.id];
      return DecorationListItem(
        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
        onPressed: _applying
            ? null
            : () => _update(() {
                final change = oldIds.contains(node.id)
                    ? _RefreshChoice.removed
                    : _RefreshChoice.added;
                _choices[node.id] = choice == change
                    ? _RefreshChoice.unchanged
                    : change;
              }),
        title: Text(node.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          [
            status,
            if (delay != null)
              delay > 0 ? '$delay ms' : delayFailureText(delay, l10n)
            else if (newIds.contains(node.id))
              l10n.configRefreshPending,
          ].join(' · '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: switch (choice) {
              _RefreshChoice.added => context.colorScheme.success,
              _RefreshChoice.removed => context.colorScheme.error,
              _RefreshChoice.unchanged => null,
            },
          ),
        ),
      );
    }

    final availableHeight = MediaQuery.sizeOf(context).height * .4;
    final errorHeight = math.min(
      _errors.length * 64.0,
      rowCount == 0 ? availableHeight : availableHeight * .25,
    );
    final listHeight = math.min(rowCount * 72.0, availableHeight - errorHeight);
    Widget buildList(List<(ConfigNode, _RefreshChoice)> entries) =>
        ListView.builder(
          primary: false,
          padding: EdgeInsets.zero,
          itemCount: entries.length,
          itemBuilder: (_, index) => buildRow(entries[index]),
        );
    return AlertDialog(
      title: _finished
          ? (_cancelled
                ? l10n.configRefreshCancelled
                : _errors.isNotEmpty
                ? l10n.serviceFailed
                : l10n.configRefreshComplete)
          : l10n.configRefresh,
      actions: [
        TextButton(
          onPressed: _applying
              ? null
              : _finished
              ? () => Navigator.of(context).pop()
              : (_cancelled ? null : _requestCancel),
          child: Text(
            canSave
                ? l10n.cancel
                : _finished
                ? l10n.close
                : l10n.cancel,
          ),
        ),
        if (canSave)
          TextButton(
            onPressed: _applying ? null : _apply,
            child: Text(l10n.save),
          ),
      ],
      child: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_finished) ...[
              if (succeeded)
                GlyphIcon(
                  AppGlyphs.checkCircle,
                  color: context.colorScheme.success,
                ),
              if (rows.isNotEmpty) ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${l10n.configRefreshAdded}: $added',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.colorScheme.success),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${l10n.configRefreshRemoved}: $removed',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.colorScheme.error),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
            ],
            if (_finished && rows.isNotEmpty)
              SizedBox(
                height: listHeight,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: buildList(additions)),
                    const SizedBox(width: 8),
                    Expanded(child: buildList(removals)),
                  ],
                ),
              ),
            if (_finished && _errors.isNotEmpty)
              SizedBox(
                height: errorHeight,
                child: ListView.builder(
                  primary: false,
                  padding: EdgeInsets.zero,
                  itemCount: _errors.length,
                  itemBuilder: (_, index) =>
                      DecorationListItem(title: Text(_errors[index])),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final success = _finished && !_cancelled && _errors.isEmpty;
    final showDefault = _defaultRemaining > 0;
    final showSubscription = _subscriptionRemaining > 0;
    final split = showDefault && showSubscription;
    return AnimatedSize(
      duration: context.motionDuration(commonDuration),
      child: IconButton(
        style: split && _running && !_cancelled && !_reviewing && !_finished
            ? const ButtonStyle(
                fixedSize: Size(68, 40),
                shape: _SplitRefreshShape(),
              )
            : null,
        tooltip: _finished && _running
            ? context.appLocalizations.configRefreshComplete
            : context.appLocalizations.configRefresh,
        onPressed: _reviewing
            ? null
            : _running
            ? (_cancelled ? null : (_finished ? _review : _requestCancel))
            : _run,
        icon: AnimatedSwitcher(
          duration: _cancelled
              ? Duration.zero
              : context.motionDuration(commonDuration),
          transitionBuilder: (child, animation) => ScaleTransition(
            scale: animation,
            child: FadeTransition(opacity: animation, child: child),
          ),
          child: !_running || _reviewing
              ? const GlyphIcon(AppGlyphs.bolt, key: ValueKey('idle'))
              : _cancelled
              ? const ActivityIndicator(key: ValueKey('cancelling'), size: 22)
              : success
              ? GlyphIcon(
                  AppGlyphs.checkCircle,
                  key: const ValueKey('complete'),
                  color: context.colorScheme.success,
                )
              : _finished
              ? GlyphIcon(
                  AppGlyphs.status,
                  key: const ValueKey('review'),
                  color: context.colorScheme.onSurfaceVariant,
                )
              : !_loaded || (!showDefault && !showSubscription)
              ? const ActivityIndicator(key: ValueKey('loading'), size: 22)
              : Row(
                  key: const ValueKey('progress'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (showDefault)
                      _RefreshCounter(
                        remaining: _defaultRemaining,
                        total: _defaultTotal,
                        color: context.colorScheme.primary,
                      ),
                    if (split) const SizedBox(width: 4),
                    if (showSubscription)
                      _RefreshCounter(
                        remaining: _subscriptionRemaining,
                        total: _subscriptionTotal,
                        color: context.colorScheme.success,
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _SplitRefreshShape extends OutlinedBorder {
  const _SplitRefreshShape({super.side});

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.all(side.width);

  @override
  OutlinedBorder copyWith({BorderSide? side}) =>
      _SplitRefreshShape(side: side ?? this.side);

  @override
  ShapeBorder scale(double t) => _SplitRefreshShape(side: side.scale(t));

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) {
    final size = math.min(rect.width, rect.height);
    final lobe = AppShape.all(size / 2);
    final middle = rect.center.dy;
    return Path.combine(
      PathOperation.union,
      lobe.getOuterPath(
        Rect.fromCenter(
          center: Offset(rect.left + size / 2, middle),
          width: size,
          height: size,
        ),
      ),
      lobe.getOuterPath(
        Rect.fromCenter(
          center: Offset(rect.right - size / 2, middle),
          width: size,
          height: size,
        ),
      ),
    );
  }

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      getOuterPath(rect.deflate(side.width), textDirection: textDirection);

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none) return;
    canvas.drawPath(
      getOuterPath(rect, textDirection: textDirection),
      side.toPaint(),
    );
  }
}

class _RefreshCounter extends StatelessWidget {
  const _RefreshCounter({
    required this.remaining,
    required this.total,
    required this.color,
  });

  final int remaining;
  final int total;
  final Color color;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(end: total == 0 ? 1 : (total - remaining) / total),
    duration: context.motionDuration(commonDuration),
    builder: (context, progress, child) => SizedBox.square(
      dimension: 24,
      child: CustomPaint(
        painter: _RefreshRingPainter(
          progress: progress,
          color: color,
          background: context.raisedSurfaceLevel.colorOf(context.colorScheme),
        ),
        child: Center(child: child),
      ),
    ),
    child: Padding(
      padding: const EdgeInsets.all(4),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text('$remaining', style: AppTextStyle.caption2.of(context)),
      ),
    ),
  );
}

class _RefreshRingPainter extends CustomPainter {
  const _RefreshRingPainter({
    required this.progress,
    required this.color,
    required this.background,
  });

  final double progress;
  final Color color;
  final Color background;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(1.5);
    canvas.drawCircle(
      size.center(Offset.zero),
      size.shortestSide / 2,
      Paint()..color = background,
    );
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..color = color.withValues(alpha: .2);
    canvas.drawOval(rect, paint);
    if (progress > 0) {
      canvas.drawArc(
        rect,
        -math.pi / 2,
        math.pi * 2 * progress.clamp(0, 1),
        false,
        paint..color = color,
      );
    }
  }

  @override
  bool shouldRepaint(_RefreshRingPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.color != color ||
      oldDelegate.background != background;
}
