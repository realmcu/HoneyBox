// vector_font.dart
//
// **HoneyGUI 矢量字体**（`VecFont`）子集器：把内置 TTF 按"内容里用到的字"裁出来，
// 产出设备 `0x80/0x83/0x84` 的 FONT 成员。
//
// 格式来源：`honeygui-design/tools/font-converter`（TS 实现，golden 逻辑）+
// 固件 `modules/honeygui/realgui/engine/font/font_ttf.c` 的解析/绘制代码。
// 逐字段对照过两者的产物，本文件的写出顺序、位域、坐标口径都以它们为准。
//
//   Header（小端）:
//     [len u8][fileFlag=2][ver 3,3,1,0][fontSize u8][renderMode u8][bitfield u8]
//     [indexAreaSize i32][nameLen u8][ascent i16][descent i16][lineGap i16]
//     [name + NUL][unitsPerEm u16]
//   bitfield: bit0 bold / bit1 italic / bit2 rvd / **bit3 = OFFSET 索引模式**
//   Index（OFFSET 模式，必须按码点升序）: N × (u16 码点 + u32 文件偏移)
//     —— 设备对 cheer 字体要求紧凑索引；ADDRESS 模式是 65536×4=256 KiB 起步，
//        直接顶爆 128 KiB 的上限。
//   Glyph:
//     [sx0 sy0 sx1 sy1 i16][advance u16]
//     [windingCount u8][windingLengths u8 × N][points (i16 x, i16 y) × 总点数]
//
// 两条容易踩的约定（都是照固件定的，不是抄 TS 工具）：
//
//   * **版本号必须写 3.3.1.0**。`font_ttf.c:1649` 是 `if (header->version[0] >= 3)`
//     才走 V3 排版（读 unitsPerEm 算 baseline / 行高）；写成 0.0.0.1 会落进
//     "Deprecated legacy layout"，基线恒为 0、行高直接等于字号。
//   * **bbox 是 Y 向下、轮廓点是 Y 向上**。绘制时固件算
//     `windingsf.y = (-glyph_y0 - point.y) * scale`：点保持 TTF 原始的 y-up，
//     而 bbox 取负（sy0 = -yMax、sy1 = -yMin，正好是"顶边为负"的屏幕口径）。
//     两边都翻或都不翻，字形就会上下颠倒。
//
// 坐标不做缩放：设备按 `unitsPerEm` 自己缩；曲线按 flatness 拆成折线（与参考
// 工具同一个 stbtt 口径：flatness = 1 / (scale * renderMode)）。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'resource_pack_service.dart';

/// 默认字体在**资源包里的路径**（不是 APK 内置 asset）。
///
/// 字体体积 7.7 MB，放进 APK 只会让每个用户都背一份；现在它随资源包下发，
/// 由 `ResourcePackService` 按需下载（抽屉 → 资源包）。
const String kPackFontPath = 'fonts/MiSans-Medium.ttf';

/// 写进头部的字体名（不含扩展名）。
const String kBundledFontName = 'MiSans-Medium';

/// 设备端用不到这些值做排版，但格式要求它们存在。
///
/// 参考工具（`font-converter`）把 `fontSize` 写成配置值（默认 16），`render_mode`
/// **恒写 0**（源码注释：`renderMode: 0, // Unused for vector fonts`）——golden
/// 文件里也是 0。`render_mode` 只用来算 flatness，而 flatness 取的是配置里的
/// BIT_4(4)，所以两个常量分开：一个进文件，一个只管拆线密度。
const int _kFontSizeField = 16;
const int _kHeaderRenderMode = 0;
const int _kFlatnessRenderMode = 4; // BIT_4

/// 一次子集化的结果。
class VectorFontBlob {
  const VectorFontBlob({
    required this.bytes,
    required this.glyphCount,
    required this.missing,
  });

  final Uint8List bytes;

  /// 实际写进去的字形数。
  final int glyphCount;

  /// 字体里没有的码点（设备会判"缺字形"，调用方应提示）。
  final List<int> missing;
}

/// 把一个码点集合子集化成 HoneyGUI 矢量字体字节。
///
/// [ttf] 是原始 TTF 字节；[codepoints] 是内容里出现的所有字符。
Future<VectorFontBlob?> buildVectorFontSubset({
  required Uint8List ttf,
  required Iterable<int> codepoints,
  String fontName = kBundledFontName,
}) async {
  final font = TtfFont.parse(ttf);
  final wanted = codepoints.toSet().toList()..sort();

  final glyphs = <int, GlyphData>{};
  final missing = <int>[];
  for (final cp in wanted) {
    if (cp < 0x20 || cp > 0xFFFF) continue; // 控制符与 BMP 外不参与
    final gid = font.glyphIndex(cp);
    if (gid == 0) {
      missing.add(cp);
      continue;
    }
    final g = font.glyph(gid);
    if (g == null) {
      missing.add(cp);
      continue;
    }
    glyphs[cp] = g;
  }
  if (glyphs.isEmpty) return null;

  // 参考工具拿**源 TTF 的文件名**当字体名，并把 '-' 换成 '_'
  // （`MiSans-Medium.ttf` → `MiSans_Medium`，C++ 侧同样是 erase('.') 后再换）。
  // 名字只是元数据，但既然要与 golden 对齐就照做。
  final writtenName = fontName.replaceAll('-', '_');
  final nameBytes = Uint8List.fromList(writtenName.codeUnits);
  final fontNameLength = nameBytes.length + 1;
  final headerLength = 20 + fontNameLength + 2;
  final indexSize = glyphs.length * 6;

  // 先算字形体量，便于一次性分配。
  var glyphBytes = 0;
  for (final g in glyphs.values) {
    glyphBytes += 10 + 1 + g.contours.length + g.pointCount * 4;
  }
  final total = headerLength + indexSize + glyphBytes;
  final out = ByteData(total);
  final u8 = Uint8List.view(out.buffer);
  var p = 0;

  void w8(int v) => out.setUint8(p++, v);
  void w16(int v) {
    out.setUint16(p, v, Endian.little);
    p += 2;
  }

  void wi16(int v) {
    out.setInt16(p, v, Endian.little);
    p += 2;
  }

  void wi32(int v) {
    out.setInt32(p, v, Endian.little);
    p += 4;
  }

  void wu32(int v) {
    out.setUint32(p, v, Endian.little);
    p += 4;
  }

  // ── Header ──
  w8(headerLength);
  w8(2); // fileFlag: vector
  // version 3.3.1.0：固件用 version[0] >= 3 判断"是否 V3 排版"，
  // 低于 3 会走 legacy 分支（基线 0、行高=字号）。见文件头注释。
  w8(3);
  w8(3);
  w8(1);
  w8(0);
  w8(_kFontSizeField);
  w8(_kHeaderRenderMode);
  w8(0x08); // bit3 = OFFSET 索引
  wi32(indexSize);
  w8(fontNameLength);
  wi16(font.ascender);
  wi16(font.descender);
  wi16(font.lineGap);
  u8.setRange(p, p + nameBytes.length, nameBytes);
  p += nameBytes.length;
  w8(0); // NUL
  w16(font.unitsPerEm);

  assert(p == headerLength, 'vector font header length drifted: $p');

  // ── Index（先占位，写完字形再回填偏移）──
  final indexStart = p;
  final cps = glyphs.keys.toList();
  for (final cp in cps) {
    w16(cp);
    wu32(0);
  }

  // ── Glyphs ──
  for (var i = 0; i < cps.length; i++) {
    final g = glyphs[cps[i]]!;
    final offset = p;
    out.setUint32(indexStart + i * 6 + 2, offset, Endian.little);

    wi16(g.sx0);
    wi16(g.sy0);
    wi16(g.sx1);
    wi16(g.sy1);
    w16(g.advance);
    final contours = g.contours;
    w8(contours.length);
    for (final c in contours) {
      w8(c.length);
    }
    for (final c in contours) {
      for (final pt in c) {
        wi16(pt.$1);
        wi16(pt.$2);
      }
    }
  }

  assert(p == total, 'vector font size drifted: $p != $total');
  return VectorFontBlob(
    bytes: Uint8List.fromList(u8),
    glyphCount: glyphs.length,
    missing: missing,
  );
}

/// 从**资源包**读取默认字体；没下载资源包时返回 null。
///
/// 缓存一份：8 MB，同一个进程里只解码一次。
Uint8List? _cachedTtf;

Future<Uint8List?> loadPackFont() async {
  final cached = _cachedTtf;
  if (cached != null) return cached;
  final packed = await ResourcePackService.loadAsset(kPackFontPath);
  if (packed == null) return null;
  _cachedTtf = packed;
  return packed;
}

/// 资源包没装时的**兜底字体**：从系统里找一个本解析器吃得下的 TrueType。
///
/// 注意现实情况：Android 的 CJK 字体基本都是 `.ttc`（集合）或 CFF 轮廓的 `.otf`，
/// 本解析器只吃 glyf 的 TrueType，所以**大概率找不到**；桌面端（Windows 的
/// simhei/msyh 部分版本、Linux 的文泉驿）更可能命中。找不到返回 null，调用方
/// 退回"无字体方案"（设备内置字体）。
Future<Uint8List?> loadSystemFont() async {
  const candidates = <String>[
    '/system/fonts/DroidSansFallback.ttf',
    '/system/fonts/NotoSansSC-Regular.ttf',
    'C:/Windows/Fonts/simhei.ttf',
    'C:/Windows/Fonts/msyh.ttf',
    '/usr/share/fonts/truetype/wqy/wqy-microhei.ttf',
  ];
  for (final path in candidates) {
    try {
      final f = File(path);
      if (!await f.exists()) continue;
      final bytes = await f.readAsBytes();
      final font = TtfFont.parse(bytes);
      // 必须真的带中文：只带拉丁的字体拿来渲染星语只会全是豆腐块。
      if (font.glyphIndex(0x4ECA) == 0) continue; // 今
      return bytes;
    } catch (_) {
      // 不认识的格式（ttc/otf）—— 换下一个候选。
    }
  }
  return null;
}

/// 从内容（JSON 文本）里取出所有需要渲染的字符。
///
/// 星语/应援的字段名是英文且不渲染，只有取值要字形；这里直接扫 JSON 里的中文
/// 与符号不现实，调用方按字段取值传进来更准（见 `ebadge_json_builder`）。
Set<int> codepointsOf(Iterable<String> texts) {
  final out = <int>{};
  for (final t in texts) {
    for (final r in t.runes) {
      if (r == 0x20 || r < 0x20) continue;
      out.add(r);
    }
  }
  return out;
}

// ── TTF 解析 ──────────────────────────────────────────────────────────────

class GlyphData {
  const GlyphData({
    required this.sx0,
    required this.sy0,
    required this.sx1,
    required this.sy1,
    required this.advance,
    required this.contours,
  });

  final int sx0, sy0, sx1, sy1;
  final int advance;

  /// 每条折线的点序列（x, y，**保持 TTF 的 Y 向上**，单位=font units）。
  ///
  /// 首点与末点相同（闭合）—— 固件按 `winding_len - 1` 条边填充，末点必须回到起点。
  final List<List<(int, int)>> contours;

  int get pointCount => contours.fold(0, (a, c) => a + c.length);
}

class TtfFont {
  TtfFont._(this.data, this._tables);

  final Uint8List data;
  final Map<String, (int offset, int length)> _tables;

  late final int unitsPerEm = _u16(_off('head') + 18);
  late final int ascender = _i16(_off('hhea') + 4);
  late final int descender = _i16(_off('hhea') + 6);
  late final int lineGap = _i16(_off('hhea') + 8);
  late final int numberOfHMetrics = _u16(_off('hhea') + 34);
  late final int numGlyphs = _u16(_off('maxp') + 4);
  late final int indexToLocFormat = _i16(_off('head') + 50);

  Map<int, int>? _cmap;

  static TtfFont parse(Uint8List data) {
    final bd = ByteData.view(data.buffer, data.offsetInBytes, data.length);
    final numTables = bd.getUint16(4);
    final tables = <String, (int, int)>{};
    for (var i = 0; i < numTables; i++) {
      final rec = 12 + i * 16;
      final tag = String.fromCharCodes(data.sublist(rec, rec + 4));
      final off = bd.getUint32(rec + 8);
      final len = bd.getUint32(rec + 12);
      tables[tag] = (off, len);
    }
    return TtfFont._(data, tables);
  }

  int _off(String tag) {
    final t = _tables[tag];
    if (t == null) {
      throw StateError('TTF 缺表 $tag');
    }
    return t.$1;
  }

  int _u16(int o) => (data[o] << 8) | data[o + 1];
  int _i16(int o) {
    final v = _u16(o);
    return v >= 0x8000 ? v - 0x10000 : v;
  }

  int _u32(int o) =>
      (data[o] << 24) | (data[o + 1] << 16) | (data[o + 2] << 8) | data[o + 3];

  /// 码点 → 字形号（只认 BMP）。优先 (3,10)/(3,1)/(0,x)。
  int glyphIndex(int cp) {
    final map = _cmap ??= _parseCmap();
    return map[cp] ?? 0;
  }

  Map<int, int> _parseCmap() {
    final base = _off('cmap');
    final n = _u16(base + 2);
    int? best;
    var bestScore = -1;
    for (var i = 0; i < n; i++) {
      final rec = base + 4 + i * 8;
      final platform = _u16(rec);
      final encoding = _u16(rec + 2);
      final sub = base + _u32(rec + 4);
      final format = _u16(sub);
      var score = -1;
      if (format == 12) {
        score = (platform == 3 && encoding == 10) ? 4 : 3;
      } else if (format == 4) {
        score = (platform == 3 && encoding == 1) ? 2 : 1;
      }
      if (score > bestScore) {
        bestScore = score;
        best = sub;
      }
    }
    if (best == null) return const {};
    return _u16(best) == 12 ? _cmap12(best) : _cmap4(best);
  }

  Map<int, int> _cmap4(int sub) {
    final segX2 = _u16(sub + 6);
    final segs = segX2 ~/ 2;
    final endBase = sub + 14;
    final startBase = endBase + segX2 + 2;
    final deltaBase = startBase + segX2;
    final rangeBase = deltaBase + segX2;
    final out = <int, int>{};
    for (var i = 0; i < segs; i++) {
      final end = _u16(endBase + i * 2);
      final start = _u16(startBase + i * 2);
      final delta = _i16(deltaBase + i * 2);
      final rangeOff = _u16(rangeBase + i * 2);
      if (start == 0xFFFF) continue;
      for (var c = start; c <= end; c++) {
        int gid;
        if (rangeOff == 0) {
          gid = (c + delta) & 0xFFFF;
        } else {
          final addr = rangeBase + i * 2 + rangeOff + (c - start) * 2;
          if (addr + 1 >= data.length) continue;
          gid = _u16(addr);
          if (gid != 0) gid = (gid + delta) & 0xFFFF;
        }
        if (gid != 0) out[c] = gid;
      }
    }
    return out;
  }

  Map<int, int> _cmap12(int sub) {
    final groups = _u32(sub + 12);
    final out = <int, int>{};
    for (var i = 0; i < groups; i++) {
      final g = sub + 16 + i * 12;
      final start = _u32(g);
      final end = _u32(g + 4);
      final startGid = _u32(g + 8);
      for (var c = start; c <= end && c <= 0xFFFF; c++) {
        out[c] = startGid + (c - start);
      }
    }
    return out;
  }

  int _loca(int gid) {
    final base = _off('loca');
    if (indexToLocFormat == 0) {
      return _u16(base + gid * 2) * 2;
    }
    return _u32(base + gid * 4);
  }

  int advanceOf(int gid) {
    final hmtx = _off('hmtx');
    final idx = gid < numberOfHMetrics ? gid : numberOfHMetrics - 1;
    return _u16(hmtx + idx * 4);
  }

  /// 取一个字形（含复合字形展开），坐标按设备口径翻转 Y。
  GlyphData? glyph(int gid, [int depth = 0]) {
    if (gid < 0 || gid >= numGlyphs || depth > 5) return null;
    final start = _loca(gid);
    final end = _loca(gid + 1);
    if (end <= start) return null;
    final glyfBase = _off('glyf');
    final o = glyfBase + start;

    final bd = ByteData.view(data.buffer, data.offsetInBytes, data.length);
    final nContours = bd.getInt16(o, Endian.big);

    if (nContours >= 0) {
      final contours = _simpleGlyph(o, nContours);
      if (contours == null) return null;
      final pts = _flattenAll(contours);
      if (pts.isEmpty) {
        return GlyphData(
          sx0: 0,
          sy0: 0,
          sx1: 0,
          sy1: 0,
          advance: advanceOf(gid),
          contours: const [],
        );
      }
      final bbox = _bbox(pts);
      return GlyphData(
        sx0: bbox.$1,
        sy0: bbox.$2,
        sx1: bbox.$3,
        sy1: bbox.$4,
        advance: advanceOf(gid),
        contours: pts,
      );
    }

    // 复合字形：把每个组件的折线变换后拼起来。
    final pieces = <List<(int, int)>>[];
    var q = o + 10;
    while (true) {
      final flags = bd.getUint16(q, Endian.big);
      final compGid = bd.getUint16(q + 2, Endian.big);
      q += 4;
      int dx = 0;
      int dy = 0;
      if ((flags & 0x0001) != 0) {
        dx = bd.getInt16(q, Endian.big);
        dy = bd.getInt16(q + 2, Endian.big);
        q += 4;
      } else {
        dx = bd.getInt8(q);
        dy = bd.getInt8(q + 1);
        q += 2;
      }
      var a = 1.0, b = 0.0, c = 0.0, d = 1.0;
      if ((flags & 0x0008) != 0) {
        final s = bd.getInt16(q, Endian.big) / 16384.0;
        a = s;
        d = s;
        q += 2;
      } else if ((flags & 0x0040) != 0) {
        a = bd.getInt16(q, Endian.big) / 16384.0;
        d = bd.getInt16(q + 2, Endian.big) / 16384.0;
        q += 4;
      } else if ((flags & 0x0080) != 0) {
        a = bd.getInt16(q, Endian.big) / 16384.0;
        b = bd.getInt16(q + 2, Endian.big) / 16384.0;
        c = bd.getInt16(q + 4, Endian.big) / 16384.0;
        d = bd.getInt16(q + 6, Endian.big) / 16384.0;
        q += 8;
      }
      final comp = glyph(compGid, depth + 1);
      if (comp != null) {
        for (final cont in comp.contours) {
          pieces.add([
            for (final pt in cont)
              (
                (a * pt.$1 + c * pt.$2 + dx).round(),
                (b * pt.$1 + d * pt.$2 + dy).round(),
              ),
          ]);
        }
      }
      if ((flags & 0x0020) == 0) break;
    }
    if (pieces.isEmpty) return null;
    final bbox = _bbox(pieces);
    return GlyphData(
      sx0: bbox.$1,
      sy0: bbox.$2,
      sx1: bbox.$3,
      sy1: bbox.$4,
      advance: advanceOf(gid),
      contours: pieces,
    );
  }

  /// 解析简单字形 → 每条轮廓的原始点（y 仍是 TTF 的 y-up，稍后翻转）。
  List<List<(int, int, bool)>>? _simpleGlyph(int o, int nContours) {
    if (nContours == 0) return const [];
    final bd = ByteData.view(data.buffer, data.offsetInBytes, data.length);
    var q = o + 10;
    final endPts = <int>[];
    for (var i = 0; i < nContours; i++) {
      endPts.add(bd.getUint16(q, Endian.big));
      q += 2;
    }
    final instrLen = bd.getUint16(q, Endian.big);
    q += 2 + instrLen;

    final totalPts = (endPts.isEmpty ? 0 : endPts.last + 1);
    final flags = <int>[];
    while (flags.length < totalPts) {
      if (q >= data.length) return null;
      final f = data[q++];
      flags.add(f);
      if ((f & 0x08) != 0) {
        if (q >= data.length) return null;
        final rep = data[q++];
        for (var r = 0; r < rep; r++) {
          flags.add(f);
        }
      }
    }

    final xs = List<int>.filled(totalPts, 0);
    var v = 0;
    for (var i = 0; i < totalPts; i++) {
      final f = flags[i];
      if ((f & 0x02) != 0) {
        final d = data[q++];
        v += (f & 0x10) != 0 ? d : -d;
      } else if ((f & 0x10) == 0) {
        v += bd.getInt16(q, Endian.big);
        q += 2;
      }
      xs[i] = v;
    }
    final ys = List<int>.filled(totalPts, 0);
    v = 0;
    for (var i = 0; i < totalPts; i++) {
      final f = flags[i];
      if ((f & 0x04) != 0) {
        final d = data[q++];
        v += (f & 0x20) != 0 ? d : -d;
      } else if ((f & 0x20) == 0) {
        v += bd.getInt16(q, Endian.big);
        q += 2;
      }
      ys[i] = v;
    }

    final result = <List<(int, int, bool)>>[];
    var start = 0;
    for (final end in endPts) {
      result.add([
        for (var i = start; i <= end; i++)
          (xs[i], ys[i], (flags[i] & 0x01) != 0),
      ]);
      start = end + 1;
    }
    return result;
  }

  /// 二次曲线拆折线（**不翻 Y**：点的坐标保持 TTF 的 y-up，翻转只发生在 bbox 里）。
  List<List<(int, int)>> _flattenAll(List<List<(int, int, bool)>> contours) {
    final tol = 1.0 /
        ((_kFontSizeField / (ascender - descender)) * _kFlatnessRenderMode);
    final out = <List<(int, int)>>[];
    for (final c in contours) {
      final flat = _flattenContour(c, tol);
      if (flat.length >= 3) out.add(flat);
    }
    return out;
  }

  List<(int, int)> _flattenContour(
    List<(int, int, bool)> pts,
    double tol,
  ) {
    final n = pts.length;
    if (n < 2) return const [];
    // 从第一个在线点开始；全离线点则用"最后一个与第一个的中点"起头。
    var start = 0;
    var found = false;
    for (var i = 0; i < n; i++) {
      if (pts[i].$3) {
        start = i;
        found = true;
        break;
      }
    }
    final seq = <(int, int, bool)>[];
    if (!found) {
      final a = pts[n - 1];
      final b = pts[0];
      seq.add((((a.$1 + b.$1) / 2).round(), ((a.$2 + b.$2) / 2).round(), true));
      seq.addAll(pts);
    } else {
      seq.addAll(pts.sublist(start));
      seq.addAll(pts.sublist(0, start));
    }

    final out = <(int, int)>[];
    var cur = seq.first;
    out.add((cur.$1, cur.$2));
    var i = 1;
    while (i < seq.length) {
      final p = seq[i];
      if (p.$3) {
        out.add((p.$1, p.$2));
        cur = p;
        i++;
        continue;
      }
      final ctrl = <(int, int, bool)>[p];
      var j = i + 1;
      while (j < seq.length && !seq[j].$3) {
        ctrl.add(seq[j]);
        j++;
      }
      final end = j < seq.length ? seq[j] : seq.first;
      var from = cur;
      for (var k = 0; k < ctrl.length; k++) {
        final to = (k == ctrl.length - 1)
            ? end
            : (
                ((ctrl[k].$1 + ctrl[k + 1].$1) / 2).round(),
                ((ctrl[k].$2 + ctrl[k + 1].$2) / 2).round(),
                true,
              );
        _flattenQuad(out, from, ctrl[k], to, tol, 0);
        out.add((to.$1, to.$2));
        from = to;
      }
      cur = end;
      i = j + (j < seq.length ? 1 : 0);
    }

    // 去掉相邻重复点，然后**补上闭合点**。
    //
    // 固件填充分段只画 `winding_len - 1` 条边：`for (j = 0; j < len - 1; j++)`
    // 连 `winding[j] → winding[j+1]`，最后一条边（末点 → 首点）靠"末点就是首点"
    // 来闭合。少这一条边，扫描线填充会漏边、字形缺角。
    final closed = <(int, int)>[];
    for (final pt in out) {
      if (closed.isEmpty || closed.last != pt) closed.add(pt);
    }
    if (closed.length >= 3 && closed.first != closed.last) {
      closed.add(closed.first);
    }
    return closed;
  }

  void _flattenQuad(
    List<(int, int)> out,
    (int, int, bool) p0,
    (int, int, bool) c,
    (int, int, bool) p1,
    double tol,
    int depth,
  ) {
    if (depth > 8) return;
    final dx = p1.$1 - p0.$1;
    final dy = p1.$2 - p0.$2;
    final len = math.sqrt((dx * dx + dy * dy).toDouble());
    if (len < 1e-6) return;
    final dist = ((c.$1 - p0.$1) * dy - (c.$2 - p0.$2) * dx).abs() / len;
    if (dist <= tol) return;
    final m01 =
        (((p0.$1 + c.$1) / 2).round(), ((p0.$2 + c.$2) / 2).round(), true);
    final m12 =
        (((c.$1 + p1.$1) / 2).round(), ((c.$2 + p1.$2) / 2).round(), true);
    final m = (
      ((m01.$1 + m12.$1) / 2).round(),
      ((m01.$2 + m12.$2) / 2).round(),
      true
    );
    _flattenQuad(out, p0, m01, m, tol, depth + 1);
    out.add((m.$1, m.$2));
    _flattenQuad(out, m, m12, p1, tol, depth + 1);
  }

  /// 字形包围盒，**屏幕口径（Y 向下）**：(x0, -yMax, x1, -yMin)。
  ///
  /// 轮廓点保持 y-up，但 bbox 要取负 —— 固件用 `-y0` 算"基线到字顶"的距离
  /// （`bearing_y = -glyph_y0 * scale`），也就是 y0 必须是个负数。
  (int, int, int, int) _bbox(List<List<(int, int)>> contours) {
    var minX = 1 << 30, minY = 1 << 30, maxX = -(1 << 30), maxY = -(1 << 30);
    for (final c in contours) {
      for (final p in c) {
        if (p.$1 < minX) minX = p.$1;
        if (p.$1 > maxX) maxX = p.$1;
        if (p.$2 < minY) minY = p.$2;
        if (p.$2 > maxY) maxY = p.$2;
      }
    }
    if (minX > maxX) return (0, 0, 0, 0);
    return (minX, -maxY, maxX, -minY);
  }
}
