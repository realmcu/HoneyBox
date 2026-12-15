import 'dart:async';

import 'package:flutter/foundation.dart';

import 'ebadge_bind.dart';
import 'ebadge_link.dart';
import 'ebadge_protocol.dart';

/// 一台 Xpy 徽章的协议会话：链路 + 绑定/登录 + 最近一次状态快照。
///
/// 为什么要有个"会话对象"而不是每个页面自己 `EBadgeLink`：
///
/// - **设备只给 3 秒认证窗口**，登录必须在挂载后立刻发生。页面各建一份就会各等一次，
///   第二份必然超窗。
/// - **日志要跨页面保留**：调试工具的价值一半在日志，切页就清空等于白测。
/// - 电量/存储/系统信息这类慢变量被多个页面共用，缓存在这里才不会各查各的。
///
/// 页面只读它，不直接碰 [EBadgeLink]（个别需要原始帧的地方用 [link]）。
class EBadgeSession extends ChangeNotifier {
  EBadgeSession({required this.deviceId, required this.deviceName})
      : link = EBadgeLink(deviceId: deviceId, deviceName: deviceName) {
    bind = EBadgeBindSession(link: link, deviceId: deviceId);
    _bindSub = bind.changes.listen((_) => notifyListeners());
    // 链路掉了：本会话「已挂载 / 已登录」的判断全部作废。不这么做，第二次连接时
    // ensureAttached 会因为 _attached 仍为 true 而早退，连 F4 都不发，设备 3 秒
    // 认证窗口一到就断链（现象：第一连正常，第二连必掉）。
    _discSub = link.onDisconnected.listen((_) {
      _attached = false;
      bind.onDisconnected();
      notifyListeners();
    });
  }

  final String deviceId;
  final String deviceName;

  final EBadgeLink link;
  late final EBadgeBindSession bind;

  bool _attached = false;
  bool _attaching = false;
  String? _attachError;

  bool get attached => _attached && link.ready;
  bool get attaching => _attaching;
  String? get attachError => _attachError;

  /// 已登录才敢发业务命令（否则设备一律回 NOT_READY）。
  bool get authed => bind.state == EBadgeBindState.authed;

  // ── 最近一次状态快照（任意页面收到就更新，所有页面共享）─────────────
  EBadgeBattery? battery;
  EBadgeStorageInfo? storage;
  EBadgeApInfo? apInfo;
  EBadgeSysInfo? sysInfo;
  EBadgeScreenOff? screenOff;
  EBadgeAssetReport? asset;
  EBadgeStarInfo? starInfo;

  /// 最近一条 0x04 RESULT —— 无专用应答的命令（0x06/0x1D/0x1E/F5–F7）靠它给结论。
  EBadgeResult? lastResult;

  StreamSubscription<EBadgeFrame>? _frameSub;
  StreamSubscription<EBadgeBindState>? _bindSub;
  StreamSubscription<void>? _discSub;

  /// 挂载链路 + 立刻登录。幂等：重复调用只生效一次。
  ///
  /// [autoBind]：本地没有 token 时直接走一次 F0 绑定（见
  /// [EBadgeBindSession.autoLogin]）。设备页对 Xpy 设备用 true —— 不这么做，连接
  /// 会在 3 秒后被打断，用户来不及点「绑定与登录」。调试页则保持 false。
  Future<bool> ensureAttached({bool autoBind = false}) async {
    // 三个条件都要：挂过、特征在手、**而且这条 ACL 还连着**。
    // 只看前两个正是第二次连接不发 F4 的原因 —— 断开后特征对象仍在缓存里。
    if (_attached && link.ready && link.isConnected) return true;
    if (_attaching) return false;

    _attaching = true;
    _attachError = null;
    _attached = false; // 重挂期间一律按"没挂上"算，失败时也不会留下假状态
    // 新链路 = 设备侧旧登录态失效。先清掉，否则上一次没走完的 working 会一直显
    // 「登录中…」，直到这次 autoLogin 的结果回来。
    bind.onDisconnected();
    notifyListeners();
    try {
      final ok = await link.attach();
      if (!ok) {
        _attachError = '未能挂载 eBadge 服务（f48affc0）';
        bind.onDisconnected();
        return false;
      }
      _frameSub ??= link.frames.listen(_onFrame);
      _attached = true;
      // 必须在 3 秒窗口内：attach() 已把 MTU 协商推到后台，这里立刻发 F4
      // （或未绑定时发 F0）。
      unawaited(bind.autoLogin(bindIfUnbound: autoBind));
      return true;
    } finally {
      _attaching = false;
      notifyListeners();
    }
  }

  /// 设备主动上报的状态帧，收到就更新快照。
  void _onFrame(EBadgeFrame f) {
    switch (f.cmd) {
      case EBadgeCmd.d2hBattery:
        final v = EBadgeBattery.parse(f);
        if (v == null) return;
        battery = v;
        break;
      case EBadgeCmd.d2hStorageInfo:
        final v = EBadgeStorageInfo.parse(f);
        if (v == null) return;
        storage = v;
        break;
      case EBadgeCmd.d2hApInfo:
        final v = EBadgeApInfo.parse(f);
        if (v == null) return;
        apInfo = v;
        break;
      case EBadgeCmd.h2dSysInfo:
        final v = EBadgeSysInfo.parse(f);
        if (v == null) return;
        sysInfo = v;
        break;
      case EBadgeCmd.d2hScreenOffTime:
        final v = EBadgeScreenOff.parse(f);
        if (v == null) return;
        screenOff = v;
        break;
      case EBadgeCmd.d2hAssetReport:
        final v = EBadgeAssetReport.parse(f);
        if (v == null) return;
        asset = v;
        break;
      case EBadgeCmd.d2hStarWordsInfo:
        final v = EBadgeStarInfo.parse(f);
        if (v == null) return;
        starInfo = v;
        break;
      case EBadgeCmd.d2hResult:
        lastResult = EBadgeResult.parse(f);
        break;
      default:
        return;
    }
    notifyListeners();
  }

  /// 把常见查询一次发出去（0x17 电量 / 0x19 存储 / 0x07 系统信息 / 0x12 AP /
  /// 0x1C 熄屏 / 0x20 星语）。需要登录，未登录时只记录不发送。
  Future<void> queryAll() async {
    if (!link.ready) return;
    final frames = <(Uint8List, String)>[
      (EBadgeRequest.getBattery(), '查询电量'),
      (EBadgeRequest.getStorage(), '查询存储'),
      (EBadgeRequest.getApInfo(), '查询 AP'),
    ];
    if (authed) {
      frames.addAll([
        (EBadgeRequest.getSysInfo(), '查询系统信息'),
        (EBadgeRequest.getScreenOff(), '查询熄屏时间'),
        (EBadgeRequest.getStarWords(), '查询星语状态'),
      ]);
    }
    for (final (frame, label) in frames) {
      await link.send(frame, label);
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
  }

  /// 等某个 D→H 帧（可同时盯一个额外命令，比如等 AP_INFO 时接 0x04）。
  Future<Object> awaitFrame<T>({
    required int cmd,
    required T? Function(EBadgeFrame) parse,
    Duration timeout = const Duration(seconds: 5),
    int? extraCmd,
    Object? Function(EBadgeFrame)? extraParse,
  }) async {
    final got = Completer<Object>();
    final sub = link.frames.listen((f) {
      if (got.isCompleted) return;
      if (f.cmd == cmd) {
        final v = parse(f);
        if (v != null) got.complete(v as Object);
      } else if (extraCmd != null && f.cmd == extraCmd) {
        final v = extraParse?.call(f);
        if (v != null) got.complete(v);
      }
    });
    try {
      return await got.future.timeout(
        timeout,
        onTimeout: () => '等待 0x${cmd.toRadixString(16)} 超时'
            '（${timeout.inSeconds}s）',
      );
    } finally {
      await sub.cancel();
    }
  }

  /// 发一条「由 0x04 RESULT 应答」的命令并等结果（超时/发送失败返回 null）。
  Future<EBadgeResult?> command(
    Uint8List frame,
    String label, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final got = Completer<EBadgeResult?>();
    final sub =
        link.frames.where((f) => f.cmd == EBadgeCmd.d2hResult).listen((f) {
      final v = EBadgeResult.parse(f);
      if (v != null && !got.isCompleted) got.complete(v);
    });
    try {
      if (!await link.send(frame, label)) return null;
      return await got.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await sub.cancel();
    }
  }

  @override
  void dispose() {
    _discSub?.cancel();
    _discSub = null;
    _bindSub?.cancel();
    _bindSub = null;
    _frameSub?.cancel();
    _frameSub = null;
    bind.dispose();
    link.dispose();
    super.dispose();
  }
}
