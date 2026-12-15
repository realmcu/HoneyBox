// ebadge_still_image_body.dart
//
// 静态图片（0x81）的发送页 —— 布局与交互对齐 demo 设备的「图片」页：
// 圆形预览里双指缩放 / 拖动取景，下面是一行产出信息与发送按钮。
//
// 与 demo 页的差别只有**出图口径**，因为设备认死了这些：
//   · 边长必须是 **466×466**（固件 `ASSET_JPEG_W/H`，按 SOF 严格比对，差一个像素
//     就判 PARAM）；
//   · 圆屏：圆外必须是纯黑（方图四角不能带内容）；
//   · 只发 JPEG，不套 16B GUI 头（设备落盘时自己补）。

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/ebadge_ble_transfer.dart';
import '../../services/ebadge_pkg_cache.dart';
import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import '../../services/ebadge_transfer_session.dart';
import '../../services/ebadge_wifi_transport.dart';
import '../../services/ebadge_xfer_config.dart';
import '../../services/file_cache.dart';
import '../../services/image_jpeg.dart';
import '../../services/raster.dart';
import '../../services/round_screen.dart';
import '../shared/cache_ui.dart';
import 'ebadge_xfer_spec.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 圆屏边长（固件硬约束）。
const int _kSide = kXferJpegSide;

/// 进内存的源图片上限：解码本身还要一份 RGBA，太大说明选错文件了。
const int _kMaxSourceBytes = 64 * 1024 * 1024;

class EBadgeStillImageBody extends ConsumerStatefulWidget {
  const EBadgeStillImageBody({
    super.key,
    required this.session,
    required this.deviceId,
  });

  final EBadgeSession session;
  final String deviceId;

  @override
  ConsumerState<EBadgeStillImageBody> createState() =>
      _EBadgeStillImageBodyState();
}

class _EBadgeStillImageBodyState extends ConsumerState<EBadgeStillImageBody> {
  ui.Image? _src;
  int _srcW = 0;
  int _srcH = 0;
  int _vp = 0;

  final _tc = TransformationController();

  int _quality = kStillImageQuality;

  /// 圆外是否涂黑。关掉后整张方图原样发出去（四角保留原内容）。
  bool _roundMask = true;
  Uint8List? _jpeg;
  bool _converting = false;

  /// 重算序号：缩放/改质量会连着触发，只有最后一次的结果能落到界面。
  int _seq = 0;

  bool _busy = false;
  int _sentBytes = 0;
  int _totalBytes = 0;
  String? _note;

  /// 当前这张是**从缓存载入**的成品 JPEG（`_cacheEntry != null`）。载入后不再
  /// 跟随取景框重算 —— 用户在缓存面板里就是为了「原样再发一次」。
  CacheEntry? _cacheEntry;

  EBadgeSession get _s => widget.session;

  @override
  void initState() {
    super.initState();
    _loadQuality();
  }

  @override
  void dispose() {
    _src?.dispose();
    _tc.dispose();
    super.dispose();
  }

  Future<void> _loadQuality() async {
    final cfg = await EBadgeXferConfigStore.load(
      widget.deviceId,
      EBadgePkgType.stillImage,
    );
    if (!mounted || cfg.imageQuality == _quality) return;
    setState(() => _quality = cfg.imageQuality);
    if (_src != null) _rebuild();
  }

  Future<void> _pick() async {
    final res = await FilePicker.platform.pickFiles(withData: false);
    if (res == null || res.files.isEmpty) return;
    final f = res.files.first;
    if (f.path == null || f.path!.isEmpty) {
      setState(() => _note = '拿不到文件路径');
      return;
    }
    final Uint8List bytes;
    try {
      bytes = await File(f.path!).readAsBytes();
    } catch (e) {
      setState(() => _note = '读取失败：$e');
      return;
    }
    if (bytes.length > _kMaxSourceBytes) {
      setState(() => _note = '图片 ${ebadgeBytesText(bytes.length)} 太大');
      return;
    }
    try {
      final img = await decodeUiImage(bytes);
      if (!mounted) return;
      setState(() {
        // 重新选图 = 换内容：把"来自缓存"的标记清掉。不清的话 `_rebuild()` 会
        // 一直早退，新选的图根本不会被合成/编码。
        _cacheEntry = null;
        _src?.dispose();
        _src = img;
        _srcW = img.width;
        _srcH = img.height;
        _jpeg = null;
        _note = null;
      });
      _tc.value = Matrix4.identity();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _rebuild();
      });
    } catch (e) {
      setState(() => _note = '解码失败：$e');
    }
  }

  /// 把当前取景（缩放/拖动）落到 466×466 的圆屏 JPEG 上。
  Future<void> _rebuild() async {
    // 从缓存载入的成品不跟随取景框重算：那种情况下用户要的就是「原样再发一次」。
    if (_cacheEntry != null) return;
    final src = _src;
    if (src == null || _srcW <= 0 || _srcH <= 0) return;
    if (_vp <= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _rebuild();
      });
      return;
    }
    final int token = ++_seq;
    setState(() => _converting = true);
    try {
      final double v = _vp.toDouble();
      final double s0 = (_srcW < _srcH ? v / _srcW : v / _srcH); // contain
      final double lx = (v - _srcW * s0) / 2;
      final double ly = (v - _srcH * s0) / 2;
      final m = _tc.value;
      final double k = m.getMaxScaleOnAxis();
      final double f = _kSide / v;
      final RgbaImage framed = await renderViewportRgba(
        src,
        outSize: _kSide,
        scale: k * s0 * f,
        tx: (k * lx + m.storage[12]) * f,
        ty: (k * ly + m.storage[13]) * f,
        bgColor: kRoundScreenBg,
      );
      final RgbaImage round = _roundMask ? _applyRoundMask(framed) : framed;
      final Uint8List jpeg = encodeBaselineJpegYuv420(
        round.rgba,
        round.width,
        round.height,
        quality: _quality,
      );
      if (!mounted || token != _seq) return;
      setState(() {
        _jpeg = jpeg;
        _converting = false;
      });
    } catch (e) {
      if (!mounted || token != _seq) return;
      setState(() {
        _converting = false;
        _note = '生成失败：$e';
      });
    }
  }

  /// 圆外涂黑：内切圆以外一律纯黑（设备是圆屏，方角不能带内容）。
  static RgbaImage _applyRoundMask(RgbaImage img) {
    final w = img.width;
    final h = img.height;
    final out = Uint8List.fromList(img.rgba);
    final double r = (w < h ? w : h) / 2;
    final double cx = w / 2;
    final double cy = h / 2;
    for (var y = 0; y < h; y++) {
      final dy = y + 0.5 - cy;
      for (var x = 0; x < w; x++) {
        final dx = x + 0.5 - cx;
        if (dx * dx + dy * dy <= r * r) continue;
        final o = (y * w + x) * 4;
        out[o] = 0;
        out[o + 1] = 0;
        out[o + 2] = 0;
        out[o + 3] = 255;
      }
    }
    return RgbaImage(out, w, h);
  }

  void _setQuality(int q) {
    if (q == _quality) return;
    setState(() => _quality = q);
    _persistQuality(q);
    _rebuild();
  }

  /// 记质量时**先读回再改一项** —— 直接写一整个新配置会把同键下的其它字段
  /// （组合下标、视频质量）清成默认值。
  Future<void> _persistQuality(int q) async {
    final cfg = await EBadgeXferConfigStore.load(
      widget.deviceId,
      EBadgePkgType.stillImage,
    );
    await EBadgeXferConfigStore.save(
      widget.deviceId,
      EBadgePkgType.stillImage,
      cfg.copyWith(imageQuality: q),
    );
  }

  Future<void> _send() async {
    final jpeg = _jpeg;
    if (jpeg == null) return;
    setState(() {
      _busy = true;
      _sentBytes = 0;
      _totalBytes = 0;
      _note = '准备中…';
    });

    final members = [
      EBadgeXferMember(
        body: jpeg,
        fileType: EBadgeFileType.jpeg,
        label: 'static:${jpeg.length}B',
      ),
    ];
    String? err;
    if (kXferSpecStill.transport == XferTransport.ble) {
      err = await EBadgeBleTransfer(
        link: _s.link,
        onBytes: (sent, total) {
          if (mounted) {
            setState(() {
              _sentBytes = sent;
              _totalBytes = total;
            });
          }
        },
        onStage: (stage, detail) {
          if (!mounted) return;
          setState(() => _note =
              '${_bleStageText(stage)}${detail == null ? '' : '：$detail'}');
        },
      ).run(pkgType: EBadgePkgType.stillImage, members: members);
    } else {
      err = await EBadgeTransferSession(
        link: _s.link,
        wifi: EBadgeWifiTransport(),
        onBytes: (sent, total) {
          if (mounted) {
            setState(() {
              _sentBytes = sent;
              _totalBytes = total;
            });
          }
        },
        onStage: (stage, detail) {
          if (!mounted) return;
          setState(() => _note =
              '${_stageText(stage)}${detail == null ? '' : '：$detail'}');
        },
      ).run(pkgType: EBadgePkgType.stillImage, members: members);
    }

    if (!mounted) return;
    if (kDebugMode) {
      debugPrint('[xfer] pkg=0x${EBadgePkgType.stillImage.toRadixString(16)} '
          'fromCache=${_cacheEntry != null} err=$err');
    }
    setState(() {
      _busy = false;
      _note = err ?? '完成';
    });
    if (err == null) await _saveToCache();
  }

  // ── 缓存 ─────────────────────────────────────────────────────────────────

  String get _pkgKey => EBadgePkgType.stillImage.toRadixString(16);

  Future<void> _loadFromCache() async {
    final entry = await showCachePicker(
      context,
      CacheKind.xpyPack,
      where: (e) => e.params['pkg'] == _pkgKey,
      label: '静态图片',
    );
    if (entry == null || !mounted) return;
    EBadgeCachedPack? pack;
    try {
      pack = EBadgeCachedPack.decode(await entry.file.readAsBytes());
    } catch (_) {
      pack = null;
    }
    if (pack == null || pack.members.length != 1) {
      setState(() => _note = '这条缓存读不出来，已忽略');
      return;
    }
    // 缓存里的成品回显到预览区：解码成 ui.Image 塞给取景框，这样载入后立刻
    // 看得见画面（不用再走一遍取景 → 合成 → 编码）。
    ui.Image? shown;
    try {
      shown = await decodeUiImage(pack.members.first.body);
    } catch (_) {
      shown = null;
    }
    if (!mounted) {
      shown?.dispose();
      return;
    }
    setState(() {
      _jpeg = pack!.members.first.body;
      if (shown != null) {
        _src?.dispose();
        _src = shown;
        _srcW = shown.width;
        _srcH = shown.height;
      }
      _cacheEntry = entry;
      _note = '已载入缓存，可直接发送（不用再转换）';
    });
  }

  Future<void> _saveToCache() async {
    // 从缓存载入的内容不再回存，避免池子里堆重复项。
    if (_cacheEntry != null) return;
    final jpeg = _jpeg;
    if (jpeg == null) return;
    try {
      await ref.read(fileCacheProvider).add(
        CacheKind.xpyPack,
        EBadgeCachedPack(
          pkgType: EBadgePkgType.stillImage,
          variant: 0,
          members: [
            EBadgeCachedMember(
              baseType: EBadgeFileType.jpeg,
              label: '静态图片',
              fileName: 'static.bin',
              body: jpeg,
              preview: jpeg,
            ),
          ],
        ).encode(),
        {'pkg': _pkgKey},
      );
    } catch (_) {
      // 见 ebadge_xfer_page：缓存写失败不影响发送结果。
    }
  }

  void _clearCacheEntry() {
    setState(() {
      _cacheEntry = null;
      _jpeg = null;
      _note = '已清空载入的缓存内容';
    });
  }

  static String _stageText(EBadgeXferStage s) => switch (s) {
        EBadgeXferStage.idle => '空闲',
        EBadgeXferStage.waitDecision => '等设备同意',
        EBadgeXferStage.waitApInfo => '等 AP 信息',
        EBadgeXferStage.joiningAp => '连热点',
        EBadgeXferStage.uploading => '上传中',
        EBadgeXferStage.waitDone => '等入库结论',
        EBadgeXferStage.done => '成功',
        EBadgeXferStage.failed => '失败',
      };

  static String _bleStageText(EBadgeBleStage s) => switch (s) {
        EBadgeBleStage.idle => '空闲',
        EBadgeBleStage.waitDecision => '等设备同意',
        EBadgeBleStage.sending => '发送中',
        EBadgeBleStage.waitDone => '等入库结论',
        EBadgeBleStage.done => '成功',
        EBadgeBleStage.failed => '失败',
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final jpeg = _jpeg;
    final disabled = _busy || _converting;

    // 与 demo 图片页一样：取景预览钉在上半屏，设置区在下面自己滚。
    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
          color: cs.surface,
          child: _buildPreview(cs),
        ),
        Divider(height: 1, color: cs.outline),
        Expanded(child: _buildSettings(cs, jpeg, disabled)),
      ],
    );
  }

  Widget _buildSettings(
    ColorScheme cs,
    Uint8List? jpeg,
    bool disabled,
  ) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        EBadgeActionRow(
          label: '选择图片',
          busy: disabled,
          onPressed: _pick,
        ),
        const EBadgeSection('输出'),
        Row(
          children: [
            const Text('质量', style: TextStyle(fontSize: 12)),
            Expanded(
              child: Slider(
                value: _quality.toDouble(),
                min: 10,
                max: 100,
                divisions: 90,
                label: '$_quality',
                onChanged: disabled ? null : (v) => _setQuality(v.round()),
              ),
            ),
            Text('$_quality', style: const TextStyle(fontSize: 12)),
          ],
        ),
        SwitchListTile(
          value: _roundMask,
          onChanged: disabled
              ? null
              : (v) {
                  setState(() => _roundMask = v);
                  _rebuild();
                },
          title: const Text('圆外纯黑', style: TextStyle(fontSize: 13)),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        const EBadgeSection('执行'),
        // 缓存与其它 xpy 页一致：成功发过的成品可以留着原样重发，不必重新
        // 解码 / 裁切 / 编码。
        if (_cacheEntry != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              children: [
                const Icon(Icons.history, size: 16, color: Color(0xFF5F6368)),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text('当前图片来自缓存，可直接发送', style: TextStyle(fontSize: 12)),
                ),
                TextButton(
                  onPressed: disabled ? null : _clearCacheEntry,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: const Text('清空'),
                ),
              ],
            ),
          ),
        Row(
          children: [
            CacheLoadButton(
              onPressed: disabled ? null : _loadFromCache,
              tooltip: '载入缓存（跳过转换）',
            ),
            const SizedBox(width: 8),
            Expanded(
              child: EBadgeActionRow(
                label: '发送',
                busy: disabled,
                onPressed: jpeg == null || _busy ? null : _send,
                // 产出规格并进说明行：原来单独一行「产出：466×466 · 12.3KB」，
                // 和发送按钮说的是同一件事。
                note: '$_kSide×$_kSide JPEG'
                    '${jpeg == null ? '' : ' · ${ebadgeBytesText(jpeg.length)}'}'
                    '${_converting ? ' · 生成中…' : ''}',
              ),
            ),
          ],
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
                ? '${ebadgeBytesText(_sentBytes)} / ${ebadgeBytesText(_totalBytes)}'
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
      ],
    );
  }

  /// 方形取景区 + 圆形遮罩。与 demo 图片页同一套观感：圆内是设备显示的内容。
  Widget _buildPreview(ColorScheme cs) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final double v = constraints.maxWidth.clamp(0.0, 320.0);
        _vp = v.toInt();
        return Center(
          child: SizedBox(
            width: v,
            height: v,
            child: ClipOval(
              child: ColoredBox(
                color: const Color(kRoundScreenBg),
                child: _src == null
                    ? Center(
                        child: Icon(Icons.image_outlined,
                            size: 40, color: cs.onSurfaceVariant),
                      )
                    : InteractiveViewer(
                        transformationController: _tc,
                        minScale: 1.0,
                        maxScale: 8.0,
                        clipBehavior: Clip.hardEdge,
                        onInteractionEnd: (_) => _rebuild(),
                        child: SizedBox(
                          width: v,
                          height: v,
                          child: RawImage(image: _src, fit: BoxFit.contain),
                        ),
                      ),
              ),
            ),
          ),
        );
      },
    );
  }
}
