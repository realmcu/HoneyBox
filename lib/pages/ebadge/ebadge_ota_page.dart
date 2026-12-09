import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import '../../services/ebadge_transfer_session.dart';
import '../../services/ebadge_wifi_transport.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 8711F 固件升级（0xE0–0xE6，协议外私有号段）。
///
/// Offer 沿用 **V1.4 布局**（0x03=SIZE、0x04=CRC32，与 0x10 的 V1.6 布局不同），
/// type 恒为 BIN；数据面与传文件共用同一条 TCP 通道，14B EBXF 头里 file_id 只能是 0。
class EBadgeOtaPage extends StatelessWidget {
  const EBadgeOtaPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: 'OTA 升级',
        deviceName: deviceName,
        deviceId: deviceId,
        body: (_, session) => _OtaBody(session: session),
      );
}

class _OtaBody extends StatefulWidget {
  const _OtaBody({required this.session});
  final EBadgeSession session;

  @override
  State<_OtaBody> createState() => _OtaBodyState();
}

class _OtaBodyState extends State<_OtaBody> {
  String? _name;
  Uint8List? _body;
  bool _busy = false;

  /// 字节进度（进度条用）。
  int _sentBytes = 0;
  int _totalBytes = 0;
  String? _note;

  EBadgeSession get _s => widget.session;

  Future<void> _pick() async {
    final res = await FilePicker.platform.pickFiles(
      // 不要 withData: true —— 升级包本身就有几十 MB，插件会把它整份读进内存
      // 再跨通道复制一遍（OOM 的典型来源）。只拿路径，下面自己读一次。
      withData: false,
      type: FileType.any,
    );
    if (res == null || res.files.isEmpty) return;
    final f = res.files.first;
    if (f.path == null || f.path!.isEmpty) {
      setState(() => _note = '拿不到文件路径，无法读取升级包');
      return;
    }
    Uint8List bytes;
    try {
      // 自己读一次：整个包最终要进内存（会话按 Uint8List 发），但不再经平台通道
      // 多复制一份。
      bytes = await File(f.path!).readAsBytes();
    } catch (e) {
      setState(() => _note = '读取升级包失败：$e');
      return;
    }
    setState(() {
      _name = f.name;
      _body = bytes;
    });
  }

  Future<void> _run() async {
    final body = _body;
    if (body == null) return;
    setState(() {
      _busy = true;
      _sentBytes = 0;
      _totalBytes = 0;
      _note = '准备中…';
    });
    final session = EBadgeTransferSession(
      link: _s.link,
      wifi: EBadgeWifiTransport(),
      kind: EBadgeXferKind.ota,
      onBytes: (sent, total) {
        if (!mounted) return;
        setState(() {
          _sentBytes = sent;
          _totalBytes = total;
        });
      },
      onStage: (stage, detail) {
        if (!mounted) return;
        setState(() =>
            _note = '${_stageText(stage)}${detail == null ? '' : '：$detail'}');
      },
    );
    final err = await session.run(
      pkgType: EBadgePkgType.stillImage, // OTA 忽略此参数，仅签名占位
      members: [EBadgeXferMember(body: body, fileType: EBadgeFileType.bin)],
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = err ?? '升级已提交（设备会重启 8711）';
    });
  }

  static String _stageText(EBadgeXferStage s) => switch (s) {
        EBadgeXferStage.idle => '空闲',
        EBadgeXferStage.waitDecision => '等设备同意(0xE1)',
        EBadgeXferStage.waitApInfo => '等 AP 信息',
        EBadgeXferStage.joiningAp => '连热点',
        EBadgeXferStage.uploading => '上传中',
        EBadgeXferStage.waitDone => '等设备校验并升级(0xE5)',
        EBadgeXferStage.done => '成功',
        EBadgeXferStage.failed => '失败',
      };

  @override
  Widget build(BuildContext context) {
    final body = _body;
    final digest = body == null ? null : eBadgeMd5(body);
    final crc = body == null ? null : eBadgeCrc32(body);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        const EBadgeSection('升级包'),
        EBadgeActionRow(
          label: '选择 .bin…',
          busy: _busy,
          onPressed: _pick,
        ),
        if (body != null) ...[
          EBadgeField(
              label: '文件',
              child: Text(_name ?? '', style: const TextStyle(fontSize: 12))),
          EBadgeField(
            label: '大小',
            child:
                Text('${body.length}B', style: const TextStyle(fontSize: 12)),
          ),
          EBadgeField(
            label: 'MD5',
            child: SelectableText(
              eBadgeHexDigest(digest!),
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
            ),
          ),
          EBadgeField(
            label: 'CRC32',
            child: Text(
                '0x${crc!.toRadixString(16).toUpperCase().padLeft(8, '0')}',
                style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
          ),
          const Text(
            'Offer 报的 size 与 crc32 必须来自**这一次真正要推的正文**；'
            'CRC 与设备收到的字节对不上会回 0xE6 / VERIFY。',
            style: TextStyle(fontSize: 12),
          ),
        ],
        const EBadgeSection('执行'),
        EBadgeActionRow(
          label: '开始升级',
          busy: _busy,
          onPressed: body == null || !_s.authed ? null : _run,
          note: _s.authed ? '0xE0 → 0xE1 → 0x13 → TCP → 0xE5' : '需要先登录',
        ),
        if (_busy) ...[
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: _totalBytes > 0
                ? (_sentBytes / _totalBytes).clamp(0.0, 1.0)
                : null,
          ),
          const SizedBox(height: 4),
          Text(
            _totalBytes > 0
                ? '$_sentBytes / $_totalBytes B'
                    '（${(_sentBytes / _totalBytes * 100).toStringAsFixed(1)}%）'
                : '准备中…',
            style: const TextStyle(fontSize: 12),
          ),
        ],
        if (_note != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(_note!, style: const TextStyle(fontSize: 12)),
          ),
        const EBadgeSection('失败码提示'),
        const Text(
          '0x0E LOW_BATTERY：电量 < 30% 且未充电，设备直接拒（充电后重试）。\n'
          '0x04 FMT_UNSUPPORTED：Offer 的 type 不是 BIN。\n'
          '0x09 VERIFY：CRC/长度不符，或 14B 头的 file_id 不是 0。\n'
          '0x06 AP_START / 0x07 STA_TIMEOUT / 0x08 IO_TIMEOUT：射频或网络那一段的问题。',
          style: TextStyle(fontSize: 12),
        ),
      ],
    );
  }
}
