import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/watch/pages/watch_god_mode_page.dart';
import 'package:honeybox/theme/app_theme.dart';

void main() {
  testWidgets('shows the system config command tile', (tester) async {
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        home: const WatchGodModePage(deviceName: 'Watch', deviceId: 'device'),
      ),
    ));
    await tester.pump();

    expect(find.text('更新系统配置'), findsOneWidget);
    expect(find.text('选择文件下发'), findsOneWidget);
  });
}
