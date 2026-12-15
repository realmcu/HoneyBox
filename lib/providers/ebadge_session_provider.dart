import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/ebadge_session.dart';

/// 一台 Xpy 徽章的协议会话，按设备分族、**跨页面常驻**。
///
/// 与 `remoteControlSessionProvider` 那种 autoDispose 的做法不同：调试台有 6 个
/// 功能页，页面之间来回切是常态，而
///
/// - 日志、登录态、电量/存储快照都挂在会话上，autoDispose 会让每次切页都重连一遍；
/// - 设备只给 3 秒认证窗口，重连＝每次都要重新抢窗口；
///
/// 因此这里用普通 family（不 autoDispose）：会话在**本进程内常驻**，换设备会
/// family 出另一个实例（旧实例的日志原样保留，方便回来对照），随 ProviderScope
/// 一起回收。一台设备一份，量级可以忽略。
final eBadgeSessionProvider =
    Provider.family<EBadgeSession, EBadgeSessionArgs>((ref, args) {
  final session = EBadgeSession(
    deviceId: args.deviceId,
    deviceName: args.deviceName,
  );
  ref.onDispose(session.dispose);
  return session;
});

/// 族参数。必须实现 `==`/`hashCode`，否则每次 build 传新对象都会重建会话。
class EBadgeSessionArgs {
  const EBadgeSessionArgs({required this.deviceId, required this.deviceName});

  final String deviceId;
  final String deviceName;

  @override
  bool operator ==(Object other) =>
      other is EBadgeSessionArgs &&
      other.deviceId == deviceId &&
      other.deviceName == deviceName;

  @override
  int get hashCode => Object.hash(deviceId, deviceName);
}
