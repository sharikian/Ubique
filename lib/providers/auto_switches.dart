import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/state.dart';

import 'action.dart';
import 'app.dart';
import 'config.dart';
import 'config_pool.dart';
import 'route_state.dart';
import 'state.dart';

final autoConfigPoolProvider = Provider<bool>((ref) {
  final (poolId, manual) = ref.watch(
    configSelectionProvider.select(
      (selection) => (selection.poolId, selection.manual),
    ),
  );
  return poolId != null &&
      !manual &&
      ref.watch(currentProfileIdProvider) == poolId;
});

final autoSwitchPausedProvider = NotifierProvider<AutoSwitchPaused, bool>(
  AutoSwitchPaused.new,
);

class AutoSwitchPaused extends Notifier<bool> {
  @override
  bool build() {
    ref.listen(isStartProvider, (_, running) {
      if (!running) state = false;
    });
    ref.listen(autoConfigPoolProvider, (_, automatic) {
      if (!automatic) state = false;
    });
    return false;
  }

  void toggle() {
    if (ref.read(autoSwitchTargetProvider) == null ||
        ref.read(autoSwitchRequestProvider).busy)
      return;
    state = !state;
  }
}

typedef AutoSwitchTarget = ({String node, int catalog, String members});

final autoSwitchTargetProvider = Provider<AutoSwitchTarget?>((ref) {
  if (!ref.watch(autoConfigPoolProvider) ||
      !ref.watch(isStartProvider) ||
      ref.watch(coreStatusProvider) != CoreStatus.connected ||
      ref.watch(suspendProvider) ||
      ref.watch(configConnectingProvider))
    return null;
  final groups = ref.watch(groupsProvider);
  final group = groups.getGroup(configPoolAutoGroup);
  final node = group?.realNow;
  if (groups.getGroup(configPoolGroup)?.realNow != configPoolAutoGroup ||
      node == null ||
      node.isEmpty ||
      node == 'REJECT')
    return null;
  return (
    node: node,
    catalog: ref.watch(configCatalogRevisionProvider),
    members: group!.all.map((proxy) => proxy.name).join('\u0000'),
  );
});

final autoSwitchRequestProvider =
    NotifierProvider<
      AutoSwitchRequest,
      ({bool busy, AutoSwitchTarget? unavailable})
    >(AutoSwitchRequest.new);

final canRequestAutoSwitchProvider = Provider<bool>((ref) {
  final target = ref.watch(autoSwitchTargetProvider);
  return !ref.watch(autoSwitchPausedProvider) &&
      target != null &&
      target != ref.watch(autoSwitchRequestProvider).unavailable;
});

class AutoSwitchRequest
    extends Notifier<({bool busy, AutoSwitchTarget? unavailable})> {
  int _generation = 0;

  @override
  ({bool busy, AutoSwitchTarget? unavailable}) build() {
    ref.listen(isStartProvider, (_, running) {
      if (!running) _reset();
    });
    ref.listen(autoConfigPoolProvider, (_, automatic) {
      if (!automatic) _reset();
    });
    return (busy: false, unavailable: null);
  }

  void _reset() {
    _generation++;
    state = (busy: false, unavailable: null);
  }

  Future<void> request() async {
    final target = ref.read(autoSwitchTargetProvider);
    if (ref.read(autoSwitchPausedProvider) ||
        target == null ||
        state.busy ||
        target == state.unavailable)
      return;
    final generation = ++_generation;
    state = (busy: true, unavailable: null);
    bool current() =>
        ref.mounted &&
        generation == _generation &&
        !ref.read(autoSwitchPausedProvider) &&
        ref.read(autoSwitchTargetProvider) == target;
    bool? recovered;
    try {
      recovered = await globalState.safeRun<bool?>(
        () => ref
            .read(profilesActionProvider.notifier)
            .recoverConfigAuto(
              failingNode: target.node,
              requested: true,
              stillCurrent: current,
            ),
      );
    } finally {
      if (ref.mounted && generation == _generation) {
        state = (
          busy: false,
          unavailable: recovered == false && current() ? target : null,
        );
      }
    }
  }
}

final autoSwitchesProvider = NotifierProvider<AutoSwitches, int>(
  AutoSwitches.new,
);

class AutoSwitches extends Notifier<int> {
  String? _node;
  bool _tracking = false;

  @override
  int build() {
    ref.listen(isStartProvider, (_, running) {
      if (!running) state = 0;
      _updateTracking();
    });
    ref.listen(autoConfigPoolProvider, (_, _) => _updateTracking());
    ref.listen(groupsProvider, (_, groups) => _observe(groups));
    ref.listen(routeTrackerProvider.select((route) => route.routeVersion), (
      _,
      _,
    ) {
      if (_tracking) _refreshGroups();
    });
    scheduleMicrotask(() {
      if (ref.mounted) _updateTracking();
    });
    return 0;
  }

  void _updateTracking() {
    final tracking =
        ref.read(isStartProvider) && ref.read(autoConfigPoolProvider);
    if (tracking == _tracking) return;
    _tracking = tracking;
    _node = null;
    if (tracking) {
      ref.read(routeTrackerProvider.notifier).attach(whileHidden: true);
      _refreshGroups();
    } else {
      ref.read(routeTrackerProvider.notifier).detach(whileHidden: true);
    }
  }

  void _refreshGroups() =>
      ref.read(proxiesActionProvider.notifier).updateGroupsDebounce();

  void _observe(List<Group> groups) {
    if (!_tracking ||
        groups.getGroup(configPoolGroup)?.realNow != configPoolAutoGroup)
      return;
    final next = groups.getGroup(configPoolAutoGroup)?.realNow;
    if (next == 'REJECT') {
      unawaited(
        globalState.safeRun(
          ref.read(profilesActionProvider.notifier).recoverConfigAuto,
          silence: true,
        ),
      );
      return;
    }
    if (next == null || next.isEmpty || next == _node) return;
    if (_node != null) state++;
    _node = next;
  }
}
