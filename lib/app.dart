import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'i18n/app_language.dart';
import 'i18n/app_strings.dart';
import 'providers/language_provider.dart';
import 'theme/app_theme.dart';
import 'pages/ebadge/ebadge_app_root.dart';
import 'pages/ebadge/ebadge_bind_page.dart';
import 'pages/ebadge/ebadge_info_page.dart';
import 'pages/ebadge/ebadge_ota_page.dart';
import 'pages/ebadge/ebadge_raw_page.dart';
import 'pages/ebadge/ebadge_stream_page.dart';
import 'pages/ebadge/ebadge_xfer_page.dart';
import 'pages/ebadge/ebadge_xfer_spec.dart';
import 'pages/ebadge/ebadge_debug_page.dart';
import 'pages/launcher/app_launcher_page.dart';
import 'pages/image/image_page.dart';
import 'pages/danmaku/danmaku_page.dart';
import 'pages/video/video_page.dart';
import 'pages/slideshow/slideshow_page.dart';
import 'pages/stream/stream_page.dart';
import 'pages/wifi/wifi_page.dart';
import 'pages/chip_config/chip_config_page.dart';
import 'pages/device/device_settings_page.dart';
import 'pages/settings/settings_page.dart';
import 'pages/settings/cache_management_page.dart';
import 'pages/settings/resource_pack_page.dart';
import 'pages/watch/pages/watch_face_page.dart';
import 'pages/watch/pages/watch_notification_page.dart';
import 'pages/watch/pages/watch_health_page.dart';
import 'pages/watch/pages/watch_factory_page.dart';
import 'pages/watch/pages/watch_god_mode_page.dart';
import 'pages/ota/demo_ota_page.dart';
import 'pages/ota/watch_rtl87x3g_ota_page.dart';
import 'pages/ota/rtl8762d_ota_scan_page.dart';

class HoneyBoxApp extends ConsumerStatefulWidget {
  const HoneyBoxApp({super.key});

  @override
  ConsumerState<HoneyBoxApp> createState() => _HoneyBoxAppState();
}

class _HoneyBoxAppState extends ConsumerState<HoneyBoxApp> {
  @override
  void initState() {
    super.initState();
    // Tell the native dashboard which language to use before it can be opened.
    pushLanguageToNative(ref.read(resolvedLanguageProvider));
  }

  @override
  Widget build(BuildContext context) {
    final strings = ref.watch(appStringsProvider);
    // Mirror every later change into the dashboard's own preference store.
    ref.listen<AppLanguage>(resolvedLanguageProvider, (_, next) {
      pushLanguageToNative(next);
    });

    return AppStringsScope(
      strings: strings,
      child: MaterialApp(
        title: 'HoneyBox',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        // The home is a single connection-aware gate (no separate "enter scan"
        // layer). Function pages are pushed on top via named routes below.
        home: const AppLauncherPage(),
        onGenerateRoute: (settings) {
          final args = settings.arguments as Map<String, String>?;
          Widget page;
          switch (settings.name) {
            case '/image':
              page = ImagePage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/danmaku':
              page = DanmakuPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/video':
              page = VideoPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/slideshow':
              page = SlideshowPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/stream':
              page = StreamPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/wifi':
              page = WifiPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            // demo 的 OTA 先留空（占位页）。这张卡一直列在网格里，但路由
            // 从来没注册过，点进来是 "Could not find a generator for route"。
            case '/ota':
              page = const DemoOtaPage();
              break;
            case '/ebadge-debug':
              // Xpy 的功能总览：六个功能页的入口（卡片已经能直达，这里只是
              // 从某个功能页里"回到其它功能"的落点）。
              page = EBadgeDebugPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-bind':
              page = EBadgeBindPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            // 传文件按功能包（0x80–0x86）分成 7 页，规格见
            // `pages/ebadge/ebadge_xfer_spec.dart`。一个路由一个包，页面由 spec
            // 驱动 —— 而不是一个页面里再让用户选包类型。
            case '/ebadge-xfer-still':
              page = EBadgeXferPage(
                spec: kXferSpecStill,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-xfer-video':
              page = EBadgeXferPage(
                spec: kXferSpecVideo,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-xfer-star':
              page = EBadgeXferPage(
                spec: kXferSpecStar,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-xfer-text-solid':
              page = EBadgeXferPage(
                spec: kXferSpecTextSolid,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-xfer-text-image':
              page = EBadgeXferPage(
                spec: kXferSpecTextImage,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-xfer-tear':
              page = EBadgeXferPage(
                spec: kXferSpecTear,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-xfer-pet':
              page = EBadgeXferPage(
                spec: kXferSpecPet,
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-stream':
              page = EBadgeStreamPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-ota':
              page = EBadgeOtaPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-info':
              page = EBadgeInfoPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/ebadge-raw':
              page = EBadgeRawPage(
                deviceName: args?['deviceName'] ?? '',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            // Drawer / dashboard entries — device-independent, so args are ignored.
            case '/ebadge-assets':
              page = ResourcePackPage(autoStart: args?['autoStart'] == '1');
              break;
            case '/device-settings':
              page = const DeviceSettingsPage();
              break;
            case '/chip-config':
              page = const ChipConfigPage();
              break;
            case '/settings':
              page = const SettingsPage();
              break;
            case '/cache':
              page = const CacheManagementPage();
              break;
            // Watch feature pages. Health consumes the connected device details.
            case '/watch-face':
              page = const WatchFacePage();
              break;
            case '/watch-notification':
              page = const WatchNotificationPage();
              break;
            case '/watch-health':
              page = WatchHealthPage(
                deviceName: args?['deviceName'] ?? 'Watch',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/watch-factory':
              page = WatchFactoryPage(
                deviceName: args?['deviceName'] ?? 'Watch',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/watch-god-mode':
              page = WatchGodModePage(
                deviceName: args?['deviceName'] ?? 'Watch',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/watch-rtl87x3g-ota':
              page = WatchRtl87x3gOtaPage(
                deviceName: args?['deviceName'] ?? 'Watch',
                deviceId: args?['deviceId'] ?? '',
              );
              break;
            case '/watch-rtl87x3g-resource-ota':
              page = WatchRtl87x3gOtaPage(
                deviceName: args?['deviceName'] ?? 'Watch',
                deviceId: args?['deviceId'] ?? '',
                resourceOta: true,
              );
              break;
            case '/rtl8762d-ota':
              page = const Rtl8762dOtaScanPage();
              break;
            default:
              page = const EBadgeAppRoot();
          }

          return MaterialPageRoute(
            builder: (context) => page,
            settings: settings,
          );
        },
      ),
    );
  }
}
