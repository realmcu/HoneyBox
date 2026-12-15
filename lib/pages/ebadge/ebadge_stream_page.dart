import 'package:flutter/material.dart';

import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import '../../services/ebadge_stream_session.dart';
import '../../services/ebadge_wifi_transport.dart';
import 'ebadge_demo_presets.dart';
import 'ebadge_stream_demo_frames.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 同屏预览（0x08/0x09 握手 + Wi-Fi 图片流 + 0x05 圆屏遥控）。
///
/// 数据面每帧自带 14B EBXS 头（magic 与 EBXF 相同，靠 **ver=0x01** 区分），
/// 单帧超 512 KiB 或首字节不是 magic 属"失帧"，设备会整会话拆掉；单帧 CRC 错只丢
/// 那一帧、流继续。
class EBadgeStreamPage extends StatelessWidget {
  const EBadgeStreamPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: '同屏预览',
        deviceName: deviceName,
        deviceId: deviceId,
        body: (_, session) => _StreamBody(session: session),
      );
}

class _StreamBody extends StatefulWidget {
  const _StreamBody({required this.session});
  final EBadgeSession session;

  @override
  State<_StreamBody> createState() => _StreamBodyState();
}

class _StreamBodyState extends State<_StreamBody> {
  int _fps = kEBadgeStreamFpsPreferred;
  int _size = kEBadgeDemoImageSize;
  EBadgeStreamSession? _session;
  bool _busy = false;
  String? _note;
  int _frameIndex = 0;
  final List<String> _remoteEvents = [];

  EBadgeSession get _s => widget.session;

  @override
  void dispose() {
    // 退页面必须停推流：Timer 与 TCP 都不属于 widget 树，而且进程网络还绑在
    // 设备热点上 —— 不停就是「退出页面后全 App 没网」。
    _session?.stop();
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _note = '准备测试帧…';
    });
    await EBadgeStreamDemoFrames.prepare(size: _size);
    if (!mounted) return;

    _frameIndex = 0;
    final session = EBadgeStreamSession(
      link: _s.link,
      wifi: EBadgeWifiTransport(),
      onCameraRemote: (cmd) {
        if (!mounted) return;
        setState(() => _remoteEvents.insert(0, EBadgeCameraCmd.name(cmd)));
      },
      onStage: (stage, detail) {
        if (!mounted) return;
        setState(() =>
            _note = '${_stageText(stage)}${detail == null ? '' : '：$detail'}');
      },
    );
    _session = session;

    final err = await session.start(
      name: '',
      requestedFps: _fps,
      nextFrame: () {
        final f = EBadgeStreamDemoFrames.at(_frameIndex);
        _frameIndex = (_frameIndex + 1) % EBadgeStreamDemoFrames.count;
        return f;
      },
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = err ?? '推流中…';
    });
  }

  Future<void> _stop() async {
    await _session?.stop();
    if (!mounted) return;
    setState(() {
      _session = null;
      _note = '已停止';
    });
  }

  static String _stageText(EBadgeStreamStage s) => switch (s) {
        EBadgeStreamStage.idle => '空闲',
        EBadgeStreamStage.waitDecision => '等设备同意(0x09)',
        EBadgeStreamStage.waitApInfo => '等 AP 信息',
        EBadgeStreamStage.joiningAp => '连热点',
        EBadgeStreamStage.streaming => '推流中',
        EBadgeStreamStage.stopped => '已停止',
        EBadgeStreamStage.failed => '失败',
      };

  @override
  Widget build(BuildContext context) {
    final streaming = _session != null;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        const EBadgeSection('参数'),
        EBadgeField(
          label: '帧率',
          child: Row(
            children: [
              Expanded(
                child: Slider(
                  value: _fps.toDouble(),
                  min: kEBadgeStreamFpsMin.toDouble(),
                  max: kEBadgeStreamFpsMax.toDouble(),
                  divisions: kEBadgeStreamFpsMax - kEBadgeStreamFpsMin,
                  label: '$_fps fps',
                  onChanged: streaming
                      ? null
                      : (v) => setState(() => _fps = v.round()),
                ),
              ),
              Text('$_fps fps'),
            ],
          ),
        ),
        const Text(
          '设备窗口 1–30 fps；超窗会协商到更低帧率。',
          style: TextStyle(fontSize: 12),
        ),
        EBadgeField(
          label: '画面边长',
          child: Row(
            children: [
              Expanded(
                child: Slider(
                  value: _size.toDouble(),
                  min: 64,
                  max: 1024,
                  divisions: 15,
                  label: '$_size px',
                  onChanged: streaming
                      ? null
                      : (v) => setState(() => _size = v.round()),
                ),
              ),
              Text('$_size px'),
            ],
          ),
        ),
        const Text(
            '内置测试帧 ${EBadgeStreamDemoFrames.count} 张轮转，'
            '质量固定 ${EBadgeStreamDemoFrames.quality}',
            style: TextStyle(fontSize: 12)),
        const EBadgeSection('执行'),
        EBadgeActionRow(
          label: streaming ? '停止推流' : '开始推流',
          busy: _busy,
          onPressed: streaming ? _stop : (_s.authed ? _start : null),
          note: _s.authed ? '0x08 → 0x09 → 0x13 → TCP' : '需要先登录',
        ),
        if (_session != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '已推 ${_session!.tcp.framesSent} 帧 / ${_session!.tcp.bytesSent}B，'
              '实测 ${_session!.tcp.lastGap?.inMilliseconds ?? '-'}ms/帧，'
              '跳 ${_session!.tcp.framesSkipped} 帧',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        if (_note != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(_note!, style: const TextStyle(fontSize: 12)),
          ),
        const EBadgeSection('圆屏遥控（0x05）'),
        const Text(
          '设备会主动上报：1 拍照 / 3 开始录像 / 4 停止 / 5 退出同屏。',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 6),
        if (_remoteEvents.isEmpty)
          const Text('（还没收到）', style: TextStyle(fontSize: 12))
        else
          for (final e in _remoteEvents.take(8))
            Text('← $e', style: const TextStyle(fontSize: 12)),
      ],
    );
  }
}
