import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../services/ebadge_link.dart';
import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 原始命令页：单条命令直发 + 任意 hex 帧。
///
/// 覆盖 0x01 校时、0x02 小文件直传、0x03 下发消息、0xFF 调试子命令，以及一个
/// "手输整帧"的入口 —— 协议调试最终总要能发出一段**自己拼**的字节。
class EBadgeRawPage extends StatelessWidget {
  const EBadgeRawPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: '原始命令',
        deviceName: deviceName,
        deviceId: deviceId,
        body: (_, session) => _RawBody(session: session),
      );
}

class _RawBody extends StatefulWidget {
  const _RawBody({required this.session});
  final EBadgeSession session;

  @override
  State<_RawBody> createState() => _RawBodyState();
}

class _RawBodyState extends State<_RawBody> {
  final _appCtrl = TextEditingController(text: 'demo');
  final _titleCtrl = TextEditingController(text: 'hi');
  final _textCtrl = TextEditingController(text: 'ok');
  final _subCtrl = TextEditingController(text: '02');
  final _valCtrl = TextEditingController(text: '');
  final _hexCtrl = TextEditingController(text: '01 17 80 00 00');
  bool _busy = false;
  String? _note;

  EBadgeSession get _s => widget.session;

  @override
  void dispose() {
    for (final c in [
      _appCtrl,
      _titleCtrl,
      _textCtrl,
      _subCtrl,
      _valCtrl,
      _hexCtrl,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  /// 发一条 0x04 应答的命令（0x01/0x03/0xFF）。
  Future<void> _cmdWithResult(Uint8List frame, String label) async {
    setState(() {
      _busy = true;
      _note = '发送 $label…';
    });
    final r = await _s.command(frame, label);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = r == null
          ? '$label：无应答（超时 / 未登录 / 通道未就绪）'
          : '$label：${EBadgeResultCode.name(r.code)}';
    });
  }

  /// 0x02：元数据帧 + 同一流上的裸正文。
  Future<void> _sendFile() async {
    final text = _textCtrl.text;
    final body = Uint8List.fromList(text.codeUnits);
    if (body.isEmpty || body.length > EBadgeLimits.sendFileMax) {
      setState(() => _note = '正文长度需要在 1..${EBadgeLimits.sendFileMax} 字节');
      return;
    }
    final digest = eBadgeMd5(body);
    setState(() {
      _busy = true;
      _note = '发送 SEND_FILE 元数据…';
    });
    final meta = EBadgeRequest.sendFileMeta(
      digest: digest,
      fileType: EBadgeFileType.text,
      length: body.length,
      date: DateTime.now().toIso8601String().substring(0, 10),
    );
    final ok = await _s.link.send(meta, 'SEND_FILE 元数据 ${body.length}B');
    if (ok) {
      await _s.link.sendRaw(body, 'SEND_FILE 正文 ${body.length}B');
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = ok ? 'SEND_FILE 已发出（设备侧只做长度/魔数日志，不落盘）' : 'SEND_FILE 发送失败';
    });
  }

  Future<void> _sendHex() async {
    final raw = _hexCtrl.text.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (raw.isEmpty || raw.length.isOdd) {
      setState(() => _note = 'hex 需要偶数个字符');
      return;
    }
    final bytes = Uint8List(raw.length ~/ 2);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = int.parse(raw.substring(i * 2, i * 2 + 2), radix: 16);
    }
    setState(() => _busy = true);
    final ok = await _s.link.sendRaw(bytes, '手输整帧 ${bytes.length}B');
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = ok ? '已发出 ${bytes.length}B（不校验帧结构）' : '发送失败';
    });
  }

  List<List<int>> _debugValues() {
    final raw = _valCtrl.text.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (raw.isEmpty) return const [];
    if (raw.length.isOdd) return const [];
    final out = <int>[];
    for (var i = 0; i < raw.length; i += 2) {
      out.add(int.parse(raw.substring(i, i + 2), radix: 16));
    }
    return [out];
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        if (_note != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(_note!, style: const TextStyle(fontSize: 12)),
          ),
        const EBadgeSection('0x01 校时'),
        EBadgeActionRow(
          label: '同步手机时间',
          busy: _busy,
          onPressed: () =>
              _cmdWithResult(EBadgeRequest.setTime(DateTime.now()), 'SET_TIME'),
          note: '星期按 1=周一…7=周日',
        ),
        const EBadgeSection('0x03 下发消息'),
        TextField(
            controller: _appCtrl,
            decoration: const InputDecoration(labelText: 'appName（≤23B）')),
        TextField(
            controller: _titleCtrl,
            decoration: const InputDecoration(labelText: 'title（≤23B）')),
        TextField(
            controller: _textCtrl,
            decoration: const InputDecoration(labelText: 'text（≤23B）')),
        const SizedBox(height: 6),
        EBadgeActionRow(
          label: '发送消息',
          busy: _busy,
          onPressed: () => _cmdWithResult(
            EBadgeRequest.sendMsg(
              appName: _appCtrl.text,
              title: _titleCtrl.text,
              text: _textCtrl.text,
              date: DateTime.now().toIso8601String().substring(0, 10),
            ),
            'SEND_MSG',
          ),
        ),
        const EBadgeSection('0x02 小文件直传（正文取上面的 text）'),
        EBadgeActionRow(
          label: '发送 SEND_FILE',
          busy: _busy,
          onPressed: _sendFile,
          note: '摘要 = MD5(正文)，正文同一流紧跟元数据帧裸发',
        ),
        const EBadgeSection('0xFF 调试子命令'),
        Row(
          children: [
            SizedBox(
              width: 120,
              child: TextField(
                controller: _subCtrl,
                decoration: const InputDecoration(labelText: 'subcmd(hex)'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _valCtrl,
                decoration:
                    const InputDecoration(labelText: 'value（hex，可空；每 2 位一个字节）'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        EBadgeActionRow(
          label: '发送 DEBUG',
          busy: _busy,
          onPressed: () {
            final sub = int.tryParse(_subCtrl.text.trim(), radix: 16);
            if (sub == null || sub < 1) {
              setState(() => _note = 'subcmd 需要 1..FF 的 hex');
              return;
            }
            _cmdWithResult(
              EBadgeRequest.debug(sub, values: _debugValues()),
              'DEBUG subcmd=0x${sub.toRadixString(16)}',
            );
          },
          note: '设备自定义：01 AP 信息 / 02 ping / 03 起 AP / 04 停传输 / 05 发 EBXR',
        ),
        const EBadgeSection('任意整帧'),
        TextField(
          controller: _hexCtrl,
          maxLines: 3,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          decoration: const InputDecoration(
            labelText: 'hex',
            helperText: '原样写入 RX（空格/换行会被忽略）',
          ),
        ),
        const SizedBox(height: 6),
        EBadgeActionRow(
          label: '直接发送',
          busy: _busy,
          onPressed: _sendHex,
        ),
        const EBadgeSection('链路'),
        EBadgeActionRow(
          label: '重建通道',
          busy: _busy,
          onPressed: () async {
            await _s.link.dispose();
            setState(() => _note = '已释放；重进页面会重新挂载');
          },
          note: '排查"特征找错/MTU 没协商"时用',
        ),
        Text(
          '当前状态：${_linkStateText(_s.link.state)}',
          style: const TextStyle(fontSize: 12),
        ),
      ],
    );
  }

  static String _linkStateText(EBadgeLinkState s) => switch (s) {
        EBadgeLinkState.idle => '未挂载',
        EBadgeLinkState.attaching => '挂载中',
        EBadgeLinkState.ready => '已就绪',
        EBadgeLinkState.failed => '挂载失败',
      };
}
