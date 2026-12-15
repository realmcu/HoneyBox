import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../providers/transfer_provider.dart';
import '../../services/image_bin.dart';
import '../../services/image_jpeg.dart';
import '../../services/raster.dart';
import '../../services/resource_pack.dart';
import '../../services/resource_pack_service.dart';
import '../../services/l2_file_transfer.dart';
import '../../services/file_cache.dart';
import '../shared/cache_ui.dart';
import '../shared/color_picker_dialog.dart';
import '../shared/example_assets.dart';
import '../shared/file_send_layout.dart';
import '../shared/preview_frame.dart';
import '../shared/thumbnail_export.dart';

/// Page for converting a picked image to a device RGB565 `.bin` and sending it
/// over BLE. The preview is a fixed square viewport: on load the whole image is
/// scaled to fit (contain), and the user pinch-zooms / pans to frame the region
/// to send — whatever is inside the square frame becomes the output (letterbox
/// filled black). Then size 160/240/360/466/480 → auto RLE/uncompressed → send.
class ImagePage extends ConsumerStatefulWidget {
  final String deviceName;
  final String deviceId;

  const ImagePage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  @override
  ConsumerState<ImagePage> createState() => _ImagePageState();
}

const List<int> _sizePresets = [160, 240, 360, 466, 480];
const double _previewMaxHRatio = 0.5; // viewport max height = 50% of screen

// Common background (letterbox / out-of-frame) colors; the palette button lets
// the user pick any color beyond these.
const List<int> _bgColors = [
  0xFF000000, // black
  0xFFFFFFFF, // white
  0xFFFF3B30, // red
  0xFF34C759, // green
  0xFF007AFF, // blue
  0xFFFFCC00, // yellow
];

class _ImagePageState extends ConsumerState<ImagePage> {
  final _picker = ImagePicker();
  final TransformationController _tc = TransformationController();

  // Captured while mounted so dispose() never touches `ref` (see initState).
  late final TransferProgressNotifier _transfer;

  XFile? _selectedImage;
  ui.Image? _srcImage;
  int _srcW = 0;
  int _srcH = 0;
  String _fileName = 'image.bin';
  int _sourceSize = 0;

  // Square preview viewport side in px (set during layout; the frame == output).
  double _vp = 0;
  // Active pointers over the preview viewport. While > 0 the page scroll is
  // suppressed so a pinch-zoom / pan edits the image instead of scrolling the
  // page out from under the user's fingers.
  int _viewportPointers = 0;

  // Conversion options.
  int _size = kImageDefaultSize; // 360
  bool _dither = false;
  // Image quality (10..100). 100 = send the lossless RGB565 `.bin` (auto
  // RLE/uncompressed) as before; < 100 = encode + send baseline-4:2:0 JPEG at
  // this quality. The quality bar thus doubles as the RGB565↔JPEG selector.
  int _quality = 100;
  int _bgColor = 0xFF000000; // viewport letterbox / out-of-frame fill
  // Preview-only: fills the square corners outside the circle, extracted from
  // the selected image via Palette. Never affects the converted resource.
  Color? _previewBg;
  // Debounces the (background) preview-color extraction so it runs only after
  // the user stops pinch-zooming / panning, not on every interaction-end.
  final _bgDebounce = Debouncer(const Duration(milliseconds: 350));

  // Conversion result. RLE-compressed vs uncompressed are both computed; the
  // smaller wins automatically (no user toggle), and both sizes are shown.
  Uint8List? _bin;
  int _binSize = 0;
  int _rawSize = 0; // uncompressed RGB565 .bin size (also the JPEG baseline)
  int _rleSize = 0; // RLE-compressed .bin size
  bool _usedCompress = false; // whether RLE (the smaller one) was chosen
  bool _isJpeg = false; // whether _bin is a JPEG container (quality < 100)
  bool _converting = false;
  int _rebuildSeq = 0;

  // The framed output RGBA of the current result, kept so _send can render a
  // matching 160 circular thumbnail as the package's second resource.
  RgbaImage? _rendered;
  // Guards the async thumbnail/package build in _send against re-entrant taps
  // (the transfer's "sending" state only latches once send() is finally called).
  bool _packaging = false;

  // Cache mode: when a cached file is loaded, the editing UI is replaced by a
  // read-only panel and the send button re-sends the cached bytes as-is.
  CacheEntry? _cacheEntry;
  Uint8List? _cacheBytes;
  bool get _cacheMode => _cacheEntry != null;

  /// 示例素材（资源包里的 PNG）：路径 → 字节。空 = 没装资源包。
  Map<String, Uint8List> _exampleBytes = const {};

  @override
  void initState() {
    super.initState();
    // Capture the notifier while the element is still mounted. Using `ref`
    // inside dispose() throws (the element is already defunct there), which
    // would abort ConsumerStatefulElement.unmount() before it closes this
    // page's provider subscription — leaking a defunct listener that then
    // crashes on the next state write (markNeedsBuild on a defunct element).
    _transfer = ref.read(transferProgressProvider.notifier);
    _loadExamples();
  }

  /// 示例素材来自「资源包」，不随 APK 打包 —— 没装就保持空表，界面上留空并
  /// 给下载入口（见 ExampleStripSection）。
  Future<void> _loadExamples() async {
    final loaded = await ExampleAssets.load(ExampleAssets.images);
    if (!mounted) return;
    setState(() => _exampleBytes = loaded);
  }

  @override
  void dispose() {
    // Stop any in-flight send and clear stale status so re-entering starts
    // clean, via the captured notifier (never `ref` here). resetForDispose
    // defers the actual state write to a microtask so it lands after unmount
    // has closed this element's own subscription.
    _transfer.resetForDispose();
    _tc.dispose();
    _srcImage?.dispose();
    _bgDebounce.dispose();
    super.dispose();
  }

  bool get _isSending =>
      ref.read(transferProgressProvider).status == TransferStatus.sending;

  // ── Pick image ─────────────────────────────────────────────────────────────
  Future<void> _pickImage() async {
    if (_isSending) return;
    try {
      final image = await _picker.pickImage(source: ImageSource.gallery);
      if (image == null) return;

      final name = image.name.toLowerCase();
      if (name.endsWith('.gif')) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请使用 视频 / GIF 功能发送 GIF 文件')),
        );
        return;
      }

      final file = File(image.path);
      final bytes = await file.readAsBytes();
      if (bytes.length > 10 * 1024 * 1024) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('文件过大，建议压缩后发送')),
        );
        return;
      }

      final decoded = await decodeUiImage(bytes);
      if (!mounted) {
        decoded.dispose();
        return;
      }
      _applyDecoded(decoded, bytes.length, image.name, image);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('选择图片失败: $e')),
      );
    }
  }

  // Apply an already-decoded image as the current selection (shared by the
  // gallery picker and the built-in examples). [marker] is only a non-null
  // "something is loaded" flag — conversion works off [decoded], not its path.
  void _applyDecoded(ui.Image decoded, int byteLen, String name, XFile marker) {
    _srcImage?.dispose();
    final base =
        name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name;
    setState(() {
      _selectedImage = marker;
      _srcImage = decoded;
      _srcW = decoded.width;
      _srcH = decoded.height;
      _sourceSize = byteLen;
      _fileName = '$base.bin';
      _bin = null;
      _binSize = 0;
      _rawSize = 0;
      _rleSize = 0;
      _rendered = null;
      _tc.value = Matrix4.identity(); // reset zoom/pan to fit
    });
    ref.read(transferProgressProvider.notifier).reset();
    _rebuild();
    _extractPreviewBg();
  }

  // Derive the preview's outside-circle fill from the selected image (Palette).
  // Preview-only — does not touch _bgColor or the conversion pipeline.
  Future<void> _extractPreviewBg() async {
    // Never compute while a finger is on the preview (pan/scale in progress);
    // it resumes after the gesture ends via the debounced onInteractionEnd.
    if (_viewportPointers > 0) return;
    final image = _srcImage;
    if (image == null) return;
    final region = framedSourceRect(_vp, _srcW, _srcH, _tc.value);
    final color = await extractPreviewBg(image, region: region);
    if (!mounted || _srcImage != image) return;
    setState(() => _previewBg = color);
  }

  // Load one of the bundled example images (assets/example/img/*.png).
  Future<void> _loadExampleImage(String assetPath) async {
    if (_isSending) return;
    try {
      final bytes = _exampleBytes[assetPath] ??
          await ResourcePackService.loadAsset(assetPath);
      if (bytes == null) {
        throw '资源包未下载（示例素材在资源包里）';
      }
      final decoded = await decodeUiImage(bytes);
      if (!mounted) {
        decoded.dispose();
        return;
      }
      _applyDecoded(
          decoded, bytes.length, assetPath.split('/').last, XFile(assetPath));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('加载示例失败: $e')));
    }
  }

  // ── Conversion ───────────────────────────────────────────────────────────
  Future<void> _rebuild() async {
    final src = _srcImage;
    if (src == null || _srcW <= 0 || _srcH <= 0) return;
    if (_vp <= 0) {
      // Preview not laid out yet — retry once the viewport size is known.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _rebuild();
      });
      return;
    }
    final int token = ++_rebuildSeq;
    // Keep the previous result visible while re-converting so the info row and
    // send button don't flash on every zoom/pan; they update in place after.
    setState(() => _converting = true);
    try {
      // Map source px → output px from the current pinch-zoom transform.
      final double v = _vp;
      final double s0 = min(v / _srcW, v / _srcH); // contain scale in v×v box
      final double lx = (v - _srcW * s0) / 2;
      final double ly = (v - _srcH * s0) / 2;
      final m = _tc.value;
      final double k = m.getMaxScaleOnAxis();
      final double mtx = m.storage[12];
      final double mty = m.storage[13];
      final double f = _size / v; // viewport px → output px
      final double scaleOut = k * s0 * f;
      final double txOut = (k * lx + mtx) * f;
      final double tyOut = (k * ly + mty) * f;

      final RgbaImage img = await renderViewportRgba(
        src,
        outSize: _size,
        scale: scaleOut,
        tx: txOut,
        ty: tyOut,
        bgColor: _bgColor,
      );

      // Quality 100 → lossless RGB565 (auto RLE); < 100 → baseline-4:2:0 JPEG.
      // The uncompressed RGB565 size (header + w*h*2) is the shared baseline the
      // info row compares against, so compute it for both paths.
      final int rawSize = 8 + img.width * img.height * 2;
      final bool useJpeg = _quality < 100;
      final Uint8List bin;
      int rleSize = 0;
      bool usedCompress = false;
      if (useJpeg) {
        bin = buildImageJpegBin(
          img.rgba,
          img.width,
          img.height,
          quality: _quality,
        );
      } else {
        final ImageBinResult result = buildImageBinAdaptive(
          img.rgba,
          img.width,
          img.height,
          dither: _dither,
        );
        bin = result.bin;
        rleSize = result.rleSize;
        usedCompress = result.compressed;
      }
      if (token != _rebuildSeq || !mounted) return;
      setState(() {
        _bin = bin;
        _binSize = bin.length;
        _rawSize = rawSize;
        _rleSize = rleSize;
        _usedCompress = usedCompress;
        _isJpeg = useJpeg;
        _rendered = img;
        _converting = false;
      });
    } catch (e) {
      if (token != _rebuildSeq || !mounted) return;
      setState(() => _converting = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('转换失败: $e')),
      );
    }
  }

  // ── Option changes ─────────────────────────────────────────────────────────
  void _onSizeTap(int size) {
    if (_isSending || size == _size) return;
    setState(() => _size = size);
    _rebuild();
  }

  void _onDitherChange(bool v) {
    if (_isSending) return;
    setState(() => _dither = v);
    _rebuild();
  }

  // Live label / mode update while dragging; the (potentially heavy JPEG)
  // re-convert is deferred to onChangeEnd so it doesn't run on every tick.
  void _onQualityChanged(double v) {
    if (_isSending) return;
    final int q = v.round();
    if (q == _quality) return;
    setState(() => _quality = q);
  }

  void _onQualityChangeEnd(double v) {
    if (_isSending) return;
    _rebuild();
  }

  void _onBgColorTap(int c) {
    if (_isSending) return;
    setState(() => _bgColor = c);
    _rebuild();
  }

  void _onResetView() {
    if (_isSending) return;
    _tc.value = Matrix4.identity();
    _rebuild();
  }

  // ── Send ───────────────────────────────────────────────────────────────────
  // Wrap the converted picture + a generated thumbnail into a resource package
  // and send that. resource[0] is the picture (_bin, RGB565 or JPEG — the device
  // tells them apart via that payload's own header type byte, 0 = RGB565 /
  // 12 = JPEG); resource[1] is a 160 circular ARGB8565 thumbnail of the framed
  // frame. The device reads the package header's type/bg_color, so no trailing
  // content-kind byte is appended anymore. The whole package is what gets cached.
  Future<void> _send() async {
    final bin = _bin;
    final rendered = _rendered;
    if (bin == null ||
        rendered == null ||
        _converting ||
        _isSending ||
        _packaging) {
      return;
    }
    _packaging = true;
    try {
      // Preview background (outside-circle fill, extracted from the content;
      // falls back to the chosen colour). Used both as the header bg and as the
      // thumbnail's opaque disc, so the badge matches the on-screen preview.
      final int bgArgb = _previewBg?.toARGB32() ?? _bgColor;
      final ui.Image content = await imageFromRgba(rendered);
      final Uint8List thumb;
      try {
        thumb = await generateThumbnailArgb8565Bin(content, bgColor: bgArgb);
      } finally {
        content.dispose();
      }
      if (!mounted) return;
      final Uint8List pkg = buildResourcePack(
        type: ResourceType.image,
        bgColor: bgArgb,
        resources: [bin],
        thumbnail: thumb,
      );
      ref.read(transferProgressProvider.notifier).send(
            TYPE.image,
            pkg,
            _fileName,
            cache: CacheSpec(
              CacheKind.image,
              _isJpeg
                  ? {'size': '$_size', 'fmt': 'jpeg', 'q': '$_quality'}
                  : {'size': '$_size', 'cmp': _usedCompress ? 'rle' : 'raw'},
            ),
          );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打包失败: $e')),
      );
    } finally {
      _packaging = false;
    }
  }

  // ── Export thumbnail ─────────────────────────────────────────────────────
  // Save just the generated badge (the converted circular ARGB8565 thumbnail,
  // resource[1]) to a user-picked file — byte-for-byte what _send packages.
  // The filename carries the header/bg colour as a hex suffix.
  Future<void> _exportThumbnail() async {
    final rendered = _rendered;
    if (rendered == null || _isSending || _converting || _packaging) return;
    _packaging = true; // reuse the re-entrancy guard
    try {
      final int bgArgb = _previewBg?.toARGB32() ?? _bgColor;
      final ui.Image content = await imageFromRgba(rendered);
      final Uint8List thumb;
      try {
        thumb = await generateThumbnailArgb8565Bin(content, bgColor: bgArgb);
      } finally {
        content.dispose();
      }
      if (!mounted) return;
      await exportThumbnailBin(
        context,
        bin: thumb,
        sourceName: _fileName,
        bgColor: bgArgb,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导出失败: $e')),
      );
    } finally {
      _packaging = false;
    }
  }

  // ── Cache load / send ────────────────────────────────────────────────────
  Future<void> _loadCache() async {
    if (_isSending) return;
    final entry = await showCachePicker(context, CacheKind.image);
    if (entry == null || !mounted) return;
    try {
      final bytes = await entry.file.readAsBytes();
      if (!mounted) return;
      setState(() {
        _cacheEntry = entry;
        _cacheBytes = bytes;
      });
      ref.read(transferProgressProvider.notifier).reset();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('读取缓存失败: $e')));
    }
  }

  void _clearCache() {
    setState(() {
      _cacheEntry = null;
      _cacheBytes = null;
    });
  }

  // Re-send the loaded cache bytes unchanged; no cache: arg so it isn't re-cached.
  void _sendCache() {
    final bytes = _cacheBytes;
    final entry = _cacheEntry;
    if (bytes == null || entry == null || _isSending) return;
    // The cache holds the whole resource package (or, for legacy caches, a bare
    // bin); either way resend it verbatim — no trailing byte, no repackaging.
    ref.read(transferProgressProvider.notifier).send(
          entry.kind.fileType,
          bytes,
          entry.kind.deviceName,
        );
  }

  @override
  Widget build(BuildContext context) {
    final transferState = ref.watch(transferProgressProvider);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final sending = transferState.status == TransferStatus.sending;

    return Scaffold(
      appBar: AppBar(
        title: const Text('发送图片'),
        actions: [
          if (_selectedImage != null && !_cacheMode) ...[
            IconButton(
              onPressed:
                  (_rendered == null || _isSending || _converting || _packaging)
                      ? null
                      : _exportThumbnail,
              icon: const Icon(Icons.save_alt),
              tooltip: '导出缩略图',
            ),
            IconButton(
              onPressed: _isSending ? null : _pickImage,
              icon: const Icon(Icons.folder_open),
              tooltip: '更换图片',
            ),
          ],
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              // Freeze page scroll while the user is editing inside the preview
              // (pinch-zoom / pan) so the gesture never leaks into scrolling.
              physics: _viewportPointers > 0
                  ? const NeverScrollableScrollPhysics()
                  : null,
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: _cacheMode
                    ? [
                        CacheLoadedPanel(
                          entry: _cacheEntry!,
                          onChange: _loadCache,
                          onClear: _clearCache,
                        ),
                      ]
                    : [
                        // Always show the "loaded" layout; the preview viewport
                        // just stays empty (tap to pick) until an image is set.
                        _buildPreview(theme, cs),
                        const SizedBox(height: 10),
                        _buildExamples(theme, cs, enabled: !sending),
                        if (_srcImage != null) ...[
                          const SizedBox(height: 8),
                          _buildViewControls(theme, cs),
                        ],
                        const SizedBox(height: 16),
                        _buildSizeSelector(theme, cs),
                        const SizedBox(height: 8),
                        _buildBgColorRow(theme, cs),
                        const SizedBox(height: 8),
                        _buildEncodeRow(theme, cs),
                        const SizedBox(height: 12),
                        _buildBinInfo(theme, cs),
                      ],
              ),
            ),
          ),
          _buildBottomBar(theme, cs, transferState, sending),
        ],
      ),
    );
  }

  // Pinned bottom bar: transfer progress + status + action button, always
  // visible (does not scroll with the page content).
  Widget _buildBottomBar(
      ThemeData theme, ColorScheme cs, TransferState state, bool sending) {
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border:
            Border(top: BorderSide(color: cs.outline.withValues(alpha: 0.3))),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (sending)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: LinearProgressIndicator(
                    value: state.progress,
                    minHeight: 6,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              _buildStatus(theme, cs, state),
              const SizedBox(height: 12),
              _buildActionButton(cs, sending),
            ],
          ),
        ),
      ),
    );
  }

  // Empty circular viewport shown before an image is picked — tap to pick.
  Widget _buildEmptyViewport(ThemeData theme, ColorScheme cs, double v) {
    return GestureDetector(
      onTap: _isSending ? null : _pickImage,
      child: Container(
        width: v,
        height: v,
        alignment: Alignment.center,
        color: cs.surfaceContainerHighest,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add_photo_alternate_outlined,
                size: 44, color: cs.outline),
            const SizedBox(height: 8),
            Text('点击选择图片',
                style: theme.textTheme.bodyMedium?.copyWith(color: cs.outline)),
          ],
        ),
      ),
    );
  }

  // A horizontal strip of round example thumbnails under the preview; tapping
  // one loads that image directly. 素材在资源包里 —— 没装就显示空态 + 下载入口。
  Widget _buildExamples(ThemeData theme, ColorScheme cs,
      {required bool enabled}) {
    return ExampleStripSection(
      paths: ExampleAssets.images
          .where(_exampleBytes.containsKey)
          .toList(growable: false),
      enabled: enabled,
      thumbBuilder: (path) => Image.memory(
        _exampleBytes[path]!,
        fit: BoxFit.cover,
        cacheWidth: 120,
      ),
      onTap: _loadExampleImage,
    );
  }

  // Fixed circular viewport representing the device's round 360×360 screen. The
  // image is pinch-zoomed / panned underneath; on first load it fits (contain),
  // centered. The sent bitmap is still square (crop math unchanged) — the circle
  // just marks what the round screen actually shows, so frame content within it.
  Widget _buildPreview(ThemeData theme, ColorScheme cs) {
    final double maxH = MediaQuery.of(context).size.height * _previewMaxHRatio;
    return LayoutBuilder(
      builder: (context, constraints) {
        final double v = min(constraints.maxWidth, maxH);
        final double d = v - 2 * kPreviewMargin; // circle floats with a margin
        _vp = d;
        return Center(
          child: Listener(
            // Track fingers on the viewport so page scroll can be frozen while
            // the image is being pinch-zoomed / panned (see SingleChildScrollView).
            onPointerDown: (_) {
              // A new touch starts: drop any pending extraction so nothing
              // computes while the finger is down (see _extractPreviewBg).
              _bgDebounce.cancel();
              setState(() => _viewportPointers++);
            },
            onPointerUp: (_) => setState(
                () => _viewportPointers = (_viewportPointers - 1).clamp(0, 99)),
            onPointerCancel: (_) => setState(
                () => _viewportPointers = (_viewportPointers - 1).clamp(0, 99)),
            child: SizedBox(
              width: v,
              height: v,
              child: previewCircle(
                size: d,
                bg: _previewBg,
                child: _srcImage == null
                    ? _buildEmptyViewport(theme, cs, d)
                    : SizedBox(
                        width: d,
                        height: d,
                        child: Stack(
                          children: [
                            Positioned.fill(
                                child: ColoredBox(color: Color(_bgColor))),
                            InteractiveViewer(
                              transformationController: _tc,
                              minScale: 1.0,
                              maxScale: 8.0,
                              clipBehavior: Clip.hardEdge,
                              onInteractionEnd: (_) {
                                _rebuild();
                                _bgDebounce.run(_extractPreviewBg);
                              },
                              child: SizedBox(
                                width: d,
                                height: d,
                                child: RawImage(
                                    image: _srcImage, fit: BoxFit.contain),
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildViewControls(ThemeData theme, ColorScheme cs) {
    return Row(
      children: [
        Icon(Icons.pinch_outlined, size: 18, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: Text('双指缩放 / 拖动取景，圆内即屏幕显示区域',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant)),
        ),
        TextButton.icon(
          onPressed: _isSending ? null : _onResetView,
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('重置'),
        ),
      ],
    );
  }

  Widget _buildSizeSelector(ThemeData theme, ColorScheme cs) {
    // Wrap (not a plain Row) so the chips flow onto a second line instead of
    // overflowing when they don't all fit — five 3-digit presets exceed a
    // ~360dp-wide phone. Label is top-aligned to sit level with the first row.
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text('尺寸', style: theme.textTheme.titleSmall),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _sizePresets
                .map((s) => PresetChip(
                      label: '$s',
                      selected: _size == s,
                      onTap: _isSending ? null : () => _onSizeTap(s),
                    ))
                .toList(),
          ),
        ),
      ],
    );
  }

  // Background fill for the letterbox / out-of-frame area (visible when the
  // image is zoomed out or panned past an edge inside the circular viewport).
  Widget _buildBgColorRow(ThemeData theme, ColorScheme cs) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text('背景', style: theme.textTheme.titleSmall),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: ColorSwatchStrip(
            presets: _bgColors,
            selected: _bgColor,
            onChanged: _onBgColorTap,
            enabled: !_isSending,
          ),
        ),
      ],
    );
  }

  // "渐变优化" (Floyd–Steinberg dither, RGB565-only) and the image-quality bar
  // share one row. Quality 100 = lossless RGB565; below 100 = JPEG, where dither
  // has no effect, so the toggle is disabled outside the RGB565 (100%) mode.
  Widget _buildEncodeRow(ThemeData theme, ColorScheme cs) {
    final tt = theme.textTheme;
    final bool jpegMode = _quality < 100;
    final bool ditherEnabled = !jpegMode && !_isSending;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('渐变优化',
                style: tt.titleSmall?.copyWith(
                    color: ditherEnabled ? null : cs.onSurfaceVariant)),
            SizedBox(
              width: 40,
              child: Transform.scale(
                scale: 0.8,
                child: Switch(
                  value: _dither,
                  onChanged: ditherEnabled ? _onDitherChange : null,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Text('质量', style: tt.titleSmall),
            Expanded(
              child: Slider(
                value: _quality.toDouble(),
                min: 10,
                max: 100,
                divisions: 90,
                label: '$_quality%',
                onChanged: _isSending ? null : _onQualityChanged,
                onChangeEnd: _isSending ? null : _onQualityChangeEnd,
              ),
            ),
            // Fixed-width readout keeps the slider from shifting as the number
            // changes (10% → 100%). Widened + single-line so the widest value,
            // "100%", never soft-wraps into "100" / "%" on two lines.
            SizedBox(
              width: 52,
              child: Text('$_quality%',
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  softWrap: false,
                  style: tt.bodyMedium),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            jpegMode
                ? 'JPEG 压缩（baseline · YUV420），渐变优化不生效'
                : '100% 无损发送 RGB565（自动 RLE），可开渐变优化降色带',
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  Widget _buildBinInfo(ThemeData theme, ColorScheme cs) {
    final tt = theme.textTheme;

    if (_selectedImage == null) {
      return Text('点击上方预览区选择图片，或选择下方示例',
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant));
    }

    // Only before the very first result show the simple single line. During a
    // re-convert we keep the previous comparison rendered (below) so the row
    // never collapses/reflows while zooming/panning.
    if (_binSize == 0) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text('原图 ${formatFileSize(_sourceSize)}',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
          Row(
            children: [
              if (_converting)
                const Padding(
                  padding: EdgeInsets.only(right: 8),
                  child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                ),
              Text(_converting ? '转换中…' : '—',
                  style: tt.bodyMedium?.copyWith(
                      color: cs.primary, fontWeight: FontWeight.w600)),
            ],
          ),
        ],
      );
    }

    // Before/after comparison: savings are measured against the uncompressed
    // RGB565 size (_rawSize), which both encodings share as a baseline.
    final int savePct = _rawSize > 0 && _binSize < _rawSize
        ? (100 * (_rawSize - _binSize) / _rawSize).round()
        : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('原图 ${formatFileSize(_sourceSize)}',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            Text('$_size×$_size · 已用 ${formatFileSize(_binSize)}',
                style: tt.bodyMedium
                    ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600)),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            if (_isJpeg) ...[
              _sizeTag(cs, tt, 'JPEG $_quality%', _binSize, true),
              const SizedBox(width: 8),
              _sizeTag(cs, tt, 'RGB565', _rawSize, false),
            ] else ...[
              _sizeTag(cs, tt, '未压缩', _rawSize, !_usedCompress),
              const SizedBox(width: 8),
              _sizeTag(cs, tt, 'RLE 压缩', _rleSize, _usedCompress),
            ],
            const Spacer(),
            if (savePct > 0)
              Text('省 $savePct%',
                  style: tt.bodySmall?.copyWith(
                      color: cs.secondary, fontWeight: FontWeight.w600)),
          ],
        ),
      ],
    );
  }

  Widget _sizeTag(
      ColorScheme cs, TextTheme tt, String label, int bytes, bool selected) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: selected ? cs.primaryContainer : cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '$label ${formatFileSize(bytes)}',
        style: tt.bodySmall?.copyWith(
          color: selected ? cs.primary : cs.onSurfaceVariant,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    );
  }

  Widget _buildStatus(ThemeData theme, ColorScheme cs, TransferState state) {
    switch (state.status) {
      case TransferStatus.idle:
        return const SizedBox.shrink();
      case TransferStatus.sending:
        final pct = (state.progress * 100).toInt();
        return Text('$pct% · ${state.speedKBs} KB/s',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(color: cs.primary));
      case TransferStatus.done:
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.check_circle, size: 20, color: cs.secondary),
            const SizedBox(width: 6),
            Text('发送成功',
                style: theme.textTheme.bodyMedium?.copyWith(
                    color: cs.secondary, fontWeight: FontWeight.w600)),
          ],
        );
      case TransferStatus.error:
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline, size: 20, color: cs.error),
            const SizedBox(width: 6),
            Flexible(
              child: Text(state.errorMessage ?? '发送失败',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: cs.error, fontWeight: FontWeight.w600)),
            ),
          ],
        );
    }
  }

  Widget _buildActionButton(ColorScheme cs, bool sending) {
    if (sending) {
      return FilledButton.icon(
        onPressed: () => ref.read(transferProgressProvider.notifier).abort(),
        icon: const Icon(Icons.close),
        label: const Text('取消'),
        style: FilledButton.styleFrom(
          backgroundColor: cs.error,
          foregroundColor: cs.onError,
          minimumSize: const Size.fromHeight(48),
        ),
      );
    }
    final Widget primary;
    if (_cacheMode) {
      primary = FilledButton.icon(
        onPressed: _cacheBytes != null ? _sendCache : null,
        icon: const Icon(Icons.send),
        label: const Text('发送缓存'),
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
      );
    } else {
      // Stay enabled during a re-convert (the retained bin is still valid) to
      // avoid a color flash on each zoom/pan; _send() no-ops while _converting.
      final bool canSend = _bin != null && _selectedImage != null;
      primary = FilledButton.icon(
        onPressed: canSend ? _send : null,
        icon: const Icon(Icons.send),
        label: const Text('发送到设备'),
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
      );
    }
    // Circular "load cache" button sits to the left of the send button.
    return Row(
      children: [
        CacheLoadButton(onPressed: _loadCache),
        const SizedBox(width: 12),
        Expanded(child: primary),
      ],
    );
  }
}
