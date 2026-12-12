import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';

Future<void> showConfigRefresh(BuildContext context) async {
  await dialogs.showCommonDialog<void>(
    context: context,
    dismissible: false,
    child: const _ConfigRefreshDialog(),
  );
}

class _ConfigRefreshDialog extends ConsumerStatefulWidget {
  const _ConfigRefreshDialog();

  @override
  ConsumerState<_ConfigRefreshDialog> createState() =>
      _ConfigRefreshDialogState();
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

class _ConfigRefreshDialogState extends ConsumerState<_ConfigRefreshDialog> {
  bool _cancelled = false;
  bool _finished = false;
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
  bool _hasSubscriptions = false;
  final _cachedDelays = <String, int?>{};
  final _delays = <String, int?>{};
  final _errors = <String>[];
  List<ConfigNode> _before = [];
  List<ConfigNode> _after = [];

  @override
  void initState() {
    super.initState();
    unawaited(Future.microtask(_run));
  }

  @override
  void dispose() {
    _cancelled = true;
    if (!_applying) {
      unawaited(_discard(_stages.toList()));
    }
    super.dispose();
  }

  void _update(VoidCallback update) {
    if (mounted) setState(update);
  }

  Future<void> _discard(List<StagedConfigSource> stages) async {
    await globalState.safeRun(
      () => _action.discardStagedConfigSources(stages),
      silence: true,
    );
  }

  Future<void> _run() async {
    if (!mounted) return;
    final action = _action;
    final l10n = context.appLocalizations;
    try {
      final before = await action.readConfigPool();
      if (!mounted) return;
      _before = before.nodes;
      _after = before.nodes;
      _excluded = ref.read(configSelectionProvider).excludedNodes;
      final url = configProbeUrlOf(ref.read(realTestUrlProvider()));
      _cachedDelays.addAll(
        ref.read(delayDataSourceProvider)[url] ?? const <String, int>{},
      );
      final sourceIds = {
        ...ref.read(configSelectionProvider).sources,
        for (final node in before.nodes) node.source.id,
      };
      final sources = ref
          .read(profilesProvider)
          .where(
            (profile) =>
                profile.type == ProfileType.url &&
                sourceIds.contains(profile.id),
          )
          .toList();
      _update(() {
        _loaded = true;
        _hasSubscriptions = sources.isNotEmpty;
        _defaultRemaining = _before
            .where((node) => node.source.type != ProfileType.url)
            .length;
        _subscriptionRemaining = _before.length - _defaultRemaining;
        _defaultTotal = _defaultRemaining;
        _subscriptionTotal = _subscriptionRemaining;
      });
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
        replacements: {
          for (final stage in _stages) stage.original.id: stage.staged,
        },
      )).nodes;
      if (!mounted) return;
      _update(() {
        _defaultRemaining = _after
            .where((node) => node.source.type != ProfileType.url)
            .length;
        _subscriptionRemaining = _after.length - _defaultRemaining;
        _defaultTotal = _defaultRemaining;
        _subscriptionTotal = _subscriptionRemaining;
        _hasSubscriptions = _hasSubscriptions || _subscriptionTotal > 0;
      });
      if (!_cancelled) {
        await action.probeConfigNodes(
          _after,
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
      _update(() => _finished = true);
    }
  }

  Future<void> _apply() async {
    setState(() => _applying = true);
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
      Navigator.of(context).pop();
    } else {
      setState(() => _applying = false);
    }
  }

  Future<void> _requestCancel() async {
    final confirmed = await dialogs.showMessage(
      context: context,
      message: TextSpan(
        text: context.appLocalizations.configRefreshCancelConfirm,
      ),
      confirmText: context.appLocalizations.confirm,
    );
    if (confirmed == true && mounted) setState(() => _cancelled = true);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final oldIds = _finished
        ? _before.map((node) => node.id).toSet()
        : <String>{};
    final newIds = _finished
        ? _after.map((node) => node.id).toSet()
        : <String>{};
    final rows = [
      if (_finished) ...[
        for (final node in _after)
          (
            node,
            oldIds.contains(node.id) || _excluded.contains(node.id)
                ? _RefreshChoice.unchanged
                : _RefreshChoice.added,
          ),
        for (final node in _before)
          if (!newIds.contains(node.id)) (node, _RefreshChoice.removed),
      ],
    ];
    final selected = {
      for (final (node, choice) in rows)
        if ((_choices[node.id] ?? choice).includes(
          originallyIncluded: oldIds.contains(node.id),
        ))
          node.id,
    };
    final added = selected.difference(oldIds).length;
    final removed = oldIds.difference(selected).length;
    final canSave = _finished && (_stages.isNotEmpty || _choices.isNotEmpty);
    final succeeded =
        _finished &&
        !_cancelled &&
        _errors.isEmpty &&
        _defaultRemaining + _subscriptionRemaining == 0;
    return AlertDialog(
      title: _finished
          ? (_cancelled
                ? l10n.configRefreshCancelled
                : _errors.isNotEmpty ||
                      _defaultRemaining + _subscriptionRemaining > 0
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
            if (!_finished) ...[
              if (!_loaded)
                const ActivityIndicator(size: 24)
              else
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _RefreshCounter(
                      remaining: _defaultRemaining,
                      total: _defaultTotal,
                      color: context.colorScheme.primary,
                    ),
                    if (_hasSubscriptions) ...[
                      const SizedBox(width: 24),
                      _RefreshCounter(
                        remaining: _subscriptionRemaining,
                        total: _subscriptionTotal,
                        color: context.colorScheme.success,
                      ),
                    ],
                  ],
                ),
              const SizedBox(height: 8),
              Text(
                l10n.configRefreshProgress(
                  _defaultRemaining,
                  _subscriptionRemaining,
                ),
              ),
            ],
            if (_finished) ...[
              if (succeeded)
                GlyphIcon(
                  AppGlyphs.checkCircle,
                  color: context.colorScheme.success,
                ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    '${l10n.configRefreshAdded}: $added',
                    style: TextStyle(color: context.colorScheme.success),
                  ),
                  const SizedBox(width: 16),
                  Text(
                    '${l10n.configRefreshRemoved}: $removed',
                    style: TextStyle(color: context.colorScheme.error),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            if (_finished && (rows.isNotEmpty || _errors.isNotEmpty))
              SizedBox(
                height: math.min(
                  MediaQuery.sizeOf(context).height * .4,
                  (rows.length + _errors.length) * 56.0,
                ),
                child: ListView.builder(
                  itemCount: rows.length + _errors.length,
                  itemBuilder: (context, index) {
                    if (index >= rows.length) {
                      return DecorationListItem(
                        title: Text(_errors[index - rows.length]),
                      );
                    }
                    final (node, suggested) = rows[index];
                    final choice = _choices[node.id] ?? suggested;
                    final status = switch (choice) {
                      _RefreshChoice.added => l10n.configRefreshAdded,
                      _RefreshChoice.removed => l10n.configRefreshRemoved,
                      _RefreshChoice.unchanged => l10n.configRefreshUnchanged,
                    };
                    final delay = _delays[node.id] ?? _cachedDelays[node.id];
                    return DecorationListItem(
                      onPressed: _applying
                          ? null
                          : () => setState(() {
                              final choices = _RefreshChoice.values;
                              _choices[node.id] =
                                  choices[(choice.index + 1) % choices.length];
                            }),
                      title: Text(
                        node.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          status,
                          if (delay != null)
                            delay > 0
                                ? '$delay ms'
                                : delayFailureText(delay, l10n)
                          else if (newIds.contains(node.id))
                            l10n.configRefreshPending,
                        ].join(' · '),
                        style: TextStyle(
                          color: switch (choice) {
                            _RefreshChoice.added => context.colorScheme.success,
                            _RefreshChoice.removed => context.colorScheme.error,
                            _RefreshChoice.unchanged => null,
                          },
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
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
      dimension: 64,
      child: CustomPaint(
        painter: _RefreshRingPainter(progress: progress, color: color),
        child: Center(child: child),
      ),
    ),
    child: Text('$remaining', style: AppTextStyle.headline.of(context)),
  );
}

class _RefreshRingPainter extends CustomPainter {
  const _RefreshRingPainter({required this.progress, required this.color});

  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(3);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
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
      oldDelegate.progress != progress || oldDelegate.color != color;
}
