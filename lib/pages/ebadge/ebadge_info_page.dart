import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 设备信息与设置（0x06/0x07/0x12/0x17–0x21）。
///
/// 这一页覆盖的都是"需要登录"的查询与设置类命令：设备对未登录链路一律回
/// `0x04 NOT_READY`，页面顶部的横幅会提示。
class EBadgeInfoPage extends StatelessWidget {
  const EBadgeInfoPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: '设备信息与设置',
        deviceName: deviceName,
        deviceId: deviceId,
        body: (_, session) => _InfoBody(session: session),
      );
}

class _InfoBody extends StatefulWidget {
  const _InfoBody({required this.session});
  final EBadgeSession session;

  @override
  State<_InfoBody> createState() => _InfoBodyState();
}

class _InfoBodyState extends State<_InfoBody> {
  final _nameCtrl = TextEditingController();
  final _digestCtrl = TextEditingController();
  bool _busy = false;
  String? _note;

  EBadgeSession get _s => widget.session;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _digestCtrl.dispose();
    super.dispose();
  }

  Future<void> _act(Future<void> Function() run, String note) async {
    setState(() {
      _busy = true;
      _note = null;
    });
    await run();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = note;
    });
  }

  /// 发一条 0x04 应答的命令，把结果写进提示。
  Future<void> _cmd(Uint8List frame, String label) async {
    setState(() {
      _busy = true;
      _note = '发送 $label…';
    });
    final r = await _s.command(frame, label);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = r == null
          ? '$label：无应答（超时或通道未就绪）'
          : '$label：${EBadgeResultCode.name(r.code)}';
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    final sys = s.sysInfo;
    final bat = s.battery;
    final sto = s.storage;
    final ap = s.apInfo;
    final so = s.screenOff;
    final asset = s.asset;
    final star = s.starInfo;

    return ListenableBuilder(
      listenable: s,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          EBadgeActionRow(
            label: '查询全部',
            busy: _busy,
            onPressed: () => _act(s.queryAll, '已发出查询，结果见下方与日志'),
            note: '0x17 / 0x19 / 0x07 / 0x12 / 0x1C / 0x20',
          ),
          if (_note != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(_note!, style: const TextStyle(fontSize: 12)),
            ),
          const EBadgeSection('系统信息（0x07）'),
          if (sys == null)
            const Text('（还没收到上报）', style: TextStyle(fontSize: 12))
          else ...[
            _kv('设备名', sys.name),
            _kv('序列号', sys.sn),
            _kv('型号', sys.productModel),
            _kv('硬件版本', '0x${sys.hwVersion.toRadixString(16).padLeft(4, '0')}'),
            _kv('软件版本', sys.swVersion),
            _kv('WiFi 版本', sys.wifiSwVersion),
            _kv('蓝牙 MAC', sys.mac),
          ],
          const EBadgeSection('电量与存储'),
          _kv(
              '电量',
              bat == null
                  ? '—'
                  : '${bat.percent}% ${EBadgeChargeState.name(bat.charge)}'),
          _kv(
              '存储',
              sto == null
                  ? '—'
                  : '可用 ${(sto.free / 1048576).toStringAsFixed(2)}MiB / '
                      '共 ${(sto.total / 1048576).toStringAsFixed(2)}MiB，'
                      '素材 ${sto.wpCount} 个'),
          _kv(
              'AP',
              ap == null
                  ? '—'
                  : '${ap.ssid} ${ap.ipv4}:${ap.port} ch=${ap.channel} '
                      '${ap.isSecurityWpa2 ? 'WPA2' : 'Open'}'),
          const EBadgeSection('熄屏时间（0x1B–0x1D）'),
          _kv('当前', so == null ? '—' : EBadgeScreenOffTiers.label(so.seconds)),
          Wrap(
            spacing: 8,
            children: [
              for (final t in EBadgeScreenOffTiers.all)
                ActionChip(
                  label: Text(EBadgeScreenOffTiers.label(t)),
                  onPressed: _busy || !s.authed
                      ? null
                      : () => _cmd(EBadgeRequest.setScreenOff(t), '设置熄屏 ${t}s'),
                ),
            ],
          ),
          const EBadgeSection('设备名（0x06）'),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _nameCtrl,
                  maxLength: 8,
                  decoration: const InputDecoration(
                    labelText: '新名称（定长 16B，UTF-8 编码）',
                    counterText: '',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: _busy || !s.authed
                    ? null
                    : () => _cmd(
                        EBadgeRequest.setDeviceName(_nameCtrl.text), '设置设备名'),
                child: const Text('设置'),
              ),
            ],
          ),
          const EBadgeSection('当前素材（0x1E / 0x1F）'),
          _kv('当前', asset == null ? '—' : (asset.isNone ? '无素材' : asset.hex)),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _digestCtrl,
                  decoration: const InputDecoration(
                    labelText: '目标素材 MD5（32 位 hex）',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: _busy || !s.authed ? null : _switchAsset,
                child: const Text('切换'),
              ),
            ],
          ),
          const EBadgeSection('星语状态（0x20 / 0x21）'),
          if (star == null)
            const Text('（还没查询）', style: TextStyle(fontSize: 12))
          else if (!star.present)
            Text('未下发；设备日期 ${star.dateToday}',
                style: const TextStyle(fontSize: 12))
          else ...[
            _kv('星座', star.constellation ?? '—'),
            _kv('批次', '${star.dateFrom} ~ ${star.dateTo}（${star.days} 条）'),
            _kv('设备日期', star.dateToday),
            _kv('今日', star.todayHit == true ? '命中' : '未命中'),
            _kv('随批字库', star.fontPresent == true ? '有' : '无'),
            _kv('主屏', star.screenOn == false ? '关闭' : '开启'),
          ],
        ],
      ),
    );
  }

  Future<void> _switchAsset() async {
    final hex = _digestCtrl.text.trim();
    if (hex.length != 32) {
      setState(() => _note = 'MD5 需要 32 位 hex（16 字节）');
      return;
    }
    final digest = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      final b = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (b == null) {
        setState(() => _note = 'MD5 里有非 hex 字符');
        return;
      }
      digest[i] = b;
    }
    await _cmd(EBadgeRequest.assetSwitch(digest), '切换素材');
  }

  Widget _kv(String k, String v) => EBadgeField(
        label: k,
        child: SelectableText(v, style: const TextStyle(fontSize: 12)),
      );
}

extension on EBadgeApInfo {
  bool get isSecurityWpa2 => security == 1;
}
