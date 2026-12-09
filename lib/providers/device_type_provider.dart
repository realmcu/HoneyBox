import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/app_settings.dart';
import '../services/device_type_store.dart';

/// 当前进程里「每台设备是什么类型」的活状态。
///
/// 为什么还要这一层：类型存在盘上（`DeviceTypeBindingStore`），但**设置页和设备页
/// 都要能改、也都要立刻看到**。各自读盘的话，在设置页切完再返回设备页，设备页还
/// 停在 initState 读到的那份旧值 —— 卡片不变，看上去像设置没生效。
///
/// 键是 BLE deviceId（Android 上是 MAC），与 `DeviceTypeBindingStore` 同一个理由。
class DeviceTypesNotifier extends StateNotifier<Map<String, DeviceType>> {
  DeviceTypesNotifier(this._ref) : super(const <String, DeviceType>{});

  final Ref _ref;

  /// 正在从盘上读的设备，避免同一个 id 并发读两遍。
  final Set<String> _loading = {};

  /// 把 [deviceId] 的绑定读进状态；读过就不重复读。
  ///
  /// 读盘失败按默认类型处理（store 自己兜底），这里不额外处理 —— 类型是便利，
  /// 不该因为一次文件读失败把界面卡住。
  Future<void> ensureLoaded(String deviceId) async {
    if (deviceId.isEmpty) return;
    if (state.containsKey(deviceId) || _loading.contains(deviceId)) return;
    _loading.add(deviceId);
    try {
      // 这台设备单独选过就听它；没选过才用「设备设置」里的默认类型。
      final bound = await DeviceTypeBindingStore.boundTypeFor(deviceId);
      final type = bound ?? _ref.read(appSettingsProvider).deviceType;
      if (!mounted) return;
      // 读盘期间用户可能已经手动改过 —— 以状态里的为准。
      if (!state.containsKey(deviceId)) {
        state = {...state, deviceId: type};
      }
    } finally {
      _loading.remove(deviceId);
    }
  }

  /// 切类型：先改内存状态（界面立刻生效），再尽力落盘。
  Future<void> set(String deviceId, DeviceType type) async {
    if (deviceId.isEmpty) return;
    if (state[deviceId] == type) return;
    state = {...state, deviceId: type};
    await DeviceTypeBindingStore.bind(deviceId, type);
  }
}

final deviceTypesProvider =
    StateNotifierProvider<DeviceTypesNotifier, Map<String, DeviceType>>(
  (ref) => DeviceTypesNotifier(ref),
);
