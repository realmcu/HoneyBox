import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/converter.dart';
import '../../i18n/app_strings.dart';
import '../../services/ebadge_pkg_cache.dart';
import '../../services/file_cache.dart';
import '../../services/image_bin.dart';
import '../../services/image_jpeg.dart';
import '../../services/resource_pack.dart';
import 'file_send_layout.dart';

// ── Formatting helpers (shared by the picker, panel and management page) ──────

/// Leading icon for a cache category.
IconData cacheKindIcon(CacheKind kind) {
  switch (kind) {
    case CacheKind.image:
      return Icons.image_outlined;
    case CacheKind.danmaku:
      return Icons.subtitles_outlined;
    case CacheKind.video:
      return Icons.movie_outlined;
    case CacheKind.xpyPack:
      return Icons.workspace_premium;
  }
}

String _two(int n) => n < 10 ? '0$n' : '$n';

/// `yyyy-MM-dd HH:mm` for a cache entry's timestamp.
String cacheTimeLabel(DateTime t) =>
    '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}';

/// Human-readable one-line summary of an entry's conversion parameters, derived
/// from the filename (mirrors what each page shows in its own convert-info row).
String cacheParamSummary(CacheEntry e, AppStrings strings) {
  final p = e.params;
  final parts = <String>[];
  switch (e.kind) {
    case CacheKind.image:
      final size = p['size'];
      if (size != null) parts.add('$size×$size');
      if (p['fmt'] == 'jpeg') {
        final q = p['q'];
        parts.add(q != null ? 'JPEG $q%' : 'JPEG');
      } else {
        final cmp = p['cmp'];
        if (cmp == 'rle') {
          parts.add('RLE');
        } else if (cmp == 'raw') {
          parts.add(strings.cacheUncompressed);
        }
      }
      break;
    case CacheKind.danmaku:
      final w = p['w'], h = p['h'];
      if (w != null && h != null) parts.add('$w×$h');
      break;
    case CacheKind.video:
      // Source tag first, so 视频/GIF/轮播 are distinguishable in the list and
      // management page (plain video carries no tag).
      switch (p['src']) {
        case 'gif':
          parts.add('GIF');
          break;
        case 'slideshow':
          parts.add(strings.cacheLabelCarousel);
          break;
      }
      final size = p['size'];
      if (size != null) parts.add('$size×$size');
      final fps = p['fps'];
      if (fps != null) parts.add('${fps}fps');
      final frames = int.tryParse(p['frames'] ?? '');
      if (frames != null) parts.add(strings.cacheFrames(frames));
      final slides = int.tryParse(p['slides'] ?? '');
      if (slides != null) parts.add(strings.cacheImages(slides));
      break;
    case CacheKind.xpyPack:
      // 徽章整包：只标出包号，成员构成由页面自己说明。
      final pkg = int.tryParse(e.params['pkg'] ?? '', radix: 16);
      if (pkg != null) parts.add('0x${pkg.toRadixString(16).toUpperCase()}');
      break;
  }
  return parts.isEmpty ? e.kind.label : parts.join(' · ');
}

/// Decode a cache entry to a preview image (image/danmaku only; video → null).
/// Callers own the returned [ui.Image] and must dispose it.
Future<ui.Image?> loadCacheThumb(CacheEntry e) async {
  if (e.kind == CacheKind.video) return null;
  // 徽章整包：缓存里存了每一件的预览 JPEG（视频是首帧），取第一件能用的。
  if (e.kind == CacheKind.xpyPack) {
    try {
      final pack = EBadgeCachedPack.decode(await e.file.readAsBytes());
      final preview = pack?.members
          .map((m) => m.preview)
          .firstWhere((p) => p != null && p.isNotEmpty, orElse: () => null);
      if (preview == null) return null;
      final codec = await ui.instantiateImageCodec(preview);
      final frame = await codec.getNextFrame();
      return frame.image;
    } catch (_) {
      return null;
    }
  }
  try {
    final raw = await e.file.readAsBytes();
    // New caches hold the whole resource package; the preview is its primary
    // resource (resource[0] — the full picture/danmaku). Legacy caches are a
    // bare bin, for which packagePrimaryResource returns null → use as-is.
    final bytes = packagePrimaryResource(raw) ?? raw;
    // Image caches come in two formats under the same CacheKind.image: an RGB565
    // `.bin` or a JPEG container (header type byte distinguishes them). A JPEG
    // container decodes through Flutter's native codec off its stripped JFIF
    // payload; RGB565 (and danmaku) expands to RGBA via our own decoder.
    final jpeg = imageJpegPayload(bytes);
    if (jpeg != null) {
      final codec = await ui.instantiateImageCodec(jpeg);
      final frame = await codec.getNextFrame();
      return frame.image;
    }
    final px = decodeImageBin(bytes);
    if (px == null) return null;
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      px.rgba,
      px.width,
      px.height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    // await so a decode failure surfaces into this try's catch, not an
    // unhandled rejection on the returned future (unawaited_return_in_try_block).
    return await completer.future;
  } catch (_) {
    return null;
  }
}

/// Decode a cache entry's embedded circular badge — resource[1], the 160×160
/// ARGB8565 thumbnail — to an image, plus the package header's bg colour
/// (0x00RRGGBB). Returns `(null, bgColor)` if the package carries no thumbnail
/// and `(null, null)` for a legacy bare-bin cache (no package) or on failure.
/// Callers own the returned [ui.Image] and must dispose it.
Future<({ui.Image? image, int? bgColor})> loadCacheBadge(CacheEntry e) async {
  try {
    final raw = await e.file.readAsBytes();
    final pack = parseResourcePack(raw);
    if (pack == null) return (image: null, bgColor: null); // legacy bare bin
    final thumb = pack.thumbnail;
    if (thumb == null) return (image: null, bgColor: pack.bgColor);
    final px = decodeArgb8565Bin(thumb);
    if (px == null) return (image: null, bgColor: pack.bgColor);
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      px.rgba,
      px.width,
      px.height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return (image: await completer.future, bgColor: pack.bgColor);
  } catch (_) {
    return (image: null, bgColor: null);
  }
}

// ── Thumbnail ─────────────────────────────────────────────────────────────────

/// Square rounded thumbnail for a cache entry. Decodes image/danmaku previews
/// itself (and disposes the decoded image), shows a category icon for video and
/// on decode failure.
class CacheThumb extends StatefulWidget {
  final CacheEntry entry;
  final double size;
  const CacheThumb({super.key, required this.entry, this.size = 48});

  @override
  State<CacheThumb> createState() => _CacheThumbState();
}

class _CacheThumbState extends State<CacheThumb> {
  ui.Image? _img;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(CacheThumb old) {
    super.didUpdateWidget(old);
    if (old.entry.file.path != widget.entry.file.path) {
      _img?.dispose();
      _img = null;
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    final img = await loadCacheThumb(widget.entry);
    if (!mounted) {
      img?.dispose();
      return;
    }
    setState(() {
      _img?.dispose();
      _img = img;
      _loading = false;
    });
  }

  @override
  void dispose() {
    _img?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = widget.size;
    Widget content;
    if (widget.entry.kind == CacheKind.video || (!_loading && _img == null)) {
      content = Icon(cacheKindIcon(widget.entry.kind),
          color: cs.onSurfaceVariant, size: s * 0.5);
    } else if (_img == null) {
      content = SizedBox(
        width: s * 0.4,
        height: s * 0.4,
        child: const CircularProgressIndicator(strokeWidth: 2),
      );
    } else {
      content = SizedBox(
        width: s,
        height: s,
        child: RawImage(image: _img, fit: BoxFit.cover),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: s,
        height: s,
        color: cs.surfaceContainerHighest,
        alignment: Alignment.center,
        child: content,
      ),
    );
  }
}

// ── Badge view ────────────────────────────────────────────────────────────────

/// Previews a cache entry's embedded circular badge (resource[1]) centered on
/// its header bg colour — i.e. exactly how the round device screen renders it:
/// the badge frame is transparent, so the (variable) bg shows through. Decodes
/// the ARGB8565 badge itself and disposes it; shows a note for legacy bare-bin
/// caches that carry no embedded thumbnail.
class CacheBadgeView extends StatefulWidget {
  final CacheEntry entry;
  final double? maxHeight;
  const CacheBadgeView({super.key, required this.entry, this.maxHeight});

  @override
  State<CacheBadgeView> createState() => _CacheBadgeViewState();
}

class _CacheBadgeViewState extends State<CacheBadgeView> {
  ui.Image? _badge;
  int? _bgColor;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(CacheBadgeView old) {
    super.didUpdateWidget(old);
    if (old.entry.file.path != widget.entry.file.path) {
      _badge?.dispose();
      _badge = null;
      _bgColor = null;
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    final res = await loadCacheBadge(widget.entry);
    if (!mounted) {
      res.image?.dispose();
      return;
    }
    setState(() {
      _badge?.dispose();
      _badge = res.image;
      _bgColor = res.bgColor;
      _loading = false;
    });
  }

  @override
  void dispose() {
    _badge?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final double maxH =
        widget.maxHeight ?? MediaQuery.of(context).size.height * 0.34;
    // The device fills the round screen with the header bg (0x00RRGGBB); show it
    // opaque behind the badge. Legacy caches (no package) have no bg → surface.
    final Color bg = _bgColor == null
        ? cs.surfaceContainerHighest
        : Color(0xFF000000 | (_bgColor! & 0x00FFFFFF));
    Widget content;
    if (_loading) {
      content = const SizedBox(
        width: 28,
        height: 28,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (_badge == null) {
      content = Text(AppStrings.of(context).cacheNoThumbnail,
          style:
              theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant));
    } else {
      final double side = maxH - 24;
      content = SizedBox(
        width: side,
        height: side,
        child: RawImage(image: _badge, fit: BoxFit.contain),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: Container(
        height: maxH,
        width: double.infinity,
        color: bg,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(12),
        child: content,
      ),
    );
  }
}

// ── Load button (circular; sits left of the send button) ──────────────────────

/// Round outlined button used to open the cache picker. Placed to the left of a
/// page's primary send/convert button.
class CacheLoadButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final String? tooltip;
  const CacheLoadButton({super.key, required this.onPressed, this.tooltip});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final button = SizedBox(
      width: 48,
      height: 48,
      child: OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          shape: const CircleBorder(),
          padding: EdgeInsets.zero,
          side: BorderSide(color: cs.outline),
          foregroundColor: cs.primary,
        ),
        child: const Icon(Icons.history, size: 22),
      ),
    );
    // `Tooltip` asserts when neither `message` nor `richMessage` is given ——
    // 调用方不传 tooltip 时（demo 各页就是这样）整个页面会直接变成红屏。
    final tip = tooltip;
    if (tip == null || tip.isEmpty) return button;
    return Tooltip(message: tip, child: button);
  }
}

// ── Picker sheet ──────────────────────────────────────────────────────────────

/// Show a modal sheet listing cached files of [kind]; resolves to the chosen
/// [CacheEntry], or null if dismissed. Entries can also be deleted in place.
/// [where] optionally narrows a shared pool (e.g. only carousels); [label]
/// overrides the category word shown in the title / empty state.
Future<CacheEntry?> showCachePicker(
  BuildContext context,
  CacheKind kind, {
  bool Function(CacheEntry)? where,
  String? label,
}) {
  return showModalBottomSheet<CacheEntry>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => _CachePickerSheet(kind: kind, where: where, label: label),
  );
}

class _CachePickerSheet extends ConsumerStatefulWidget {
  final CacheKind kind;
  final bool Function(CacheEntry)? where;
  final String? label;
  const _CachePickerSheet({required this.kind, this.where, this.label});

  @override
  ConsumerState<_CachePickerSheet> createState() => _CachePickerSheetState();
}

class _CachePickerSheetState extends ConsumerState<_CachePickerSheet> {
  late Future<List<CacheEntry>> _future;

  String _label(BuildContext context) =>
      widget.label ?? AppStrings.of(context).cacheKindLabel(widget.kind);

  @override
  void initState() {
    super.initState();
    _future = ref
        .read(fileCacheProvider)
        .list(kind: widget.kind, where: widget.where);
  }

  void _reload() {
    setState(() {
      _future = ref
          .read(fileCacheProvider)
          .list(kind: widget.kind, where: widget.where);
    });
  }

  Future<void> _delete(CacheEntry e) async {
    await ref.read(fileCacheProvider).delete(e.file);
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.7),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Row(
                children: [
                  Icon(cacheKindIcon(widget.kind), size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Text(AppStrings.of(context).cachePick(_label(context)),
                      style: theme.textTheme.titleMedium),
                ],
              ),
            ),
            Flexible(
              child: FutureBuilder<List<CacheEntry>>(
                future: _future,
                builder: (context, snap) {
                  if (!snap.hasData) {
                    return const Padding(
                      padding: EdgeInsets.all(32),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  final items = snap.data!;
                  if (items.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                          AppStrings.of(context).cacheEmptyFor(_label(context)),
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(color: cs.onSurfaceVariant)),
                    );
                  }
                  return ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 8),
                    itemCount: items.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final e = items[i];
                      return ListTile(
                        leading: CacheThumb(entry: e),
                        title: Text(
                            cacheParamSummary(e, AppStrings.of(context)),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          '${cacheTimeLabel(e.time)} · ${formatFileSize(e.size)}',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                        trailing: IconButton(
                          icon: Icon(Icons.delete_outline, color: cs.error),
                          tooltip: AppStrings.of(context).delete,
                          onPressed: () => _delete(e),
                        ),
                        onTap: () => Navigator.of(context).pop(e),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Loaded-cache panel (replaces a page's editing UI in cache mode) ───────────

/// Shown in place of a sender page's editing content once a cache file is
/// loaded: a [CachePreview] plus its size and parameters, presented like the
/// normal convert-info so the user can confirm before re-sending. [onChange]
/// reopens the picker; [onClear] exits cache mode.
class CacheLoadedPanel extends StatelessWidget {
  final CacheEntry entry;
  final VoidCallback onChange;
  final VoidCallback onClear;
  const CacheLoadedPanel({
    super.key,
    required this.entry,
    required this.onChange,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CachePreview(entry: entry),
        const SizedBox(height: 16),
        CacheInfoCard(entry: entry),
        const SizedBox(height: 8),
        Row(
          children: [
            TextButton.icon(
              onPressed: onChange,
              icon: const Icon(Icons.swap_horiz, size: 18),
              label: Text(AppStrings.of(context).cacheReplace),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: onClear,
              icon: const Icon(Icons.close, size: 18),
              label: Text(AppStrings.of(context).cacheCancelLoad),
            ),
          ],
        ),
      ],
    );
  }
}

// ── Info card (kind · size · params · time) ───────────────────────────────────

/// The rounded info block shown beneath a preview: category, file size, the
/// param summary and the timestamp. Shared by [CacheLoadedPanel] and the
/// management-page preview sheet.
class CacheInfoCard extends StatelessWidget {
  final CacheEntry entry;
  const CacheInfoCard({super.key, required this.entry});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final e = entry;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(cacheKindIcon(e.kind), size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Text(
                  AppStrings.of(context).cacheKindTitle(
                      AppStrings.of(context).cacheKindLabel(e.kind)),
                  style: theme.textTheme.titleSmall),
              const Spacer(),
              Text(formatFileSize(e.size),
                  style: theme.textTheme.bodyMedium?.copyWith(
                      color: cs.primary, fontWeight: FontWeight.w600)),
            ],
          ),
          const SizedBox(height: 6),
          Text(cacheParamSummary(e, AppStrings.of(context)),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant)),
          const SizedBox(height: 2),
          Text(cacheTimeLabel(e.time),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }
}

// ── Preview sheet (view a cache file, e.g. from the management page) ──────────

/// Show a modal sheet that previews [entry] (image/danmaku still or looping
/// video) with its info card and a delete action. Resolves to `true` if the
/// entry was deleted — so the caller can refresh its list — otherwise null.
Future<bool?> showCachePreview(BuildContext context, CacheEntry entry) {
  return showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => _CachePreviewSheet(entry: entry),
  );
}

class _CachePreviewSheet extends ConsumerStatefulWidget {
  final CacheEntry entry;
  const _CachePreviewSheet({required this.entry});

  @override
  ConsumerState<_CachePreviewSheet> createState() => _CachePreviewSheetState();
}

class _CachePreviewSheetState extends ConsumerState<_CachePreviewSheet> {
  // false = 内容 (primary resource: the picture / danmaku still / video);
  // true = 缩略图 (the embedded badge, resource[1], on its header bg colour).
  bool _showBadge = false;

  Future<void> _delete() async {
    await ref.read(fileCacheProvider).delete(widget.entry.file);
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final entry = widget.entry;
    final double maxH = MediaQuery.of(context).size.height * 0.42;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.85),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(cacheKindIcon(entry.kind), size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Text(
                      AppStrings.of(context).cachePreview(
                          AppStrings.of(context).cacheKindLabel(entry.kind)),
                      style: theme.textTheme.titleMedium),
                ],
              ),
              const SizedBox(height: 12),
              // 内容 / 缩略图 toggle. 缩略图 shows the embedded badge centered on
              // its header bg colour — how the round device screen displays it.
              Center(
                child: SegmentedButton<bool>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(
                      value: false,
                      icon: const Icon(Icons.image_outlined, size: 18),
                      label: Text(AppStrings.of(context).cacheTabContent),
                    ),
                    ButtonSegment(
                      value: true,
                      icon: const Icon(Icons.circle_outlined, size: 18),
                      label: Text(AppStrings.of(context).cacheTabThumbnail),
                    ),
                  ],
                  selected: {_showBadge},
                  onSelectionChanged: (s) =>
                      setState(() => _showBadge = s.first),
                ),
              ),
              const SizedBox(height: 12),
              // Keep both mounted (IndexedStack) so toggling never re-decodes the
              // video frames / badge — instant switch, no flicker.
              IndexedStack(
                index: _showBadge ? 1 : 0,
                children: [
                  CachePreview(entry: entry, maxHeight: maxH),
                  CacheBadgeView(entry: entry, maxHeight: maxH),
                ],
              ),
              const SizedBox(height: 16),
              CacheInfoCard(entry: entry),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _delete,
                  icon: Icon(Icons.delete_outline, color: cs.error),
                  label: Text(AppStrings.of(context).delete,
                      style: TextStyle(color: cs.error)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Cache preview engine (still image / looping video) ────────────────────────

/// Renders a cache entry's visual preview: a decoded still for image/danmaku, or
/// the cached CVID/AVI decoded to frames and auto-looped for video (with a
/// play/pause overlay). Owns and disposes every decoded [ui.Image]. Used by
/// [CacheLoadedPanel] on the sender pages and by the management-page preview.
class CachePreview extends StatefulWidget {
  final CacheEntry entry;

  /// Max height of the preview box; defaults to 34% of the screen height.
  final double? maxHeight;
  const CachePreview({super.key, required this.entry, this.maxHeight});

  @override
  State<CachePreview> createState() => _CachePreviewState();
}

class _CachePreviewState extends State<CachePreview> {
  final _converter = ConverterService();

  // Image / danmaku: a single decoded still.
  ui.Image? _preview;

  // Video: decoded frames cycled by a timer. The cached AVI is Cinepak, which no
  // platform player can decode, so the frames come from our own [CinepakDecoder]
  // (see ConverterService.decodeCachedVideo).
  List<ui.Image>? _frames;
  int _frameIdx = 0;
  int _intervalMs = 100;
  Timer? _timer;
  bool _playing = false;
  bool _decodeFailed = false;

  bool get _isVideo => widget.entry.kind == CacheKind.video;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(CachePreview old) {
    super.didUpdateWidget(old);
    if (old.entry.file.path != widget.entry.file.path) {
      _reset();
      _load();
    }
  }

  void _load() {
    if (_isVideo) {
      _loadFrames();
    } else {
      _decode();
    }
  }

  void _reset() {
    _timer?.cancel();
    _timer = null;
    _playing = false;
    _frameIdx = 0;
    _decodeFailed = false;
    _preview?.dispose();
    _preview = null;
    _disposeFrames();
  }

  // ── image / danmaku still ────────────────────────────────────────────────
  Future<void> _decode() async {
    final img = await loadCacheThumb(widget.entry);
    if (!mounted) {
      img?.dispose();
      return;
    }
    setState(() {
      _preview?.dispose();
      _preview = img;
    });
  }

  // ── video: decode the cached CVID/AVI to frames, then auto-play the loop ───
  Future<void> _loadFrames() async {
    try {
      final clip = await _converter.decodeCachedVideo(widget.entry.file.path);
      final imgs = <ui.Image>[];
      for (final png in clip.frames) {
        imgs.add(await _decodePng(png));
      }
      if (!mounted) {
        for (final im in imgs) {
          im.dispose();
        }
        return;
      }
      setState(() {
        _disposeFrames();
        _frames = imgs;
        _frameIdx = 0;
        _intervalMs = clip.intervalMs;
        _decodeFailed = false;
      });
      _startPlay(); // "预览播放" — loop as soon as it's loaded
    } catch (_) {
      if (!mounted) return;
      setState(() => _decodeFailed = true);
    }
  }

  Future<ui.Image> _decodePng(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    return frame.image;
  }

  void _startPlay() {
    final frames = _frames;
    if (frames == null || frames.length < 2) return; // single frame → static
    _timer?.cancel();
    _timer = Timer.periodic(Duration(milliseconds: _intervalMs), (_) {
      if (!mounted) return;
      setState(() => _frameIdx = (_frameIdx + 1) % frames.length);
    });
    setState(() => _playing = true);
  }

  void _pausePlay() {
    _timer?.cancel();
    _timer = null;
    if (mounted) setState(() => _playing = false);
  }

  void _togglePlay() {
    if (_playing) {
      _pausePlay();
    } else {
      _startPlay();
    }
  }

  // Stop = pause and rewind to the first frame (the still cover), mirroring the
  // video page's stop button.
  void _onStop() {
    _timer?.cancel();
    _timer = null;
    if (mounted) {
      setState(() {
        _playing = false;
        _frameIdx = 0;
      });
    }
  }

  void _disposeFrames() {
    final frames = _frames;
    if (frames != null) {
      for (final im in frames) {
        im.dispose();
      }
    }
    _frames = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    _preview?.dispose();
    _disposeFrames();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return _preview_(theme, cs);
  }

  Widget _preview_(ThemeData theme, ColorScheme cs) {
    final e = widget.entry;
    final double maxH =
        widget.maxHeight ?? MediaQuery.of(context).size.height * 0.34;
    if (e.kind == CacheKind.video) {
      return _videoPreview(theme, cs, maxH);
    }
    return Container(
      height: maxH,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(12),
      child: _preview == null
          ? const SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2))
          : (e.kind == CacheKind.image
              // Image caches are square and represent the round screen.
              ? ClipOval(
                  child: SizedBox(
                    width: maxH - 24,
                    height: maxH - 24,
                    child: RawImage(image: _preview, fit: BoxFit.cover),
                  ),
                )
              // Danmaku is a wide strip — contain-fit the whole thing.
              : FittedBox(
                  fit: BoxFit.contain,
                  child: SizedBox(
                    width: _preview!.width.toDouble(),
                    height: _preview!.height.toDouble(),
                    child: RawImage(image: _preview, fit: BoxFit.fill),
                  ),
                )),
    );
  }

  // 缓存视频是 Cinepak(CVID)编码,平台播放器无法解码,因此 [_loadFrames] 用
  // 自带的 CinepakDecoder 把它解成若干帧,在这里以圆屏内自动循环的方式"播放预览"。
  // 解码中显示进度圈;解码失败回退为图标(此时仍可重新发送,只是无法预览)。
  Widget _videoPreview(ThemeData theme, ColorScheme cs, double maxH) {
    final double side = maxH - 24;
    Widget content;
    if (_decodeFailed) {
      content = Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.movie_outlined, size: 56, color: cs.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(AppStrings.of(context).cacheVideoNoPreview,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant)),
        ],
      );
    } else if (_frames == null) {
      content = const SizedBox(
          width: 28,
          height: 28,
          child: CircularProgressIndicator(strokeWidth: 2));
    } else {
      final frames = _frames!;
      final img = frames[_frameIdx % frames.length];
      content = Stack(
        alignment: Alignment.center,
        children: [
          // 帧本身是方形 → 对应圆屏(与图片预览一致)。
          ClipOval(
            child: SizedBox(
              width: side,
              height: side,
              child: RawImage(image: img, fit: BoxFit.cover),
            ),
          ),
          // 循环帧即"预览播放";单帧视频不显示控制按钮。播放/暂停 + 停止,
          // 与视频转换页的预览控制一致。
          if (frames.length >= 2)
            Positioned(
              right: 4,
              bottom: 4,
              child: Material(
                color: Colors.black.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(24),
                clipBehavior: Clip.antiAlias,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      onPressed: _togglePlay,
                      icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                      iconSize: 22,
                      color: Colors.white,
                      disabledColor: Colors.white38,
                      visualDensity: VisualDensity.compact,
                      tooltip: _playing
                          ? AppStrings.of(context).cachePause
                          : AppStrings.of(context).cachePlay,
                    ),
                    IconButton(
                      onPressed: (_playing || _frameIdx != 0) ? _onStop : null,
                      icon: const Icon(Icons.stop),
                      iconSize: 22,
                      color: Colors.white,
                      disabledColor: Colors.white38,
                      visualDensity: VisualDensity.compact,
                      tooltip: AppStrings.of(context).stop,
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    }
    return Container(
      height: maxH,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(12),
      child: content,
    );
  }
}
