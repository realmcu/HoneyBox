import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../i18n/app_language.dart';
import 'device_type_store.dart';

/// App-wide user preferences (persisted to a small JSON file in the app support
/// directory). Currently: local-cache size cap and the eBadge debug-mode
/// switch. More knobs can be added alongside these without touching the
/// persistence plumbing.
class AppSettings {
  /// Upper bound on the total size of the local send-cache, in megabytes.
  final int cacheLimitMB;

  /// eBadge 无实物调试模式:开启后扫描列表首行注入虚拟设备
  /// `eBadge-debug`,供 UI/交互走查(不发起真实 BLE 连接、不发送数据)。
  /// 见 docs/superpowers/specs/2026-07-29-debug-mode-fake-device-design.md
  final bool debugMode;

  /// UI language: `system` follows the device locale.
  final AppLanguage language;

  /// 「不再提醒下载资源包」记下的 **App 版本**。
  ///
  /// 语义按版本：只在记下的这个 App 版本里不再提醒；App 升级后第一次进来还会提醒
  /// 一次（资源包该不该更新，新版本才能判断）。
  final String assetPromptMutedApp;

  /// 这台机器上**装过**资源包（装好后被打上，删掉也不清）。
  ///
  /// 用途只有一个：用户把已下载的资源包删了之后，「不再提醒」不该继续静默 ——
  /// 东西是真没了，字体和示例素材全都用不了，必须再提醒一次。反过来，从没装过
  /// 的人明确选了「不再提醒」，就别再烦他。
  final bool assetPackSeen;

  /// 默认设备类型（Demo / Xpy）。
  ///
  /// 只在**这台设备还没被单独选过类型**时生效：真正接线的是按 MAC 的记忆
  /// （`DeviceTypeBindingStore`），这里管"第一次连一台新机器该按哪一类走"。
  final DeviceType deviceType;

  const AppSettings({
    this.cacheLimitMB = kDefaultCacheLimitMB,
    this.debugMode = false,
    this.language = AppLanguage.system,
    this.deviceType = DeviceType.demo,
    this.assetPromptMutedApp = '',
    this.assetPackSeen = false,
  });

  AppSettings copyWith({
    int? cacheLimitMB,
    bool? debugMode,
    AppLanguage? language,
    DeviceType? deviceType,
    String? assetPromptMutedApp,
    bool? assetPackSeen,
  }) =>
      AppSettings(
        cacheLimitMB: cacheLimitMB ?? this.cacheLimitMB,
        debugMode: debugMode ?? this.debugMode,
        language: language ?? this.language,
        deviceType: deviceType ?? this.deviceType,
        assetPromptMutedApp: assetPromptMutedApp ?? this.assetPromptMutedApp,
        assetPackSeen: assetPackSeen ?? this.assetPackSeen,
      );

  Map<String, dynamic> toJson() => {
        'cacheLimitMB': cacheLimitMB,
        'debugMode': debugMode,
        'language': language.tag,
        'deviceType': deviceType.name,
        'assetPromptMutedApp': assetPromptMutedApp,
        'assetPackSeen': assetPackSeen,
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) => AppSettings(
        cacheLimitMB:
            ((json['cacheLimitMB'] as num?)?.toInt() ?? kDefaultCacheLimitMB)
                .clamp(kMinCacheLimitMB, kMaxCacheLimitMB),
        debugMode: json['debugMode'] as bool? ?? false,
        language: appLanguageFromTag(json['language'] as String?),
        // 认不出的名字退回 Demo —— 旧版本存下的文件里没有这个键。
        deviceType: DeviceType.byName(json['deviceType'] as String?),
        assetPromptMutedApp: json['assetPromptMutedApp'] is String
            ? json['assetPromptMutedApp'] as String
            : '',
        assetPackSeen: json['assetPackSeen'] as bool? ?? false,
      );
}

/// Cache-limit slider bounds and default (megabytes).
const int kMinCacheLimitMB = 5;
const int kMaxCacheLimitMB = 50;
const int kDefaultCacheLimitMB = 20;

/// Reactive holder for [AppSettings]. Loads the persisted value on creation
/// (state starts at defaults, then updates once the file is read) and writes
/// back on every change. Persistence is best-effort — failures are swallowed so
/// a read-only filesystem never blocks the UI.
class AppSettingsNotifier extends StateNotifier<AppSettings> {
  AppSettingsNotifier() : super(const AppSettings()) {
    _load();
  }

  static const _fileName = 'app_settings.json';

  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  Future<void> _load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return;
      final map = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      state = AppSettings.fromJson(map);
    } catch (_) {
      // Keep defaults on any read/parse failure.
    }
  }

  Future<void> _save() async {
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode(state.toJson()));
    } catch (_) {}
  }

  /// Update the cache cap (clamped to the allowed range) and persist.
  void setCacheLimitMB(int mb) {
    final clamped = mb.clamp(kMinCacheLimitMB, kMaxCacheLimitMB);
    if (clamped == state.cacheLimitMB) return;
    state = state.copyWith(cacheLimitMB: clamped);
    _save();
  }

  /// Switch the UI language and persist it. Pushing it to the native dashboard
  /// is the caller's job (see `languageProviders`), because that needs the
  /// platform channel and a `WidgetRef`.
  void setLanguage(AppLanguage value) {
    if (value == state.language) return;
    state = state.copyWith(language: value);
    _save();
  }

  /// 设置默认设备类型（新连接的设备用它，除非这台设备已经单独选过）。
  void setDeviceType(DeviceType type) {
    if (type == state.deviceType) return;
    state = state.copyWith(deviceType: type);
    _save();
  }

  /// 「不再提醒下载资源包」—— 记下当前 App 版本；升级后会重新提醒一次。
  void muteAssetPromptFor(String appVersion) {
    if (state.assetPromptMutedApp == appVersion) return;
    state = state.copyWith(assetPromptMutedApp: appVersion);
    _save();
  }

  /// 记下"这台机器装过资源包"。只置真、不清零 —— 用户删掉包之后还要靠它把
  /// 「不再提醒」作废，重新弹一次下载提示。
  void markAssetPackSeen() {
    if (state.assetPackSeen) return;
    state = state.copyWith(assetPackSeen: true);
    _save();
  }

  /// Toggle eBadge 无实物调试模式(see [AppSettings.debugMode]).
  void setDebugMode(bool value) {
    if (value == state.debugMode) return;
    state = state.copyWith(debugMode: value);
    _save();
  }
}

final appSettingsProvider =
    StateNotifierProvider<AppSettingsNotifier, AppSettings>(
        (ref) => AppSettingsNotifier());
