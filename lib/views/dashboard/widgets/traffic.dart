import 'dart:math' as math;

import 'package:ubique/common/common.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/views/dashboard/layout.dart';
import 'package:ubique/views/dashboard/style.dart';
import 'package:ubique/views/dashboard/traffic_history.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';

import 'card.dart';

const _minSpeedScale = 8 * 1024.0;

const _chartBleed = 3.0;

enum TrafficDirection {
  upload,
  download;

  num of(Traffic traffic) => this == upload ? traffic.up : traffic.down;

  Glyph get glyph => this == upload ? AppGlyphs.arrowUp : AppGlyphs.arrowDown;

  Color colorOf(BuildContext context) => this == upload
      ? DashboardColors.of(context).series2
      : context.colorScheme.primary;

  Color glyphColorOf(BuildContext context) => this == upload
      ? context.colorScheme.onSurfaceVariant
      : context.colorScheme.primary;

  String labelOf(BuildContext context) => this == upload
      ? context.appLocalizations.upload
      : context.appLocalizations.download;
}

String _speedUnit(TrafficShow show) => '${show.unit}/s';

class _Figure extends StatelessWidget {
  const _Figure({
    required this.show,
    required this.unit,
    required this.style,
    required this.unitStyle,
  });

  final TrafficShow show;
  final String unit;
  final AppTextStyle style;
  final AppTextStyle unitStyle;

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: show.value,
            style: DashboardText.figure(context, style),
          ),
          TextSpan(
            text: ' $unit',
            style: DashboardText.unit(context, unitStyle),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.clip,
    );
  }
}

/// The zero line is the chart's bottom: a card lets the chart bleed past its
/// edge so idle traffic, or none sampled yet, leaves no line.
class _SpeedChart extends StatelessWidget {
  const _SpeedChart({required this.direction, required this.traffics});

  final TrafficDirection direction;
  final FixedList<Traffic> traffics;

  @override
  Widget build(BuildContext context) {
    return LineChart(
      values: [
        for (final traffic in traffics.list) direction.of(traffic).toDouble(),
      ],
      revision: traffics.revision,
      capacity: traffics.maxLength,
      minScale: _minSpeedScale,
      baselineRatio: 1,
      color: direction.colorOf(context),
    );
  }
}

/// The upload or the download on its own desktop card.
class SpeedCard extends ConsumerWidget {
  const SpeedCard({super.key, required this.direction});

  final TrafficDirection direction;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final density = DashboardDensityScope.of(context);
    final compact = density.isCompact;
    final scale = DashboardDensityScope.scaleOf(context);
    final padding = dashboardCardPadding(density);
    final appLocalizations = context.appLocalizations;
    final traffics = ref.watch(trafficsProvider);
    final total = ref.watch(
      totalTrafficProvider.select((state) => direction.of(state)),
    );
    final current = direction.of(traffics.list.safeLast(const Traffic()));
    final peak = traffics.list.fold<num>(
      0,
      (peak, traffic) => math.max(peak, direction.of(traffic)),
    );
    final speed = current.traffic;
    return PopupAnchor(
      targetBuilder: (open) => DashboardCard(
        onTap: open,
        padding: EdgeInsets.zero,
        semanticLabel: direction.labelOf(context),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Positioned(
              left: -_chartBleed,
              right: -_chartBleed,
              bottom: -_chartBleed,
              height: compact ? 62 : 88,
              child: RepaintBoundary(
                child: _SpeedChart(direction: direction, traffics: traffics),
              ),
            ),
            Padding(
              padding: padding,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    height: 24 * scale,
                    child: Row(
                      spacing: 8,
                      children: [
                        GlyphIcon(
                          direction.glyph,
                          size: 18,
                          color: direction.glyphColorOf(context),
                        ),
                        Text(
                          direction.labelOf(context),
                          maxLines: 1,
                          style: DashboardText.cardTitle(context),
                        ),
                        Expanded(
                          child: Text(
                            appLocalizations.trafficPeak(
                              '${dashboardTraffic(peak)}/s',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.end,
                            style: DashboardText.label(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(height: compact ? 6 : 10),
                  _Figure(
                    show: speed,
                    unit: _speedUnit(speed),
                    style: compact
                        ? AppTextStyle.largeTitle
                        : AppTextStyle.display,
                    unitStyle: AppTextStyle.subheadline,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    appLocalizations.trafficTotal(dashboardTraffic(total)),
                    maxLines: 1,
                    style: DashboardText.label(context),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      popupBuilder: (_) => const _TrafficReport(popup: true),
    );
  }
}

/// The phone's single card: both directions side by side.
class NetworkSpeedCard extends ConsumerWidget {
  const NetworkSpeedCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final traffics = ref.watch(trafficsProvider);
    final total = ref.watch(totalTrafficProvider);
    final latest = traffics.list.safeLast(const Traffic());
    Widget card(VoidCallback open) => DashboardCard(
      semanticLabel: context.appLocalizations.networkSpeed,
      onTap: open,
      child: Column(
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.speed,
            title: context.appLocalizations.networkSpeed,
            chevron: true,
          ),
          const SizedBox(height: 12),
          Row(
            spacing: 10,
            children: [
              for (final direction in TrafficDirection.values)
                Expanded(
                  child: _SpeedTile(
                    direction: direction,
                    speed: direction.of(latest),
                    total: direction.of(total),
                    traffics: traffics,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
    if (system.isDesktop) {
      return PopupAnchor(
        targetBuilder: card,
        popupBuilder: (_) => const _TrafficReport(popup: true),
      );
    }
    return card(
      () => showNestedSheet<void>(
        context,
        builder: (_) => const _TrafficReport(),
      ),
    );
  }
}

/// Keeps one shape at every width, growing only when the text needs more. The
/// chart fills the tile under the title row, behind the figure and the total.
class _SpeedTile extends StatelessWidget {
  const _SpeedTile({
    required this.direction,
    required this.speed,
    required this.total,
    required this.traffics,
  });

  final TrafficDirection direction;
  final num speed;
  final num total;
  final FixedList<Traffic> traffics;

  static const _aspectRatio = 1.45;
  static const _padding = EdgeInsets.fromLTRB(16, 14, 16, 12);
  static const _titleGap = 4.0;
  static const _bleed = 2.0;

  @override
  Widget build(BuildContext context) {
    final color = direction.glyphColorOf(context);
    final show = speed.traffic;
    final scale = DashboardDensityScope.scaleOf(context);
    final chartTop =
        _padding.top + _titleGap + AppTextStyle.footnote.leading * scale;
    return LayoutBuilder(
      builder: (context, constraints) {
        return Container(
          constraints: BoxConstraints(
            minHeight: constraints.maxWidth / _aspectRatio,
          ),
          clipBehavior: Clip.antiAlias,
          decoration: ShapeDecoration(
            color: DashboardColors.of(context).tone,
            shape: AppShape.all(DashboardCorner.mobileBlock),
          ),
          child: Stack(
            children: [
              Positioned(
                left: -_bleed,
                right: -_bleed,
                top: chartTop,
                bottom: -_bleed,
                child: RepaintBoundary(
                  child: _SpeedChart(direction: direction, traffics: traffics),
                ),
              ),
              Padding(
                padding: _padding,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      spacing: 4,
                      children: [
                        GlyphIcon(direction.glyph, size: 16, color: color),
                        Flexible(
                          child: Text(
                            direction.labelOf(context),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyle.footnote
                                .of(context, emphasized: true)
                                .copyWith(
                                  color: context.colorScheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: _titleGap),
                    _Figure(
                      show: show,
                      unit: _speedUnit(show),
                      style: AppTextStyle.title1,
                      unitStyle: AppTextStyle.footnote,
                    ),
                    Text(
                      context.appLocalizations.trafficTotal(
                        dashboardTraffic(total),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DashboardText.label(context),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

enum _TrafficPeriod { today, week, all }

class _TrafficReport extends ConsumerStatefulWidget {
  const _TrafficReport({this.popup = false});

  final bool popup;

  @override
  ConsumerState<_TrafficReport> createState() => _TrafficReportState();
}

class _TrafficReportState extends ConsumerState<_TrafficReport> {
  var _period = _TrafficPeriod.all;
  var _showHistory = false;
  late final _nodes = ref
      .read(profilesActionProvider.notifier)
      .readConfigPool();

  Future<void> _reset() async {
    final confirmed = await dialogs.showMessage(
      title: context.appLocalizations.reset,
      message: TextSpan(
        text: context.appLocalizations.trafficHistoryResetConfirm,
      ),
    );
    if (confirmed == true && mounted) {
      await ref.read(trafficHistoryProvider).reset();
    }
  }

  void _toggleHistory() => setState(() {
    _showHistory = !_showHistory;
    if (!_showHistory) _period = _TrafficPeriod.all;
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final history = ref.watch(trafficHistoryProvider);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final since = switch (_period) {
      _TrafficPeriod.today => today,
      _TrafficPeriod.week => today.subtract(Duration(days: today.weekday - 1)),
      _TrafficPeriod.all => null,
    };
    final totals = history.totals(since: since);
    final sum = totals.values.fold<Traffic>(
      const Traffic(),
      (sum, item) => Traffic(up: sum.up + item.up, down: sum.down + item.down),
    );
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedSize(
          duration: context.motionDuration(commonDuration),
          curve: Easing.standard,
          alignment: AlignmentDirectional.topStart,
          child: !_showHistory
              ? const SizedBox.shrink()
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedControl<_TrafficPeriod>(
                      segments: [
                        (_TrafficPeriod.today, l10n.trafficToday),
                        (_TrafficPeriod.week, l10n.trafficWeek),
                        (_TrafficPeriod.all, l10n.trafficAllTime),
                      ],
                      value: _period,
                      onChanged: (value) => setState(() => _period = value),
                    ),
                    if (totals.isNotEmpty)
                      ListItem(
                        title: Text(l10n.totalTraffic),
                        subtitle: Text(
                          '↓ ${dashboardTraffic(sum.down)}  ·  ↑ ${dashboardTraffic(sum.up)}',
                        ),
                      ),
                  ],
                ),
        ),
        const SizedBox(height: 12),
        if (totals.isEmpty)
          ListItem(title: Text(l10n.trafficHistoryEmpty))
        else
          FutureBuilder(
            future: _nodes,
            builder: (context, snapshot) {
              final names = {
                for (final node in snapshot.data?.nodes ?? <ConfigNode>[])
                  node.id: node.name,
              };
              return Column(
                children: [
                  for (final entry in totals.entries)
                    ListItem(
                      title: Text(names[entry.key] ?? entry.key),
                      subtitle: Text(
                        '${l10n.download}: ${dashboardTraffic(entry.value.down)}  ·  ${l10n.upload}: ${dashboardTraffic(entry.value.up)}',
                      ),
                    ),
                ],
              );
            },
          ),
      ],
    );
    if (widget.popup) {
      return Container(
        width: 360,
        constraints: const BoxConstraints(maxHeight: 480),
        decoration: ShapeDecoration(
          color: context.colorScheme.surfaceContainerHigh,
          shape: AppShape.md,
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.trafficUsage,
                      style: AppTextStyle.headline.of(context),
                    ),
                  ),
                  TextButton(
                    onPressed: _toggleHistory,
                    child: Text(
                      _showHistory ? l10n.configs : l10n.trafficReport,
                    ),
                  ),
                  if (_showHistory && totals.isNotEmpty)
                    TextButton(onPressed: _reset, child: Text(l10n.reset)),
                ],
              ),
              Flexible(child: SingleChildScrollView(child: content)),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      title: l10n.trafficUsage,
      iconActions: [
        IconButtonData(
          glyph: _showHistory ? AppGlyphs.close : AppGlyphs.status,
          tooltip: _showHistory ? l10n.configs : l10n.trafficReport,
          onPressed: _toggleHistory,
        ),
        if (_showHistory && totals.isNotEmpty)
          IconButtonData(
            glyph: AppGlyphs.broom,
            tooltip: l10n.reset,
            onPressed: _reset,
          ),
      ],
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.contentTopPadding,
          bottom: 20 + context.bottomInset,
        ),
        children: [content],
      ),
    );
  }
}
