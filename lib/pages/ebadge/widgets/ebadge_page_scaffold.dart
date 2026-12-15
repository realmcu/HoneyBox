import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/ebadge_session_provider.dart';
import '../../../services/ebadge_bind.dart';
import '../../../services/ebadge_link.dart';
import '../../../services/ebadge_protocol.dart';
import '../../../services/ebadge_session.dart';
import '../../../theme/app_theme.dart';

/// Xpy 侧所有功能页共用的骨架：连接 + 登录态 + 状态条 + 日志区。
///
/// 页面之间共享同一个 [EBadgeSession]（见 `ebadge_session_provider.dart`），所以
/// 切页不会重连、不会丢日志，登录窗口也只抢一次。
class EBadgePageScaffold extends ConsumerStatefulWidget {
  const EBadgePageScaffold({
    super.key,
    required this.title,
    required this.deviceName,
    required this.deviceId,
    required this.body,
    this.actions = const [],
  });

  final String title;
  final String deviceName;
  final String deviceId;

  /// 页面主体。拿到的一定是已经挂载过（或正在挂载）的会话。
  final Widget Function(BuildContext context, EBadgeSession session) body;

  /// 额外 AppBar 动作（日志的复制/清空由本骨架提供）。
  final List<Widget> actions;

  @override
  ConsumerState<EBadgePageScaffold> createState() => _EBadgePageScaffoldState();
}

class _EBadgePageScaffoldState extends ConsumerState<EBadgePageScaffold> {
  StreamSubscription<void>? _logSub;
  final _logScroll = ScrollController();
  bool _autoScroll = true;

  /// 日志区默认**收起**：这些页面的正文是功能本身，收发包只在排障时才需要看。
  /// 收起时只留一条 8px 的标题条（带条数与展开箭头），点一下展开 30% 高度。
  bool _logOpen = false;

  /// 会话对象**缓存一份**。
  ///
  /// 不能在 `dispose()` 里走 `ref.read` —— Riverpod 那时会抛
  /// "Cannot use ref after the widget was disposed"，异常把 dispose 余下的清理
  /// 全部跳过：订阅没取消、监听没摘掉，于是掉线（页面被 pop）之后每来一条日志就
  /// `setState` 一次已销毁的 State，刷屏的
  /// `_lifecycleState != _ElementLifecycle.defunct` 就是这么来的。
  EBadgeSession? _sessionCache;

  /// 已经 dispose。监听回调里必须看它：`mounted` 在 dispose 期间仍可能为 true。
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final s = _session;
      _logSub ??= s.link.onLogChanged.listen((_) {
        if (_disposed || !mounted) return;
        setState(() {});
        if (_autoScroll) _scrollToBottom();
      });
      // 会话里的电量/存储/登录态随时可能变，统一在这里刷新状态条。
      s.addListener(_onSessionChanged);
      await s.ensureAttached();
      if (_disposed || !mounted) return;
      setState(() {});
    });
  }

  @override
  void dispose() {
    // 顺序要紧：先立标志并摘订阅/监听，再销毁控制器。
    _disposed = true;
    _logSub?.cancel();
    _logSub = null;
    _sessionCache?.removeListener(_onSessionChanged);
    _logScroll.dispose();
    super.dispose();
  }

  void _onSessionChanged() {
    if (_disposed || !mounted) return;
    setState(() {});
  }

  EBadgeSession get _session {
    final cached = _sessionCache;
    if (cached != null) return cached;
    final s = ref.read(eBadgeSessionProvider(EBadgeSessionArgs(
      deviceId: widget.deviceId,
      deviceName: widget.deviceName,
    )));
    _sessionCache = s;
    return s;
  }

  void _scrollToBottom() {
    if (!_logScroll.hasClients) return;
    _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
  }

  Future<void> _copyLog() async {
    final text = _session.link.log.map((e) => e.toPlainText()).join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制 ${_session.link.log.length} 条日志')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    // watch 让 autoDispose 之外的 family 也保持引用（并触发重建）。
    ref.watch(eBadgeSessionProvider(EBadgeSessionArgs(
      deviceId: widget.deviceId,
      deviceName: widget.deviceName,
    )));
    final cs = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          ...widget.actions,
          IconButton(
            tooltip: '复制日志',
            onPressed: _copyLog,
            icon: const Icon(Icons.copy_all_outlined),
          ),
          IconButton(
            tooltip: '清空日志',
            onPressed: () {
              session.link.clearLog();
              setState(() {});
            },
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          // 顶部不再显示设备名 / MTU / IP / 电量那一整条 —— 这些是排障信息，
          // 正文要的是功能本身；需要时看「收发日志」里的帧记录。
          if (!session.authed)
            _UnauthedHint(
              state: session.bind.state,
              onOpenBind: () => Navigator.of(context).pushNamed(
                '/ebadge-bind',
                arguments: {
                  'deviceName': widget.deviceName,
                  'deviceId': widget.deviceId,
                },
              ),
            ),
          Expanded(child: widget.body(context, session)),
          Divider(height: 1, color: cs.outline),
          // 收起态的标题条：始终显示条数，点一下展开/收起。
          InkWell(
            onTap: () => setState(() => _logOpen = !_logOpen),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Row(
                children: [
                  Icon(
                    _logOpen ? Icons.expand_more : Icons.expand_less,
                    size: 18,
                    color: AppTheme.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '收发日志 ${session.link.log.length}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _logOpen ? '收起' : '展开',
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppTheme.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_logOpen)
            SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.30,
              child: Container(
                color: AppTheme.surface,
                child: Column(
                  children: [
                    Expanded(child: _buildLogList(session)),
                    _LogToolbar(
                      count: session.link.log.length,
                      autoScroll: _autoScroll,
                      onAutoScroll: (v) {
                        setState(() => _autoScroll = v);
                        if (v) _scrollToBottom();
                      },
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildLogList(EBadgeSession session) {
    final entries = session.link.log;
    if (entries.isEmpty) {
      return const Center(
        child: Text('暂无收发记录',
            style: TextStyle(color: AppTheme.textSecondary, fontSize: 12)),
      );
    }
    return ListView.builder(
      controller: _logScroll,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      itemCount: entries.length,
      itemBuilder: (_, i) => _LogRow(entry: entries[i]),
    );
  }
}

class _UnauthedHint extends StatelessWidget {
  const _UnauthedHint({required this.state, required this.onOpenBind});
  final EBadgeBindState state;
  final VoidCallback onOpenBind;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final msg = switch (state) {
      EBadgeBindState.unbound => '本机没有该设备的绑定 token —— 先去「绑定与登录」绑定一次',
      EBadgeBindState.failed => '登录失败 —— 去「绑定与登录」重试或重新绑定',
      EBadgeBindState.working => '正在登录…',
      _ => '未登录：设备会把这些命令一律回 0x04 NOT_READY',
    };
    return Container(
      width: double.infinity,
      color: cs.errorContainer.withValues(alpha: 0.5),
      padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 16, color: cs.error),
          const SizedBox(width: 6),
          Expanded(child: Text(msg, style: const TextStyle(fontSize: 12))),
          TextButton(onPressed: onOpenBind, child: const Text('去登录')),
        ],
      ),
    );
  }
}

class _LogToolbar extends StatelessWidget {
  const _LogToolbar({
    required this.count,
    required this.autoScroll,
    required this.onAutoScroll,
  });

  final int count;
  final bool autoScroll;
  final ValueChanged<bool> onAutoScroll;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(
            top: BorderSide(color: Theme.of(context).colorScheme.outline)),
      ),
      child: Row(
        children: [
          Text('$count 条', style: const TextStyle(fontSize: 11)),
          const Spacer(),
          const Text('自动滚动', style: TextStyle(fontSize: 11)),
          Switch(value: autoScroll, onChanged: onAutoScroll),
        ],
      ),
    );
  }
}

class _LogRow extends StatelessWidget {
  const _LogRow({required this.entry});
  final EBadgeLogEntry entry;

  @override
  Widget build(BuildContext context) {
    final color = entry.hasViolation
        ? Theme.of(context).colorScheme.error
        : switch (entry.kind) {
            EBadgeLogKind.send => const Color(0xFF1565C0),
            EBadgeLogKind.recv => const Color(0xFF2E7D32),
            EBadgeLogKind.info => AppTheme.textSecondary,
            EBadgeLogKind.error => Theme.of(context).colorScheme.error,
          };
    final arrow = switch (entry.kind) {
      EBadgeLogKind.send => '→',
      EBadgeLogKind.recv => '←',
      EBadgeLogKind.info => 'ⓘ',
      EBadgeLogKind.error => '✗',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${entry.timeText} $arrow ${entry.title}',
            style: TextStyle(
                fontSize: 12, color: color, fontWeight: FontWeight.w500),
          ),
          if (entry.detail != null && entry.detail!.isNotEmpty)
            Text(entry.detail!,
                style: const TextStyle(
                    fontSize: 11, color: AppTheme.textSecondary)),
          if (entry.hex != null)
            Text(entry.hex!,
                style: const TextStyle(
                    fontSize: 10,
                    fontFamily: 'monospace',
                    color: AppTheme.textSecondary)),
          for (final v in entry.violations)
            Text('! ${v.hint}',
                style: TextStyle(
                    fontSize: 11, color: Theme.of(context).colorScheme.error)),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 页面常用小件
// ---------------------------------------------------------------------------

class EBadgeSection extends StatelessWidget {
  const EBadgeSection(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 14, 0, 6),
        child: Text(text,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
      );
}

class EBadgeField extends StatelessWidget {
  const EBadgeField({
    super.key,
    required this.label,
    required this.child,
  });

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(
          children: [
            SizedBox(
              width: 96,
              child: Text(label, style: const TextStyle(fontSize: 13)),
            ),
            Expanded(child: child),
          ],
        ),
      );
}

/// 一行"动作按钮 + 结果文本"，六页共用。
class EBadgeActionRow extends StatelessWidget {
  const EBadgeActionRow({
    super.key,
    required this.label,
    required this.onPressed,
    this.busy = false,
    this.note,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool busy;
  final String? note;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            // 按钮按文字**自适应宽度**，不再是写死的 132 —— 固定宽度下
            // 「选择图片…」这种五字标签会被省略号吃掉，而短标签（发送/重选）
            // 又白占一大截。下限 88 保证一排按钮高度和观感一致。
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 88, maxWidth: 168),
              child: FilledButton.tonal(
                onPressed: busy ? null : onPressed,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                child: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    // 按钮文字一律单行：换行会让按钮高度跳动、一排按钮对不齐。
                    : Text(
                        label,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ),
            const SizedBox(width: 12),
            if (note != null)
              Expanded(
                child: Text(note!,
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textSecondary)),
              ),
          ],
        ),
      );
}

/// 把一段字节流描述成一行（调试页到处要用）。
String eBadgeBytesSummary(Uint8List bytes) =>
    '${bytes.length}B ${EBadgeCodec.hex(bytes, max: 12)}';
