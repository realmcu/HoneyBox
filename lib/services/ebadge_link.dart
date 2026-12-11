import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'ebadge_protocol.dart';

/// 链路状态。
enum EBadgeLinkState {
  /// 还没挂载服务。
  idle,

  /// 正在找服务/订阅通知。
  attaching,

  /// 特征已订阅，可以收发。
  ready,

  /// 挂载失败（见日志里的原因）。
  failed,
}

/// eBadge 协议的 BLE 传输层 —— 独立于 [BleManager] 的 L1/L2 协议栈。
///
/// eBadge 的帧**没有 L1 层**：没有 CRC、没有 ACK、没有序号，靠 ATT 自己保证
/// 可靠；设备侧是字节流重组器，允许一次写被拆帧、一次通知挤多帧。所以这里
/// 只做三件事：找特征、按 MTU 分片写、跨 notify 拼包。
///
/// **订阅通知必须早于 MTU 协商**：设备在 GAP 连上后有 3000ms 认证窗口
/// （[kEBadgeAuthWindow]），而 `requestMtu` 在部分机型上要好几秒。这里把 MTU
/// 协商放到后台，`attach()` 一返回就能发登录帧。
class EBadgeLink {
  EBadgeLink({required this.deviceId, required this.deviceName});

  final String deviceId;
  final String deviceName;

  BluetoothDevice? _device;
  BluetoothCharacteristic? _rxWrite; // f48affc1 —— app 写
  BluetoothCharacteristic? _txNotify; // f48affc2 —— app 收
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothConnectionState>? _connSub;

  final _disconnectController = StreamController<void>.broadcast();

  /// 链路断开（ACL 掉了）。订阅方必须把它当成"这条连接的一切都已作废"：
  /// CCCD 归零、登录态消失、缓冲无意义。
  Stream<void> get onDisconnected => _disconnectController.stream;

  /// 设备当前**真的**连着。注意它和 [ready] 不是一回事：断开后特征对象仍在
  /// 缓存里，`ready` 会继续为 true —— 只看 `ready` 正是第二次连接丢登录的根因。
  bool get isConnected => _device?.isConnected ?? false;

  int _mtu = 23;
  bool _disposed = false;
  EBadgeLinkState _state = EBadgeLinkState.idle;

  /// 已发现并订阅成功。
  bool get ready => _rxWrite != null && _txNotify != null;

  EBadgeLinkState get state => ready ? EBadgeLinkState.ready : _state;

  int get mtu => _mtu;

  /// 单次 ATT 写的净荷上限。
  int get writeChunkSize {
    final c = _mtu - 3;
    return c < 1 ? 1 : c;
  }

  // ── 日志 ────────────────────────────────────────────────────────────

  final List<EBadgeLogEntry> _log = [];
  static const int _logLimit = 800;

  List<EBadgeLogEntry> get log => List.unmodifiable(_log);

  final _logController = StreamController<void>.broadcast();
  Stream<void> get onLogChanged => _logController.stream;

  final _frameController = StreamController<EBadgeFrame>.broadcast();

  /// 解析出的完整帧。各会话/页面据此等待自己的应答。
  Stream<EBadgeFrame> get frames => _frameController.stream;

  void _emit(EBadgeLogEntry e) {
    if (_disposed) return;
    // 同步打一份到 logcat：设备 3 秒认证窗口一到就断链，页面里的日志面板往往
    // 来不及看（连上就断时根本点不进日志）。debug 包直接 `adb logcat | grep
    // EBadgeLink` 就能拿到收发帧；release 下 kDebugMode=false，不会刷日志。
    if (kDebugMode) {
      debugPrint('EBadgeLink ${e.toPlainText().replaceAll('\n', ' ⏎ ')}');
    }
    _log.add(e);
    if (_log.length > _logLimit) {
      _log.removeRange(0, _log.length - _logLimit);
    }
    if (!_logController.isClosed) _logController.add(null);
  }

  void logInfo(String text, {String? detail}) =>
      _emit(EBadgeLogEntry.info(text, detail: detail));

  void logError(String text, {String? detail}) =>
      _emit(EBadgeLogEntry.error(text, detail: detail));

  void clearLog() {
    _log.clear();
    if (!_logController.isClosed) _logController.add(null);
  }

  // ── 接收缓冲 ────────────────────────────────────────────────────────

  final List<int> _rxBuf = [];

  // ── 连接 ────────────────────────────────────────────────────────────

  /// 找到 eBadge 服务并订阅通知。返回是否就绪。
  ///
  /// **每次连接都要走完整流程**：ACL 断开时 CCCD 会被系统复位，但特征对象仍留在
  /// `servicesList` 缓存里 —— 所以 [ready] 在重连后依然是 true。曾经这里
  /// `if (ready) return true;` 直接早退，结果第二次连接既不重新使能通知、也不
  /// 重新登录，设备 3 秒认证窗口一到就把链路踢了。
  ///
  /// 前提是 [deviceId] 对应的设备已由 BleManager 连上（本项目里 eBadge 设备共用
  /// 同一条物理连接，`BluetoothDevice` 按 remoteId 全局缓存）。
  Future<bool> attach() async {
    if (_disposed) return false;
    if (deviceId.isEmpty) {
      logError('设备未连接', detail: 'deviceId 为空');
      _state = EBadgeLinkState.failed;
      return false;
    }

    _state = EBadgeLinkState.attaching;
    try {
      _device = BluetoothDevice(remoteId: DeviceIdentifier(deviceId));

      // 先把上一次连接的痕迹全部清掉（重连时它们一律作废）。
      await _notifySub?.cancel();
      _notifySub = null;
      _rxWrite = null;
      _txNotify = null;
      _rxBuf.clear();

      // `connectedDeviceProvider` 可能比 GATT 就绪早一拍（扫描页刚连上就进来），
      // 给三次短等待；真断了才判失败 —— 判早了的代价是这一整条连接都拿不到登录帧。
      for (var i = 0; i < 3 && !_device!.isConnected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (!_device!.isConnected) {
        logError('设备链路未建立', detail: 'isConnected=false');
        _state = EBadgeLinkState.failed;
        return false;
      }

      var services = _device!.servicesList;
      if (services.isEmpty) {
        logInfo('服务表为空，重新发现服务…');
        // **必须带超时**：discoverServices() 在某些机型/固件组合上会一直不返回，
        // 那样 ensureAttached 的 _attaching 永远为真，页面就一直停在「连接中…」。
        await _device!.discoverServices().timeout(const Duration(seconds: 10),
            onTimeout: () {
          logError('发现服务超时', detail: '10s 内未返回，按失败处理');
          return <BluetoothService>[];
        });
        services = _device!.servicesList;
      }

      for (final s in services) {
        final su = s.uuid.toString().toLowerCase();
        if (su != EBadgeGatt.service && !su.contains('f48affc0')) continue;
        for (final c in s.characteristics) {
          final cu = c.uuid.toString().toLowerCase();
          if (cu.contains('f48affc1') &&
              (c.properties.write || c.properties.writeWithoutResponse)) {
            _rxWrite = c;
          }
          if (cu.contains('f48affc2') &&
              (c.properties.notify || c.properties.indicate)) {
            _txNotify = c;
          }
        }
      }

      if (!ready) {
        final have = <String>[
          if (_rxWrite != null) 'f48affc1',
          if (_txNotify != null) 'f48affc2',
        ];
        logError(
          '未找到 eBadge 服务特征',
          detail: '需要 ${EBadgeGatt.service} 下的 f48affc1(write)+'
              'f48affc2(notify)；当前只找到 '
              '${have.isEmpty ? "无" : have.join(" + ")}。'
              '共 ${services.length} 个服务。',
        );
        _state = EBadgeLinkState.failed;
        return false;
      }

      // 先订阅（认证窗口从这里开始算），MTU 随后在后台协商。
      // setNotifyValue 必须在**每条连接**上重做一次：它写的是 CCCD。
      await _txNotify!.setNotifyValue(true);
      _notifySub = _txNotify!.onValueReceived.listen(
        _onNotify,
        onError: (Object e) => logError('通知流异常', detail: '$e'),
      );
      _watchConnection();
      _mtu = 23; // 新连接按默认 MTU 起算，稍后在后台重新协商
      _state = EBadgeLinkState.ready;
      logInfo('eBadge 通道就绪（通知已重新使能）',
          detail: 'MTU=$_mtu(单写 $writeChunkSize B)');

      // MTU 协商**让开登录窗口**：设备只给 3 秒做完 F4→F3（或 F0→F1→F2→F3），
      // 而一次 MTU 交换（3 个 ATT 包）实测能把登录往返从 ~50ms 拖到 ~400ms ——
      // 在 3 秒预算里这是最不该花的时间。登录/绑定很快，1.2 秒后再谈 MTU 完全
      // 来得及（用户点选文件、建传输都在那之后）。
      unawaited(Future<void>.delayed(
        const Duration(milliseconds: 1200),
        () => _disposed ? null : _negotiateMtu(),
      ));
      return true;
    } catch (e) {
      logError('挂载 eBadge 服务失败', detail: '$e');
      _state = EBadgeLinkState.failed;
      return false;
    }
  }

  /// 盯住这条连接。一旦掉了就把通道标记为作废并广播 [onDisconnected] ——
  /// 会话据此清掉"已登录"，下次 [attach] 才会重新走完整流程。
  void _watchConnection() {
    _connSub?.cancel();
    final dev = _device;
    if (dev == null) return;
    _connSub = dev.connectionState.listen((s) {
      if (_disposed) return;
      if (s == BluetoothConnectionState.disconnected) _handleDisconnected();
    });
  }

  void _handleDisconnected() {
    if (_disposed) return;
    _connSub?.cancel();
    _connSub = null;
    _notifySub?.cancel();
    _notifySub = null;
    _rxWrite = null;
    _txNotify = null;
    _rxBuf.clear();
    _state = EBadgeLinkState.idle;
    _emit(EBadgeLogEntry.info('链路已断开：协议通道作废，重连后需重新订阅并登录'));
    if (!_disconnectController.isClosed) _disconnectController.add(null);
  }

  /// MTU 协商放到后台：成功就更新分片大小，失败沿用默认 23。
  Future<void> _negotiateMtu() async {
    final dev = _device;
    if (dev == null) return;
    try {
      final mtu = await dev.requestMtu(512).timeout(
            const Duration(seconds: 3),
            onTimeout: () => dev.mtuNow,
          );
      if (mtu > 0) _mtu = mtu;
      logInfo('MTU 协商完成', detail: 'MTU=$_mtu（单写 $writeChunkSize B）');
    } catch (e) {
      _mtu = dev.mtuNow;
      logInfo('MTU 协商跳过', detail: '$e；沿用 MTU=$_mtu');
    }
  }

  void _onNotify(List<int> data) {
    if (_disposed || data.isEmpty) return;
    final chunk = Uint8List.fromList(data);
    _rxBuf.addAll(chunk);
    _emit(EBadgeLogEntry.recvRaw(chunk));
    _drain();
  }

  void _drain() {
    while (_rxBuf.isNotEmpty) {
      final buf = Uint8List.fromList(_rxBuf);
      final r = EBadgeCodec.decode(buf);

      if (r.isOk) {
        _rxBuf.removeRange(0, r.consumed);
        final f = r.frame!;
        _emit(EBadgeLogEntry.recvFrame(f));
        if (!_frameController.isClosed) _frameController.add(f);
        continue;
      }

      switch (r.error!) {
        case EBadgeParseError.incomplete:
          return;
        case EBadgeParseError.badVersion:
        case EBadgeParseError.badMarker:
          _emit(EBadgeLogEntry.error(
            '帧同步失败，丢弃 1 字节',
            detail: '首字节 0x${buf[0].toRadixString(16).padLeft(2, '0')}'
                '（期望 ver=0x01、第 3 字节 0x80）；缓冲 ${_rxBuf.length}B',
          ));
          _rxBuf.removeRange(0, r.consumed);
        case EBadgeParseError.paramsTooLong:
          _emit(EBadgeLogEntry.error(
            '参数区超过设备上限，丢弃',
            detail: '声明 ${buf[3] | (buf[4] << 8)}B > $kEBadgeParamsMax B',
          ));
          _rxBuf.removeRange(0, r.consumed);
        case EBadgeParseError.tlvOverflow:
          _emit(EBadgeLogEntry.error(
            'TLV 长度越界，丢弃整帧',
            detail: EBadgeCodec.hex(
              Uint8List.sublistView(buf, 0, r.consumed),
              max: 64,
            ),
          ));
          _rxBuf.removeRange(0, r.consumed);
      }
    }
  }

  // ── 发送 ────────────────────────────────────────────────────────────

  /// 写一整帧，超过单写上限时切片连续写。
  Future<bool> send(Uint8List frame, String label) async {
    if (_disposed) return false;
    if (!ready) {
      logError('发送失败：通道未就绪', detail: label);
      return false;
    }
    _emit(EBadgeLogEntry.sendFrame(label, frame));
    try {
      await _writeAll(frame);
      return true;
    } catch (e) {
      logError('写入失败', detail: '$label — $e');
      return false;
    }
  }

  /// 写裸字节（0x02 SEND_FILE 的正文段用）。
  Future<bool> sendRaw(Uint8List bytes, String label) async {
    if (_disposed) return false;
    if (!ready) {
      logError('发送失败：通道未就绪', detail: label);
      return false;
    }
    _emit(EBadgeLogEntry.sendRaw(label, bytes));
    try {
      await _writeAll(bytes);
      return true;
    } catch (e) {
      logError('写入失败', detail: '$label — $e');
      return false;
    }
  }

  Future<void> _writeAll(Uint8List bytes) async {
    final char = _rxWrite!;
    final noRsp = char.properties.writeWithoutResponse;
    final size = writeChunkSize;
    for (var o = 0; o < bytes.length; o += size) {
      final end = (o + size < bytes.length) ? o + size : bytes.length;
      await char.write(
        Uint8List.sublistView(bytes, o, end),
        withoutResponse: noRsp,
      );
    }
  }

  // ── 释放 ────────────────────────────────────────────────────────────

  Future<void> dispose() async {
    _disposed = true;
    await _connSub?.cancel();
    _connSub = null;
    await _notifySub?.cancel();
    _notifySub = null;
    _rxWrite = null;
    _txNotify = null;
    _device = null;
    _rxBuf.clear();
    if (!_logController.isClosed) await _logController.close();
    if (!_frameController.isClosed) await _frameController.close();
    if (!_disconnectController.isClosed) await _disconnectController.close();
    debugPrint('EBadgeLink: disposed ($deviceName)');
  }
}

// ---------------------------------------------------------------------------
// 日志条目
// ---------------------------------------------------------------------------

enum EBadgeLogKind { send, recv, info, error }

class EBadgeLogEntry {
  EBadgeLogEntry._({
    required this.kind,
    required this.title,
    required this.at,
    this.detail,
    this.hex,
    this.violations = const [],
  });

  final EBadgeLogKind kind;
  final String title;
  final String? detail;
  final String? hex;
  final DateTime at;
  final List<EBadgeViolation> violations;

  bool get hasViolation => violations.isNotEmpty;

  factory EBadgeLogEntry.info(String text, {String? detail}) =>
      EBadgeLogEntry._(
        kind: EBadgeLogKind.info,
        title: text,
        detail: detail,
        at: DateTime.now(),
      );

  factory EBadgeLogEntry.error(String text, {String? detail}) =>
      EBadgeLogEntry._(
        kind: EBadgeLogKind.error,
        title: text,
        detail: detail,
        at: DateTime.now(),
      );

  factory EBadgeLogEntry.sendFrame(String label, Uint8List frame) {
    final cmd = frame.length > 1 ? frame[1] : 0;
    final decoded = EBadgeCodec.decode(frame);
    return EBadgeLogEntry._(
      kind: EBadgeLogKind.send,
      title: '0x${cmd.toRadixString(16).toUpperCase().padLeft(2, '0')} '
          '${EBadgeCmd.name(cmd)} → $label',
      detail: '${frame.length}B',
      hex: EBadgeCodec.hex(frame, max: 96),
      at: DateTime.now(),
      violations: decoded.isOk
          ? eBadgeValidate(decoded.frame!)
          : const <EBadgeViolation>[],
    );
  }

  factory EBadgeLogEntry.sendRaw(String label, Uint8List bytes) =>
      EBadgeLogEntry._(
        kind: EBadgeLogKind.send,
        title: label,
        detail: '${bytes.length}B 裸数据',
        hex: EBadgeCodec.hex(bytes, max: 96),
        at: DateTime.now(),
      );

  factory EBadgeLogEntry.recvRaw(Uint8List bytes) => EBadgeLogEntry._(
        kind: EBadgeLogKind.recv,
        title: 'notify ${bytes.length}B',
        hex: EBadgeCodec.hex(bytes, max: 96),
        at: DateTime.now(),
      );

  factory EBadgeLogEntry.recvFrame(EBadgeFrame f) => EBadgeLogEntry._(
        kind: EBadgeLogKind.recv,
        title: '0x${f.cmd.toRadixString(16).toUpperCase().padLeft(2, '0')} '
            '${f.cmdName}',
        detail: eBadgeDescribe(f),
        hex: EBadgeCodec.hex(f.raw, max: 96),
        at: DateTime.now(),
        violations: eBadgeValidate(f),
      );

  String get timeText {
    final h = at.hour.toString().padLeft(2, '0');
    final m = at.minute.toString().padLeft(2, '0');
    final s = at.second.toString().padLeft(2, '0');
    final ms = at.millisecond.toString().padLeft(3, '0');
    return '$h:$m:$s.$ms';
  }

  String toPlainText() {
    final arrow = switch (kind) {
      EBadgeLogKind.send => '→',
      EBadgeLogKind.recv => '←',
      EBadgeLogKind.info => 'ⓘ',
      EBadgeLogKind.error => '✗',
    };
    final flag = hasViolation ? ' [!协议违规]' : '';
    final sb = StringBuffer('$timeText $arrow $title$flag');
    if (detail != null && detail!.isNotEmpty) sb.write('  | $detail');
    if (hex != null) sb.write('\n           $hex');
    for (final v in violations) {
      sb.write('\n           ! ${v.hint}');
    }
    return sb.toString();
  }
}
