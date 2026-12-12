import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/ebadge_ble_transfer.dart';
import '../../services/ebadge_pkg_cache.dart';
import '../../services/ebadge_protocol.dart';
import '../../services/ebadge_session.dart';
import '../../services/ebadge_transfer_session.dart';
import '../../services/ebadge_xfer_config.dart';
import '../../services/ebadge_wifi_transport.dart';
import '../../services/file_cache.dart';
import '../../services/round_screen.dart';
import '../../services/round_size_store.dart';
import '../shared/cache_ui.dart';
import 'ebadge_json_builder.dart';
import 'ebadge_still_image_body.dart';
import 'ebadge_xfer_spec.dart';
import '../shared/preview_frame.dart';
import 'widgets/ebadge_page_scaffold.dart';

/// 一个功能包的传输页（0x10 Wi-Fi 数据面 / 0x0A–0x0F BLE 数据面）。
///
/// **7 种 `EB_PKG_TYPE_*` 各有一页**，页面由 [spec] 驱动：槽位、顺序、基础类型、
/// 几何与容量全部来自 `ebadge_xfer_spec.dart`，这里只管「按槽位选文件 → 加工 →
/// 发出去」。规格写死的好处是选错组合这件事在点发送之前就不成立了 —— 设备对错槽
/// 位只回一个 `FMT_UNSUPPORTED`，不会说哪一项不对。
class EBadgeXferPage extends StatelessWidget {
  const EBadgeXferPage({
    super.key,
    required this.spec,
    required this.deviceName,
    required this.deviceId,
  });

  final EBadgeXferSpec spec;
  final String deviceName;
  final String deviceId;

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: spec.title,
        deviceName: deviceName,
        deviceId: deviceId,
        // 静态图片单独一套布局：和 demo 的图片页一样是「取景预览 + 质量 +
        // 发送」，而不是通用的"选槽位"表单 —— 这类素材只有一张图、最需要的是
        // 取景，槽位那套在这里是噪音。
        body: (_, session) => spec.pkgType == EBadgePkgType.stillImage
            ? EBadgeStillImageBody(session: session, deviceId: deviceId)
            : _XferBody(
                spec: spec,
                session: session,
                deviceId: deviceId,
              ),
      );
}

/// 需要进 Dart 内存的槽位（图片/JSON/字体）的单文件上限。
///
/// 视频不走这条 —— 它只把路径交给原生。图片解码本身就要一份 RGBA，给 64 MiB 已经
/// 很宽松；再大说明选错了文件。
const int _kMaxInMemoryBytes = 64 * 1024 * 1024;

/// 一个已经加工完、可以发的成员。
class _Picked {
  const _Picked({
    required this.fileName,
    required this.body,
    required this.sourceBytes,
    this.preview,
    this.isVideo = false,
    this.previewFrames = const [],
    this.fps = 10,
    this.sourceName,
    this.sourcePath,
    this.sourceSize = 0,
  });

  final String fileName;
  final Uint8List body;
  final int sourceBytes;

  /// 预览用 JPEG：图片就是成品，视频是编码侧给的首帧。
  final Uint8List? preview;
  final bool isVideo;

  /// 视频预览帧（均匀抽样）与帧率 —— 萌宠页拿它们真的"播"起来。
  final List<Uint8List> previewFrames;
  final double fps;

  /// 源文件信息：换了视频参数（蒙版/尺寸/质量）要**就地重转**，不能逼用户重选。
  /// 视频只存路径（字节不进内存），所以这里是重转的唯一凭据。
  final String? sourceName;
  final String? sourcePath;
  final int sourceSize;
}

class _XferBody extends ConsumerStatefulWidget {
  const _XferBody({
    required this.spec,
    required this.session,
    required this.deviceId,
  });

  final EBadgeXferSpec spec;
  final EBadgeSession session;

  /// 视频边长按设备记忆要用它（Android 上是 MAC）。
  final String deviceId;

  @override
  ConsumerState<_XferBody> createState() => _XferBodyState();
}

class _XferBodyState extends ConsumerState<_XferBody> {
  int _variant = 0;
  bool _busy = false;
  bool _processing = false;
  String? _note;

  /// 视频口径：边长 368 / 480（静图那条是 466），质量 1..100。
  ///
  /// 参考 `tools/video-converter-ts`：那边是 `-vcodec mjpeg -pix_fmt yuvj420p`
  /// 加 `-q:v`，帧是 YUV420 JPEG。这里把尺寸和质量都交给用户，是因为视频体积
  /// 直接决定能不能过 5 MiB 的单件上限。
  int _videoSize = 480;
  int _videoQuality = kRoundVideoQuality;

  /// 视频是否做圆外纯黑遮罩（方视频的四角涂黑）。默认关 —— 设备按自己的窗口
  /// 合成，多涂一层黑反而挡住内容；需要圆屏效果时打开。
  bool _videoMask = true;

  /// 本次传输的字节进度（页面进度条用）。与 [_total]（待发总字节）区分开：
  /// 那个是"要发多少"，这两个是"已经发了多少 / 总共多少"。
  int _sentBytes = 0;
  int _totalBytes = 0;

  /// 是否已经从盘上载入过配置。载入前不写回 —— 否则会把默认值覆盖掉上次的记录。
  bool _configLoaded = false;

  /// 按槽位下标存；null = 还没选。
  final List<_Picked?> _picked = [];

  /// 本次内容是从缓存载入的（只是一个提示 + 清空入口）。
  CacheEntry? _cacheEntry;

  /// 缓存按包类型分池：`pkg-86` 之类写进文件名参数，选包时据此过滤。
  String get _pkgKey => widget.spec.pkgType.toRadixString(16);

  EBadgeSession get _s => widget.session;
  XferVariant get _v => widget.spec.variants[_variant];

  /// 数据面由功能包决定（V1.7 通道分工），不是用户可选项。
  bool get _useBle => widget.spec.transport == XferTransport.ble;

  /// 当前组合里有没有视频槽 —— 决定要不要显示视频尺寸/质量两个旋钮。
  bool get _hasVideo => _v.slots.any((s) => s.prep == XferSlotPrep.video);

  /// 视频参数一变，已选的视频就不是这次要发的字节了，全部作废。
  bool _invalidateVideoPicks() {
    var cleared = false;
    for (var i = 0; i < _v.num; i++) {
      if (_v.slots[i].prep == XferSlotPrep.video && _picked[i] != null) {
        _picked[i] = null;
        cleared = true;
      }
    }
    if (cleared) {
      setState(() => _note = '视频参数变了，已选的视频需要重选（要重新转码）');
    }
    return cleared;
  }

  /// 读回这台设备、这个包上次的配置（组合 / 数据面 / 视频质量）。
  ///
  /// 读盘是异步的：进来先按默认值画一帧，读回来再套上 —— 套的时候顺便把组合
  /// 下标按当前 `variants.length` 夹一次（组合增删过的话，旧下标会越界）。
  Future<void> _loadConfig() async {
    final cfg =
        await EBadgeXferConfigStore.load(widget.deviceId, widget.spec.pkgType);
    if (!mounted) return;
    final variant = cfg.variant < widget.spec.variants.length ? cfg.variant : 0;
    setState(() {
      if (variant != _variant) {
        _variant = variant;
        _resetSlots();
      }
      _videoQuality = cfg.videoQuality;
      _videoMask = cfg.videoRoundMask;
      _configLoaded = true;
    });
  }

  /// 把当前选择写回（尽力而为，不阻塞界面）。
  void _saveConfig() {
    if (!_configLoaded) return;
    EBadgeXferConfigStore.save(
      widget.deviceId,
      widget.spec.pkgType,
      EBadgeXferConfig(
        variant: _variant,
        videoQuality: _videoQuality,
        videoRoundMask: _videoMask,
      ),
    );
  }

  /// 视频参数（蒙版 / 边长 / 质量）变了：**就地重转已选视频**。
  ///
  /// 只有拿不到源路径时才退回"作废重选"（本次改动之前选的记录没有存路径）。
  Future<void> _reconvertVideos() async {
    final idx = <int>[];
    for (var i = 0; i < _v.num; i++) {
      if (_v.slots[i].prep == XferSlotPrep.video && _picked[i] != null) {
        idx.add(i);
      }
    }
    if (idx.isEmpty) return;
    if (idx.any((i) {
      final p = _picked[i]!.sourcePath;
      return p == null || p.isEmpty;
    })) {
      _invalidateVideoPicks();
      setState(() => _note = '这段视频没留源路径，需要重选一次');
      return;
    }

    setState(() {
      _processing = true;
      _note = '按新参数重转…';
    });
    try {
      for (final i in idx) {
        final old = _picked[i]!;
        final out = await _process(
          i,
          name: old.sourceName ?? 'video',
          path: old.sourcePath,
          bytes: Uint8List(0),
          size: old.sourceSize,
        );
        if (!mounted) return;
        setState(() {
          _picked[i] = _Picked(
            fileName: old.fileName,
            body: out.body,
            sourceBytes: old.sourceSize,
            preview: out.preview,
            isVideo: out.isVideo,
            previewFrames: out.frames,
            fps: out.fps,
            sourceName: old.sourceName,
            sourcePath: old.sourcePath,
            sourceSize: old.sourceSize,
          );
        });
      }
      if (!mounted) return;
      setState(() {
        _processing = false;
        _note = '已按新参数重转 ${idx.length} 段视频';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _note = '重转失败：$e';
      });
    }
  }

  /// 视频边长按设备记忆（跟静图无关）。读盘回来之前先用默认值画。
  Future<void> _loadVideoSize() async {
    final v = await RoundSizeStore.sizeFor(widget.deviceId);
    if (!mounted || _videoSize == v) return;
    setState(() => _videoSize = v);
  }

  void _setVideoSize(int size) {
    if (size == _videoSize) return;
    setState(() {
      _videoSize = size;
      _note = '视频尺寸改为 $size×$size';
    });
    RoundSizeStore.bind(widget.deviceId, size);
    _saveConfig();
    _reconvertVideos();
  }

  @override
  void initState() {
    super.initState();
    _resetSlots();
    _loadVideoSize();
    _loadConfig();
  }

  void _resetSlots() {
    _picked
      ..clear()
      ..addAll(List<_Picked?>.filled(_v.num, null));
  }

  void _selectVariant(int i) {
    if (i == _variant) return;
    final oldVariant = _v;
    final oldPicked = List<_Picked?>.of(_picked);
    setState(() {
      _variant = i;
      // **保留已选内容**：新旧组合里"同下标且基础类型相同"的槽位直接沿用
      // （星语/应援的 JSON 在两种组合里都是 id0，切来切去不该让它丢）。
      _picked
        ..clear()
        ..addAll([
          for (var k = 0; k < _v.num; k++)
            (k < oldPicked.length &&
                    oldPicked[k] != null &&
                    oldVariant.slots[k].baseType == _v.slots[k].baseType)
                ? oldPicked[k]
                : null,
        ]);
      _note = '已切换组合（已选内容按槽位自动保留）';
    });
    _saveConfig();
  }

  /// 选一个槽位的文件并就地加工。
  Future<void> _pick(int slot) async {
    final XferSlot s = _v.slots[slot];
    // **不要 withData: true**：file_picker 会把整个文件读进内存、再跨平台通道
    // 复制一遍，几百 MB 的视频直接 OOM（实测过 150 MB 分配失败）。只拿路径。
    final res = await FilePicker.platform.pickFiles(withData: false);
    if (res == null || res.files.isEmpty) return;
    final f = res.files.first;

    // 视频只把路径交给原生转码（原生逐帧读盘），Dart 侧一个字节都不用读。
    Uint8List bytes;
    if (s.prep == XferSlotPrep.video) {
      if (f.path == null || f.path!.isEmpty) {
        setState(() => _note = '${s.label}：拿不到文件路径，无法转码');
        return;
      }
      bytes = Uint8List(0);
    } else {
      try {
        bytes = f.bytes ?? await File(f.path!).readAsBytes();
      } catch (e) {
        setState(() => _note = '${s.label}：读取失败 $e');
        return;
      }
      // 图片/JSON 要在 Dart 侧解码，仍然得进内存 —— 给个上限，别又走到 OOM。
      if (bytes.length > _kMaxInMemoryBytes) {
        setState(
            () => _note = '${s.label}：文件 ${ebadgeBytesText(bytes.length)} 太大，'
                '超过本页可处理上限 ${ebadgeBytesText(_kMaxInMemoryBytes)}');
        return;
      }
    }

    setState(() {
      _processing = true;
      _note = '处理中…${s.prep == XferSlotPrep.video ? '（视频要逐帧转码，会慢一些）' : ''}';
    });

    try {
      // 不要再复制一份：bytes 已经是新读出来的 Uint8List，`fromList` 会把
      // 整张大图再拷一遍（OOM 就是这么叠出来的）。
      final out = await _process(
        slot,
        name: f.name,
        path: f.path,
        bytes: bytes,
        size: f.size,
      );
      final body = out.body;
      if (!mounted) return;

      // 加工完再比上限：上限是对**发出去的字节**说的，不是源文件。
      if (body.length > s.maxBytes) {
        setState(() {
          _processing = false;
          _note = '${s.label}：处理后 ${ebadgeBytesText(body.length)} 超过上限 '
              '${ebadgeBytesText(s.maxBytes)}，换个小点的文件（设备会回 TOO_LARGE）';
        });
        return;
      }
      setState(() {
        _processing = false;
        // 重新选文件 = 换内容：缓存那套提示/「不再回存」的标记一律作废，
        // 这次发成功要正常写一份新缓存。
        _cacheEntry = null;
        _picked[slot] = _Picked(
          fileName: f.name,
          body: body,
          sourceBytes: f.size > 0 ? f.size : bytes.length,
          preview: out.preview,
          isVideo: out.isVideo,
          previewFrames: out.frames,
          fps: out.fps,
          sourceName: f.name,
          sourcePath: f.path,
          sourceSize: f.size,
        );
        _note = '${s.label}：${f.name} → ${ebadgeBytesText(body.length)}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _note = '${s.label} 处理失败：$e';
      });
    }
  }

  /// JSON 槽位的**表单生成**：字段/枚举/颜色格式按设备侧的严格解析器拼，
  /// 免得手写 JSON 时一个字符不对就被设备判 FMT_UNSUPPORTED。
  Future<void> _generateJson(int slot) async {
    final XferSlot s = _v.slots[slot];
    final res = await showXferJsonBuilder(
      context,
      pkgType: widget.spec.pkgType,
    );
    if (res == null || !mounted) return;
    final bytes = res.json;
    if (bytes.length > s.maxBytes) {
      setState(() => _note = '${s.label}：生成 ${ebadgeBytesText(bytes.length)} '
          '超过上限 ${ebadgeBytesText(s.maxBytes)}');
      return;
    }

    // 不切换成员组合：哪怕资源包没装，也照样走同一套字体子集化（用系统字体），
    // 用户已经选好的组合不该被"跳回"。
    final jsonSlot =
        _v.slots.indexWhere((sl) => sl.baseType == EBadgeFileType.json);
    final target = jsonSlot >= 0 ? jsonSlot : slot;

    // 组合里有字体槽时，顺手把**内置 MiSans 按内容做的子集**填进去：
    // 设备渲染星语/应援必须有能覆盖这些字的字库，让用户自己准备一份是多余的。
    final fontSlot =
        _v.slots.indexWhere((sl) => sl.baseType == EBadgeFileType.font);
    String extra = '';
    _Picked? fontPick;
    if (fontSlot >= 0) {
      final font = res.font;
      final limit = _v.slots[fontSlot].maxBytes;
      if (font == null) {
        extra =
            res.fontPackMissing ? '；字体槽留空：资源包未下载（抽屉 → 资源包）' : '；字体槽留空（没有可渲染的字）';
      } else if (font.bytes.length > limit) {
        extra = '；字体子集 ${ebadgeBytesText(font.bytes.length)} 超过上限 '
            '${ebadgeBytesText(limit)}，需换更短的文字';
      } else {
        fontPick = _Picked(
          fileName: '(内置 MiSans 子集 ${font.glyphCount} 字)',
          body: font.bytes,
          sourceBytes: font.bytes.length,
        );
        final source = res.fontFromSystem ? '系统字体' : '资源包字体';
        extra = font.missing.isEmpty
            ? '；$source子集 ${font.glyphCount} 字，'
                '${ebadgeBytesText(font.bytes.length)}'
            : '；$source缺 ${font.missing.length} 个字，设备会判缺字形';
      }
    }

    setState(() {
      _picked[target] = _Picked(
        fileName: '(表单生成) ${widget.spec.title}.json',
        body: bytes,
        sourceBytes: bytes.length,
      );
      if (fontPick != null && fontSlot >= 0 && fontSlot < _v.num) {
        _picked[fontSlot] = fontPick;
      }
      _note = '${s.label}：已生成 ${ebadgeBytesText(bytes.length)}$extra';
    });
  }

  /// 按槽位要求加工：图片走圆屏/裁切 JPEG，视频走原生 MJPEG AVI，内容文件原样透传。
  ///
  /// 返回值带上**预览用 JPEG**：图片就是成品本身，视频是编码侧给的首帧 —— App 里
  /// 没有 AVI 帧的解码器，预览只能由编码那一侧顺手交出来。
  Future<
      ({
        Uint8List body,
        Uint8List? preview,
        bool isVideo,
        List<Uint8List> frames,
        double fps,
      })> _process(
    int slot, {
    required String name,
    required String? path,
    required Uint8List bytes,
    required int size,
  }) async {
    final XferSlot s = _v.slots[slot];
    switch (s.prep) {
      case XferSlotPrep.raw:
        return (
          body: bytes,
          preview: null,
          isVideo: false,
          frames: const <Uint8List>[],
          fps: 10.0,
        );

      case XferSlotPrep.roundJpeg:
        if (!isImageFileName(name)) {
          throw '这一槽要的是图片（jpg/png/webp/bmp），选到的是 $name';
        }
        final jpeg = await prepareSlotJpeg(
          bytes,
          width: s.width ?? kXferJpegSide,
          height: s.height ?? kXferJpegSide,
        );
        return (
          body: jpeg,
          preview: jpeg,
          isVideo: false,
          frames: const <Uint8List>[],
          fps: 10.0,
        );

      case XferSlotPrep.video:
        final isGif = name.toLowerCase().endsWith('.gif');
        if (!isVideoFileName(name) && !isGif) {
          throw '这一槽要的是视频或 GIF，选到的是 $name';
        }
        final media = await prepareRoundMedia(
          fileName: name,
          bytes: bytes,
          size: kXferJpegSide,
          // 视频走 MJPEG：边长是 368/480 这一套，与静图的 466 无关。
          videoSize: _videoSize,
          videoQuality: _videoQuality,
          videoRoundMask: _videoMask,
          sourceBytes: size > 0 ? size : null,
          path: path,
          onVideoProgress: (done, total) {
            if (!mounted) return;
            setState(() => _note = '转码中 $name：$done/$total 帧');
          },
        );
        if (media.fileType != EBadgeFileType.video) {
          // 没有路径时原生转码用不了，prepareRoundMedia 会退回首帧静图 ——
          // 那种字节发出去设备只会判 FMT_UNSUPPORTED，不如在这里就拦住。
          throw '视频转码不可用（拿不到文件路径），无法产出 AVI';
        }
        return (
          body: media.body,
          preview: media.preview,
          isVideo: true,
          frames: media.previewFrames,
          fps: 10.0,
        );
    }
  }

  /// 发出去之前能算出来的问题，一次性列给用户。
  List<String> _problems() {
    final out = <String>[];
    for (var i = 0; i < _v.num; i++) {
      if (_picked[i] == null) out.add('缺成员：${_v.slots[i].label}');
    }
    if (out.isNotEmpty) return out;

    final total = _total;
    final cap = widget.spec.batchMaxBytes;
    if (cap != null && total > cap) {
      out.add('整批 ${ebadgeBytesText(total)} 超过上限 ${ebadgeBytesText(cap)}');
    }
    return out;
  }

  int get _total => _picked.fold<int>(0, (a, p) => a + (p?.body.length ?? 0));

  // ── 缓存：整包存取 ───────────────────────────────────────────────────────
  //
  // demo 那几页把转换结果存进 FileCache，重发时不再转换。xpy 这边一次发送是
  // 「1–2 个成员」的成套内容（萌宠 A/B、轮播几张图最典型），所以整包打成一个
  // 容器存（[EBadgeCachedPack]），载入即恢复全部成员 —— 点发送不用再转码。

  Future<void> _loadFromCache() async {
    final entry = await showCachePicker(
      context,
      CacheKind.xpyPack,
      where: (e) => e.params['pkg'] == _pkgKey,
      label: widget.spec.title,
    );
    if (entry == null || !mounted) return;
    EBadgeCachedPack? pack;
    try {
      pack = EBadgeCachedPack.decode(await entry.file.readAsBytes());
    } catch (_) {
      pack = null;
    }
    if (pack == null) {
      setState(() => _note = '缓存文件读不出来，已忽略');
      return;
    }
    if (pack.pkgType != widget.spec.pkgType || pack.members.length != _v.num) {
      setState(() => _note = '这条缓存和当前页面不匹配（包类型或成员数不同）');
      return;
    }
    setState(() {
      for (var i = 0; i < _v.num; i++) {
        final m = pack!.members[i];
        final isVideo = _v.slots[i].prep == XferSlotPrep.video;
        _picked[i] = _Picked(
          fileName: m.fileName,
          body: m.body,
          sourceBytes: m.body.length,
          // 预览优先级：缓存里的预览 JPEG（视频是首帧）→ 图片槽的成品本身。
          // 有了它，载入缓存后预览区立刻有画面，不用再转一遍。
          preview: m.preview ?? (isVideo ? null : m.body),
          isVideo: isVideo,
        );
      }
      _cacheEntry = entry;
      _note = '已载入缓存，可直接发送（不用再转换）';
    });
  }

  /// 成功发出去之后把这次的内容整包存一份。
  Future<void> _saveToCache() async {
    // 这次内容本来就是从缓存载入的 —— 再存一份只会在池子里堆重复项。
    if (_cacheEntry != null) return;
    final members = <EBadgeCachedMember>[];
    for (var i = 0; i < _v.num; i++) {
      final p = _picked[i];
      if (p == null) return;
      members.add(EBadgeCachedMember(
        baseType: _v.slots[i].baseType,
        label: _v.slots[i].label,
        fileName: p.fileName,
        body: p.body,
        // 存一份预览：视频的 AVI 在 Dart 侧解不了，没有它载入后预览区就是空白。
        preview: p.preview,
      ));
    }
    try {
      await ref.read(fileCacheProvider).add(
        CacheKind.xpyPack,
        EBadgeCachedPack(
          pkgType: widget.spec.pkgType,
          variant: _variant,
          members: members,
        ).encode(),
        {'pkg': _pkgKey},
      );
    } catch (_) {
      // 缓存是"省时间"，写不进去不该影响发送结果。
    }
  }

  void _clearCacheEntry() {
    setState(() {
      for (var i = 0; i < _v.num; i++) {
        _picked[i] = null;
      }
      _cacheEntry = null;
      _note = '已清空载入的缓存内容';
    });
  }

  Future<void> _run() async {
    if (_problems().isNotEmpty) return;
    final members = [
      for (var i = 0; i < _v.num; i++)
        EBadgeXferMember(
          body: _picked[i]!.body,
          fileType: _v.slots[i].baseType,
          label: '${_v.slots[i].label}:${_picked[i]!.fileName}',
        ),
    ];

    setState(() {
      _busy = true;
      _sentBytes = 0;
      _totalBytes = 0;
      _note = '准备中…';
    });

    String? err;
    if (_useBle) {
      final session = EBadgeBleTransfer(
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
      );
      err = await session.run(pkgType: widget.spec.pkgType, members: members);
    } else {
      final session = EBadgeTransferSession(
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
      );
      err = await session.run(pkgType: widget.spec.pkgType, members: members);
    }

    if (!mounted) return;
    // 现场排查：结果同时打一份到 logcat（debug 包）。缓存载入后再发失败时，
    // 这一行是最直接的证据 —— 页面上的 note 往往来不及看就被下次操作覆盖。
    if (kDebugMode) {
      debugPrint('[xfer] pkg=0x${widget.spec.pkgType.toRadixString(16)} '
          'fromCache=${_cacheEntry != null} err=$err');
    }
    setState(() {
      _busy = false;
      _note = err ?? '完成';
    });
    // 发成功就把这一整包存下来：下次进来「载入缓存 → 发送」即可，省掉转码。
    if (err == null) await _saveToCache();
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
        EBadgeBleStage.waitDecision => '等设备同意(0x0B)',
        EBadgeBleStage.sending => 'BLE 发送中',
        EBadgeBleStage.waitDone => '等入库结论(0x0E)',
        EBadgeBleStage.done => '成功',
        EBadgeBleStage.failed => '失败',
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final disabled = _busy || _processing;
    final problems = _problems();
    final total = _total;
    final preview = _buildPreview(cs, tt);
    // 所有页面都把预览钉在顶部（含星语：它显示的是 JSON 模板/内容）。
    final pinPreview = preview != null;

    final settings = <Widget>[
      // 组合与参数合成一节：原来「说明 / 数据面 / 视频输出」三段小字全是
      // 同一个包固定不变的信息，读一次就够，不该每次进页面都占三行。
      if (widget.spec.variants.length > 1) ...[
        const EBadgeSection('组合'),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (var i = 0; i < widget.spec.variants.length; i++)
              ChoiceChip(
                label: Text(widget.spec.variants[i].label),
                selected: _variant == i,
                onSelected: disabled ? null : (_) => _selectVariant(i),
              ),
          ],
        ),
      ],
      // 视频口径只在有视频槽的组合里出现。改尺寸或质量都会让已选视频作废 ——
      // 它们是转码结果，不是原始文件，改参数必须重转。
      if (_hasVideo) ...[
        const EBadgeSection('参数'),
        Wrap(
          spacing: 8,
          children: [
            for (final s in kRoundVideoSizes)
              ChoiceChip(
                label: Text('$s×$s'),
                selected: _videoSize == s,
                onSelected: disabled ? null : (_) => _setVideoSize(s),
              ),
          ],
        ),
        Row(
          children: [
            const Text('质量', style: TextStyle(fontSize: 12)),
            Expanded(
              child: Slider(
                value: _videoQuality.toDouble(),
                min: 1,
                max: 100,
                divisions: 99,
                label: '$_videoQuality',
                onChanged: disabled
                    ? null
                    : (v) => setState(() => _videoQuality = v.round()),
                onChangeEnd: disabled
                    ? null
                    : (_) {
                        _saveConfig();
                        _reconvertVideos();
                      },
              ),
            ),
            Text('$_videoQuality', style: const TextStyle(fontSize: 12)),
          ],
        ),
        Row(
          children: [
            const Expanded(
              child: Text('圆外纯黑', style: TextStyle(fontSize: 12)),
            ),
            Switch(
              value: _videoMask,
              onChanged: disabled
                  ? null
                  : (v) {
                      setState(() => _videoMask = v);
                      _saveConfig();
                      _reconvertVideos();
                    },
            ),
          ],
        ),
      ],
      const EBadgeSection('成员'),
      for (var i = 0; i < _v.num; i++) _buildSlot(context, i, disabled, cs),
      for (final p in problems)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(p, style: TextStyle(fontSize: 12, color: cs.error)),
        ),
      // 预览已挪到页面顶部固定显示（见 build 末尾），这里不再重复。
      if (preview != null && !pinPreview) ...[
        const EBadgeSection('预览'),
        preview,
      ],
      const EBadgeSection('执行'),
      // 缓存：和 demo 各页一样，成功发过一次的内容可以整包留在本地，
      // 下次「载入缓存 → 发送」就跳过解码/裁切/转码（视频转码最费时间）。
      if (_cacheEntry != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              const Icon(Icons.history, size: 16, color: Color(0xFF5F6368)),
              const SizedBox(width: 6),
              const Expanded(
                child: Text('当前内容来自缓存，可直接发送', style: TextStyle(fontSize: 12)),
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
              onPressed: problems.isEmpty ? _run : null,
              // 包号 / 成员数 / 数据面 / 合计字节挤成一行说明，替代原来那三段
              // 独立文字（信息一样，占的地方少一半）。
              note:
                  '${widget.spec.pkgType == 0 ? '' : '0x${widget.spec.pkgType.toRadixString(16).toUpperCase()} · '}'
                  'NUM=${_v.num} · ${_useBle ? 'BLE' : 'Wi-Fi'}'
                  '${total > 0 ? ' · Σ ${ebadgeBytesText(total)}' : ''}',
            ),
          ),
        ],
      ),
      // 传输进度：字节进度能拿到就画定量条，拿不到（等设备同意/等 AP）画不定量条。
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
              ? '${ebadgeBytesText(_sentBytes)} / '
                  '${ebadgeBytesText(_totalBytes)}'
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
    ];

    final list = ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: settings,
    );
    if (!pinPreview) return list;

    // demo 的排法：预览固定在上半屏，设置区在下面自己滚 —— 调参数时画面一直在。
    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          color: cs.surface,
          child: Center(child: preview),
        ),
        Divider(height: 1, color: cs.outline),
        Expanded(child: list),
      ],
    );
  }

  /// 发送前预览。返回 null = 这一组合没有可画的东西。
  Widget? _buildPreview(ColorScheme cs, TextTheme tt) {
    // 萌宠（0x86）：专门的播放器 —— 默认 A 循环，点一下 B 播一遍再回到 A，
    // 左下角带播放/暂停，下面有交换按钮。
    //
    // **A 选好就先出播放器**（B 可以还没选）：早退到下面那个通用分支的话，
    // 视频会被塞进 `previewCircle` 里，看到的永远是个圆 —— 圆外纯黑开关自然
    // 也就看不出任何变化。
    if (widget.spec.pkgType == EBadgePkgType.petVideo &&
        _picked.isNotEmpty &&
        _picked[0] != null) {
      return _buildPetPreview(cs, tt);
    }
    // 动态视频：单段循环播放，矩形窗 + 左下角播放键。
    if (widget.spec.pkgType == EBadgePkgType.dynVideo &&
        _picked.isNotEmpty &&
        _picked[0] != null) {
      return _VideoPlayer(a: _picked[0]!, b: null, masked: _videoMask);
    }

    // 有画面就画画面（按 file_id 顺序取第一张）。
    for (var i = 0; i < _v.num; i++) {
      final p = _picked[i];
      final jpeg = p?.preview;
      if (jpeg == null) continue;
      // 视频一律走矩形的播放器窗，不要塞进圆形窗 —— 上面两个分支已经覆盖了
      // 现有的视频包，这里只是给将来的组合留个兜底。
      if (p!.isVideo) return _VideoPlayer(a: p, masked: _videoMask);
      return Column(
        children: [
          Center(
            child: previewCircle(
              size: 180,
              bg: const Color(0xFF141416),
              child: Image.memory(
                jpeg,
                fit: BoxFit.cover,
                gaplessPlayback: true,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'file_id=$i ${_v.slots[i].label}'
              '${p.isVideo ? ' · 编码后首帧（实际发的是 AVI）' : ' · 实际发送的 JPEG'}',
              style: tt.bodySmall?.copyWith(color: const Color(0xFF5F6368)),
            ),
          ),
        ],
      );
    }

    // 星语这种纯 JSON 的包没有画面，走到下面的文本预览；
    // 其余页面即使什么都没选，也要有预览窗（进来就在，只是空白）。

    for (var i = 0; i < _v.num; i++) {
      final p = _picked[i];
      if (p == null || _v.slots[i].baseType != EBadgeFileType.json) continue;
      final text = utf8.decode(
        p.body.take(320).toList(),
        allowMalformed: true,
      );
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          text,
          maxLines: 8,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
        ),
      );
    }

    // 有 JSON 槽、但还没生成内容：给一份**空白 value 的模板**，比图标更能说明要填什么。
    final jsonSlot =
        _v.slots.indexWhere((sl) => sl.baseType == EBadgeFileType.json);
    if (jsonSlot >= 0) return _jsonTemplateBox(cs, tt);

    // 其它页面：窗口**进来就在**，没选素材时是空的占位。
    return Column(
      children: [
        Center(
          child: _previewPlaceholderHolder(),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text('选择素材后显示',
              style: tt.bodySmall?.copyWith(color: const Color(0xFF5F6368))),
        ),
      ],
    );
  }

  /// 空白 value 的 JSON 模板（预览区进来即显示，选好内容后换成真实字节）。
  Widget _jsonTemplateBox(ColorScheme cs, TextTheme tt) {
    final template = switch (widget.spec.pkgType) {
      EBadgePkgType.starWords => _jsonEncoder.convert(const {
          'constellation': '',
          'days': 0,
          'list': [
            {'date': '', 'title': '', 'content': ''},
          ],
        }),
      _ => _jsonEncoder.convert(const {
          'text': '',
          'fontSize': 0,
          'textColor': '',
          'bgColor': '',
          'bgFx': '',
          'textFx': '',
        }),
    };
    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            template,
            maxLines: 8,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text('模板（value 为空）',
              style: tt.bodySmall?.copyWith(color: const Color(0xFF5F6368))),
        ),
      ],
    );
  }

  /// 空占位窗：视频类是灰色矩形（与播放时的窗一致），图片类是圆形窗。
  Widget _previewPlaceholderHolder() {
    final isVideo = widget.spec.pkgType == EBadgePkgType.dynVideo ||
        widget.spec.pkgType == EBadgePkgType.petVideo;
    if (isVideo) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: 260,
          height: 260 * 3 / 4,
          color: _kVideoPreviewBg,
          child: const Center(
            child: Icon(Icons.play_circle_outline,
                size: 36, color: Colors.white24),
          ),
        ),
      );
    }
    return previewCircle(
      size: 180,
      bg: const Color(0xFF141416),
      child: const Center(
        child: Icon(Icons.image_outlined, size: 36, color: Colors.white24),
      ),
    );
  }

  /// 交换 A / B：换的是 **file_id 0 ↔ 1** 的成员顺序，界面与发出的字节同时生效。
  void _swapPetVideos() {
    if (_picked.length < 2) return;
    setState(() {
      final tmp = _picked[0];
      _picked[0] = _picked[1];
      _picked[1] = tmp;
      _note = '已交换：file_id 0 ↔ 1（A 与 B 对调）';
    });
  }

  Widget _buildPetPreview(ColorScheme cs, TextTheme tt) {
    final hasB = _picked.length >= 2 && _picked[1] != null;
    return Column(
      children: [
        Center(
          child: _VideoPlayer(
            a: _picked[0]!,
            b: hasB ? _picked[1] : null,
            masked: _videoMask,
          ),
        ),
        if (hasB) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _busy ? null : _swapPetVideos,
            icon: const Icon(Icons.swap_horiz, size: 18),
            label: const Text('交换视频 A / B',
                maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
          ),
        ],
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            hasB ? 'A 循环；点画面播一遍 B。' : 'B 还没选：选好后点画面可以播一遍 B。',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(color: const Color(0xFF5F6368)),
          ),
        ),
      ],
    );
  }

  Widget _buildSlot(
    BuildContext context,
    int i,
    bool disabled,
    ColorScheme cs,
  ) {
    final XferSlot s = _v.slots[i];
    final picked = _picked[i];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // 只留"第几件 + 槽位名"：几何/类型/上限是固定信息，塞在标题里
              // 每次都占一行还容易把选择按钮挤出去 —— 超限时错误行会明确报出来。
              Expanded(
                child: Text(
                  'file_id=$i  ${s.label}',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              if (s.baseType == EBadgeFileType.json)
                TextButton(
                  onPressed: disabled ? null : () => _generateJson(i),
                  child: const Text('快捷生成…'),
                ),
              TextButton(
                onPressed: disabled ? null : () => _pick(i),
                child: Text(picked == null ? '选择…' : '重选'),
              ),
            ],
          ),
          if (s.hint != null && picked == null)
            Text(s.hint!,
                style: const TextStyle(fontSize: 11, color: Color(0xFF5F6368))),
          if (picked != null)
            Text(
              '${picked.fileName} · ${ebadgeBytesText(picked.body.length)}',
              style: const TextStyle(fontSize: 12, color: Color(0xFF5F6368)),
            ),
        ],
      ),
    );
  }
}

/// 视频预览播放器（动态视频与萌宠共用）。
///
/// 外形是**矩形窗**（4:3、圆角、灰底），帧按 contain 放进去；左下角是播放/暂停。
/// 萌宠多一段 B：点画面播一遍 B，播完回到 A 循环。
///
/// 播放的是编码侧顺手带回的抽样帧（`RoundMedia.previewFrames`）—— App 里没有
/// AVI 解码器，这样预览与真正发出去的字节是同一份编码结果。
class _VideoPlayer extends StatefulWidget {
  const _VideoPlayer({required this.a, this.b, this.masked = false});

  final _Picked a;
  final _Picked? b;

  /// 编码时是否把圆外涂黑（发出去的 AVI 里已经烘焙好）。
  ///
  /// 预览跟着它变：**开着 → 圆形窗口 + 黑底**（和圆屏上看到的一致）；关着 →
  /// 矩形窗 + 灰底，四角的内容原样露出来。之前这个开关只影响编码结果、预览
  /// 一直是同一个样子，等于没法确认自己选的对不对。
  final bool masked;

  @override
  State<_VideoPlayer> createState() => _VideoPlayerState();
}

/// 模板/预览用的 JSON 排版器（两处共享，别各写一个缩进）。
const JsonEncoder _jsonEncoder = JsonEncoder.withIndent('  ');

/// 预览窗底色：灰色，视频不满幅时露出来的就是它。
const Color _kVideoPreviewBg = Color(0xFF3C3C3E);

class _VideoPlayerState extends State<_VideoPlayer> {
  Timer? _timer;
  bool _playing = true;
  bool _bMode = false;
  int _index = 0;

  static List<Uint8List> _framesOf(_Picked p) => p.previewFrames.isNotEmpty
      ? p.previewFrames
      : [if (p.preview != null) p.preview!];

  List<Uint8List> get _current =>
      _bMode ? _framesOf(widget.b!) : _framesOf(widget.a);

  bool get _hasB => widget.b != null && _framesOf(widget.b!).isNotEmpty;

  @override
  void initState() {
    super.initState();
    final fps = widget.a.fps > 0 ? widget.a.fps : 10;
    final ms = (1000 / fps).round().clamp(33, 1000);
    _timer = Timer.periodic(Duration(milliseconds: ms), (_) => _tick());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _tick() {
    if (!mounted || !_playing) return;
    final frames = _current;
    if (frames.isEmpty) return;
    setState(() {
      _index++;
      if (_index < frames.length) return;
      // A 到头从头循环；B 到头切回 A（"播一遍"）。
      _index = 0;
      if (_bMode) _bMode = false;
    });
  }

  void _playBOnce() {
    if (!_hasB) return;
    setState(() {
      _bMode = true;
      _index = 0;
      _playing = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final frames = _current;
    final frame =
        frames.isEmpty ? null : frames[_index.clamp(0, frames.length - 1)];
    final single = _framesOf(widget.a).length <= 1 &&
        (widget.b == null || _framesOf(widget.b!).length <= 1);

    return Column(
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final double w = constraints.maxWidth.clamp(0.0, 320.0);
            return GestureDetector(
              onTap: _hasB ? _playBOnce : null,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: w,
                  height: w * 3 / 4, // 矩形窗 4:3
                  child: ColoredBox(
                    // 涂了圆遮罩就用黑底：圆外本来就是黑的，配灰底会露出一圈
                    // 方形边界，看着像图层叠错了。
                    color: widget.masked ? Colors.black : _kVideoPreviewBg,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (frame != null)
                          Center(
                            child: AspectRatio(
                              aspectRatio: 1,
                              child: widget.masked
                                  // 帧本身已经涂黑，这里再裁成圆是为了让预览
                                  // 只呈现圆屏内容（免得看到方框套黑角）。
                                  ? ClipOval(
                                      child: Image.memory(
                                        frame,
                                        fit: BoxFit.cover,
                                        gaplessPlayback: true,
                                      ),
                                    )
                                  : Image.memory(
                                      frame,
                                      fit: BoxFit.contain,
                                      gaplessPlayback: true,
                                    ),
                            ),
                          ),
                        Positioned(
                          left: 6,
                          bottom: 6,
                          child: Material(
                            color: Colors.black54,
                            shape: const CircleBorder(),
                            child: IconButton(
                              iconSize: 20,
                              color: Colors.white,
                              tooltip: _playing ? '暂停' : '播放',
                              onPressed: () =>
                                  setState(() => _playing = !_playing),
                              icon: Icon(
                                  _playing ? Icons.pause : Icons.play_arrow),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            single
                // 转码没带回预览帧时只可能是首帧，别假装在播放。
                ? '首帧预览'
                : (_bMode ? '播放 B（一遍）' : (_playing ? 'A 循环中' : '已暂停')),
            style: const TextStyle(fontSize: 12),
          ),
        ),
      ],
    );
  }
}
