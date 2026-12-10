import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/vector_font.dart';

/// 字体**不再打进 APK**，仓库里的副本在 `assets/pack/fonts/`（只随资源包下发）。
/// 测试直接从仓库读它；文件不在（例如某些精简检出）就跳过。
Future<Uint8List?> _testFont() async {
  final f = File('assets/pack/fonts/MiSans-Medium.ttf');
  return await f.exists() ? f.readAsBytes() : null;
}

/// 用**内置的真实字体**跑一遍：TTF 解析（cmap/glyf/loca/hmtx）与矢量字体写出
/// 都在这里被验证，而不是只测常量。
void main() {
  test('资源包字体存在且能解析', () async {
    final ttf = await _testFont();
    if (ttf == null) {
      markTestSkipped('仓库缺少 assets/pack/fonts/MiSans-Medium.ttf');
      return;
    }
    expect(ttf.length, greaterThan(1024 * 1024));
    final font = TtfFont.parse(ttf);
    expect(font.unitsPerEm, greaterThan(0));
    expect(font.numGlyphs, greaterThan(100));
    // "生" 一定有字形；U+0378 是 Unicode 未分配区，字体里不该有。
    expect(font.glyphIndex('生'.runes.first), greaterThan(0));
    expect(font.glyphIndex(0x0378), 0);
    // 字形号必须落在表内。
    expect(font.glyphIndex('A'.runes.first),
        inInclusiveRange(0, font.numGlyphs - 1));
  });

  test('按内容子集化：只保留用到的字', () async {
    final ttf = await _testFont();
    if (ttf == null) {
      markTestSkipped('仓库缺少 assets/pack/fonts/MiSans-Medium.ttf');
      return;
    }
    final blob = await buildVectorFontSubset(
      ttf: ttf,
      codepoints: codepointsOf(['生日快乐']),
    );
    expect(blob, isNotNull);
    expect(blob!.glyphCount, 4);
    expect(blob.missing, isEmpty);
    // 4 个字的子集应该非常小（整份 TTF 8 MB）。
    expect(blob.bytes.length, lessThan(200 * 1024));
  });

  group('二进制布局（对齐 tools/font-converter）', () {
    late Uint8List b;
    late VectorFontBlob blob;
    var fontReady = false;

    setUpAll(() async {
      final ttf = await _testFont();
      if (ttf == null) return;
      fontReady = true;
      blob = (await buildVectorFontSubset(
        ttf: ttf,
        codepoints: codepointsOf(['生日快乐']),
        fontName: kBundledFontName,
      ))!;
      b = blob.bytes;
    });

    test('头部字段', () {
      if (!fontReady) {
        markTestSkipped('仓库缺少 assets/pack/fonts/MiSans-Medium.ttf');
        return;
      }
      final bd = ByteData.view(b.buffer);
      // 写进文件的字体名把 '-' 换成 '_'（对齐 font-converter 的命名口径）。
      final writtenName = kBundledFontName.replaceAll('-', '_');
      final nameLen = writtenName.length + 1;
      expect(b[0], 20 + nameLen + 2, reason: 'header length');
      expect(b[1], 2, reason: 'fileFlag = vector');
      // 固件用 version[0] >= 3 判断 V3 排版，低于 3 会走 legacy 分支。
      expect(b.sublist(2, 6), [3, 3, 1, 0], reason: 'version 3.3.1.0');
      // render_mode 与参考工具一致恒为 0（只参与 flatness，不参与排版）。
      expect(b[7], 0, reason: 'render_mode = 0');
      expect(b[8] & 0x08, 0x08, reason: 'OFFSET 索引模式');
      expect(bd.getInt32(9, Endian.little), blob.glyphCount * 6,
          reason: 'indexAreaSize');
      expect(b[13], nameLen);
      expect(bd.getUint16(b.length - 2, Endian.little), greaterThan(0),
          reason: 'unitsPerEm 在文件末尾');
      // 字体名紧跟固定头。
      final name = String.fromCharCodes(b.sublist(20, 20 + nameLen - 1));
      expect(name, writtenName);
      expect(b[20 + nameLen - 1], 0, reason: 'NUL 结尾');
    });

    test('索引按码点升序，偏移递增且指向字形', () {
      if (!fontReady) {
        markTestSkipped('仓库缺少 assets/pack/fonts/MiSans-Medium.ttf');
        return;
      }
      final bd = ByteData.view(b.buffer);
      final headerLen = b[0];
      final indexSize = bd.getInt32(9, Endian.little);
      var prevCp = -1;
      var prevOff = -1;
      for (var i = 0; i < blob.glyphCount; i++) {
        final at = headerLen + i * 6;
        final cp = bd.getUint16(at, Endian.little);
        final off = bd.getUint32(at + 2, Endian.little);
        expect(cp, greaterThan(prevCp));
        expect(off, greaterThanOrEqualTo(headerLen + indexSize));
        expect(off, greaterThan(prevOff));
        expect(off, lessThan(b.length));
        prevCp = cp;
        prevOff = off;
      }
    });

    test('每个字形的数据结构自洽', () {
      if (!fontReady) {
        markTestSkipped('仓库缺少 assets/pack/fonts/MiSans-Medium.ttf');
        return;
      }
      final bd = ByteData.view(b.buffer);
      final headerLen = b[0];
      for (var i = 0; i < blob.glyphCount; i++) {
        final off = bd.getUint32(headerLen + i * 6 + 2, Endian.little);
        final sx0 = bd.getInt16(off, Endian.little);
        final sy0 = bd.getInt16(off + 2, Endian.little);
        final sx1 = bd.getInt16(off + 4, Endian.little);
        final sy1 = bd.getInt16(off + 6, Endian.little);
        final advance = bd.getUint16(off + 8, Endian.little);
        final windings = bd.getUint8(off + 10);
        expect(sx1, greaterThanOrEqualTo(sx0));
        expect(sy1, greaterThanOrEqualTo(sy0));
        expect(advance, greaterThan(0));
        expect(windings, greaterThan(0));
        // 点坐标是 y-up、bbox 是 y-down（屏幕口径），所以比对时要取负；
        // 每条轮廓还必须首尾闭合（固件只画 len-1 条边）。
        var p = off + 11 + windings;
        for (var w = 0; w < windings; w++) {
          final len = bd.getUint8(off + 11 + w);
          expect(len, greaterThanOrEqualTo(3));
          final first = (
            bd.getInt16(p, Endian.little),
            bd.getInt16(p + 2, Endian.little)
          );
          for (var k = 0; k < len; k++) {
            final x = bd.getInt16(p, Endian.little);
            final y = bd.getInt16(p + 2, Endian.little);
            p += 4;
            expect(x, inInclusiveRange(sx0, sx1));
            expect(-y, inInclusiveRange(sy0, sy1), reason: 'bbox 是 Y 向下');
            if (k == len - 1) {
              expect((x, y), first, reason: '轮廓必须闭合');
            }
          }
        }
      }
    });
  });

  test('空字集返回 null', () async {
    final ttf = await _testFont();
    if (ttf == null) {
      markTestSkipped('仓库缺少 assets/pack/fonts/MiSans-Medium.ttf');
      return;
    }
    final blob = await buildVectorFontSubset(ttf: ttf, codepoints: const []);
    expect(blob, isNull);
  });
}
