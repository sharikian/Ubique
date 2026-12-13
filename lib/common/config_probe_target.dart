import 'package:shared_preferences/shared_preferences.dart';

const configProbeTargetOptions = [4, 8, 12, 16, 24];
const defaultConfigProbeTarget = 8;
const _key = 'configProbeTarget';

Future<int> readConfigProbeTarget() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    final value = preferences.getInt(_key);
    return configProbeTargetOptions.contains(value)
        ? value!
        : defaultConfigProbeTarget;
  } catch (_) {
    return defaultConfigProbeTarget;
  }
}

Future<void> writeConfigProbeTarget(int value) async {
  if (!configProbeTargetOptions.contains(value)) {
    throw ArgumentError.value(value, 'value');
  }
  final preferences = await SharedPreferences.getInstance();
  await preferences.setInt(_key, value);
}
