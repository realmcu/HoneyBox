// ebadge_xfer_config.dart
//
// 传文件页的**上次配置**记忆：每个（设备, 功能包）一份。
//
// 为什么要记：7 个页面各有自己的组合与旋钮（成员组合、数据面、视频质量），而这些
// 选择在同一个工位上是稳定的 —— 调一次「应援·背景图 用 BLE、质量 70」，下次进来
// 还要再点一遍，漏点其中一项（尤其是数据面）会让整次传输走错径，而现象只是
// "设备没反应"。记下来之后进页面就是上次的样子。
//
// 键是 `deviceId#功能包号`：同一台设备的不同功能包各记一份；换一台设备不串味。
// 视频**边长**不在这里 —— 它按设备记在 `RoundSizeStore` 里，两处都存会是两个真相。

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'round_screen.dart';

/// 静态图片页的 JPEG 质量默认值（1..100）。
const int kStillImageQuality = 90;

/// 一个传文件页的可记忆配置。
///
/// [variant] 是**成员组合的下标**。存下标而不是 label 字符串：label 是给人看的
/// 文案，改一个字就会让所有旧记录失效；下标会随组合增减错位，所以读取时还要用
/// 实际的 `variants.length` 夹一次（见页面的 `_applyConfig`）。
class EBadgeXferConfig {
  const EBadgeXferConfig({
    this.variant = 0,
    this.videoQuality = kRoundVideoQuality,
    this.imageQuality = kStillImageQuality,
    this.videoRoundMask = true,
  });

  final int variant;
  final int videoQuality;

  /// 视频是否做圆外纯黑遮罩。默认**开**：圆屏设备上四角带内容很显眼。
  final bool videoRoundMask;

  /// 静态图片（0x81）的 JPEG 质量 1..100。
  final int imageQuality;

  EBadgeXferConfig copyWith({
    int? variant,
    int? videoQuality,
    int? imageQuality,
    bool? videoRoundMask,
  }) =>
      EBadgeXferConfig(
        variant: variant ?? this.variant,
        videoQuality: videoQuality ?? this.videoQuality,
        imageQuality: imageQuality ?? this.imageQuality,
        videoRoundMask: videoRoundMask ?? this.videoRoundMask,
      );

  Map<String, dynamic> toJson() => {
        'variant': variant,
        'videoQuality': videoQuality,
        'imageQuality': imageQuality,
        'videoRoundMask': videoRoundMask,
      };

  /// 逐字段兜底：某一项类型不对只丢那一项，不整份作废。
  factory EBadgeXferConfig.fromJson(Map<String, dynamic> json) {
    final v = json['variant'];
    final q = json['videoQuality'];
    final iq = json['imageQuality'];
    return EBadgeXferConfig(
      variant: v is num && v.toInt() >= 0 ? v.toInt() : 0,
      videoQuality: q is num ? q.toInt().clamp(1, 100) : kRoundVideoQuality,
      imageQuality: iq is num ? iq.toInt().clamp(1, 100) : kStillImageQuality,
      videoRoundMask: json['videoRoundMask'] is bool
          ? json['videoRoundMask'] as bool
          : true,
    );
  }
}

/// 把配置存到 app support 目录下一个小 JSON 文件，键是 `deviceId#pkg`。
///
/// 与 `EBadgeDebugConfigStore` 同形：静态读写、失败一律吞掉 —— 记不住最坏是回到
/// 默认档，不该让一次文件写把页面卡住。
class EBadgeXferConfigStore {
  EBadgeXferConfigStore._();

  static const _fileName = 'ebadge_xfer_config.json';

  static Map<String, EBadgeXferConfig>? _cache;
  static Future<Map<String, EBadgeXferConfig>>? _inflight;

  static String _key(String deviceId, int pkgType) => '$deviceId#$pkgType';

  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  static Future<Map<String, EBadgeXferConfig>> _all() async {
    final cached = _cache;
    if (cached != null) return cached;
    final pending = _inflight;
    if (pending != null) return pending;
    final future = _read();
    _inflight = future;
    try {
      return await future;
    } finally {
      _inflight = null;
    }
  }

  static Future<Map<String, EBadgeXferConfig>> _read() async {
    var map = <String, EBadgeXferConfig>{};
    try {
      final file = await _file();
      if (await file.exists()) {
        final raw = jsonDecode(await file.readAsString());
        if (raw is Map) {
          raw.forEach((k, v) {
            if (k is String && k.isNotEmpty && v is Map) {
              map[k] = EBadgeXferConfig.fromJson(
                v.map((a, b) => MapEntry(a.toString(), b)),
              );
            }
          });
        }
      }
    } catch (_) {
      // 文件不存在 / 坏了 —— 当成没记过。
    }
    _cache = map;
    return map;
  }

  /// 这台设备、这个功能包上次的配置；没记过就是默认值。
  static Future<EBadgeXferConfig> load(String deviceId, int pkgType) async {
    if (deviceId.isEmpty) return const EBadgeXferConfig();
    return (await _all())[_key(deviceId, pkgType)] ?? const EBadgeXferConfig();
  }

  static Future<void> save(
    String deviceId,
    int pkgType,
    EBadgeXferConfig config,
  ) async {
    if (deviceId.isEmpty) return;
    final map = Map<String, EBadgeXferConfig>.of(await _all());
    map[_key(deviceId, pkgType)] = config;
    _cache = map;
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode(
        map.map((k, v) => MapEntry(k, v.toJson())),
      ));
    } catch (_) {
      // 见类文档：存不下来最坏是下次回到默认。
    }
  }
}
