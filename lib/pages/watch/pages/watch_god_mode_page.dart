import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/ble_provider.dart';
import '../../../services/watch_factory_protocol.dart';
import '../../../services/watch_god_mode_protocol.dart';
import '../../../services/watch_model_protocol.dart';
import '../../../theme/app_theme.dart';

/// Gate for the privileged console. Deliberately trivial: it keeps casual
/// taps away during demos, not a security boundary.
const watchGodModePassword = '123';

/// Parses a typed hex frame such as `02 00 30 00 01 01` or `0x02003000 0101`.
/// Returns null when a character is not hex or the byte count is odd.
Uint8List? parseHexFrame(String input) {
  final cleaned = input
      .replaceAll(RegExp(r'0[xX]'), '')
      .replaceAll(RegExp(r'[\s,;:_-]'), '');
  if (cleaned.isEmpty ||
      cleaned.length.isOdd ||
      !RegExp(r'^[0-9a-fA-F]+$').hasMatch(cleaned)) {
    return null;
  }
  final bytes = Uint8List(cleaned.length ~/ 2);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return bytes;
}

String formatFrame(Uint8List frame) => frame
    .map((byte) => byte.toRadixString(16).padLeft(2, '0').toUpperCase())
    .join(' ');

class _GodLogEntry {
  const _GodLogEntry(this.at, {required this.outbound, required this.frame});

  final DateTime at;
  final bool outbound;
  final Uint8List frame;
}

class _QuickCommand {
  const _QuickCommand(this.label, this.icon, this.frame);

  final String label;
  final IconData icon;
  final Uint8List frame;
}

/// Privileged watch console: sends arbitrary HoneyProtocol L2 frames on the
/// live command channel and mirrors every notification, without waiting for a
/// successful bind. Intended for testers digging into protocol behaviour.
class WatchGodModePage extends ConsumerStatefulWidget {
  const WatchGodModePage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  @override
  ConsumerState<WatchGodModePage> createState() => _WatchGodModePageState();
}

class _WatchGodModePageState extends ConsumerState<WatchGodModePage> {
  static const _maxEntries = 200;

  final _frameCtrl = TextEditingController();
  final List<_GodLogEntry> _entries = [];
  StreamSubscription<Uint8List>? _frames;
  Completer<WatchGodModeReady>? _readyWaiter;
  Completer<int>? _resultWaiter;
  bool _updating = false;
  String? _configName;
  String? _configStatus;
  int _configTotal = 0;
  int _configSent = 0;

  @override
  void initState() {
    super.initState();
    _frames =
        ref.read(bleManagerProvider).commandNotifications.listen(_onFrame);
  }

  @override
  void dispose() {
    _frames?.cancel();
    _frameCtrl.dispose();
    super.dispose();
  }

  List<_QuickCommand> get _quickCommands => [
        _QuickCommand(
          '设备信息',
          Icons.info_outline,
          WatchModelProtocol.buildGetRequest(),
        ),
        _QuickCommand(
          '电池电压',
          Icons.battery_std_outlined,
          WatchFactoryProtocol.buildRead(0x03),
        ),
        _QuickCommand(
          'Patch 版本',
          Icons.memory_outlined,
          WatchFactoryProtocol.buildRead(0x20),
        ),
        _QuickCommand(
          'SN',
          Icons.numbers_outlined,
          WatchFactoryProtocol.buildRead(0x2D),
        ),
        _QuickCommand(
          'PID',
          Icons.qr_code_2_outlined,
          WatchFactoryProtocol.buildRead(0x4C),
        ),
        _QuickCommand(
          'DebugShow',
          Icons.terminal_outlined,
          WatchFactoryProtocol.buildRead(0x5A),
        ),
      ];

  void _onFrame(Uint8List frame) {
    if (!mounted) return;
    final ready = WatchGodModeProtocol.parseReady(frame);
    if (ready != null && _readyWaiter?.isCompleted == false) {
      _readyWaiter!.complete(ready);
    }
    final result = WatchGodModeProtocol.parseResult(frame);
    if (result != null && _resultWaiter?.isCompleted == false) {
      _resultWaiter!.complete(result);
    }
    setState(() {
      _entries.insert(
        0,
        _GodLogEntry(
          DateTime.now(),
          outbound: false,
          frame: Uint8List.fromList(frame),
        ),
      );
      if (_entries.length > _maxEntries) {
        _entries.removeRange(_maxEntries, _entries.length);
      }
    });
  }

  void _send([Uint8List? prepared]) {
    final frame = prepared ?? parseHexFrame(_frameCtrl.text);
    if (frame == null) {
      _notify('请输入完整的十六进制帧，例如 02 00 30 00 01 01');
      return;
    }
    final accepted = ref.read(bleManagerProvider).sendCommand(frame);
    if (accepted == null) {
      _notify('命令通道不可用，请确认设备已连接');
      return;
    }
    setState(() {
      _entries.insert(
        0,
        _GodLogEntry(
          DateTime.now(),
          outbound: true,
          frame: Uint8List.fromList(frame),
        ),
      );
      if (_entries.length > _maxEntries) {
        _entries.removeRange(_maxEntries, _entries.length);
      }
    });
  }

  void _notify(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _readyText(int status) => switch (status) {
        WatchGodModeProtocol.readyOk => '设备已接受会话',
        WatchGodModeProtocol.readyBusy => '设备忙，已有更新会话在进行',
        WatchGodModeProtocol.readyInvalidSize => '设备拒绝：镜像长度无效',
        _ => '设备拒绝：未知状态 $status',
      };

  String _resultText(int status) => switch (status) {
        WatchGodModeProtocol.resultOk => '整包校验通过',
        WatchGodModeProtocol.resultCrcMismatch => 'CRC32 不匹配',
        WatchGodModeProtocol.resultIncomplete => '数据不完整',
        WatchGodModeProtocol.resultNoSession => '设备没有活动会话',
        _ => '未知结果 $status',
      };

  Future<void> _startSystemConfigUpdate() async {
    if (_updating) return;
    final ble = ref.read(bleManagerProvider);
    if (!ble.commandAvailable) {
      _notify('命令通道不可用，请确认设备已连接');
      return;
    }

    final picked = await FilePicker.platform.pickFiles(type: FileType.any);
    if (picked == null || picked.files.isEmpty) return;
    final file = picked.files.single;

    Uint8List bytes;
    try {
      bytes = file.bytes ?? await File(file.path!).readAsBytes();
    } catch (error) {
      _notify('读取文件失败：$error');
      return;
    }
    if (bytes.isEmpty) {
      _notify('文件为空');
      return;
    }
    if (bytes.length > WatchGodModeProtocol.maxImageBytes) {
      _notify('文件超过 16 KB，设备会拒绝');
      return;
    }

    final ready = Completer<WatchGodModeReady>();
    final result = Completer<int>();
    setState(() {
      _updating = true;
      _configName = file.name;
      _configStatus = '正在请求设备…';
      _configTotal = bytes.length;
      _configSent = 0;
      _readyWaiter = ready;
      _resultWaiter = result;
    });

    try {
      if (ble.sendCommand(WatchGodModeProtocol.buildRequest(bytes.length)) ==
          null) {
        throw StateError('命令通道不可用');
      }
      final accepted = await ready.future.timeout(const Duration(seconds: 5));
      if (accepted.status != WatchGodModeProtocol.readyOk) {
        throw StateError(_readyText(accepted.status));
      }

      final chunk =
          accepted.chunkSize.clamp(1, WatchGodModeProtocol.preferredChunkSize);
      var seq = 0;
      var offset = 0;
      while (offset < bytes.length) {
        final end =
            offset + chunk < bytes.length ? offset + chunk : bytes.length;
        final frame = WatchGodModeProtocol.buildData(
          seq,
          Uint8List.sublistView(bytes, offset, end),
        );
        if (ble.sendCommand(frame) == null) {
          throw StateError('命令通道中断');
        }
        offset = end;
        seq++;
        setState(() {
          _configSent = offset;
          _configStatus = '正在发送…';
        });
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      if (ble.sendCommand(WatchGodModeProtocol.buildEnd(
            WatchGodModeProtocol.crc32(bytes),
          )) ==
          null) {
        throw StateError('命令通道中断');
      }
      setState(() => _configStatus = '正在校验…');

      final status = await result.future.timeout(const Duration(seconds: 15));
      setState(() => _configStatus = _resultText(status));
      _notify('系统配置更新：${_resultText(status)}');
    } catch (error) {
      if (mounted) {
        setState(() => _configStatus = '更新失败：$error');
      }
    } finally {
      if (mounted) {
        setState(() {
          _updating = false;
          _readyWaiter = null;
          _resultWaiter = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final connected = ref.watch(connectedDeviceProvider);
    final commandReady = ref.read(bleManagerProvider).commandAvailable;

    return Scaffold(
      appBar: AppBar(title: const Text('上帝权限')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(Icons.security, color: cs.primary, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.deviceName, style: tt.titleSmall),
                      const SizedBox(height: 2),
                      Text(
                        '${widget.deviceId} · MTU ${connected?.mtu ?? '—'} · '
                        '${commandReady ? '命令通道就绪' : '命令通道不可用'}',
                        style: tt.bodySmall?.copyWith(color: cs.outline),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '直接收发 L2 帧，写入类指令会立即改变手表状态。',
            style: tt.bodySmall?.copyWith(color: AppTheme.onWarningContainer),
          ),
          const SizedBox(height: 16),
          Container(
            decoration: BoxDecoration(
              border: Border.all(color: cs.outline),
              borderRadius: BorderRadius.circular(8),
            ),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              leading: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.settings_suggest_outlined,
                  color: cs.primary,
                  size: 20,
                ),
              ),
              title: const Text('更新系统配置'),
              subtitle: Text(_configName ?? '选择一个 SYSTEM_Config 文件下发'),
              trailing: Icon(Icons.chevron_right, color: cs.outline),
              onTap: _updating ? null : _startSystemConfigUpdate,
            ),
          ),
          if (_configTotal > 0) ...[
            const SizedBox(height: 8),
            if (_updating)
              LinearProgressIndicator(
                value: _configSent / _configTotal,
              )
            else
              const SizedBox.shrink(),
            const SizedBox(height: 4),
            Text(
              '${_configStatus ?? ''} · $_configSent / $_configTotal',
              style: tt.bodySmall?.copyWith(color: cs.outline),
            ),
          ],
          const SizedBox(height: 20),
          Text('快捷指令', style: tt.titleSmall),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _quickCommands
                .map((command) => ActionChip(
                      avatar: Icon(command.icon, size: 18),
                      label: Text(command.label),
                      onPressed: () => _send(command.frame),
                    ))
                .toList(),
          ),
          const SizedBox(height: 20),
          Text('原始帧', style: tt.titleSmall),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: _frameCtrl,
                  maxLines: 2,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: cs.surfaceContainerHighest,
                    hintText: '02 00 30 00 01 01',
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  onPressed: _send,
                  icon: const Icon(Icons.send, size: 18),
                  label: const Text('发送'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Text('收发记录', style: tt.titleSmall),
              const Spacer(),
              IconButton(
                onPressed:
                    _entries.isEmpty ? null : () => setState(_entries.clear),
                icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                tooltip: '清空',
              ),
            ],
          ),
          if (_entries.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                '暂无收发记录',
                style: tt.bodySmall?.copyWith(color: cs.outline),
              ),
            )
          else
            ..._entries.map((entry) => _buildEntry(cs, tt, entry)),
        ],
      ),
    );
  }

  Widget _buildEntry(ColorScheme cs, TextTheme tt, _GodLogEntry entry) {
    final at = entry.at;
    final stamp = '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}:'
        '${at.second.toString().padLeft(2, '0')}';
    final color = entry.outbound ? cs.secondary : cs.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            entry.outbound ? Icons.arrow_upward : Icons.arrow_downward,
            size: 15,
            color: color,
          ),
          const SizedBox(width: 6),
          Text(
            stamp,
            style: tt.labelSmall?.copyWith(
              color: cs.outline,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              formatFrame(entry.frame),
              style: tt.bodySmall?.copyWith(fontFamily: 'monospace'),
            ),
          ),
        ],
      ),
    );
  }
}
