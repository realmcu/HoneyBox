import 'dart:async';
import 'dart:typed_data';

import 'ebadge_link.dart';
import 'ebadge_protocol.dart';

/// BLE 传文件的阶段（0x0A–0x0F 控制面 + GATT 0x0C/0x0D 数据面）。
enum EBadgeBleStage {
  idle,

  /// 已发 0x0A，等 0x0B（含 PKG_SIZE 协商）。
  waitDecision,

  /// 正在逐包发 0x0C，每包等一条 0x0D。
  sending,

  /// 数据发完，等 0x0E / 0x0F。
  waitDone,
  done,
  failed,
}

/// 走 BLE 的传文件（V1.5 §4.9，APP↔设备 GATT 径）。
///
/// 与 Wi-Fi 径的区别只在**数据面**：这条路径没有 TCP、没有 EBXR，靠
/// `0x0C`（FILE_HEAD+OFFSET+DATA）逐包停等 `0x0D` 应答，整批终态是 `0x0E/0x0F`。
/// 数据帧的净荷上限由设备在 0x0B 里协商（`PKG_SIZE`，通常 200）。
///
/// 适用场景：小文件、或 V1.7 之后 0x81 静态图片改走蓝牙的通道分工。
class EBadgeBleTransfer {
  EBadgeBleTransfer({required this.link, this.onStage, this.onBytes});

  final EBadgeLink link;
  final void Function(EBadgeBleStage stage, String? detail)? onStage;

  /// 字节层面的进度（已发 / 总数）。页面拿它画进度条 —— stage 只说明"在发"，
  /// 而 BLE 逐包停等可能要走几分钟，只看文字看不出走了多少。
  final void Function(int sent, int total)? onBytes;

  EBadgeBleStage _stage = EBadgeBleStage.idle;
  EBadgeBleStage get stage => _stage;

  int _sent = 0;
  int _total = 0;
  int _pkgSize = 200;
  int get pkgSize => _pkgSize;

  void _to(EBadgeBleStage s, [String? detail]) {
    _stage = s;
    onStage?.call(s, detail);
  }

  String get progressText {
    if (_total <= 0) return '未开始';
    final pct = (_sent / _total * 100).toStringAsFixed(1);
    return '已发 $_sent/$_total B（$pct%），单包 $_pkgSize B';
  }

  /// 跑一次 BLE 传文件。返回 null 表示成功，否则是失败原因。
  Future<String?> run({
    required int pkgType,
    required List<EBadgeXferMember> members,
    int isVip = 0,
    Duration decisionTimeout = const Duration(seconds: 10),
    Duration ackTimeout = const Duration(seconds: 6),
  }) async {
    if (!link.ready) {
      const msg = 'BLE 通道未就绪，无法发起蓝牙传文件';
      link.logError(msg);
      _to(EBadgeBleStage.failed, msg);
      return msg;
    }
    if (members.isEmpty) {
      const msg = '没有要传的成员';
      _to(EBadgeBleStage.failed, msg);
      return msg;
    }

    _total = members.fold<int>(0, (a, m) => a + m.body.length);
    _sent = 0;

    final failed = Completer<EBadgeTransferFail>();
    final failSub = link.frames
        .where((f) => f.cmd == EBadgeCmd.d2hBtFail)
        .map(EBadgeTransferFail.parse)
        .where((f) => f != null)
        .cast<EBadgeTransferFail>()
        .listen((f) {
      if (!failed.isCompleted) failed.complete(f);
    });

    try {
      return await _run(
        pkgType: pkgType,
        members: members,
        isVip: isVip,
        decisionTimeout: decisionTimeout,
        ackTimeout: ackTimeout,
        deviceFailed: failed.future,
      );
    } finally {
      await failSub.cancel();
    }
  }

  Future<String?> _run({
    required int pkgType,
    required List<EBadgeXferMember> members,
    required int isVip,
    required Duration decisionTimeout,
    required Duration ackTimeout,
    required Future<EBadgeTransferFail> deviceFailed,
  }) async {
    // ── 1. 0x0A OFFER ─────────────────────────────────────────────────
    _to(EBadgeBleStage.waitDecision, '等待设备同意（0x0B）');
    final last = members.last;
    final offer = EBadgeRequest.btOffer(
      digest: eBadgeMd5(last.body),
      pkgType: pkgType,
      num: members.length,
      size: _total,
      isVip: isVip,
    );
    if (!await link.send(
      offer,
      '${EBadgePkgType.name(pkgType)} NUM=${members.length} Σ${_total}B '
      '末文件=${eBadgeHexDigest(eBadgeMd5(last.body))}',
    )) {
      return _fail('0x0A 发送失败');
    }

    // ── 2. 0x0B DECISION ──────────────────────────────────────────────
    final dec = await _await<EBadgeBtDecision>(
      cmd: EBadgeCmd.d2hBtDecision,
      parse: EBadgeBtDecision.parse,
      timeout: decisionTimeout,
      deviceFailed: deviceFailed,
      what: '蓝牙传文件确认(0x0B)',
    );
    if (dec is String) return _fail(dec);
    final d = dec as EBadgeBtDecision;
    if (!d.accepted) {
      final why = d.reason == null
          ? EBadgeDecision.name(d.decision)
          : '${EBadgeDecision.name(d.decision)} / '
              '${EBadgeXferError.name(d.reason!)}';
      return _fail('设备未同意蓝牙传文件：$why');
    }
    if (d.pkgSize != null && d.pkgSize! > 0) {
      // 留出 TLV 头（3B）+ OFFSET TLV（7B）+ 首包 FILE_HEAD（17B）的余量。
      _pkgSize = d.pkgSize!;
      link.logInfo('设备协商单包净荷 PKG_SIZE=$_pkgSize');
    }

    // ── 3. 数据面：逐成员、逐包停等 ───────────────────────────────────
    _to(EBadgeBleStage.sending, progressText);
    for (var i = 0; i < members.length; i++) {
      final m = members[i];
      final head = EBadgeXferHeader.build(
        fileId: i,
        fileType: m.fileType,
        size: m.body.length,
        crc32: m.crc32,
      );

      var offset = 0;
      while (offset < m.body.length) {
        final isFirst = offset == 0;
        // 首包要挤下 14B 头，所以正文少发一点；后续包用满 PKG_SIZE。
        final room = isFirst ? _pkgSize - EBadgeXferHeader.length : _pkgSize;
        final take = (room <= 0) ? m.body.length : room;
        final end =
            (offset + take < m.body.length) ? offset + take : m.body.length;

        final frame = EBadgeRequest.btData(
          fileHead: isFirst ? head : null,
          offset: offset,
          data: Uint8List.sublistView(m.body, offset, end),
        );
        if (!await link.send(
            frame, '文件 $i ${m.label} offset=$offset ${end - offset}B')) {
          return _fail('0x0C 发送失败（offset=$offset）');
        }

        // 停等：每个数据包都由设备回一条 0x0D。
        final ack = await _await<EBadgeBtProgress>(
          cmd: EBadgeCmd.d2hBtProgress,
          parse: EBadgeBtProgress.parse,
          timeout: ackTimeout,
          deviceFailed: deviceFailed,
          what: '数据确认(0x0D)',
        );
        if (ack is String) return _fail(ack);

        _sent += end - offset;
        onBytes?.call(_sent, _total);
        offset = end;
        _to(EBadgeBleStage.sending, progressText);
      }
    }

    // ── 4. 0x0E / 0x0F ────────────────────────────────────────────────
    _to(EBadgeBleStage.waitDone, '等待设备入库（0x0E）');
    final done = await _await<EBadgeBtDone>(
      cmd: EBadgeCmd.d2hBtDone,
      parse: EBadgeBtDone.parse,
      timeout: const Duration(seconds: 20),
      deviceFailed: deviceFailed,
      what: '入库结果(0x0E)',
    );
    if (done is String) return _fail(done);
    final dn = done as EBadgeBtDone;
    _to(
      EBadgeBleStage.done,
      '${dn.describe()}${dn.alreadyExists ? '（设备已持有，未传正文）' : ''}',
    );
    return null;
  }

  String _fail(String msg) {
    final full = _total > 0 ? '$msg\n$progressText' : msg;
    link.logError('蓝牙传文件中止', detail: full);
    _to(EBadgeBleStage.failed, full);
    return full;
  }

  Future<Object> _await<T>({
    required int cmd,
    required T? Function(EBadgeFrame) parse,
    required Duration timeout,
    required Future<EBadgeTransferFail> deviceFailed,
    required String what,
  }) async {
    final got = Completer<T>();
    final sub = link.frames.where((f) => f.cmd == cmd).listen((f) {
      final v = parse(f);
      if (v != null && !got.isCompleted) got.complete(v);
    });
    try {
      return await Future.any<Object>([
        got.future.then<Object>((v) => v as Object),
        deviceFailed.then<Object>((f) => '设备报告失败：'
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
