// round_size_store.dart
//
// 「这台设备用 368 还是 480」的本地记忆 —— 记的是**视频**边长。
//
// 为什么按设备存而不是全局一个值：两种屏（低配 360 / 主线 466）在同一个工位上
// 同时存在，全局值会让"换到另一台机器时忘了改"变成一种极难发现的错误 —— 传过去
// 的图被缩放，而界面上一切正常。键用 BLE deviceId（Android 上是 MAC），与
// `DeviceTypeBindingStore` 同一个理由：设备名不可靠，MAC 才认得出同一台。

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'round_screen.dart';

/// 认不出的值一律落回 466（主线屏的口径）。
int normalizeRoundSize(int? v) =>
    kRoundVideoSizes.contains(v) ? v! : kRoundVideoSizes.last;

class RoundSizeStore {
  RoundSizeStore._();

  static const _fileName = 'round_sizes.json';

  static Map<String, int>? _cache;
  static Future<Map<String, int>>? _inflight;

  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  static Future<Map<String, int>> _load() async {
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

  static Future<Map<String, int>> _read() async {
    var map = <String, int>{};
    try {
      final file = await _file();
      if (await file.exists()) {
        final raw = jsonDecode(await file.readAsString());
        if (raw is Map) {
          raw.forEach((k, v) {
            if (k is String && k.isNotEmpty && v is num) {
              final size = v.toInt();
              if (kRoundVideoSizes.contains(size)) map[k] = size;
            }
          });
        }
      }
    } catch (_) {
      // 坏了 / 读不到 —— 当成没记过。
    }
    _cache = map;
    return map;
  }

  /// 这台设备上次选的边长；没记过返回默认（466）。
  static Future<int> sizeFor(String deviceId) async {
    if (deviceId.isEmpty) return kRoundVideoSizes.last;
    return (await _load())[deviceId] ?? kRoundVideoSizes.last;
  }

  static Future<void> bind(String deviceId, int size) async {
    if (deviceId.isEmpty) return;
    final v = normalizeRoundSize(size);
    final map = Map<String, int>.of(await _load());
    if (map[deviceId] == v) return;
    map[deviceId] = v;
    _cache = map;
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode(map));
    } catch (_) {
      // 见类文档：存不下来最坏是下次回到默认。
    }
  }
}
