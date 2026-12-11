import 'package:ubique/common/common.dart';
import 'package:ubique/models/common.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/outbound_ip.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/views/dashboard/style.dart';
import 'package:ubique/views/profiles/config_pool_view.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';
import 'connections_table.dart';
import 'current_outbound.dart';

class MobileConnectionsCard extends ConsumerStatefulWidget {
  const MobileConnectionsCard({super.key});

  @override
  ConsumerState<MobileConnectionsCard> createState() =>
      _MobileConnectionsCardState();
}

class _MobileConnectionsCardState extends ConsumerState<MobileConnectionsCard>
    with
        WidgetsBindingObserver,
        ActivePollingMixin<MobileConnectionsCard>,
        RouteMotionHoldMixin<MobileConnectionsCard>,
        ConnectionsPolling<MobileConnectionsCard> {
  @override
  bool get pollsConnections => true;

  @override
  Widget build(BuildContext context) {
    final packages = {
      for (final package in ref.watch(packagesProvider))
        package.packageName: package.label,
    };
    final counts = <String, int>{};
    final outbounds = <String, String?>{};
    for (final connection in connections) {
      final process = connection.metadata.process;
      if (process.isNotEmpty) {
        counts.update(process, (count) => count + 1, ifAbsent: () => 1);
        final outbound = connection.chains.firstOrNull;
        outbounds.putIfAbsent(
          process,
          () =>
              outbound == null ||
                  outbound.isEmpty ||
                  isBuiltinOutbound(outbound)
              ? null
              : outbound,
        );
      }
    }
    final apps = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return DashboardCard(
      semanticLabel: context.appLocalizations.liveConnections,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.connections,
            title: context.appLocalizations.liveConnections,
          ),
          const SizedBox(height: 12),
          for (final app in apps.take(3))
            _AppRow(
              key: ValueKey(app.key),
              package: app.key,
              label: packages[app.key] ?? app.key,
              knownPackage: system.isAndroid && packages.containsKey(app.key),
              outbound: outbounds[app.key],
              count: app.value,
            ),
          if (apps.isEmpty)
            Text(
              dashboardCount(connectionCount.value),
              style: DashboardText.label(context),
            ),
        ],
      ),
    );
  }
}

class _AppRow extends ConsumerStatefulWidget {
  const _AppRow({
    super.key,
    required this.package,
    required this.label,
    required this.knownPackage,
    required this.outbound,
    required this.count,
  });

  final String package;
  final String label;
  final bool knownPackage;
  final String? outbound;
  final int count;

  @override
  ConsumerState<_AppRow> createState() => _AppRowState();
}

class _AppRowState extends ConsumerState<_AppRow> {
  late final OutboundIpProbe _probe;

  @override
  void initState() {
    super.initState();
    _probe = ref.read(outboundIpProbeProvider.notifier);
    if (widget.outbound case final outbound?) _probe.watch(outbound);
  }

  @override
  void didUpdateWidget(_AppRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.outbound != widget.outbound) {
      if (oldWidget.outbound case final outbound?) _probe.unwatch(outbound);
      if (widget.outbound case final outbound?) _probe.watch(outbound);
    }
  }

  @override
  void dispose() {
    if (widget.outbound case final outbound?) _probe.unwatch(outbound);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final outbound = widget.outbound;
    final info = outbound == null
        ? null
        : ref.watch(
            outboundIpProbeProvider.select((state) => state.valueOf(outbound)),
          );
    final choice = ref.watch(
      configSelectionProvider.select(
        (state) => state.appChoices[widget.package],
      ),
    );
    final usage = ref.watch(
      appSessionTrafficProvider.select((state) => state[widget.package]),
    );
    return ListItem(
      title: Text(widget.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (info != null) '${info.countryCode.countryFlagEmoji} ${info.ip}',
          if (usage != null)
            '↑ ${usage.up.traffic.show} · ↓ ${usage.down.traffic.show}',
        ].join('\n'),
        maxLines: 2,
      ),
      trailing: Text(
        widget.knownPackage
            ? (choice == null || choice.isEmpty
                  ? context.appLocalizations.auto
                  : context.appLocalizations.manual)
            : dashboardCount(widget.count),
      ),
      onTap: widget.knownPackage
          ? () => showAppConfigRoute(context, ref, widget.package, widget.label)
          : () => openDashboardFeed(context, DashboardFeed.connections),
    );
  }
}
