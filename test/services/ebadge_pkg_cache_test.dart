import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/ebadge_pkg_cache.dart';

void main() {
  group('徽章整包缓存容器', () {
    test('编码 → 解码 原样还原', () {
      final pack = EBadgeCachedPack(
        pkgType: 0x86,
        variant: 1,
        members: [
          EBadgeCachedMember(
            baseType: 0x05,
            label: 'file_id=0 · A 段',
            fileName: 'a.avi',
            body: Uint8List.fromList(List.generate(1000, (i) => i & 0xFF)),
            // 预览（视频首帧）随包存：载入后预览区要能立刻回显。
            preview: Uint8List.fromList(List.generate(64, (i) => 0xFF - i)),
          ),
          EBadgeCachedMember(
            baseType: 0x05,
            label: 'file_id=1 · B 段',
            fileName: 'b.avi',
            body: Uint8List.fromList(List.generate(37, (i) => (i * 7) & 0xFF)),
          ),
        ],
      );

      final decoded = EBadgeCachedPack.decode(pack.encode());
      expect(decoded, isNotNull);
      expect(decoded!.pkgType, 0x86);
      expect(decoded.variant, 1);
      expect(decoded.members.length, 2);
      for (var i = 0; i < 2; i++) {
        expect(decoded.members[i].baseType, pack.members[i].baseType);
        expect(decoded.members[i].label, pack.members[i].label);
        expect(decoded.members[i].fileName, pack.members[i].fileName);
        expect(decoded.members[i].body, pack.members[i].body);
        expect(decoded.members[i].preview, pack.members[i].preview);
      }
    });

    test('不是本格式的字节一律返回 null，不抛异常', () {
      expect(EBadgeCachedPack.decode(Uint8List(0)), isNull);
      expect(EBadgeCachedPack.decode(Uint8List.fromList([1, 2, 3])), isNull);
      // 魔数对、长度截断（成员数据不完整）。
      final truncated = EBadgeCachedPack(
        pkgType: 0x81,
        variant: 0,
        members: [
          EBadgeCachedMember(
            baseType: 0x01,
            label: '静态图片',
            fileName: 'x.bin',
            body: Uint8List.fromList(List.generate(64, (i) => i)),
          ),
        ],
      ).encode().sublist(0, 20);
      expect(EBadgeCachedPack.decode(Uint8List.fromList(truncated)), isNull);
    });

    test('包类型写进参数后能按 pkg 过滤', () {
      // 页面用 params['pkg'] == pkgType.toRadixString(16) 过滤缓存池。
      expect(0x86.toRadixString(16), '86');
      expect(0x80.toRadixString(16), '80');
    });
  });
}
