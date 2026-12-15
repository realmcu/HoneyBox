import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'ebadge_protocol.dart';

/// eBadge Wi-Fi 数据面：连设备 SoftAP + 裸 TCP 上传一批文件。
///
/// 与 BLE 控制面的分工：控制面负责握手（Offer / Decision / AP_INFO）和结果
/// （Progress / Done / Fail），本类只管「连热点 → 写 N×(14B EBXF + 正文) → 读 EBXR」。
///
/// **必须按设备上报的 IP/端口走**：固件的 AP 是 192.168.43.1:9000（老文档写
/// 192.168.4.1），且 AP 是按传输拉起的，连不上时先确认 0x13 是不是最新的。
class EBadgeWifiTransport {
  EBadgeWifiTransport({MethodChannel? channel})
      : _ch = channel ?? const MethodChannel('ebadge/wifi');

  final MethodChannel _ch;

  bool _joined = false;
  bool get joined => _joined;

  // ── STA：连设备热点 ──────────────────────────────────────────────────

  /// 连上 [ssid]。返回 null 表示成功，否则是给人看的失败原因。
  ///
  /// 原生侧连上后会 `bindProcessToNetwork`，让本进程的 `Socket.connect` 落到这张
  /// 无外网的热点上。副作用是**绑定期间 App 其它网络功能都会失败**，所以务必配对
  /// 调用 [leave]，并放在 finally 里。
  Future<String?> join({
    required String ssid,
    required String password,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    try {
      final bound = await _ch.invokeMethod<bool>('joinAp', {
        'ssid': ssid,
        'password': password,
        'timeoutMs': timeout.inMilliseconds,
      });
      _joined = true;
      if (bound != true) {
        // 连上了但没绑成功。不直接判失败 —— 万一默认路由碰巧可达还能传。
        return null;
      }
      return null;
    } on PlatformException catch (e) {
      _joined = false;
      return e.message ?? e.code;
    } on MissingPluginException {
      _joined = false;
      return '当前平台不支持连接指定 Wi-Fi（仅 Android）';
    }
  }

  Future<void> leave() async {
    _joined = false;
    try {
      await _ch.invokeMethod<void>('leaveAp');
    } catch (_) {}
  }

  // ── TCP：写 N 个文件，读 8B EBXR ────────────────────────────────────

  /// 按 §5.2 上传一批成员，返回设备的 EBXR 应答。
  ///
  /// 线格式：成员 0 的 14B 头 + 正文，紧跟成员 1 的头 + 正文……
  /// `file_id` 严格 0..N−1，`Σsize` 必须等于 Offer 的 SIZE（否则设备整批拒）。
  Future<EBadgeWifiResult> upload({
    required String ip,
    required int port,
    required List<EBadgeXferMember> members,
    void Function(int sent, int total)? onProgress,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration ackTimeout = const Duration(seconds: 30),
    int chunkSize = 8 * 1024,
  }) async {
    if (members.isEmpty) {
      return const EBadgeWifiResult.fail(EBadgeWifiFailure.socket,
          detail: '没有要上传的成员');
    }

    final total = members.fold<int>(0, (a, m) => a + m.body.length);
    var sent = 0;
    var headerSent = false;

    Socket? socket;
    try {
      socket = await Socket.connect(ip, port, timeout: connectTimeout);
    } catch (e) {
      return EBadgeWifiResult.fail(
        EBadgeWifiFailure.connect,
        totalBytes: total,
        detail: 'TCP 连接 $ip:$port 失败：$e',
      );
    }

    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    // 应答只有 8 字节且传完才来，但监听必须在写之前挂上 —— 设备校验失败会立刻
    // 回 EBXR 并关连接，那时我们可能还在写正文。
    final ackBuf = <int>[];
    final ackDone = Completer<void>();
    void settle() {
      if (!ackDone.isCompleted) ackDone.complete();
    }

    late StreamSubscription<Uint8List> sub;
    sub = socket.listen(
      (data) {
        ackBuf.addAll(data);
        if (ackBuf.length >= EBadgeXferAck.length) settle();
      },
      onError: (Object _) => settle(),
      onDone: settle,
      cancelOnError: true,
    );

    EBadgeWifiResult finish() {
      final raw = Uint8List.fromList(ackBuf);
      if (raw.isEmpty) {
        return EBadgeWifiResult.fail(
          sent >= total
              ? EBadgeWifiFailure.ackMissing
              : EBadgeWifiFailure.closedWhileSending,
          bytesSent: sent,
          totalBytes: total,
          headerSent: headerSent,
        );
      }
      if (raw.length < EBadgeXferAck.length) {
        return EBadgeWifiResult.fail(
          EBadgeWifiFailure.ackTruncated,
          bytesSent: sent,
          totalBytes: total,
          headerSent: headerSent,
          ackRaw: raw,
        );
      }
      final ack = EBadgeXferAck.parse(raw);
      if (ack == null) {
        return EBadgeWifiResult.fail(
          EBadgeWifiFailure.ackMalformed,
          bytesSent: sent,
          totalBytes: total,
          headerSent: headerSent,
          ackRaw: raw,
        );
      }
      return EBadgeWifiResult.ok(
        ack,
        bytesSent: sent,
        totalBytes: total,
        headerSent: headerSent,
      );
    }

    try {
      // 逐个成员：14B 头 + 正文，背靠背。
      for (var i = 0; i < members.length; i++) {
        final m = members[i];
        final header = EBadgeXferHeader.build(
          fileId: i,
          fileType: m.fileType,
          size: m.body.length,
          crc32: m.crc32,
        );
        socket.add(header);
        await socket.flush();
        headerSent = true;

        for (var o = 0; o < m.body.length; o += chunkSize) {
          final end =
              (o + chunkSize < m.body.length) ? o + chunkSize : m.body.length;
          socket.add(Uint8List.sublistView(m.body, o, end));
          await socket.flush();
          sent += end - o;
          onProgress?.call(sent, total);
        }
      }

      await ackDone.future.timeout(
        ackTimeout,
        onTimeout: () => throw TimeoutException('等待 EBXR 应答超时'),
      );
      return finish();
    } on TimeoutException catch (e) {
      if (ackBuf.isNotEmpty) return finish();
      return EBadgeWifiResult.fail(
        EBadgeWifiFailure.ackTimeout,
        bytesSent: sent,
        totalBytes: total,
        headerSent: headerSent,
        detail: '${e.message ?? "超时"}（设备侧 ack 落定限 30s）',
      );
    } on SocketException {
      if (ackBuf.isNotEmpty) return finish();
      return EBadgeWifiResult.fail(
        EBadgeWifiFailure.closedWhileSending,
        bytesSent: sent,
        totalBytes: total,
        headerSent: headerSent,
      );
    } catch (e) {
      return EBadgeWifiResult.fail(
        EBadgeWifiFailure.socket,
        bytesSent: sent,
        totalBytes: total,
        headerSent: headerSent,
        detail: '上传失败：$e',
      );
    } finally {
      await sub.cancel();
      try {
        await socket.close();
      } catch (_) {}
      socket.destroy();
    }
  }
}

/// [EBadgeWifiTransport.upload] 失败的**具体环节**。
enum EBadgeWifiFailure {
  none,

  /// TCP 连不上 —— 热点、IP、端口这一层的问题。
  connect,

  /// 设备在正文写完之前就关了连接（校验失败时设备直接 close）。
  closedWhileSending,

  /// 正文全部写出去了，但设备一个字节都没回。
  ackMissing,

  /// 设备回了 1–7 字节就关连接。
  ackTruncated,

  /// 回够 8 字节但 magic 不是 'EBXR'。
  ackMalformed,

  /// 等应答超时，连接还开着。
  ackTimeout,

  /// 其它 socket 异常。
  socket,
}

class EBadgeWifiResult {
  const EBadgeWifiResult.ok(
    this.ack, {
    this.bytesSent = 0,
    this.totalBytes = 0,
    this.headerSent = false,
  })  : failure = EBadgeWifiFailure.none,
        ackRaw = null,
        _detail = null;

  const EBadgeWifiResult.fail(
    this.failure, {
    this.bytesSent = 0,
    this.totalBytes = 0,
    this.headerSent = false,
    this.ackRaw,
    String? detail,
  })  : ack = null,
        _detail = detail;

  final EBadgeXferAck? ack;
  final EBadgeWifiFailure failure;
  final int bytesSent;
  final int totalBytes;
  final bool headerSent;
  final Uint8List? ackRaw;
  final String? _detail;

  /// 以设备的 EBXR 为准（`status == 0x00` 才是成功）。
  bool get succeed => ack?.succeed ?? false;

  String? get error =>
      failure == EBadgeWifiFailure.none ? null : '$_reasonText（$progressText）';

  String get progressText {
    if (failure == EBadgeWifiFailure.connect) return '未建立连接，0 字节发出';
    if (!headerSent) return '14B EBXF 头都没写出去';
    const head = '14B 头已发';
    if (totalBytes <= 0) return '$head，正文为空';
    if (bytesSent == 0) return '$head，正文 0/$totalBytes B（0%）';
    final pct = (bytesSent / totalBytes * 100).toStringAsFixed(1);
    return '$head，正文 $bytesSent/$totalBytes B（$pct%）';
  }

  String get _reasonText => switch (failure) {
        EBadgeWifiFailure.none => '',
        EBadgeWifiFailure.connect => _detail ?? 'TCP 连接失败',
        EBadgeWifiFailure.closedWhileSending =>
          '设备在正文写完前就关闭了连接 —— 校验失败时设备会直接 close',
        EBadgeWifiFailure.ackMissing => '正文已全部写出，但设备一个字节都没回就关闭了连接',
        EBadgeWifiFailure.ackTruncated =>
          '设备只回了 ${ackRaw?.length ?? 0} 字节就关闭连接（EBXR 需 ${EBadgeXferAck.length} 字节）：${_ackHex()}',
        EBadgeWifiFailure.ackMalformed =>
          '设备回了 ${ackRaw?.length ?? 0} 字节，但开头不是 EBXR（应为 45 42 58 52）：${_ackHex()}',
        EBadgeWifiFailure.ackTimeout => _detail ?? '等待 EBXR 应答超时',
        EBadgeWifiFailure.socket => _detail ?? 'socket 异常',
      };

  String _ackHex() {
    final r = ackRaw;
    if (r == null || r.isEmpty) return '(无)';
    return EBadgeCodec.hex(r, max: 16);
  }

  String describe() {
    if (failure != EBadgeWifiFailure.none) return error!;
    final a = ack;
    if (a == null) return '正文已全部写出，但没有 EBXR 可读（$progressText）';
    if (a.succeed) return 'EBXR 成功（$progressText）';
    return '${a.describe()}（$progressText）';
  }
}
