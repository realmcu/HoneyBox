import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/ebadge/ebadge_xfer_spec.dart';
import 'package:honeybox/services/ebadge_protocol.dart';
import 'package:honeybox/services/round_screen.dart';

/// 传文件规格表是「App 认为设备会接受什么」的唯一出处，所以这里逐条对着固件
/// `app/ziyew/resource/asset_rules.c` 的 `asset_slot_base_type()` /
/// `asset_slot_jpeg_dims()` 钉住。
void main() {
  group('目录覆盖', () {
    test('7 种功能包各有一页，包号不重复', () {
      final pkgs = kEBadgeXferSpecs.map((s) => s.pkgType).toList();
      expect(pkgs, [
        EBadgePkgType.stillImage,
        EBadgePkgType.dynVideo,
        EBadgePkgType.starWords,
        EBadgePkgType.textSolid,
        EBadgePkgType.textImage,
        EBadgePkgType.tearBadge,
        EBadgePkgType.petVideo,
      ]);
      expect(pkgs.toSet().length, pkgs.length);
      expect(pkgs.toSet(), {
        EBadgePkgType.starWords,
        EBadgePkgType.stillImage,
        EBadgePkgType.dynVideo,
        EBadgePkgType.textSolid,
        EBadgePkgType.textImage,
        EBadgePkgType.tearBadge,
        EBadgePkgType.petVideo,
      });
    });

    test('按包号能取回同一个规格', () {
      for (final s in kEBadgeXferSpecs) {
        expect(ebadgeXferSpecFor(s.pkgType), same(s));
      }
      expect(ebadgeXferSpecFor(0x7f), isNull);
      expect(ebadgeXferSpecFor(0x87), isNull);
    });

    test('每页至少一种组合，槽位非空', () {
      for (final s in kEBadgeXferSpecs) {
        expect(s.variants, isNotEmpty, reason: s.title);
        for (final v in s.variants) {
          expect(v.slots, isNotEmpty, reason: '${s.title}/${v.label}');
        }
      }
    });
  });

  // 关键回归：0x86 的成员是 AVI，不是 MJPEG。固件 2026-09-18 起把萌宠两段都按
  // 通用 VIDEO 基础类型收（asset_rules.c:105-109 原话 "not the MJPEG wallpaper
  // codec"），而 ebadge_cmd.h 的布局注释还写着 mjpeg。发成 0x08 设备只会回
  // FMT_UNSUPPORTED。
  group('萌宠视频的成员类型', () {
    test('两段都是 VIDEO(0x05)，不是 MJPEG(0x08)', () {
      final slots = kXferSpecPet.defaultVariant.slots;
      expect(slots, hasLength(2));
      for (final s in slots) {
        expect(s.baseType, EBadgeFileType.video);
        expect(s.baseType, isNot(EBadgeFileType.mjpeg));
      }
    });

    test('协议层的 memberType 也跟着改过来了', () {
      expect(EBadgePkgType.memberType(EBadgePkgType.petVideo),
          EBadgeFileType.video);
      expect(EBadgePkgType.slotBaseType(EBadgePkgType.petVideo, 2, 1),
          EBadgeFileType.video);
    });
  });

  group('槽位与固件矩阵一致', () {
    // 规格表里的每一槽，都必须和协议层（镜像 asset_rules.c）算出来的基础类型一致。
    // 两边一旦漂移，页面会按一个类型组头、设备按另一个类型校验。
    test('每个变体的每槽基础类型都对得上 slotBaseType()', () {
      for (final spec in kEBadgeXferSpecs) {
        for (final v in spec.variants) {
          for (var i = 0; i < v.num; i++) {
            expect(
              v.slots[i].baseType,
              EBadgePkgType.slotBaseType(spec.pkgType, v.num, i),
              reason: '${spec.title}/${v.label} slot$i',
            );
          }
        }
      }
    });

    test('0x84 的 NUM 决定第二槽是字体还是背景图', () {
      for (final v in kXferSpecTextImage.variants) {
        expect(v.slots.first.baseType, EBadgeFileType.json);
        expect(v.slots.last.baseType, EBadgeFileType.jpeg, reason: v.label);
      }
      final two = kXferSpecTextImage.variants.firstWhere((v) => v.num == 2);
      expect(two.slots[1].baseType, EBadgeFileType.jpeg);
      final three = kXferSpecTextImage.variants.firstWhere((v) => v.num == 3);
      expect(three.slots[1].baseType, EBadgeFileType.font);
    });

    test('撕拉吧唧全槽 JPEG', () {
      for (final v in kXferSpecTear.variants) {
        for (final s in v.slots) {
          expect(s.baseType, EBadgeFileType.jpeg, reason: v.label);
        }
      }
    });
  });

  group('几何', () {
    // 固件用 JPEG 的 SOF 读出的宽高与 asset_slot_jpeg_dims() 严格比对，
    // 差一个像素就判 PARAM。
    test('普通 JPEG 槽都是 466×466', () {
      for (final spec in kEBadgeXferSpecs) {
        for (final v in spec.variants) {
          for (final s in v.slots) {
            if (s.baseType != EBadgeFileType.jpeg) continue;
            if (spec.pkgType == EBadgePkgType.tearBadge && s.label == '撕裂条') {
              continue;
            }
            expect(s.width, kXferJpegSide, reason: '${spec.title}/${s.label}');
            expect(s.height, kXferJpegSide, reason: '${spec.title}/${s.label}');
          }
        }
      }
    });

    test('撕拉吧唧的撕裂条是 164×466 长条', () {
      final v = kXferSpecTear.variants.firstWhere((v) => v.num >= 3);
      final strip = v.slots[2];
      expect(strip.label, '撕裂条');
      expect(strip.width, 164);
      expect(strip.height, 466);
      // 非方条不能走圆屏遮罩，否则两端会被切掉。
      expect(strip.width == strip.height, isFalse);
    });
  });

  group('数据面与容量', () {
    // V1.7 通道分工：只有 0x82/0x86 走 Wi-Fi，其余素材包（含星语、静态壁纸、
    // 应援、撕拉）走蓝牙。固件目前只强制了 0x85 一条，这里按文档定。
    test('数据面按功能包固定：只有两个视频包走 Wi-Fi', () {
      for (final s in kEBadgeXferSpecs) {
        final wifi = s.pkgType == EBadgePkgType.dynVideo ||
            s.pkgType == EBadgePkgType.petVideo;
        expect(
          s.transport,
          wifi ? XferTransport.wifi : XferTransport.ble,
          reason: s.title,
        );
      }
    });

    test('每个包都写明了为什么走这条径', () {
      for (final s in kEBadgeXferSpecs) {
        expect(s.transportReason, isNotEmpty, reason: s.title);
      }
    });

    test('萌宠整批上限 6 MiB，单段 5 MiB', () {
      expect(kXferSpecPet.batchMaxBytes, 6 * 1024 * 1024);
      for (final s in kXferSpecPet.defaultVariant.slots) {
        expect(s.maxBytes, 5 * 1024 * 1024);
      }
    });

    test('应援 JSON ≤1024 B、随行字体 ≤128 KiB；星语字体 ≤512 KiB', () {
      final cheer = kXferSpecTextSolid.defaultVariant.slots;
      expect(cheer.first.maxBytes, kXferCheerJsonMaxBytes);
      final cheerFont =
          kXferSpecTextSolid.variants.firstWhere((v) => v.num == 2).slots[1];
      expect(cheerFont.maxBytes, kXferCheerFontMaxBytes);

      final starFont =
          kXferSpecStar.variants.firstWhere((v) => v.num == 2).slots[1];
      expect(starFont.maxBytes, kXferStarFontMaxBytes);
      expect(starFont.baseType, EBadgeFileType.font);
    });

    test('每个槽位都有一条上限', () {
      for (final spec in kEBadgeXferSpecs) {
        for (final v in spec.variants) {
          for (final s in v.slots) {
            expect(s.maxBytes, greaterThan(0),
                reason: '${spec.title}/${s.label}');
          }
        }
      }
    });
  });

  // 视频走的是另一条产出口径（MJPEG，帧是 YUV420 JPEG），边长跟设备的 video
  // 口径走 —— 368 / 480，不是静图的 466。
  group('视频口径', () {
    test('边长是 368/480，和静图 466 分开', () {
      expect(kRoundVideoSizes, [368, 480]);
      expect(kRoundVideoSizes, isNot(contains(kXferJpegSide)));
      for (final s in kRoundVideoSizes) {
        expect(s % 2, 0, reason: '4:2:0 要求偶数边长');
      }
    });

    test('两个视频包的槽都是 VIDEO，且不带 JPEG 几何', () {
      for (final spec in [kXferSpecVideo, kXferSpecPet]) {
        for (final v in spec.variants) {
          for (final s in v.slots) {
            expect(s.prep, XferSlotPrep.video, reason: spec.title);
            expect(s.baseType, EBadgeFileType.video, reason: spec.title);
            expect(s.width, isNull, reason: '视频尺寸由页面上的 368/480 决定');
            expect(s.height, isNull);
          }
        }
      }
    });

    test('质量默认值在 libjpeg 的 1..100 里', () {
      expect(kRoundVideoQuality, inInclusiveRange(1, 100));
    });
  });

  group('字节数显示', () {
    test('B / KiB / MiB 三档', () {
      expect(ebadgeBytesText(512), '512B');
      expect(ebadgeBytesText(2048), '2.0KiB');
      expect(ebadgeBytesText(6 * 1024 * 1024), '6.00MiB');
    });
  });
}
