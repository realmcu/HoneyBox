// scan_filter_store.dart
//
// 扫描页的筛选条件（过滤词 + 三个开关）按「应用」记住，下次进来直接复用。
//
// 为什么要按应用分别记：eBadge 与 Watch 共用同一个 ScanPage 实现，但筛选语义
// 完全不同（eBadge 默认只留名字里带 eBadge 的，Watch 还有 JW 候选与排序）。
// 用一张全局记录会把两边的状态互相串味 —— 「我明明只想看可连接的」在另一个应用里
// 被打开，现象是设备列表少了一半而没有任何提示。
//
// 存盘策略与 `DeviceTypeBindingStore` 同形：静态读写、失败一律吞掉、内存缓存一份。
// **写回是防抖的**：过滤词每敲一个字就变一次，逐字写盘既慢又会把「刚打一半」的
// 中间态落盘。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 扫描页可记住的筛选条件。
class ScanFilterState {
  const ScanFilterState({
    this.query = '',
    this.onlyConnectable = false,
    this.onlyNamed = false,
    this.sortBySignal = false,
  });

  final String query;
  final bool onlyConnectable;
  final bool onlyNamed;
  final bool sortBySignal;

  bool get isDefault =>
      query.isEmpty && !onlyConnectable && !onlyNamed && !sortBySignal;

  Map<String, dynamic> toJson() => {
        'query': query,
        'onlyConnectable': onlyConnectable,
        'onlyNamed': onlyNamed,
        'sortBySignal': sortBySignal,
      };

  /// 逐字段兜底：一条野值只该让那一项回默认，不该整份作废。
  factory ScanFilterState.fromJson(Map<String, dynamic> json) =>
      ScanFilterState(
        query: json['query'] is String ? json['query'] as String : '',
        onlyConnectable: json['onlyConnectable'] is bool
            ? json['onlyConnectable'] as bool
            : false,
        onlyNamed:
            json['onlyNamed'] is bool ? json['onlyNamed'] as bool : false,
        sortBySignal:
            json['sortBySignal'] is bool ? json['sortBySignal'] as bool : false,
      );

  @override
  bool operator ==(Object other) =>
      other is ScanFilterState &&
      other.query == query &&
      other.onlyConnectable == onlyConnectable &&
      other.onlyNamed == onlyNamed &&
      other.sortBySignal == sortBySignal;

  @override
  int get hashCode =>
      Object.hash(query, onlyConnectable, onlyNamed, sortBySignal);
}

/// 「应用 → 上一次的筛选条件」。
class ScanFilterStore {
  ScanFilterStore._();

  static const _fileName = 'scan_filters.json';

  static Map<String, ScanFilterState>? _cache;
  static Future<Map<String, ScanFilterState>>? _inflight;

  /// 关键：防抖定时器与「最后一次想写的值」。写完就清。
  static Timer? _saveTimer;
  static String? _pendingApp;
  static ScanFilterState? _pendingState;

  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  static Future<Map<String, ScanFilterState>> _load() async {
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

  static Future<Map<String, ScanFilterState>> _read() async {
    var map = <String, ScanFilterState>{};
    try {
      final file = await _file();
      if (await file.exists()) {
        final raw = jsonDecode(await file.readAsString());
        if (raw is Map) {
          raw.forEach((k, v) {
            if (k is String && k.isNotEmpty && v is Map) {
              map[k] = ScanFilterState.fromJson(Map<String, dynamic>.from(v));
            }
          });
        }
      }
    } catch (_) {
      // 文件坏了 / 读不到 —— 当成「没记过」。
    }
    _cache = map;
    return map;
  }

  /// 取 [app] 上次的条件；没记过或记的是默认值都返回 null（调用方用自己的默认）。
  static Future<ScanFilterState?> load(String app) async {
    if (app.isEmpty) return null;
    final saved = (await _load())[app];
    if (saved == null || saved.isDefault) return null;
    return saved;
  }

  /// 记住 [app] 的条件（防抖 400ms）。默认值等价于「没设过」，直接删掉。
  static void save(String app, ScanFilterState state) {
    if (app.isEmpty) return;
    _pendingApp = app;
    _pendingState = state;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), flush);
  }

  /// 立刻落盘（页面 dispose 时调用，避免最后一次改动被定时器吞掉）。
  static Future<void> flush() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    final app = _pendingApp;
    final state = _pendingState;
    _pendingApp = null;
    _pendingState = null;
    if (app == null || state == null) return;

    final map = Map<String, ScanFilterState>.of(await _load());
    if (state.isDefault) {
      if (map.remove(app) == null) return;
    } else {
      if (map[app] == state) return;
      map[app] = state;
    }
    _cache = map;
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode(
        map.map((k, v) => MapEntry(k, v.toJson())),
      ));
    } catch (_) {
      // 存不下来最坏是下次回默认条件，不该影响扫描本身。
    }
  }

  /// 仅测试用：清掉内存缓存/待写值。
  static void debugReset() {
    _cache = null;
    _inflight = null;
    _saveTimer?.cancel();
    _saveTimer = null;
    _pendingApp = null;
    _pendingState = null;
  }
}
