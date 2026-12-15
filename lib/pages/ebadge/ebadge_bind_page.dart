import 'package:flutter/material.dart';

import '../../services/ebadge_bind.dart';
import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 绑定与登录（0xF0–0xF7）。
///
/// **这是 Xpy 设备其它所有功能的前置**：设备在 BLE 连上后 3 秒内收不到 F3 成功
/// 就主动断开，未登录链路上除 F0/F2/F4 外的命令一律回 `0x04 NOT_READY`。
class EBadgeBindPage extends StatelessWidget {
  const EBadgeBindPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: '绑定与登录',
        deviceName: deviceName,
        deviceId: deviceId,
        body: (_, session) => _BindBody(session: session),
      );
}

class _BindBody extends StatefulWidget {
  const _BindBody({required this.session});
  final EBadgeSession session;

  @override
  State<_BindBody> createState() => _BindBodyState();
}

class _BindBodyState extends State<_BindBody> {
  bool _busy = false;
  String? _note;

  EBadgeSession get _s => widget.session;

  Future<void> _run(Future<String?> Function() action, String okText) async {
    setState(() {
      _busy = true;
      _note = null;
    });
    final err = await action();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = err ?? okText;
    });
  }

  Future<bool> _confirm(String title, String body) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定')),
        ],
      ),
    );
    return ok ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final bind = _s.bind;
    final token = bind.token;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        const EBadgeSection('状态'),
        EBadgeField(
          label: '链路',
          child: Text(_s.attached ? '已连接（MTU ${_s.link.mtu}）' : '未挂载',
              style: const TextStyle(fontSize: 13)),
        ),
        EBadgeField(
          label: '登录态',
          child: Text(
            switch (bind.state) {
              EBadgeBindState.unknown => '未登录（本次连接）',
              EBadgeBindState.working => '进行中…',
              EBadgeBindState.authed => '已登录',
              EBadgeBindState.unbound => '本机没有该设备的 token',
              EBadgeBindState.failed => '失败：${bind.lastError ?? "未知"}',
            },
            style: const TextStyle(fontSize: 13),
          ),
        ),
        EBadgeField(
          label: 'token',
          child: SelectableText(
            token == null ? '（无）' : eBadgeHexDigest(token),
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
          ),
        ),
        if (_note != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(_note!, style: const TextStyle(fontSize: 12)),
          ),
        const EBadgeSection('绑定'),
        const Text(
          '首次使用先绑定；之后每次连接用下面的登录。',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 8),
        EBadgeActionRow(
          label: '绑定（0xF0）',
          busy: _busy,
          onPressed: () => _run(bind.bind, '绑定成功，token 已保存'),
          note: '已绑定过的设备会拒绝，需先解绑',
        ),
        const EBadgeSection('登录'),
        const Text(
          '每次连接都要登录（设备侧登录态随链路消亡）。'
          '必须在连上后 3 秒内完成，否则设备主动断链 —— 正常情况进页面就已经自动发了。',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 8),
        EBadgeActionRow(
          label: '登录（0xF4）',
          busy: _busy,
          onPressed: () => _run(bind.login, '登录成功'),
        ),
        const EBadgeSection('维护（需已登录）'),
        EBadgeActionRow(
          label: '解绑（0xF5）',
          busy: _busy,
          onPressed: () async {
            if (!await _confirm('解绑设备？', '设备会删除绑定 token，**用户素材全部保留**。')) {
              return;
            }
            await _run(bind.unbind, '已解绑（素材保留）');
          },
          note: '只删 token，不动素材',
        ),
        EBadgeActionRow(
          label: '清数据（0xF6）',
          busy: _busy,
          onPressed: () async {
            if (!await _confirm('清除设备数据？', '会删除设备上的壁纸/视频等素材，绑定保留。')) {
              return;
            }
            await _run(bind.clearData, '已清除素材（绑定保留）');
          },
          note: '删素材，保留绑定',
        ),
        EBadgeActionRow(
          label: '恢复出厂（0xF7）',
          busy: _busy,
          onPressed: () async {
            if (!await _confirm('恢复出厂？', '会删除全部素材并解绑，设备回到未绑定状态。')) {
              return;
            }
            await _run(bind.factoryReset, '已恢复出厂');
          },
          note: '删素材 + 解绑',
        ),
        const EBadgeSection('说明'),
        const Text(
          '设备回 0x04 BUSY 表示当前有传输/同屏/OTA 在进行，等它结束再试；'
          '回 0x04 NOT_READY 表示链路未登录（或开机 KVDB 还没就绪，稍后重试）。',
          style: TextStyle(fontSize: 12),
        ),
      ],
    );
  }
}
