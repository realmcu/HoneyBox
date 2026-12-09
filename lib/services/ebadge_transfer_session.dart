import 'dart:async';

import 'ebadge_link.dart';
import 'ebadge_protocol.dart';
import 'ebadge_wifi_transport.dart';
import 'package:flutter/foundation.dart';

/// 传文件/OTA 会话所处阶段。调试页据此显示进度，也决定失败时清理什么。
enum EBadgeXferStage {
  idle,

  /// 已发 Offer，等 decision（0x11 / 0xE1）。
  waitDecision,

  /// 已同意，等 0x13 AP_INFO（设备可能在 WAIT_AP 里等射频）。
  waitApInfo,

  /// 正在连设备 SoftAP。
  joiningAp,

  /// TCP 已连，正在写 N 个 14B EBXF 头 + 正文。
  uploading,

  /// 正文已传完，等 BLE 0x15 / 0xE5 的业务结论。
  waitDone,

  done,
  failed,
}

/// 这条会话是「传素材」还是「升级 8711F」。
///
/// 两者时序完全一致，只差五个 cmd 号；差异还有：OTA 的 Offer 是 **V1.4 布局**
/// （0x03=SIZE、0x04=CRC32），而文件 Offer 是 V1.6 布局（0x03=NUM、0x04=SIZE）。
enum EBadgeXferKind {
  file(
    '传文件',
    offerCmd: EBadgeCmd.h2dTransferOffer,
    decisionCmd: EBadgeCmd.d2hTransferDecision,
    progressCmd: EBadgeCmd.d2hTransferProgress,
    doneCmd: EBadgeCmd.d2hTransferDone,
    failCmd: EBadgeCmd.d2hTransferFail,
  ),
  ota(
    'OTA',
    offerCmd: EBadgeCmd.h2dOtaOffer,
    decisionCmd: EBadgeCmd.d2hOtaDecision,
    progressCmd: EBadgeCmd.d2hOtaProgress,
    doneCmd: EBadgeCmd.d2hOtaDone,
    failCmd: EBadgeCmd.d2hOtaFail,
  );

  const EBadgeXferKind(
    this.label, {
    required this.offerCmd,
    required this.decisionCmd,
    required this.progressCmd,
    required this.doneCmd,
    required this.failCmd,
  });

  final String label;
  final int offerCmd;
  final int decisionCmd;
  final int progressCmd;
  final int doneCmd;
  final int failCmd;
}

/// §5 的 Wi-Fi 传文件时序编排（也用于 0xE0 OTA）。
///
/// 会话一次性：一个实例跑一次 [run]。设备侧同样只允许单会话（文件/同屏/OTA 互斥），
/// 复用实例只会让状态更难对齐。
/// 正在跑的 Wi-Fi 传文件数。
///
/// 用来区分"用户真的断开"和"Wi-Fi 传输期间天线被设备让走导致的 BLE 掉链" ——
/// 后者是预期内的：固件 `ebadge_port_antenna.c:95` 明写 BLE is off air until
/// release，手机侧 ACL 会被超时回收。根页据此换一句提示，而不是笼统说"设备已断开"。
final ValueNotifier<int> eBadgeWifiXferInFlight = ValueNotifier<int>(0);

class EBadgeTransferSession {
  EBadgeTransferSession({
    required this.link,
    required this.wifi,
    this.onStage,
    this.onBytes,
    this.kind = EBadgeXferKind.file,
  });

  final EBadgeLink link;
  final EBadgeWifiTransport wifi;
  final EBadgeXferKind kind;
  final void Function(EBadgeXferStage stage, String? detail)? onStage;

  /// 字节层面的进度（已发 / 总数），页面拿它画进度条。
  final void Function(int sent, int total)? onBytes;

  EBadgeXferStage _stage = EBadgeXferStage.idle;
  EBadgeXferStage get stage => _stage;

  int _sent = 0;
  int _total = 0;
  int? _deviceRecv;

  String get progressText {
    if (_total <= 0) return '未开始传输正文';
    final pct = (_sent / _total * 100).toStringAsFixed(1);
    final mine = '本机已发 $_sent/$_total B（$pct%）';
    final dev = _deviceRecv;
    if (dev == null) return '$mine；设备未上报进度';
    if (dev == _sent) return '$mine；设备确认收到 $dev B';
    return '$mine；设备只确认收到 $dev B（差 ${_sent - dev} B）';
  }

  void _to(EBadgeXferStage s, [String? detail]) {
    _stage = s;
    onStage?.call(s, detail);
  }

  /// 跑一次传文件。返回 null 表示成功，否则是失败原因（已同时写进 link 日志）。
  ///
  /// [members] 是**整批**成员（NUM = members.length）。Offer 的 NAME 取**末成员**
  /// 的 16B MD5 —— 这是固件对"多文件名单编码"缺省的裁决。
  Future<String?> run({
    required int pkgType,
    required List<EBadgeXferMember> members,
    int isVip = 0,
    int from = 0,
    String? peerName,
    Duration decisionTimeout = const Duration(seconds: 35),
  }) async {
    if (!link.ready) {
      final msg = 'BLE 通道未就绪，无法发起${kind.label}';
      link.logError(msg);
      _to(EBadgeXferStage.failed, msg);
      return msg;
    }
    if (members.isEmpty) {
      const msg = '没有要传的成员（NUM 至少 1）';
      _to(EBadgeXferStage.failed, msg);
      return msg;
    }

    _total = members.fold<int>(0, (a, m) => a + m.body.length);
    _sent = 0;
    _deviceRecv = null;

    // 设备任何阶段失败都走 FAIL 命令，整个会话期间都盯着它。
    final failed = Completer<EBadgeTransferFail>();
    final failSub = link.frames
        .where((f) => f.cmd == kind.failCmd)
        .map(EBadgeTransferFail.parse)
        .where((f) => f != null)
        .cast<EBadgeTransferFail>()
        .listen((f) {
      if (!failed.isCompleted) failed.complete(f);
    });

    final progSub = link.frames
        .where((f) => f.cmd == kind.progressCmd)
        .map(EBadgeProgress.parse)
        .where((p) => p != null)
        .cast<EBadgeProgress>()
        .listen((p) {
      _deviceRecv = p.recv;
      if (_total <= 0 && p.total > 0) _total = p.total;
      if (_stage == EBadgeXferStage.uploading) {
        _to(EBadgeXferStage.uploading, progressText);
      }
    });

    try {
      return await _run(
        pkgType: pkgType,
        members: members,
        isVip: isVip,
        from: from,
        peerName: peerName,
        decisionTimeout: decisionTimeout,
        deviceFailed: failed.future,
      );
    } finally {
      await failSub.cancel();
      await progSub.cancel();
      // 无论成败都解绑进程网络，否则 App 之后所有请求都会往一张已消失的网上发。
      await wifi.leave();
    }
  }

  Future<String?> _run({
    required int pkgType,
    required List<EBadgeXferMember> members,
    required int isVip,
    required int from,
    required String? peerName,
    required Duration decisionTimeout,
    required Future<EBadgeTransferFail> deviceFailed,
  }) async {
    // ── 1. Offer ──────────────────────────────────────────────────────
    _to(EBadgeXferStage.waitDecision, '等待设备自检并回复');

    final last = members.last;
    final offer = switch (kind) {
      EBadgeXferKind.file => EBadgeRequest.transferOffer(
          digest: eBadgeMd5(last.body),
          pkgType: pkgType,
          num: members.length,
          size: _total,
          isVip: isVip,
          from: from,
          peerName: peerName,
        ),
      // OTA 是单文件 + V1.4 布局，没有 NUM/IS_VIP/FROM。
      EBadgeXferKind.ota => EBadgeRequest.otaOffer(
          digest: eBadgeMd5(last.body),
          size: last.body.length,
          crc32: last.crc32,
        ),
    };
    final label = kind == EBadgeXferKind.ota
        ? '${eBadgeHexDigest(eBadgeMd5(last.body))} BIN ${last.body.length}B '
            'crc32=0x${last.crc32.toRadixString(16).padLeft(8, '0')}'
        : '${EBadgePkgType.name(pkgType)} NUM=${members.length} '
            'Σ${_total}B 末文件=${eBadgeHexDigest(eBadgeMd5(last.body))}';
    if (!await link.send(offer, label)) {
      return _fail('Offer 发送失败');
    }

    // ── 2. Decision ───────────────────────────────────────────────────
    final gate = await _awaitGo(
      deviceFailed: deviceFailed,
      timeout: decisionTimeout,
    );
    if (gate is String) return _fail(gate);

    final earlyAp = gate is EBadgeApInfo ? gate : null;
    if (gate is EBadgeTransferDecision && !gate.accepted) {
      final why = gate.reason == null
          ? EBadgeDecision.name(gate.decision)
          : '${EBadgeDecision.name(gate.decision)} / '
              '${EBadgeXferError.name(gate.reason!)}'
              '${EBadgeXferError.hint(gate.reason!).isEmpty ? '' : '（${EBadgeXferError.hint(gate.reason!)}）'}';
      return _fail('设备未同意${kind.label}：$why');
    }

    // ── 3. AP_INFO ────────────────────────────────────────────────────
    // 设备的 AP 是**按传输拉起**的（最长 ~25s 才 ready）。AP 未就绪时它回
    // 0x04 NOT_READY —— 这不是失败，补发 0x12 重试即可。这里给 30s 上限，
    // 覆盖固件 XS_WAIT_AP(15s) + 射频 bring-up 的余量。
    Object apResult;
    if (earlyAp != null) {
      _to(EBadgeXferStage.waitApInfo, '热点信息已替代同意一并收到');
      apResult = earlyAp;
    } else {
      _to(EBadgeXferStage.waitApInfo, '等待设备上报热点信息');
      apResult = await _waitApInfo(deviceFailed: deviceFailed);
      if (apResult is String) return _fail(apResult);
    }
    final ap = apResult as EBadgeApInfo;
    if (ap.proto != 0x01) {
      return _fail('设备上报的数据面协议 proto=0x'
          '${ap.proto.toRadixString(16).padLeft(2, '0')}，只支持 0x01 裸 TCP');
    }

    // ── 4. 连热点 ─────────────────────────────────────────────────────
    // 从这里起天线归 Wi-Fi，BLE 会停播 —— 计数给根页用（见 eBadgeWifiXferInFlight）。
    eBadgeWifiXferInFlight.value += 1;
    try {
      return await _runWifiTail(ap, members, deviceFailed, progressText);
    } finally {
      eBadgeWifiXferInFlight.value -= 1;
    }
  }

  /// Wi-Fi 阶段：连热点 → TCP 上传 → 等结论。抽出来只为给上面那段 try/finally 腾位置。
  Future<String?> _runWifiTail(
    EBadgeApInfo ap,
    List<EBadgeXferMember> members,
    Future<EBadgeTransferFail> deviceFailed,
    String progressText,
  ) async {
    _to(EBadgeXferStage.joiningAp, '连接 ${ap.ssid}');
    final joinErr = await wifi.join(
      ssid: ap.ssid,
      password: ap.password,
      timeout: const Duration(seconds: 60),
    );
    if (joinErr != null) return _fail('连接设备热点失败：$joinErr');
    link.logInfo('已连上设备热点 ${ap.ssid}',
        detail: '${ap.ipv4}:${ap.port} '
            '${ap.isOpen ? "Open" : "WPA2-PSK"} ch=${ap.channel}');

    // ── 5. TCP 上传 ───────────────────────────────────────────────────
    _to(EBadgeXferStage.uploading, progressText);
    final up = await wifi.upload(
      ip: ap.ipv4,
      port: ap.port,
      members: members,
      onProgress: (sent, total) {
        _sent = sent;
        _total = total;
        onBytes?.call(sent, total);
        _to(EBadgeXferStage.uploading, progressText);
      },
    );
    link.logInfo('TCP 上传结束', detail: up.describe());
    if (!up.succeed) return _fail('数据面上传失败：${up.describe()}');

    // ── 6. 等 BLE 结论 ────────────────────────────────────────────────
    //
    // **天线是独占的**：固件 `ebadge_port_antenna.c:95` 原话
    // "BT -> WIFI; BLE is off air until release" —— Wi-Fi 数据面一开，设备把
    // 天线让给 Wi-Fi，BLE 停播，手机侧基本必然 GATT 超时掉链（Android
    // status=8）。这时 0x15/0xE5 永远不会到，但数据面已经用 EBXR 确认过收妥，
    // 把 EBXR 当结论；否则一次**成功**的传输会被报成"等待入库结果超时"。
    _to(EBadgeXferStage.waitDone,
        kind == EBadgeXferKind.ota ? '等待设备校验并升级' : '等待设备入库');
    if (!link.isConnected) return _doneOnAckAlone();

    final doneResult = await _await<Object>(
      cmd: kind.doneCmd,
      parse: kind == EBadgeXferKind.ota
          ? EBadgeOtaDone.parse
          : EBadgeXferDone.parse,
      timeout: const Duration(seconds: 20),
      deviceFailed: deviceFailed,
      what: kind == EBadgeXferKind.ota ? '升级结果' : '入库结果',
    );
    if (doneResult is String) {
      // 等的这 20 秒里掉链 —— 同样是"结论拿不到，但数据面已经收妥"。
      if (!link.isConnected) return _doneOnAckAlone();
      return _fail(doneResult);
    }

    _to(
      EBadgeXferStage.done,
      switch (doneResult) {
        EBadgeOtaDone d => d.describe(),
        EBadgeXferDone d => d.describe(),
        _ => '$doneResult',
      },
    );
    return null;
  }

  /// 数据面 EBXR 已经成功、但 BLE 结论（0x15/0xE5）拿不到时的收尾。
  ///
  /// 只在 [EBadgeXferKind.file] 的 Wi-Fi 径上可能发生：设备把天线让给 Wi-Fi 后
  /// BLE 停播，手机侧的 ACL 会被超时回收。**不能**因此判失败 —— EBXR 的
  /// status/reason 就是数据面自己的收包结论，而设备侧入库失败的场景本来也会先回
  /// EBXR 失败或 0x16。
  String? _doneOnAckAlone() {
    link.logInfo('BLE 已断开（Wi-Fi 传输期间天线让给 Wi-Fi），按数据面 EBXR 判定成功');
    _to(EBadgeXferStage.done, '数据面 EBXR 成功；BLE 已断开，未收到 0x15/0xE5');
    return null;
  }

  /// 等 AP_INFO：先等设备主动上报，超时补发 0x12；收到 0x04 就判断是不是
  /// NOT_READY/BUSY，NOT_READY 隔 1s 重试，直到 [deadline]。
  Future<Object> _waitApInfo({
    required Future<EBadgeTransferFail> deviceFailed,
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    String? lastNote;

    while (DateTime.now().isBefore(deadline)) {
      final r = await _await<Object>(
        cmd: EBadgeCmd.d2hApInfo,
        parse: EBadgeApInfo.parse,
        timeout: const Duration(seconds: 5),
        deviceFailed: deviceFailed,
        what: 'AP 信息',
        // 0x04 也在这里收：设备 AP 没起来时就是这么答的。
        extraCmd: EBadgeCmd.d2hResult,
        extraParse: EBadgeResult.parse,
      );
      if (r is EBadgeApInfo) return r;
      if (r is EBadgeResult) {
        lastNote = '设备回 ${EBadgeResultCode.name(r.code)}';
        if (r.code == EBadgeResultCode.busy) {
          return '设备忙：${EBadgeResultCode.name(r.code)}';
        }
      } else {
        lastNote = '$r';
      }
      link.logInfo('AP 未就绪，补发 0x12 重试', detail: lastNote);
      await link.send(EBadgeRequest.getApInfo(), '补查 AP 信息');
      await Future<void>.delayed(const Duration(milliseconds: 900));
    }
    return '等待 AP 信息超时（30s）：${lastNote ?? '设备一直没有上报 0x13'}';
  }

  String _fail(String msg) {
    final full = _total > 0 ? '$msg\n$progressText' : msg;
    link.logError('${kind.label}中止', detail: full);
    _to(EBadgeXferStage.failed, full);
    return full;
  }

  /// 等「可以往下走」的信号。三态：DECISION / AP_INFO / 失败原因。
  ///
  /// OTA 额外容忍设备跳过 0xE1 直接回 0x13（历史固件就是这么实现的）。
  Future<Object> _awaitGo({
    required Future<EBadgeTransferFail> deviceFailed,
    required Duration timeout,
  }) async {
    final apMeansYes = kind == EBadgeXferKind.ota;
    final got = Completer<Object>();
    final sub = link.frames.listen((f) {
      if (got.isCompleted) return;
      if (f.cmd == kind.decisionCmd) {
        final v = EBadgeTransferDecision.parse(f);
        if (v != null) got.complete(v);
      } else if (apMeansYes && f.cmd == EBadgeCmd.d2hApInfo) {
        final v = EBadgeApInfo.parse(f);
        if (v != null) {
          link.logInfo('设备跳过 0xE1 直接回了 AP_INFO，按同意处理');
          got.complete(v);
        }
      }
    });
    try {
      return await Future.any<Object>([
        got.future,
        deviceFailed.then<Object>((f) => '设备报告${kind.label}失败：'
            '${EBadgeXferError.name(f.reason)}'
            '${f.detail == null ? "" : " (${f.detail})"}'),
      ]).timeout(
        timeout,
        onTimeout: () => '等待${kind.label}确认超时（${timeout.inSeconds}s）',
      );
    } finally {
      await sub.cancel();
    }
  }

  /// 等一个 D→H 帧。可选再盯一个额外命令（AP_INFO 需要同时接 0x04）。
  Future<Object> _await<T>({
    required int cmd,
    required T? Function(EBadgeFrame) parse,
    required Duration timeout,
    required Future<EBadgeTransferFail> deviceFailed,
    required String what,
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
      return await Future.any<Object>([
        got.future,
        deviceFailed.then<Object>((f) => '设备报告${kind.label}失败：'
            '${EBadgeXferError.name(f.reason)}'
            '${f.detail == null ? "" : " (${f.detail})"}'),
      ]).timeout(
        timeout,
        onTimeout: () => '等待$what超时（${timeout.inSeconds}s）',
      );
    } finally {
      await sub.cancel();
    }
  }
}
