import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../providers/ble_provider.dart';
import '../../providers/current_app_provider.dart';
import '../../providers/ota_in_progress_provider.dart';
import '../../services/ota/ota_target.dart';
import '../launcher/app_catalog.dart';
import '../launcher/connected_app.dart';
import '../scan/scan_page.dart';
import 'watch_device_page.dart';
import 'jw_device_page.dart';
import 'jw_history_page.dart';

/// The C18/8762D wristband firmware also exposes JW GATT services, but the
/// Watch OTA entry lives on [WatchDevicePage]. Keep JW devices on [JwDevicePage]
/// while routing the 8762D family to the Watch page.
bool shouldUseWatchDevicePage(ConnectedDeviceInfo connected) =>
    !connected.isJw || isWristband8762dDevice(connected.name);

/// Watch 应用根：结构与 EBadgeAppRoot 一致。
/// 返回 Launcher 时保留连接并清 currentApp，由 Launcher 展示连接状态。
class WatchAppRoot extends ConsumerStatefulWidget {
  const WatchAppRoot({super.key});

  @override
  ConsumerState<WatchAppRoot> createState() => _WatchAppRootState();
}

class _WatchAppRootState extends ConsumerState<WatchAppRoot> {
  bool _leaving = false;

  @override
  Widget build(BuildContext context) {
    if (_leaving) return const SizedBox.shrink();
    ref.listen<ConnectedDeviceInfo?>(connectedDeviceProvider, (prev, next) {
      // A popped route remains mounted during its exit animation. Its delayed
      // disconnect must not pop the Launcher after this route left the stack.
      if (connectedDeviceMatchesApp(prev, AppId.watch) &&
          !connectedDeviceMatchesApp(next, AppId.watch) &&
          !_leaving &&
          !ref.read(otaInProgressProvider)) {
        Navigator.of(context).popUntil((r) =>
            r.settings.name == '/watch-root' ||
            (r.settings.name?.startsWith('/jw-history') ?? false) ||
            (r.settings.name?.startsWith('/jw-health') ?? false));
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('设备已断开')),
        );
      }
    });

    final allConnected = ref.watch(connectedDeviceProvider);
    final connected = connectedDeviceMatchesApp(allConnected, AppId.watch)
        ? allConnected
        : null;
    final otaInProgress = ref.watch(otaInProgressProvider);
    final child = connected != null
        ? shouldUseWatchDevicePage(connected)
            ? WatchDevicePage(
                deviceName: connected.name,
                deviceId: connected.deviceId,
              )
            : JwDevicePage(
                deviceName: connected.name, deviceId: connected.deviceId)
        : otaInProgress
            ? const Scaffold(body: Center(child: CircularProgressIndicator()))
            : ScanPage(
                defaultDeviceFilter: 'Watch',
                appTitle: 'Watch',
                // Broad scan preserves FD50/manufacturer-only JW adverts. Shared
                // legacy adverts are candidates too; discovered GATT selects SDK.
                acceptJwCandidates: true,
                onBrowseSavedHistory: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        settings:
                            const RouteSettings(name: '/jw-history-devices'),
                        builder: (_) => const JwSavedHistoryDevicesPage())),
              );

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) return;
        _leaving = true;
        ref.read(currentAppProvider.notifier).state = null;
      },
      child: child,
    );
  }
}
