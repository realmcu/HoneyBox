import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/ble_provider.dart';
import '../../../services/watch_god_mode_protocol.dart';
import '../../../theme/app_theme.dart';

/// Gate for the privileged page. Deliberately trivial: it keeps casual taps
/// away during demos, not a security boundary.
const watchGodModePassword = '123';

/// Privileged command surface, laid out like the factory-test page. Each tile
/// is one privileged operation; only SYSTEM_CONFIG_UPDATE exists today.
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
  StreamSubscription<Uint8List>? _frames;
  Completer<WatchGodModeReady>? _readyWaiter;
  Completer<int>? _resultWaiter;

  bool _updating = false;
  String? _fileName;
  String _status = '选择文件下发';
  int _total = 0;
  int _sent = 0;

  @override
  void initState() {
    super.initState();
    _frames =
        ref.read(bleManagerProvider).commandNotifications.listen(_onFrame);
  }

  @override
  void dispose() {
    _frames?.cancel();
    super.dispose();
  }

  void _onFrame(Uint8List frame) {
    final ready = WatchGodModeProtocol.parseReady(frame);
    if (ready != null && _readyWaiter?.isCompleted == false) {
      _readyWaiter!.complete(ready);
    }
    final result = WatchGodModeProtocol.parseResult(frame);
    if (result != null && _resultWaiter?.isCompleted == false) {
      _resultWaiter!.complete(result);
    }
  }

  void _notify(String message) {
    if (!mounted) return;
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

  /// MP-tool images carry a 512-byte MP header in front of the IMG header,
  /// while the watch only accepts the IMG header + payload. Detect the
  /// prefix and drop it at send time so the phone keeps one file per MAC.
  static const int _mpHeaderBytes = 0x200;
  static const List<int> _imgMagic = [0x49, 0x4D, 0x47, 0x48, 0x44, 0x52];

  static bool _hasImgMagic(Uint8List data, int offset) {
    if (offset + _imgMagic.length > data.length) return false;
    for (var i = 0; i < _imgMagic.length; i++) {
      if (data[offset + i] != _imgMagic[i]) return false;
    }
    return true;
  }

  /// Returns the IMG header + payload view of [data], or null when the file
  /// is neither a plain image nor an MP-header-prefixed image.
  static Uint8List? _stripMpHeader(Uint8List data) {
    if (_hasImgMagic(data, 0)) return data;
    if (_hasImgMagic(data, _mpHeaderBytes)) {
      return Uint8List.sublistView(data, _mpHeaderBytes);
    }
    return null;
  }

  Future<void> _updateSystemConfig() async {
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
    final image = _stripMpHeader(bytes);
    if (image == null) {
      _notify('文件不是系统配置镜像（缺少 IMGHDR）');
      return;
    }
    bytes = image;
    if (bytes.length > WatchGodModeProtocol.maxImageBytes) {
      _notify('文件超过 16 KB，设备会拒绝');
      return;
    }

    final ready = Completer<WatchGodModeReady>();
    final result = Completer<int>();
    setState(() {
      _updating = true;
      _fileName = file.name;
      _status = '正在请求设备…';
      _total = bytes.length;
      _sent = 0;
      _readyWaiter = ready;
      _resultWaiter = result;
    });

    try {
      final request = WatchGodModeProtocol.buildRequest(bytes.length);
      if (ble.sendCommand(request) == null) {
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
          _sent = offset;
          _status = '正在发送…';
        });
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      if (ble.sendCommand(WatchGodModeProtocol.buildEnd(
            WatchGodModeProtocol.crc32(bytes),
          )) ==
          null) {
        throw StateError('命令通道中断');
      }
      setState(() => _status = '正在校验…');

      final status = await result.future.timeout(const Duration(seconds: 30));
      setState(() => _status = _resultText(status));
      _notify('系统配置更新：${_resultText(status)}');
    } catch (error) {
      if (mounted) {
        setState(() => _status = '更新失败：$error');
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
    final ready = ref.watch(bleManagerProvider).commandAvailable;

    return Scaffold(
      appBar: AppBar(title: const Text('上帝权限')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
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
                              '${widget.deviceId} · '
                              '${ready ? '命令通道就绪' : '命令通道不可用'}',
                              style: tt.bodySmall?.copyWith(color: cs.outline),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                GridView.count(
                  crossAxisCount: 2,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 1.45,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  children: [
                    _CommandTile(
                      icon: Icons.settings_suggest_outlined,
                      title: '更新系统配置',
                      status:
                          _fileName == null ? _status : '$_status\n$_fileName',
                      enabled: ready && !_updating,
                      onTap: _updateSystemConfig,
                    ),
                  ],
                ),
                if (_updating) ...[
                  const SizedBox(height: 14),
                  LinearProgressIndicator(
                    value: _total == 0 ? null : _sent / _total,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '已发送 $_sent / $_total',
                    style: tt.bodySmall?.copyWith(color: cs.outline),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CommandTile extends StatelessWidget {
  const _CommandTile({
    required this.icon,
    required this.title,
    required this.status,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String status;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: AppTheme.outline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 22, color: cs.primary),
              const Spacer(),
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context)
                    .textTheme
                    .titleSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                status,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: cs.outline),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
