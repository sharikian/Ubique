import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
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
