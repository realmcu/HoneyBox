import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/device/device_settings_page.dart';
import 'package:honeybox/providers/ble_provider.dart';
import 'package:honeybox/providers/device_type_provider.dart';
import 'package:honeybox/services/app_settings.dart';
import 'package:honeybox/services/device_type_store.dart';
import 'package:honeybox/theme/app_theme.dart';

/// 设备设置页：类型选择既是"这台设备"的绑定，也是功能目录/协议栈的分岔点。
/// 落盘走平台通道，测试里会失败 —— 但内存状态必须照样生效。
void main() {
  Widget buildPage({ConnectedDeviceInfo? connected}) {
    return ProviderScope(
      overrides: [
        connectedDeviceProvider.overrideWith((ref) => connected),
      ],
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        home: const DeviceSettingsPage(),
      ),
    );
  }

  ProviderContainer containerOf(WidgetTester tester) =>
      ProviderScope.containerOf(
          tester.element(find.byType(DeviceSettingsPage)));

  testWidgets('未连接时改的是"新设备默认类型"', (tester) async {
    await tester.pumpWidget(buildPage());
    await tester.pump();

    expect(find.textContaining('当前未连接设备'), findsOneWidget);
    expect(find.text('Demo'), findsOneWidget);
    expect(find.text('Xpy'), findsOneWidget);

    await tester.tap(find.text('Xpy'));
    await tester.pump();

    expect(containerOf(tester).read(appSettingsProvider).deviceType,
        DeviceType.xpy);
  });

  testWidgets('已连接时改的是这台设备的类型（按 MAC 记住）', (tester) async {
    final info = ConnectedDeviceInfo(
      deviceId: 'AA:BB:CC:DD:EE:FF',
      name: '徽章-EEFF',
      mtu: 247,
    );
    await tester.pumpWidget(buildPage(connected: info));
    await tester.pump();

    expect(find.textContaining('AA:BB:CC:DD:EE:FF'), findsOneWidget);

    await tester.tap(find.text('Xpy'));
    await tester.pump();

    expect(
      containerOf(tester).read(deviceTypesProvider)[info.deviceId],
      DeviceType.xpy,
    );
  });
}
