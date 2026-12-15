// 资源包页：查看/下载/强制重下/删除 eBadge 的大资源（字体 + demo 素材）。
//
// 资源包是 Release 上的**一个**资产（`assets-pack.zip`），版本号来自 Release body
// 的 `EBADGE-ASSETS:` 那一行，详见 `lib/services/resource_pack_service.dart`。

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/app_settings.dart';
import '../../services/resource_pack_service.dart';
import '../../services/update_service.dart' show UpdateSource;
import '../../theme/app_theme.dart';

class ResourcePackPage extends ConsumerStatefulWidget {
  const ResourcePackPage({super.key, this.autoStart = false});

  /// 从"是否现在下载"弹窗点进来时自动开下。
  final bool autoStart;

  @override
  ConsumerState<ResourcePackPage> createState() => _ResourcePackPageState();
}

class _ResourcePackPageState extends ConsumerState<ResourcePackPage> {
  UpdateSource _source = UpdateSource.github;
  ResourcePackState? _local;
  ResourcePackInfo? _remote;
  String? _error;
  String? _note;
  bool _busy = false;
  int _received = 0;
  int _total = 0;

  /// 调试用的 tag 输入（仅 debug 包显示）。`--dart-define` 是编译期的，
  /// 换 pre-release 就要重建；这里能在 App 里直接换。
  final _tagCtrl = TextEditingController(
    text: ResourcePackService.effectiveTag,
  );

  @override
  void initState() {
    super.initState();
    _refresh().then((_) {
      if (widget.autoStart) _download(force: false);
    });
  }

  @override
  void dispose() {
    _tagCtrl.dispose();
    super.dispose();
  }

  Future<void> _applyDebugTag() async {
    ResourcePackService.debugTagOverride = _tagCtrl.text.trim();
    setState(() {
      _remote = null;
      _error = null;
      _note = '已切换来源：${ResourcePackService.describeSource()}';
    });
    await _refresh();
  }

  Future<void> _refresh() async {
    final local = await ResourcePackService.installed();
    ResourcePackInfo? remote;
    String? error;
    try {
      remote = await ResourcePackService.fetchRemote(source: _source);
      if (remote == null) {
        error = '${ResourcePackService.describeSource()} 未声明资源包'
            '（Release body 里没有 EBADGE-ASSETS 行）。'
            '调试请用 --dart-define=ASSET_TAG=<pre-release tag> 重新构建。';
      }
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() {
      _local = local;
      _remote = remote;
      _error = error;
    });
  }

  Future<void> _download({required bool force}) async {
    final remote = _remote;
    if (remote == null || _busy) return;
    setState(() {
      _busy = true;
      _received = 0;
      _total = 0;
      _note = force ? '强制重新下载…' : '下载中…';
    });
    try {
      final pack = await ResourcePackService.downloadAndInstall(
        remote,
        force: force,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            _total = total;
          });
        },
      );
      if (!mounted) return;
      // 记一笔"装过"：删掉之后进 eBadge 要能再提醒一次下载（见 _maybePromptAssets）。
      ref.read(appSettingsProvider.notifier).markAssetPackSeen();
      setState(() => _note = '已安装资源包 v$pack');
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _note = '失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _uninstall() async {
    await ResourcePackService.uninstall();
    if (!mounted) return;
    setState(() => _note = '已删除，回到使用 App 内置资源');
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final local = _local;
    final remote = _remote;
    final hasUpdate = remote != null &&
        (!(local?.installed ?? false) || (local!.pack ?? 0) < remote.pack);
    final compatible = remote != null && ResourcePackService.compatible(remote);

    // 这一页是边栏的二级页面：**不放 drawer**，AppBar 左上角就是返回箭头；
    // 返回后由抽屉那边重新展开边栏（见 AppDrawer._go）。
    return Scaffold(
      appBar: AppBar(title: const Text('资源包')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        children: [
          Text(
            '包含字体（星语/应援用）与 demo 示例素材。整包下载，按版本校验。',
            style: tt.bodySmall?.copyWith(color: AppTheme.textSecondary),
          ),
          const SizedBox(height: 16),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              for (final src in UpdateSource.values)
                ChoiceChip(
                  label: Text(src == UpdateSource.github ? 'GitHub' : 'Gitee'),
                  selected: _source == src,
                  onSelected: _busy
                      ? null
                      : (_) {
                          setState(() {
                            _source = src;
                            _remote = null;
                            _error = null;
                          });
                          _refresh();
                        },
                ),
            ],
          ),
          if (kDebugMode) ...[
            const SizedBox(height: 4),
            TextField(
              controller: _tagCtrl,
              enabled: _source == UpdateSource.github,
              decoration: InputDecoration(
                labelText: '调试：Release tag（留空走 latest）',
                helperText: _source == UpdateSource.github
                    ? null
                    : '调试 tag 只对 GitHub 生效（Gitee 只放正式包）',
                isDense: true,
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _busy ? null : _applyDebugTag,
                child: const Text('应用并刷新'),
              ),
            ),
          ],
          _row('来源', ResourcePackService.describeSource(_source), small: true),
          _row('已安装', local?.installed == true ? 'v${local!.pack}' : '未安装'),
          _row(
              '远端版本',
              remote == null
                  ? '—'
                  : 'v${remote.pack}'
                      '（最低 App ${remote.minApp}）'),
          if (remote != null) _row('下载地址', remote.zipUrl, small: true),
          if (remote != null && !compatible)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '这个资源包需要 App ${remote.minApp} 及以上，请先升级 App。',
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!,
                  style: TextStyle(fontSize: 12, color: cs.error)),
            ),
          if (_busy) ...[
            const SizedBox(height: 12),
            LinearProgressIndicator(
              value: _total > 0 ? (_received / _total).clamp(0.0, 1.0) : null,
            ),
            const SizedBox(height: 4),
            Text(
              _total > 0
                  ? '${(_received / 1048576).toStringAsFixed(1)} / '
                      '${(_total / 1048576).toStringAsFixed(1)} MiB'
                  : '准备中…',
              style: const TextStyle(fontSize: 12),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed:
                remote == null || _busy ? null : () => _download(force: false),
            child: Text(hasUpdate ? '下载 / 更新' : '已是最新（仍可重下）'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed:
                remote == null || _busy ? null : () => _download(force: true),
            child: const Text('强制重新下载'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed:
                !(local?.installed ?? false) || _busy ? null : _uninstall,
            child: const Text('删除资源包'),
          ),
          if (_note != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(_note!, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Widget _row(String label, String value, {bool small = false}) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 84,
              child: Text(label,
                  style: const TextStyle(
                      fontSize: 13, color: AppTheme.textSecondary)),
            ),
            Expanded(
              child: Text(value, style: TextStyle(fontSize: small ? 11 : 13)),
            ),
          ],
        ),
      );
}
