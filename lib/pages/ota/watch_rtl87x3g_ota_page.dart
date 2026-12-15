import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../providers/ble_provider.dart';
import '../../providers/ota_in_progress_provider.dart';
import '../../providers/watch_ota_result_provider.dart';
import '../../services/ota/ota_session.dart';
import '../../services/ota/ota_target.dart';
import '../launcher/app_catalog.dart';
import 'realtek_ota_page.dart';

const watchRtl87x3gBundledAppFirmwareAsset =
    'assets/ota/watch_rtl8773g_app_mp.bin';
const watchRtl87x3gBundledUserDataFirmwareAsset =
    'assets/ota/app_romfs_0x704D1400_USER_DATA1.bin';
const watchRtl87x3gBundledFirmwareName = 'Watch 内置固件';
const watchRtl87x3gBundledUserDataFirmwareName = 'Watch 内置 UI 资源';

/// The watch may rotate the random part of its BLE address across a reboot
/// while the lower three octets stay tied to the device. Reconnect fallback
/// uses that suffix to find the same watch at a new address.
bool sameBleAddressSuffix(String a, String b) {
  String normalize(String value) =>
      value.replaceAll(RegExp('[^0-9a-fA-F]'), '').toLowerCase();
  final left = normalize(a);
  final right = normalize(b);
  if (left.length != 12 || right.length != 12) return false;
  return left.substring(6) == right.substring(6);
}

/// Lowers the bundled OTA image into a file the OTA transport can read. Both
/// assets may be Realtek MP packages; the transport strips the 512-byte MP
/// header and rewrites a stale IMG-header SHA256 before sending.
Future<String> stageWatchRtl87x3gBundledFirmware({
  Directory? directory,
  bool userData = false,
}) async {
  final asset = userData
      ? watchRtl87x3gBundledUserDataFirmwareAsset
      : watchRtl87x3gBundledAppFirmwareAsset;
  final fileName = userData
      ? 'app_romfs_0x704D1400_USER_DATA1.bin'
      : 'watch_rtl87x3g_app_mp.bin';
  final data = await rootBundle.load(asset);
  final targetDirectory = directory ?? await getTemporaryDirectory();
  final file = File(
    '${targetDirectory.path}${Platform.pathSeparator}$fileName',
  );
  await file.writeAsBytes(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    flush: true,
  );
  return file.path;
}

/// Watch OTA entry. RTL8773G Watches are handed over from the normal BLE
/// connection to a bundled MP image; the RTL8762D wristband uses the same
/// entry but selects its own MP file. When the run ends the route pops back to
/// the Watch home page.
class WatchRtl87x3gOtaPage extends ConsumerStatefulWidget {
  final String deviceName;
  final String deviceId;
  final bool resourceOta;

  const WatchRtl87x3gOtaPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
    this.resourceOta = false,
  });

  @override
  ConsumerState<WatchRtl87x3gOtaPage> createState() =>
      _WatchRtl87x3gOtaPageState();
}

class _WatchRtl87x3gOtaPageState extends ConsumerState<WatchRtl87x3gOtaPage> {
  String? _firmwarePath;
  Object? _error;
  bool _isJw = false;
  String? _ownerApp;
  bool _finishing = false;
  String? _stage;
  bool _prepared = false;

  bool get _wristband => isWristband8762dDevice(widget.deviceName);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_prepareHandoff());
    });
  }

  Future<void> _prepareHandoff() async {
    // Keep the Watch root from popping this route while the normal connection
    // is intentionally released for OTA mode.
    ref.read(otaInProgressProvider.notifier).state = true;
    try {
      if (_wristband && widget.resourceOta) {
        throw StateError('8762D 手环没有 UI 资源 OTA');
      }
      final connected = ref.read(connectedDeviceProvider);
      if (connected == null || connected.deviceId != widget.deviceId) {
        throw StateError('当前连接已变化，请返回 Watch 主页重新进入');
      }
      // Remember how the Watch was attached so it can be restored afterwards.
      _isJw = connected.isJw;
      _ownerApp = connected.ownerApp;
      await ref.read(bleNotifierProvider.notifier).disconnect();
      final path = _wristband
          ? null
          : await stageWatchRtl87x3gBundledFirmware(
              userData: widget.resourceOta,
            );
      if (!mounted) return;
      setState(() {
        _firmwarePath = path;
        _prepared = true;
      });
    } catch (error) {
      if (!mounted) return;
      ref.read(otaInProgressProvider.notifier).state = false;
      setState(() => _error = error);
    }
  }

  /// Hands the radio back to a normal Watch connection, then returns home with
  /// the result so the tester never lands on a scan page.
  Future<void> _handleFinished(OtaOutcome outcome, String message) async {
    if (_finishing) return;
    _finishing = true;
    if (mounted) setState(() => _stage = '正在重新连接 Watch');
    final reconnected = await _reconnect();
    if (!mounted) return;
    // The Watch home page shows this as a banner. A SnackBar would be replaced
    // by the automatic bind message that follows the reconnect.
    ref.read(watchOtaResultProvider.notifier).state = WatchOtaResult(
      outcome: outcome,
      detail: message,
      reconnected: reconnected,
      resourceOta: widget.resourceOta,
    );
    ref.read(otaInProgressProvider.notifier).state = false;
    Navigator.of(context).pop(outcome);
  }

  /// A freshly flashed Watch reboots before its normal service is advertised,
  /// so retry instead of surfacing a transient connect failure.
  Future<bool> _reconnect() async {
    final notifier = ref.read(bleNotifierProvider.notifier);
    for (var attempt = 0; attempt < 8; attempt++) {
      if (!mounted) return false;
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!mounted) return false;
      }
      if (await _tryConnect(notifier, widget.deviceId, widget.deviceName)) {
        return true;
      }
    }

    // The direct address can stop matching when the watch picks a new random
    // prefix after the reboot. Scan once and match the stable lower 3 octets.
    if (!mounted) return false;
    await notifier.startScan();
    await Future<void>.delayed(const Duration(seconds: 6));
    if (!mounted) return false;
    notifier.stopScan();
    final candidates = ref
        .read(scannedDevicesProvider)
        .where((device) =>
            device.deviceId != widget.deviceId &&
            sameBleAddressSuffix(device.deviceId, widget.deviceId))
        .toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
    for (final candidate in candidates) {
      if (!mounted) return false;
      if (await _tryConnect(notifier, candidate.deviceId, candidate.name)) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _tryConnect(
      BleNotifier notifier, String deviceId, String deviceName) async {
    try {
      return await notifier.connect(
        deviceId,
        deviceName,
        allowJw: _isJw,
        ownerApp: _ownerApp ?? AppId.watch.name,
      );
    } catch (_) {
      // The device may still be rebooting into normal mode.
      return false;
    }
  }

  @override
  void dispose() {
    final otaInProgress = ref.read(otaInProgressProvider.notifier);
    Future.microtask(() => otaInProgress.state = false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Scaffold(
        appBar:
            AppBar(title: Text(_wristband ? 'Wristband OTA' : 'RTL8773G OTA')),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: Text(
              '无法准备 Watch 升级：$_error',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    if (!_prepared) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(_wristband ? '正在准备 Wristband 升级' : '正在准备 Watch 升级'),
            ],
          ),
        ),
      );
    }

    return PopScope(
      canPop: !_finishing,
      child: Stack(
        children: [
          RealtekOtaPage(
            device: ScanDevice(
              deviceId: widget.deviceId,
              name: widget.deviceName,
              rssi: 0,
            ),
            target: _wristband ? OtaTarget.rtl8762d : OtaTarget.rtl87x3g,
            initialFirmwarePath: _firmwarePath,
            initialFirmwareName: _wristband
                ? null
                : widget.resourceOta
                    ? watchRtl87x3gBundledUserDataFirmwareName
                    : watchRtl87x3gBundledFirmwareName,
            autoVerify: !widget.resourceOta,
            onFinished: _handleFinished,
          ),
          // Keep the OTA page mounted while the radio is handed back, so its
          // teardown still owns the transport.
          if (_stage != null)
            Positioned.fill(
              // Material is required: text outside a Material ancestor renders
              // with Flutter's red error style.
              child: Material(
                color: Theme.of(context).colorScheme.surface,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(),
                      const SizedBox(height: 16),
                      Text(_stage!,
                          style: Theme.of(context).textTheme.bodyLarge),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
