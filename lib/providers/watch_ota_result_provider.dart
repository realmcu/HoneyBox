import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/ota/ota_session.dart';

/// Severity drives how the Watch home banner is drawn: a pending verification
/// is an expected end state (UI resource OTA never gets a version post-check),
/// so only real failures should turn the banner red.
enum WatchOtaSeverity { success, warning, failure, neutral }

/// Outcome of the last Watch OTA run, kept until the Watch home page shows it.
///
/// A SnackBar is not enough here: reconnecting after the upgrade remounts the
/// Watch home page, whose automatic bind posts its own SnackBar and would
/// replace the upgrade result before the tester can read it.
class WatchOtaResult {
  final OtaOutcome outcome;
  final String detail;
  final bool reconnected;
  final bool resourceOta;

  const WatchOtaResult({
    required this.outcome,
    required this.detail,
    required this.reconnected,
    this.resourceOta = false,
  });

  bool get success => outcome == OtaOutcome.verified;

  WatchOtaSeverity get severity => switch (outcome) {
        OtaOutcome.verified => WatchOtaSeverity.success,
        OtaOutcome.pendingVerification => WatchOtaSeverity.warning,
        OtaOutcome.failed ||
        OtaOutcome.recoveryRequired =>
          WatchOtaSeverity.failure,
        OtaOutcome.cancelled => WatchOtaSeverity.neutral,
      };

  String get message => watchOtaResultMessage(outcome, detail,
      reconnected: reconnected, resourceOta: resourceOta);
}

String watchOtaResultMessage(
  OtaOutcome outcome,
  String message, {
  required bool reconnected,
  bool resourceOta = false,
}) {
  final noun = resourceOta ? 'UI 资源' : '固件';
  final base = switch (outcome) {
    OtaOutcome.verified => 'Watch $noun升级成功',
    OtaOutcome.failed => 'Watch $noun升级失败：$message',
    OtaOutcome.cancelled => '已取消升级',
    // The UI resource has no version to compare against, so a completed write
    // is terminal; asking the tester to check the screen is clearer than
    // repeating the transport message with a "固件/版本" prefix.
    OtaOutcome.pendingVerification =>
      resourceOta ? 'UI 资源已写入，重启后请核对界面' : '固件已写入，版本待核验：$message',
    OtaOutcome.recoveryRequired => '升级中断，设备状态未知：$message',
  };
  return reconnected ? base : '$base（设备未自动重连，请重新扫描连接）';
}

final watchOtaResultProvider = StateProvider<WatchOtaResult?>((ref) => null);
