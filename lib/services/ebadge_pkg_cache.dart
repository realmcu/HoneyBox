// ebadge_pkg_cache.dart
//
// xpy 功能包的**缓存容器**：一次发送（0x80–0x86）的 1–2 个成员打成一个字节块，
// 存进 `FileCache`（`CacheKind.xpyPack`）。下次进来直接载入、直接发，跳过
// 解码 / 裁切 / 转码那一步 —— 视频转码动辄几十秒，重复转最伤。
//
// 为什么不按"一个成员一个缓存文件"存：一次发送的成员是**成套**的（萌宠 A/B、
// 多图轮播的几张图），拆开存就得再记一套分组关系，载入时还要校验一致性。
// 整包存一个文件，「载入 = 恢复这次发送的全部内容」语义最简单。
//
// 容器的格式（小端，自描述，不带图片预览）：
//
//   'XBPK' | ver u8 | pkgType u8 | variant u8 | count u8
//   每个成员: baseType u8
//             nameLen u8  + name  (utf8)
//             labelLen u8 + label (utf8)
//             bodyLen u32 + body
//
// 只存**要发出去的字节**和标识；预览、源文件路径这些是 App 内部状态，重新打开
// 页面时按槽位重建即可（图片槽的 body 本身就是 JPEG，可以直接预览）。

import 'dart:convert';
import 'dart:typed_data';

/// 缓存里的一个成员。
class EBadgeCachedMember {
  const EBadgeCachedMember({
    required this.baseType,
    required this.label,
    required this.fileName,
    required this.body,
    this.preview,
  });

  /// 数据面 14B EBXF 头里的基础类型（JPEG/VIDEO/FONT/JSON…）。
  final int baseType;

  /// 槽位说明（`file_id=0 · A 段` 之类），用于恢复界面文案。
  final String label;

  /// 发给设备时用的文件名。
  final String fileName;

  final Uint8List body;

  /// 预览用的 JPEG（图片是成品本身，视频是编码侧给的首帧）。
  ///
  /// 只用于「缓存选择器缩略图」和「载入后回显到预览区」——视频的 AVI 在 Dart
  /// 侧解不了，没有它的话载入缓存后预览区只能是空白。不参与发送。
  final Uint8List? preview;
}

/// 一次发送的完整内容。
class EBadgeCachedPack {
  const EBadgeCachedPack({
    required this.pkgType,
    required this.variant,
    required this.members,
  });

  final int pkgType;
  final int variant;
  final List<EBadgeCachedMember> members;

  static const int _magic0 = 0x58; // X
  static const int _magic1 = 0x42; // B
  static const int _magic2 = 0x50; // P
  static const int _magic3 = 0x4B; // K
  /// v1：只有 body；v2 起每个成员多一段可选的预览 JPEG（长度 0 = 没有）。
  static const int _version = 2;

  Uint8List encode() {
    var size = 8; // magic4 + ver + pkgType + variant + count
    final names = <Uint8List>[];
    final labels = <Uint8List>[];
    for (final m in members) {
      names.add(_clip(utf8.encode(m.fileName)));
      labels.add(_clip(utf8.encode(m.label)));
      size += 1 + 1 + names.last.length + 1 + labels.last.length + 4;
      size += m.body.length;
      size += 4 + (m.preview?.length ?? 0);
    }
    final out = ByteData(size);
    final bytes = Uint8List.view(out.buffer);
    var p = 0;
    void u8(int v) => out.setUint8(p++, v);
    void u32(int v) {
      out.setUint32(p, v, Endian.little);
      p += 4;
    }

    u8(_magic0);
    u8(_magic1);
    u8(_magic2);
    u8(_magic3);
    u8(_version);
    u8(pkgType);
    u8(variant);
    u8(members.length);
    for (var i = 0; i < members.length; i++) {
      final m = members[i];
      u8(m.baseType);
      u8(names[i].length);
      bytes.setRange(p, p + names[i].length, names[i]);
      p += names[i].length;
      u8(labels[i].length);
      bytes.setRange(p, p + labels[i].length, labels[i]);
      p += labels[i].length;
      u32(m.body.length);
      bytes.setRange(p, p + m.body.length, m.body);
      p += m.body.length;
      final preview = m.preview ?? Uint8List(0);
      u32(preview.length);
      bytes.setRange(p, p + preview.length, preview);
      p += preview.length;
    }
    return Uint8List.fromList(bytes);
  }

  /// 解析；不是本容器的格式（或版本不符）时返回 null。
  static EBadgeCachedPack? decode(Uint8List data) {
    if (data.length < 8) return null;
    if (data[0] != _magic0 ||
        data[1] != _magic1 ||
        data[2] != _magic2 ||
        data[3] != _magic3) {
      return null;
    }
    final version = data[4];
    if (version != 1 && version != _version) return null;
    final bd = ByteData.view(data.buffer, data.offsetInBytes, data.length);
    final pkgType = data[5];
    final variant = data[6];
    final count = data[7];
    final members = <EBadgeCachedMember>[];
    var p = 8;
    try {
      for (var i = 0; i < count; i++) {
        final baseType = data[p++];
        final nameLen = data[p++];
        final name = utf8.decode(data.sublist(p, p + nameLen));
        p += nameLen;
        final labelLen = data[p++];
        final label = utf8.decode(data.sublist(p, p + labelLen));
        p += labelLen;
        final bodyLen = bd.getUint32(p, Endian.little);
        p += 4;
        final body = Uint8List.sublistView(data, p, p + bodyLen);
        p += bodyLen;
        Uint8List? preview;
        if (version >= 2) {
          final previewLen = bd.getUint32(p, Endian.little);
          p += 4;
          if (previewLen > 0) {
            preview = Uint8List.fromList(
              Uint8List.sublistView(data, p, p + previewLen),
            );
            p += previewLen;
          }
        }
        members.add(EBadgeCachedMember(
          baseType: baseType,
          label: label,
          fileName: name,
          body: Uint8List.fromList(body),
          preview: preview,
        ));
      }
    } catch (_) {
      return null;
    }
    if (members.isEmpty) return null;
    return EBadgeCachedPack(
      pkgType: pkgType,
      variant: variant,
      members: members,
    );
  }

  /// 文件名 / 槽位说明按 u8 存长度，超长就截断（实际不会接近 255）。
  static Uint8List _clip(List<int> raw) => raw.length <= 255
      ? Uint8List.fromList(raw)
      : Uint8List.fromList(raw.sublist(0, 255));
}
