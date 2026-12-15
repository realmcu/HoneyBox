import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/raster.dart';
import 'package:honeybox/services/round_screen.dart';

/// 圆屏合成的行为断言：圆内是内容、圆外是纯黑、输出严格 size×size。
///
/// 只测 dart:ui 那一半 —— 视频链在原生（Kotlin）里，Dart 侧没有可断言的实现。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// 造一张纯色 [w]×[h] 不透明图片。
  Future<ui.Image> solid(int w, int h, int argb) {
    final rgba = Uint8List(w * h * 4);
    final r = (argb >> 16) & 0xFF;
    final g = (argb >> 8) & 0xFF;
    final b = argb & 0xFF;
    for (var i = 0; i < w * h; i++) {
      rgba[i * 4] = r;
      rgba[i * 4 + 1] = g;
      rgba[i * 4 + 2] = b;
      rgba[i * 4 + 3] = 0xFF;
    }
    final c = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
    return c.future;
  }

  int pixel(RgbaImage img, int x, int y) {
    final o = (y * img.width + x) * 4;
    return (img.rgba[o + 3] << 24) |
        (img.rgba[o] << 16) |
        (img.rgba[o + 1] << 8) |
        img.rgba[o + 2];
  }

  test('圆内是内容，圆外四角是纯黑', () async {
    final src = await solid(200, 200, 0xFFFF0000); // 纯红
    final out = await renderRoundScreenRgba(src, size: 64);
    src.dispose();

    expect(out.width, 64);
    expect(out.height, 64);
    expect(out.rgba.length, 64 * 64 * 4);

    // 四角：落在内切圆之外 → 黑。
    for (final (x, y) in [(0, 0), (63, 0), (0, 63), (63, 63)]) {
      expect(pixel(out, x, y), 0xFF000000, reason: '角($x,$y) 应为黑');
    }
    // 中心与上下左右近边缘：圆内 → 仍是内容色。
    for (final (x, y) in [(32, 32), (10, 32), (53, 32), (32, 10), (32, 53)]) {
      expect(pixel(out, x, y), 0xFFFF0000, reason: '圆内($x,$y) 应为内容色');
    }
  });

  test('非正方形源按 cover 缩放：短边铺满圆，长边被圆裁掉', () async {
    // 400×200 的红图：cover 后高度铺满，左右超出部分落在圆外。
    final src = await solid(400, 200, 0xFF00FF00);
    final out = await renderRoundScreenRgba(src, size: 96);
    src.dispose();

    expect(pixel(out, 48, 48), 0xFF00FF00); // 圆心
    // 四角在圆外 → 黑（注意：圆的左右端点正好切在边长中点，那里没有黑色区域，
    // 所以不能拿 (0,48) 当"圆外"的样本）。
    expect(pixel(out, 4, 4), 0xFF000000);
    expect(pixel(out, 91, 91), 0xFF000000);
    // 圆内：内容已按 cover 拉伸铺满，上下左右都是绿色。
    expect(pixel(out, 48, 12), 0xFF00FF00);
    expect(pixel(out, 12, 48), 0xFF00FF00);
  });

  test('输出尺寸就是选定尺寸（360 / 466）', () async {
    for (final size in kRoundScreenSizes) {
      final src = await solid(50, 80, 0xFF0000FF);
      final out = await renderRoundScreenRgba(src, size: size);
      src.dispose();
      expect(out.width, size);
      expect(out.height, size);
    }
  });
}
