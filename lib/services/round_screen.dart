// round_screen.dart
//
// xpy eBadge 的**圆屏适配**：发送前把图片/视频统一成「正方形画布 + 内切圆内容 +
// 圆外纯黑」。
//
// 为什么要做：设备是圆形屏，方图直接发过去，圆外的四个角要么被裁掉一半、要么
// （固件按方图缩放显示时）把画面压边。统一的形状让设备侧只需要「铺满屏」，也让
// App 里的效果预览与设备上看到的一致。
//
// 两条处理链：
//   - **图片**：dart:ui 解码 → 居中 cover 裁切缩放成 size×size → 圆内绘制 + 圆外填黑
//     → 纯 Dart 基线 JPEG 编码（项目里已有编码器，不引新依赖）。
//   - **视频/GIF**：原生 `ConverterService.convertVideo(roundMask: true)`。逐帧的
//     缩放/裁切/遮罩必须在原生里做 —— Dart 侧没有解码视频的能力，把帧搬来搬去
//     也不现实（一路 300 帧 × size²×4 字节）。
//
// 只服务 xpy eBadge：demo 那套发送页有自己的取景框与尺寸档位，不经过这里。

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'converter.dart';
import 'image_jpeg.dart';
import 'raster.dart';

/// 可选的圆屏边长。360 是低配屏（ST77916）的口径，466 是主线的口径。
const List<int> kRoundScreenSizes = [360, 466];

/// 视频输出的边长口径。**静图是 466、视频是 368 或 480** —— 视频走的是另一套
/// 解码/显示路径，尺寸跟着设备侧的 video 口径走，不跟着静图走。
const List<int> kRoundVideoSizes = [368, 480];

/// 视频 JPEG 质量默认值（libjpeg 1..100）。参考工具用 ffmpeg `-q:v 5`，换算到
/// libjpeg 大致相当于 80 分位；两者刻度不同，所以界面上直接给 1..100。
const int kRoundVideoQuality = 80;

/// 圆外填充色（不透明黑）。
const int kRoundScreenBg = 0xFF000000;

/// 处理后的一件"可发送物"。
class RoundMedia {
  const RoundMedia({
    required this.body,
    required this.fileType,
    required this.label,
    required this.sourceBytes,
    required this.isVideo,
    this.preview,
    this.previewFrames = const [],
  });

  /// 要发出去的正文（图片是 JPEG，视频是 AVI/CVID）。
  final Uint8List body;

  /// 数据面 14B EBXF 头里要填的基础类型。
  final int fileType;

  /// 给人看的一行说明：`名字 · 处理后 size×size · 字节数`。
  final String label;

  /// 原始文件字节数，用来在界面上对比"压成了多少"。
  final int sourceBytes;

  final bool isVideo;

  /// 发送前预览用的 JPEG 字节。图片就是成品本身；视频是编码侧给的首帧。
  final Uint8List? preview;

  /// 视频预览帧序列（均匀抽样）。页面用它"播放"，App 里没有 AVI 解码器。
  final List<Uint8List> previewFrames;
}

/// 把 [img] 画成「圆内内容 + 圆外黑」的正方形 [size]×[size] RGBA。
///
/// 内容用 cover：短边贴合圆的直径，长边溢出部分落在圆外、被圆裁掉 —— 与设备
/// 「铺满圆屏」的观感一致，也不会出现拉伸变形。
Future<RgbaImage> renderRoundScreenRgba(
  ui.Image img, {
  required int size,
  int bgColor = kRoundScreenBg,
}) async {
  final double s = size.toDouble();
  final ui.PictureRecorder recorder = ui.PictureRecorder();
  final ui.Canvas canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, s, s));

  // 1) 整块先铺黑：圆外就是它露出来的颜色。圆内随后被内容盖住。
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, s, s),
    ui.Paint()..color = ui.Color(bgColor),
  );

  // 2) 圆内画内容。
  final int iw = img.width;
  final int ih = img.height;
  if (iw > 0 && ih > 0) {
    canvas.save();
    canvas.clipPath(ui.Path()..addOval(ui.Rect.fromLTWH(0, 0, s, s)));
    final double scale = s / (iw < ih ? iw : ih);
    final double dw = iw * scale;
    final double dh = ih * scale;
    canvas.drawImageRect(
      img,
      ui.Rect.fromLTWH(0, 0, iw.toDouble(), ih.toDouble()),
      ui.Rect.fromLTWH((s - dw) / 2, (s - dh) / 2, dw, dh),
      ui.Paint()
        ..filterQuality = ui.FilterQuality.high
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  final ui.Picture picture = recorder.endRecording();
  final ui.Image out = await picture.toImage(size, size);
  picture.dispose();
  final ByteData? bd = await out.toByteData(format: ui.ImageByteFormat.rawRgba);
  out.dispose();
  if (bd == null) {
    throw StateError('圆屏合成失败：像素读取为空');
  }
  return RgbaImage(bd.buffer.asUint8List(), size, size);
}

/// 图片字节 → 圆屏 JPEG。
Future<Uint8List> roundScreenJpeg(
  Uint8List bytes, {
  required int size,
  int quality = 90,
}) async {
  final ui.Image decoded = await decodeUiImage(bytes);
  try {
    final RgbaImage img = await renderRoundScreenRgba(decoded, size: size);
    return encodeBaselineJpegYuv420(
      img.rgba,
      img.width,
      img.height,
      quality: quality,
    );
  } finally {
    decoded.dispose();
  }
}

/// 按**槽位几何**产出 JPEG。
///
/// 方形槽（466×466）走 [roundScreenJpeg]：圆内内容 + 圆外纯黑，与设备圆屏一致。
/// 非方形槽（撕拉吧唧的 164×466 撕裂条）走居中 cover 裁切、**不加圆遮罩** ——
/// 那条是长条图案，不是屏幕画面，套圆遮罩会把两端切掉。
Future<Uint8List> prepareSlotJpeg(
  Uint8List bytes, {
  required int width,
  required int height,
  int quality = 90,
}) async {
  if (width == height) {
    return roundScreenJpeg(bytes, size: width, quality: quality);
  }
  final ui.Image decoded = await decodeUiImage(bytes);
  try {
    final RgbaImage img =
        await _renderCoverRgba(decoded, width: width, height: height);
    return encodeBaselineJpegYuv420(
      img.rgba,
      img.width,
      img.height,
      quality: quality,
    );
  } finally {
    decoded.dispose();
  }
}

/// 居中 cover 到 [width]×[height]（不铺底色、不裁圆）。
Future<RgbaImage> _renderCoverRgba(
  ui.Image img, {
  required int width,
  required int height,
}) async {
  final double w = width.toDouble();
  final double h = height.toDouble();
  final ui.PictureRecorder recorder = ui.PictureRecorder();
  final ui.Canvas canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, w, h));

  final int iw = img.width;
  final int ih = img.height;
  if (iw > 0 && ih > 0) {
    final double scale = w / iw > h / ih ? w / iw : h / ih;
    final double dw = iw * scale;
    final double dh = ih * scale;
    canvas.drawImageRect(
      img,
      ui.Rect.fromLTWH(0, 0, iw.toDouble(), ih.toDouble()),
      ui.Rect.fromLTWH((w - dw) / 2, (h - dh) / 2, dw, dh),
      ui.Paint()
        ..filterQuality = ui.FilterQuality.high
        ..isAntiAlias = true,
    );
  }

  final ui.Picture picture = recorder.endRecording();
  final ui.Image out = await picture.toImage(width, height);
  picture.dispose();
  final ByteData? bd = await out.toByteData(format: ui.ImageByteFormat.rawRgba);
  out.dispose();
  if (bd == null) {
    throw StateError('裁切合成失败：像素读取为空');
  }
  return RgbaImage(bd.buffer.asUint8List(), width, height);
}

/// 是不是视频容器（需要走原生转码）。
bool isVideoFileName(String name) {
  final n = name.toLowerCase();
  return n.endsWith('.mp4') ||
      n.endsWith('.mov') ||
      n.endsWith('.m4v') ||
      n.endsWith('.mkv') ||
      n.endsWith('.webm') ||
      n.endsWith('.3gp') ||
      n.endsWith('.avi');
}

/// 是不是静态图片（可以直接解码）。
bool isImageFileName(String name) {
  final n = name.toLowerCase();
  return n.endsWith('.jpg') ||
      n.endsWith('.jpeg') ||
      n.endsWith('.png') ||
      n.endsWith('.webp') ||
      n.endsWith('.bmp');
}

/// 统一入口：把一个用户选中的文件处理成「圆屏、size×size」的可发送正文。
///
/// [path] 是原生转码需要的**文件路径**（Android 上 file_picker 给的是缓存副本），
/// 图片路径可以没有（有 [bytes] 就够了）。GIF 走视频链保留动画；原生不可用时
/// 退回首帧静图，至少形状是对的。
Future<RoundMedia> prepareRoundMedia({
  required String fileName,
  required Uint8List bytes,
  required int size,

  /// 源文件字节数。视频只传路径、不读进内存时用它显示"原始多大"，
  /// 缺省用 [bytes] 的长度。
  int? sourceBytes,
  int videoSize = 480,
  int videoQuality = kRoundVideoQuality,
  bool videoRoundMask = false,
  String? path,
  ConverterService? converter,
  int jpegQuality = 90,
  void Function(int done, int total)? onVideoProgress,
}) async {
  final lower = fileName.toLowerCase();

  // ── 视频：原生逐帧缩放/裁切，帧编成 YUV420 JPEG 后装 MJPEG AVI ──
  //
  // 这条链与设计工具对齐（见 `ConverterService.convertVideoMjpeg`）：不是
  // Cinepak，帧是 yuvj420p 的 baseline JPEG，尺寸用 [videoSize]（368/480）。
  // 默认**不涂圆遮罩**：工具产出的素材没有遮罩，设备按自己的窗口合成。
  if (isVideoFileName(fileName) || lower.endsWith('.gif')) {
    if (path != null && path.isNotEmpty) {
      final VideoConvertResult r =
          await (converter ?? ConverterService()).convertVideoMjpeg(
        path: path,
        width: videoSize,
        height: videoSize,
        fps: 10,
        quality: videoQuality,
        cropMode: 'cover',
        bgColor: kRoundScreenBg,
        roundMask: videoRoundMask,
        maxFrames: 150,
        onProgress: onVideoProgress,
      );
      return RoundMedia(
        body: r.avi,
        fileType: 0x05, // VIDEO(avi)
        label: '$fileName · ${r.width}×${r.height} MJPEG AVI '
            '${r.frameCount} 帧 q=$videoQuality',
        sourceBytes: sourceBytes ?? bytes.length,
        isVideo: true,
        preview: r.preview,
        previewFrames: r.previewFrames,
      );
    }
    // 没有路径（桌面/内存选择器）：只能退回首帧静图。
    final Uint8List jpeg =
        await _tryGifFirstFrameJpeg(bytes, size, jpegQuality);
    return RoundMedia(
      body: jpeg,
      fileType: 0x01, // JPEG
      label: '$fileName · $size×$size JPEG（无路径，退回首帧）',
      sourceBytes: bytes.length,
      isVideo: false,
    );
  }

  // ── 图片：dart:ui 合成圆屏 ──
  final Uint8List jpeg = await roundScreenJpeg(
    bytes,
    size: size,
    quality: jpegQuality,
  );
  return RoundMedia(
    body: jpeg,
    fileType: 0x01, // JPEG
    label: '$fileName · $size×$size JPEG',
    sourceBytes: sourceBytes ?? bytes.length,
    isVideo: false,
    preview: jpeg,
  );
}

/// GIF 首帧（或任意图片字节）→ 圆屏 JPEG；解不出来就把原字节原样还回去。
Future<Uint8List> _tryGifFirstFrameJpeg(
  Uint8List bytes,
  int size,
  int quality,
) async {
  try {
    return await roundScreenJpeg(bytes, size: size, quality: quality);
  } catch (_) {
    return bytes;
  }
}
