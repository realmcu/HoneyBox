import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/watch/watch_device_page.dart';
import 'package:honeybox/pages/device/widgets/action_card.dart';
import 'package:honeybox/providers/watch_bind_provider.dart';
import 'package:honeybox/providers/watch_model_provider.dart';
import 'package:honeybox/providers/ota_in_progress_provider.dart';
import 'package:honeybox/theme/app_theme.dart';

void main() {
  late StreamController<Uint8List> notifications;
  late List<Uint8List> sent;

  setUp(() {
    notifications = StreamController<Uint8List>.broadcast();
    sent = [];
  });

  tearDown(() async {
    await notifications.close();
  });

  Widget buildPage({
    String deviceName = 'HoneyBox Watch',
    int? Function(Uint8List)? send,
    DateTime Function()? clock,
    Route<dynamic>? Function(RouteSettings)? onGenerateRoute,
  }) {
    return ProviderScope(
      overrides: [
        watchBindProvider.overrideWith((ref) {
          return WatchBindNotifier(
            commandAvailable: () => true,
            sendCommand: send ??
                (frame) {
                  sent.add(Uint8List.fromList(frame));
                  return 1;
                },
            notifications: notifications.stream,
            userId: Uint8List(32),
            clock: clock ?? () => DateTime(2024, 7, 27, 15, 42, 36),
          );
        }),
        watchModelProvider.overrideWith((ref) => WatchModelNotifier(
              commandAvailable: () => false,
              isBound: () => false,
              sendCommand: (_) => null,
              notifications: const Stream.empty(),
            )),
      ],
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        onGenerateRoute: onGenerateRoute,
        home: WatchDevicePage(
          deviceName: deviceName,
          deviceId: 'test-device',
        ),
      ),
    );
  }

  testWidgets('starts automatic binding instead of WiFi provisioning',
      (tester) async {
    await tester.pumpWidget(buildPage());
    await tester.pump();

    expect(find.text('WiFi 配网'), findsNothing);
    expect(find.text('绑定中...'), findsOneWidget);
    expect(sent.where((frame) => frame.first == 0x03), hasLength(1));
    // Privileged entry stays available before the device is bound.
    expect(find.text('上帝权限'), findsOneWidget);
  });

  testWidgets('shows binding progress and then the success state',
      (tester) async {
    await tester.pumpWidget(buildPage());
    await tester.pump();

    expect(sent, hasLength(1));
    expect(find.text('绑定中...'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    notifications.add(
      Uint8List.fromList([0x03, 0x00, 0x02, 0x00, 0x01, 0x00]),
    );
    await tester.pump();

    expect(find.text('已绑定'), findsOneWidget);
    expect(find.text('设备绑定成功，时间已同步'), findsOneWidget);
    expect(sent, hasLength(2));
    expect(find.text('重试同步'), findsNothing);
  });

  testWidgets('locks feature cards until binding succeeds', (tester) async {
    await tester.pumpWidget(buildPage());
    await tester.pump();

    var cards = tester.widgetList<ActionCard>(find.byType(ActionCard)).toList();
    expect(cards, isNotEmpty);
    // God mode is the deliberate exception: privileged access does not wait
    // for a successful bind.
    final godMode = cards.singleWhere((card) => card.title == '上帝权限');
    expect(godMode.enabled, isTrue);
    expect(godMode.onTap, isNotNull);
    expect(
      cards
          .where((card) => card.title != '上帝权限')
          .every((card) => !card.enabled && card.onTap == null),
      isTrue,
    );

    notifications.add(
      Uint8List.fromList([0x03, 0x00, 0x02, 0x00, 0x01, 0x00]),
    );
    await tester.pump();

    cards = tester.widgetList<ActionCard>(find.byType(ActionCard)).toList();
    expect(cards.every((card) => card.enabled && card.onTap != null), isTrue);
  });

  testWidgets('gates god mode behind the password', (tester) async {
    final opened = <String?>[];
    await tester.pumpWidget(buildPage(onGenerateRoute: (settings) {
      opened.add(settings.name);
      return MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => const Scaffold(body: Text('god-mode-target')),
      );
    }));
    await tester.pump();

    await tester.ensureVisible(find.text('上帝权限'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上帝权限'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.enterText(find.byType(TextField).last, '000');
    await tester.tap(find.text('进入'));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.text('密码错误'), findsOneWidget);

    await tester.tap(find.text('上帝权限'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '123');
    await tester.tap(find.text('进入'));
    await tester.pumpAndSettle();
    expect(opened, contains('/watch-god-mode'));
  });

  testWidgets('opens the Watch-specific OTA route from the connected page',
      (tester) async {
    RouteSettings? opened;
    await tester.pumpWidget(buildPage(onGenerateRoute: (settings) {
      opened = settings;
      return MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => const Scaffold(body: Text('watch-ota-target')),
      );
    }));
    await tester.pump();

    notifications.add(
      Uint8List.fromList([0x03, 0x00, 0x02, 0x00, 0x01, 0x00]),
    );
    await tester.pump();
    await tester.ensureVisible(find.text('固件 OTA 升级'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('固件 OTA 升级'));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.text('watch-ota-target')),
    );

    expect(opened?.name, '/watch-rtl87x3g-ota');
    expect(
        (opened?.arguments as Map<String, String>)['deviceId'], 'test-device');
    expect(container.read(otaInProgressProvider), isTrue);
    expect(find.text('watch-ota-target'), findsOneWidget);

    Navigator.of(tester.element(find.text('watch-ota-target'))).pop();
    await tester.pumpAndSettle();
    expect(container.read(otaInProgressProvider), isFalse);
  });

  testWidgets('wristband uses the Watch OTA entry without a resource card',
      (tester) async {
    await tester.pumpWidget(buildPage(deviceName: 'WB-8762D'));
    await tester.pump();

    expect(find.text('固件 OTA 升级'), findsOneWidget);
    expect(find.text('UI 资源 OTA'), findsNothing);
    final ota = tester
        .widgetList<ActionCard>(find.byType(ActionCard))
        .singleWhere((card) => card.title == '固件 OTA 升级');
    expect(ota.enabled, isTrue);
    expect(ota.onTap, isNotNull);
  });

  testWidgets('opens UI resource OTA without using the bundled App image',
      (tester) async {
    RouteSettings? opened;
    await tester.pumpWidget(buildPage(onGenerateRoute: (settings) {
      opened = settings;
      return MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => const Scaffold(body: Text('resource-ota-target')),
      );
    }));
    await tester.pump();
    notifications.add(
      Uint8List.fromList([0x03, 0x00, 0x02, 0x00, 0x01, 0x00]),
    );
    await tester.pump();
    await tester.ensureVisible(find.text('UI 资源 OTA'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('UI 资源 OTA'));
    await tester.pumpAndSettle();

    expect(opened?.name, '/watch-rtl87x3g-resource-ota');
    expect(find.text('resource-ota-target'), findsOneWidget);
  });

  testWidgets('keeps bound state and retries only time synchronization',
      (tester) async {
    var calls = 0;
    var now = DateTime(2024, 7, 27, 15, 42, 36);
    await tester.pumpWidget(buildPage(
      clock: () => now,
      send: (frame) {
        sent.add(Uint8List.fromList(frame));
        calls++;
        return calls == 2 ? null : 1;
      },
    ));
    await tester.pump();

    notifications.add(
      Uint8List.fromList([0x03, 0x00, 0x02, 0x00, 0x01, 0x00]),
    );
    await tester.pump();

    expect(find.text('已绑定'), findsOneWidget);
    expect(find.text('设备绑定成功，时间同步失败'), findsOneWidget);
    expect(find.text('重试同步'), findsOneWidget);
    expect(sent, hasLength(2));

    now = DateTime(2024, 7, 27, 15, 43, 1);
    await tester.tap(find.text('重试同步'));
    await tester.pump();

    expect(sent, hasLength(3));
    expect(sent.where((frame) => frame.first == 0x03), hasLength(1));
    expect(find.text('重试同步'), findsNothing);
    expect(find.text('设备绑定成功，时间已同步'), findsOneWidget);
  });
}
