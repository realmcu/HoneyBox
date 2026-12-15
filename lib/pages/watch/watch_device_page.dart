import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../i18n/app_strings.dart';
import '../../i18n/watch_strings.dart';
import '../../providers/ble_provider.dart';
import '../../providers/ota_in_progress_provider.dart';
import '../../providers/watch_bind_provider.dart';
import '../../providers/watch_model_provider.dart';
import '../../providers/watch_ota_result_provider.dart';
import '../../services/ota/ota_target.dart';
import '../../theme/app_theme.dart';
import '../shared/app_drawer.dart';
import '../device/widgets/action_card.dart';
import 'pages/watch_god_mode_page.dart';

/// Watch 应用连接设备后的主页 —— 结构对齐 eBadge 的 [DevicePage]：
/// 顶部已连接状态条 + Watch 状态摘要卡 + 功能入口。
///
/// 四张功能卡（表盘推送 / 通知转发 / 运动·健康 / 固件 OTA）当前都指向各自的
/// 占位子页。摘要卡里的电量 / 固件版本 / 当前表盘需要通过 BLE 从设备回读，
/// 协议尚未接入前显示占位符 "—"，不展示假数据。
class WatchDevicePage extends ConsumerStatefulWidget {
  final String deviceName;
  final String deviceId;

  const WatchDevicePage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  @override
  ConsumerState<WatchDevicePage> createState() => _WatchDevicePageState();
}

class _WatchDevicePageState extends ConsumerState<WatchDevicePage>
    with SingleTickerProviderStateMixin {
  late AnimationController _fadeController;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();
    _fadeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _fadeAnimation = CurvedAnimation(
      parent: _fadeController,
      curve: Curves.easeOut,
    );
    _fadeController.forward();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(watchBindProvider.notifier).bind();
    });
  }

  @override
  void dispose() {
    _fadeController.dispose();
    super.dispose();
  }

  void _onDisconnectTap() {
    final cs = Theme.of(context).colorScheme;
    showDialog(
      context: context,
      builder: (ctx) {
        final strings = AppStrings.of(ctx);
        return AlertDialog(
          title: Text(strings.disconnectTitle, textAlign: TextAlign.center),
          content: Text(strings.disconnectBody),
          actionsOverflowDirection: VerticalDirection.down,
          actions: [
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      ref.read(bleNotifierProvider.notifier).disconnect();
                    },
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                      backgroundColor: cs.error,
                      foregroundColor: cs.onError,
                    ),
                    child: Text(strings.disconnect),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                      backgroundColor: cs.surfaceContainerHighest,
                      foregroundColor: cs.onSurface,
                    ),
                    child: Text(strings.cancel),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Future<void> _open(String route) async {
    if (route == '/watch-god-mode' && !await _requestGodModePassword()) {
      return;
    }
    if (!mounted) return;
    final isOtaRoute = route == '/watch-rtl87x3g-ota' ||
        route == '/watch-rtl87x3g-resource-ota';
    final otaInProgress = ref.read(otaInProgressProvider.notifier);
    if (isOtaRoute) {
      otaInProgress.state = true;
    }
    final routeDone = Navigator.pushNamed(
      context,
      route,
      arguments: {
        'deviceName': widget.deviceName,
        'deviceId': widget.deviceId,
      },
    );
    if (isOtaRoute) {
      // The OTA page disconnects the normal link, which rebuilds WatchAppRoot
      // and disposes this page before the route future completes. Capture the
      // notifier first and always clear the suppression flag when the route is
      // popped; otherwise the Watch root remains a blank SizedBox.
      routeDone.whenComplete(() => otaInProgress.state = false);
    }
  }

  Future<bool> _requestGodModePassword() async {
    final entered = await showDialog<String>(
      context: context,
      builder: (_) => const _GodModePasswordDialog(),
    );
    if (entered == null) return false;
    if (entered == watchGodModePassword) return true;
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('密码错误')));
    }
    return false;
  }

  static List<_ActionItem> _actions(WatchStrings w,
          {required bool wristband}) =>
      [
        _ActionItem(
            icon: Icons.palette_outlined,
            title: w.cardFace,
            route: '/watch-face'),
        _ActionItem(
            icon: Icons.notifications_active_outlined,
            title: w.cardNotification,
            route: '/watch-notification'),
        _ActionItem(
            icon: Icons.favorite_outline,
            title: w.cardHealth,
            route: '/watch-health'),
        _ActionItem(
            icon: Icons.system_update_alt,
            title: w.cardOta,
            route: '/watch-rtl87x3g-ota',
            alwaysAvailable: wristband),
        if (!wristband)
          _ActionItem(
              icon: Icons.dashboard_customize_outlined,
              title: w.cardResourceOta,
              route: '/watch-rtl87x3g-resource-ota'),
        _ActionItem(
            icon: Icons.admin_panel_settings_outlined,
            title: w.cardGodMode,
            route: '/watch-god-mode',
            alwaysAvailable: true),
      ];

  static _ActionItem _factoryAction(WatchStrings w) => _ActionItem(
        icon: Icons.precision_manufacturing_outlined,
        title: w.cardFactory,
        route: '/watch-factory',
      );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final strings = AppStrings.of(context);
    final watch = strings.watch;
    final wristband = isWristband8762dDevice(widget.deviceName);
    final bindState = ref.watch(watchBindProvider);
    final modelState = ref.watch(watchModelProvider);
    final otaResult = ref.watch(watchOtaResultProvider);
    final bound = bindState.phase == WatchBindPhase.success;
    final canPop = ModalRoute.of(context)?.canPop ?? false;

    ref.listen<WatchBindState>(watchBindProvider, (previous, next) {
      if (previous?.phase != WatchBindPhase.success &&
          next.phase == WatchBindPhase.success) {
        ref.read(watchModelProvider.notifier).refresh();
      }
      if (next.message == null || next.message == previous?.message) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(next.message!)));
    });

    return Scaffold(
      drawer: const AppDrawer(),
      drawerEdgeDragWidth: MediaQuery.sizeOf(context).width * 0.5,
      appBar: AppBar(
        leading: canPop ? const BackButton() : null,
        title: Text(widget.deviceName),
        actions: [
          TextButton.icon(
            onPressed: _onDisconnectTap,
            icon: Icon(Icons.link_off, size: 18, color: cs.error),
            label: Text(strings.disconnect),
            style: TextButton.styleFrom(foregroundColor: cs.onPrimary),
          ),
        ],
      ),
      body: FadeTransition(
        opacity: _fadeAnimation,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 升级结果由 OTA 页写回，用常驻横幅展示 —— SnackBar 会被重连后的
              // 自动绑定提示覆盖。
              if (otaResult != null)
                _WatchOtaResultBanner(
                  result: otaResult,
                  onDismiss: () =>
                      ref.read(watchOtaResultProvider.notifier).state = null,
                ),
              // 已连接状态条 —— 与 DevicePage 顶部一致的样式。
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 12),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(Icons.watch_outlined,
                          color: cs.primary, size: 22),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(watch.connected,
                              style:
                                  tt.titleSmall?.copyWith(color: cs.secondary)),
                          const SizedBox(height: 2),
                          Text(widget.deviceName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tt.bodySmall?.copyWith(color: cs.outline)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 112,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _WatchBindButton(
                            state: bindState,
                            onPressed: () =>
                                ref.read(watchBindProvider.notifier).bind(),
                          ),
                          if (bindState.timeSyncPhase ==
                              WatchTimeSyncPhase.failed)
                            TextButton.icon(
                              onPressed: () => ref
                                  .read(watchBindProvider.notifier)
                                  .retryTimeSync(),
                              icon: const Icon(Icons.sync, size: 16),
                              label: Text(watch.retrySync),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // Watch 状态摘要卡（青绿渐变，Watch 专属 accent）。
              _WatchSummaryCard(
                deviceName: widget.deviceName,
                state: modelState,
                onRefresh: () =>
                    ref.read(watchModelProvider.notifier).refresh(),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: ListView(
                  physics: const BouncingScrollPhysics(),
                  children: [
                    GridView.count(
                      crossAxisCount: 2,
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: 1.25,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      children: _actions(watch, wristband: wristband)
                          .map((a) => ActionCard(
                                icon: a.icon,
                                title: a.title,
                                enabled: bound || a.alwaysAvailable,
                                disabledMessage: watch.needBind,
                                onTap: bound || a.alwaysAvailable
                                    ? () => _open(a.route)
                                    : null,
                              ))
                          .toList(),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 116,
                      child: ActionCard(
                        icon: _factoryAction(watch).icon,
                        title: _factoryAction(watch).title,
                        enabled: bound,
                        disabledMessage: watch.needBind,
                        onTap: bound
                            ? () => _open(_factoryAction(watch).route)
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 上一次 Watch OTA 的结果，常驻到用户关闭。重新连接后主页会自动重新绑定并弹出
/// SnackBar，因此结果不能用 SnackBar 展示。
class _WatchOtaResultBanner extends StatelessWidget {
  final WatchOtaResult result;
  final VoidCallback onDismiss;

  const _WatchOtaResultBanner({required this.result, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final (background, foreground, icon) = switch (result.severity) {
      WatchOtaSeverity.success => (
          cs.secondaryContainer,
          cs.onSecondaryContainer,
          Icons.check_circle,
        ),
      WatchOtaSeverity.warning => (
          AppTheme.warningContainer,
          AppTheme.onWarningContainer,
          Icons.warning_amber,
        ),
      WatchOtaSeverity.failure => (
          cs.errorContainer,
          cs.onErrorContainer,
          Icons.error_outline,
        ),
      WatchOtaSeverity.neutral => (
          cs.surfaceContainerHighest,
          cs.onSurfaceVariant,
          Icons.info_outline,
        ),
    };
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(12, 6, 0, 6),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(
            icon,
            color: foreground,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              result.message,
              style: tt.bodyMedium?.copyWith(color: foreground),
            ),
          ),
          IconButton(
            onPressed: onDismiss,
            icon: Icon(Icons.close, size: 18, color: foreground),
            tooltip: '关闭',
          ),
        ],
      ),
    );
  }
}

class _WatchBindButton extends StatelessWidget {
  final WatchBindState state;
  final VoidCallback onPressed;

  const _WatchBindButton({required this.state, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isBinding = state.phase == WatchBindPhase.binding;
    final isSuccess = state.phase == WatchBindPhase.success;
    final isFailure = state.phase == WatchBindPhase.failure;
    final isUnavailable = state.phase == WatchBindPhase.unavailable;

    final watch = AppStrings.of(context).watch;
    final label = switch (state.phase) {
      WatchBindPhase.idle => watch.bindDevice,
      WatchBindPhase.binding => watch.binding,
      WatchBindPhase.success => watch.bound,
      WatchBindPhase.failure => watch.rebind,
      WatchBindPhase.unavailable => watch.cannotBind,
    };
    final foregroundColor = isSuccess
        ? cs.secondary
        : isFailure
            ? cs.error
            : null;

    return OutlinedButton.icon(
      onPressed: isBinding || isSuccess || isUnavailable ? null : onPressed,
      icon: isBinding
          ? SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: cs.primary,
              ),
            )
          : Icon(
              isSuccess
                  ? Icons.check
                  : isFailure
                      ? Icons.refresh
                      : isUnavailable
                          ? Icons.block
                          : Icons.link,
              size: 18,
            ),
      label: Text(label, maxLines: 1),
      style: OutlinedButton.styleFrom(
        foregroundColor: foregroundColor,
        side:
            foregroundColor == null ? null : BorderSide(color: foregroundColor),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        visualDensity: VisualDensity.compact,
      ),
    );
  }
}

/// Watch 专属的状态摘要卡。电量 / 固件 / 当前表盘需通过 BLE 从设备回读，
/// 协议接入前统一显示 "—"，避免展示假数据。
class _WatchSummaryCard extends StatelessWidget {
  final String deviceName;
  final WatchModelState state;
  final VoidCallback onRefresh;

  const _WatchSummaryCard({
    required this.deviceName,
    required this.state,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final watch = AppStrings.of(context).watch;
    final model = state.snapshot;
    final batteryLabel = model?.batteryValid == true
        ? '${watch.battery(model!.batteryPercent)}'
            '${model.charging ? watch.chargingSuffix : ''}'
        : watch.batteryUnknown;
    final firmwareLabel = model == null || model.firmwareVersion.isEmpty
        ? watch.firmwareUnknown
        : watch.firmware(model.firmwareVersion);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [AppTheme.watchAccent, AppTheme.watchAccentDark],
        ),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: AppTheme.watchAccent.withValues(alpha: 0.28),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 66,
            height: 66,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white.withValues(alpha: 0.25)),
            ),
            child: const Icon(Icons.watch, color: Colors.white, size: 30),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(watch.currentFaceUnknown,
                    style: tt.titleMedium?.copyWith(
                        color: Colors.white, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    _SummaryChip(icon: Icons.battery_full, label: batteryLabel),
                    _SummaryChip(icon: Icons.memory, label: firmwareLabel),
                    _SummaryChip(
                        icon: Icons.bluetooth_connected,
                        label: watch.bleConnected),
                    if (state.loading)
                      _SummaryChip(icon: Icons.sync, label: watch.reading),
                    if (state.errorMessage != null)
                      _SummaryChip(
                        icon: Icons.refresh,
                        label: watch.retryRead,
                        onTap: onRefresh,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SummaryChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  const _SummaryChip({required this.icon, required this.label, this.onTap});

  @override
  Widget build(BuildContext context) {
    final content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: Colors.white),
          const SizedBox(width: 4),
          Text(label,
              style: const TextStyle(fontSize: 11, color: Colors.white)),
        ],
      ),
    );
    return onTap == null
        ? content
        : InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(20),
            child: content,
          );
  }
}

class _ActionItem {
  final IconData icon;
  final String title;
  final String route;
  final bool alwaysAvailable;
  const _ActionItem({
    required this.icon,
    required this.title,
    required this.route,
    this.alwaysAvailable = false,
  });
}

class _GodModePasswordDialog extends StatefulWidget {
  const _GodModePasswordDialog();

  @override
  State<_GodModePasswordDialog> createState() => _GodModePasswordDialogState();
}

class _GodModePasswordDialogState extends State<_GodModePasswordDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text.trim());

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return AlertDialog(
      title: const Text('上帝权限'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        obscureText: true,
        keyboardType: TextInputType.number,
        decoration: const InputDecoration(labelText: '密码'),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings.cancel),
        ),
        FilledButton(onPressed: _submit, child: const Text('进入')),
      ],
    );
  }
}
