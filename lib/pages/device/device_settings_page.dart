import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/ble_provider.dart';
import '../../providers/device_type_provider.dart';
import '../../services/app_settings.dart';
import '../../services/device_type_store.dart';
import '../../theme/app_theme.dart';
import '../shared/app_drawer.dart';

/// 设备设置：选择设备类型（Demo / Xpy）。
///
/// 类型不只是一个目录开关 —— 它决定**后面走哪条蓝牙协议栈**：Demo 走老的
/// HoneyBox L1/L2（FFD0/FFC1/FFC2），Xpy 走 `f48affc0` 那套私有协议（先绑定/登录
/// 再发命令）。选错的表现是「点进去每条命令都没反应」，而不是报错，所以这个开关
/// 放在抽屉里显眼的位置，而不是埋在某个功能页里。
///
/// 记忆分两层：
///   - **已连接设备** → 按 MAC 记住（`DeviceTypeBindingStore`），下次连它就是这一类；
///   - **没连设备时** → 改的是"新设备默认类型"（`AppSettings.deviceType`），
///     已单独选过类型的设备不受影响。
class DeviceSettingsPage extends ConsumerWidget {
  const DeviceSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final connected = ref.watch(connectedDeviceProvider);
    final types = ref.watch(deviceTypesProvider);
    final deviceType = connected == null
        ? ref.watch(appSettingsProvider).deviceType
        : types[connected.deviceId] ?? DeviceType.demo;

    return Scaffold(
      drawer: const AppDrawer(),
      appBar: AppBar(title: const Text('设备设置')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text(
            connected == null
                ? '当前未连接设备。这里选的是**新设备的默认类型**；已经单独选过类型的'
                    '设备不受影响。'
                : '当前连接：${connected.name}（${connected.deviceId}）。这里的改动'
                    '按这台设备记住，下次连它自动恢复。',
            style: tt.bodySmall?.copyWith(color: AppTheme.textSecondary),
          ),
          const SizedBox(height: 16),
          Text('设备类型', style: tt.titleSmall),
          const SizedBox(height: 8),
          for (final type in DeviceType.values)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: Icon(
                  type == deviceType
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color:
                      type == deviceType ? cs.primary : AppTheme.textSecondary,
                ),
                title: Text(type.label),
                subtitle: Text(
                  _describe(type),
                  style: tt.bodySmall?.copyWith(color: AppTheme.textSecondary),
                ),
                onTap: () => _select(context, ref, type, connected),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            '类型决定功能卡片和后继的蓝牙流程：Demo 走 HoneyBox L1/L2，Xpy 走'
            '私有协议（需先绑定/登录）。切换后回到设备页即可看到卡片变化。',
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  static void _select(
    BuildContext context,
    WidgetRef ref,
    DeviceType type,
    ConnectedDeviceInfo? connected,
  ) {
    if (connected == null) {
      ref.read(appSettingsProvider.notifier).setDeviceType(type);
      return;
    }
    ref.read(deviceTypesProvider.notifier).set(connected.deviceId, type);
  }

  static String _describe(DeviceType type) => switch (type) {
        DeviceType.demo => '业务功能：图片 / 弹幕 / 视频 / 轮播 / 投屏 / OTA（HoneyBox L1/L2）',
        DeviceType.xpy => '协议调试：绑定登录 / 传文件 / 同屏预览 / OTA / 设备信息 / 原始命令',
      };
}
