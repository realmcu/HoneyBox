import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../providers/ble_provider.dart';
import '../../providers/current_app_provider.dart';
import '../../providers/transfer_provider.dart';
import '../launcher/app_catalog.dart';
import '../launcher/connected_app.dart';
import '../scan/scan_page.dart';
import '../device/device_page.dart';
import '../../app_info.dart';
import '../../services/app_settings.dart';
import '../../services/ebadge_transfer_session.dart';
import '../../services/resource_pack_service.dart';

/// eBadge 应用根:Launcher 之上的第一个页面,作为连接状态门。
/// - 未连接 → [ScanPage](过滤 eBadge 设备名前缀)
/// - 已连接 → [DevicePage]
///
/// 断连时通过 `popUntil((r) => r.settings.name == '/ebadge-root')`
/// 弹回自己,而不弹到 Launcher。
///
/// 返回 Launcher 不主动断开设备；连接由设备页的“断开”按钮显式结束。
/// Launcher 继续展示连接状态，再次点击应用可直接回到设备页。
class EBadgeAppRoot extends ConsumerStatefulWidget {
  const EBadgeAppRoot({super.key});

  @override
  ConsumerState<EBadgeAppRoot> createState() => _EBadgeAppRootState();
}

enum _AssetsPrompt { now, later, never }

class _EBadgeAppRootState extends ConsumerState<EBadgeAppRoot> {
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybePromptAssets());
  }

  /// 进 eBadge 时**只查本地**：有没有装好的资源包。
  ///
  /// 刻意不碰网络 —— 这是个启动必经的检查，联网会拖慢进入、还可能撞上 GitHub
  /// 的未认证限额。远端版本只在用户打开「资源包」页（或点「现在下载」）时才查，
  /// 那时才需要它。
  ///
  /// 本地已装 → 什么都不做（更新提示交给资源包页）；未装 → 弹一次三选一：
  /// 现在下载 / 稍后 / 不再提醒。
  Future<void> _maybePromptAssets() async {
    final ResourcePackState local;
    try {
      local = await ResourcePackService.installed();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    if (local.installed) {
      // 装好了就记一笔：万一用户之后把它删了，要靠这个标记把「不再提醒」作废。
      ref.read(appSettingsProvider.notifier).markAssetPackSeen();
      return;
    }
    final settings = ref.read(appSettingsProvider);
    // 只对**当前 App 版本**静默：升级后第一次进来会再提醒一次。
    //
    // 例外：这台机器**装过**资源包，现在却没了（用户在资源包页删掉了）。那不是
    // 「没兴趣」，是东西真没了 —— 字体和示例素材全都用不了，必须再提醒一次。
    if (settings.assetPromptMutedApp == AppInfo.version &&
        !settings.assetPackSeen) {
      return;
    }

    final choice = await showDialog<_AssetsPrompt>(
      context: context,
      // 按钮样式对齐「检查更新」弹窗：竖排、整宽、主操作用 FilledButton，
      // 其余用同形状的浅色按钮（见 lib/pages/shared/update_flow.dart）。
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: const Text('资源包未下载'),
          content: const Text('字体与 demo 示例素材需要单独下载一次。'),
          actionsOverflowDirection: VerticalDirection.down,
          actions: [
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(_AssetsPrompt.now),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    child: const Text('现在下载'),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(_AssetsPrompt.later),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                      backgroundColor: cs.surfaceContainerHighest,
                      foregroundColor: cs.onSurface,
                    ),
                    child: const Text('稍后'),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(_AssetsPrompt.never),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                      backgroundColor: cs.surfaceContainerHighest,
                      foregroundColor: cs.onSurface,
                    ),
                    child: const Text('不再提醒'),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case _AssetsPrompt.now:
        Navigator.of(context).pushNamed(
          '/ebadge-assets',
          arguments: const {'autoStart': '1'},
        );
      case _AssetsPrompt.later:
        break;
      case _AssetsPrompt.never:
        ref
            .read(appSettingsProvider.notifier)
            .muteAssetPromptFor(AppInfo.version);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ConnectedDeviceInfo?>(connectedDeviceProvider, (prev, next) {
      if (connectedDeviceMatchesApp(prev, AppId.ebadge) &&
          !connectedDeviceMatchesApp(next, AppId.ebadge) &&
          !_leaving) {
        // Wi-Fi 传文件期间天线被设备让给 Wi-Fi，BLE 停播 → 手机侧 ACL 会被
        // 超时回收。这是**预期内**的掉链，不是用户断开：传输结果看数据面
        // （TCP/EBXR），提示也要说清这一点，否则会被当成"传到一半失败"。
        final duringWifiXfer = eBadgeWifiXferInFlight.value > 0;
        ref.read(transferProgressProvider.notifier).reset();
        Navigator.of(context)
            .popUntil((r) => r.settings.name == '/ebadge-root');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(duringWifiXfer
                ? 'BLE 已断开（Wi-Fi 传输期间天线切给 Wi-Fi）；结果以数据面为准'
                : '设备已断开'),
          ),
        );
      }
    });

    final allConnected = ref.watch(connectedDeviceProvider);
    final connected = connectedDeviceMatchesApp(allConnected, AppId.ebadge)
        ? allConnected
        : null;
    final child = connected != null
        ? DevicePage(
            deviceName: connected.name,
            deviceId: connected.deviceId,
          )
        : const ScanPage(
            defaultDeviceFilter: 'eBadge',
            appTitle: 'eBadge',
            // 徽章的广播名里带「徽章」二字，而默认的 'eBadge' 过滤词会把这类设备
            // 整批挡住 —— 这个 chip 一键切过去。
            quickFilterTag: '徽章',
          );

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _leaving = true;
          // 未连接分支:pop 已完成,回到 Launcher。清理动作延到下一 frame,
          // 避免同步改 provider 时 subtree 已 deactivated 引发
          // markNeedsBuild-on-defunct 断言。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            ref.read(bleNotifierProvider.notifier).stopScan();
            ref.read(transferProgressProvider.notifier).reset();
            ref.read(currentAppProvider.notifier).state = null;
          });
        }
      },
      child: child,
    );
  }
}
