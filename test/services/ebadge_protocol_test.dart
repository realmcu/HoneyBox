import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/ebadge_protocol.dart';

/// 协议层线字节断言。
///
/// 基准是设备端 `app/ziyew/proto/ebadge_cmd.h`（V1.6 + 本地修订），**不是** 旧的
/// V1.3 文档 —— 这里每一条都在钉「升级固件后会变的那几个字节」。
void main() {
  Uint8List digestOf(String s) => eBadgeMd5(utf8.encode(s));

  group('帧编码', () {
    test('无参数命令 = 5 字节头，params_len=0', () {
      expect(EBadgeRequest.getBattery(),
          Uint8List.fromList([0x01, 0x17, 0x80, 0x00, 0x00]));
      expect(EBadgeRequest.getStorage(),
          Uint8List.fromList([0x01, 0x19, 0x80, 0x00, 0x00]));
      expect(EBadgeRequest.getApInfo(),
          Uint8List.fromList([0x01, 0x12, 0x80, 0x00, 0x00]));
    });

    test('params_len 是小端 uint16,TLV length 也是', () {
      final frame = EBadgeCodec.encode(
        EBadgeCmd.h2dSendMsg,
        [
          EBadgeTlv(EBadgeTlvSendMsg.text, Uint8List.fromList([1, 2, 3]))
        ],
      );
      // ver cmd 0x80 | len_lo len_hi | type len_lo len_hi value
      expect(frame.sublist(0, 5), [0x01, 0x03, 0x80, 0x06, 0x00]);
      expect(frame.sublist(5), [0x03, 0x03, 0x00, 1, 2, 3]);
    });

    test('参数区超过 512B 直接抛（设备上限）', () {
      final big = Uint8List(kEBadgeParamsMax);
      expect(
        () => EBadgeCodec.encode(
          EBadgeCmd.h2dSendMsg,
          [EBadgeTlv(0x03, big)],
        ),
        throwsArgumentError,
      );
    });

    test('解码拒绝超过 512B 的 params_len', () {
      final buf =
          Uint8List.fromList([0x01, 0x10, 0x80, 0x01, 0x02]); // 0x0201 = 513
      final r = EBadgeCodec.decode(buf);
      expect(r.isOk, isFalse);
      expect(r.error, EBadgeParseError.paramsTooLong);
    });
  });

  group('0x10 TRANSFER_OFFER（V1.6 布局）', () {
    final digest = digestOf('last-file');

    test('TLV 顺序与宽度：NAME16 / TYPE(pkg) / NUM / SIZE / IS_VIP', () {
      final frame = EBadgeRequest.transferOffer(
        digest: digest,
        pkgType: EBadgePkgType.stillImage,
        num: 1,
        size: 1024,
      );
      final decoded = EBadgeCodec.decode(frame).frame!;
      expect(decoded.tlvs.map((t) => t.type).toList(),
          [0x01, 0x02, 0x03, 0x04, 0x05]);
      expect(decoded.value(EBadgeTlvOffer.name)!.length, EBadgeLimits.digest);
      expect(decoded.value(EBadgeTlvOffer.type), [0x81]);
      expect(decoded.value(EBadgeTlvOffer.num), [1]);
      expect(decoded.value(EBadgeTlvOffer.size), [0x00, 0x04, 0x00, 0x00]);
      expect(decoded.value(EBadgeTlvOffer.isVip), [0]);
      // 关键：V1.6 起 Offer 里**没有** CRC32，0x04 是 SIZE。
      expect(decoded.value(0x06), isNull);
    });

    test('TYPE 必须是功能包 0x80–0x86，填基础类型会被拦下', () {
      expect(
        () => EBadgeRequest.transferOffer(
          digest: digest,
          pkgType: EBadgeFileType.jpeg, // 0x01
          num: 1,
          size: 10,
        ),
        throwsArgumentError,
      );
    });

    test('NAME 不是 16B 摘要就抛（固件对长度强校验）', () {
      expect(
        () => EBadgeRequest.transferOffer(
          digest: Uint8List.fromList([1, 2, 3]),
          pkgType: EBadgePkgType.stillImage,
          num: 1,
          size: 10,
        ),
        throwsArgumentError,
      );
    });

    test('校验器把 TYPE=0x01 的 Offer 标成违规', () {
      final frame = EBadgeCodec.encode(EBadgeCmd.h2dTransferOffer, [
        EBadgeTlv(EBadgeTlvOffer.name, digest),
        EBadgeTlv.u8(EBadgeTlvOffer.type, EBadgeFileType.jpeg),
        EBadgeTlv.u8(EBadgeTlvOffer.num, 1),
        EBadgeTlv.u32(EBadgeTlvOffer.size, 10),
      ]);
      final f = EBadgeCodec.decode(frame).frame!;
      expect(eBadgeValidate(f), isNotEmpty);
    });
  });

  group('0xE0 OTA_OFFER（V1.4 布局，与文件 Offer 不同）', () {
    test('0x03=SIZE、0x04=CRC32，type 恒为 BIN', () {
      final frame = EBadgeRequest.otaOffer(
        digest: digestOf('fw'),
        size: 0x1234,
        crc32: 0xAABBCCDD,
      );
      final f = EBadgeCodec.decode(frame).frame!;
      expect(f.cmd, EBadgeCmd.h2dOtaOffer);
      expect(f.value(EBadgeTlvOtaOffer.type), [EBadgeFileType.bin]);
      expect(f.value(EBadgeTlvOtaOffer.size), [0x34, 0x12, 0x00, 0x00]);
      expect(f.value(EBadgeTlvOtaOffer.crc32), [0xDD, 0xCC, 0xBB, 0xAA]);
    });
  });

  group('数据面帧', () {
    test('EBXF 头 14B：magic / file_id / 基础类型 / size / crc32', () {
      final h = EBadgeXferHeader.build(
        fileId: 1,
        fileType: EBadgeFileType.jpeg,
        size: 0x00019000,
        crc32: 0x12345678,
      );
      expect(h.length, 14);
      expect(h.sublist(0, 4), [0x45, 0x42, 0x58, 0x46]); // EBXF
      expect(h[4], 1);
      expect(h[5], 0x01);
      expect(h.sublist(6, 10), [0x00, 0x90, 0x01, 0x00]);
      expect(h.sublist(10, 14), [0x78, 0x56, 0x34, 0x12]);
      // 旧 40B 头的 byte4 是 version(0x01)：按新格式解析会被读成 file_id=1，
      // 而批内首帧必须是 0 —— 这就是两边硬切的不兼容点。
      final legacy = Uint8List(40);
      legacy.setRange(0, 4, EBadgeXferHeader.magic);
      legacy[4] = kEBadgeVersion;
      expect(EBadgeXferHeader.parse(legacy)!.fileId, 1);
    });

    test('EBXS 流头第 5 字节是版本号，用来和 EBXF 区分', () {
      final s = EBadgeStreamHeader.build(size: 100, crc32: 0);
      expect(s.length, 14);
      expect(s[4], kEBadgeVersion);
      expect(s[5], EBadgeFileType.jpegStream);
    });

    test('EBXR 极性：0x00 才是成功', () {
      final ok = EBadgeXferAck.parse(
          Uint8List.fromList([0x45, 0x42, 0x58, 0x52, 0x00, 0x00, 0, 0]));
      expect(ok!.succeed, isTrue);
      final bad = EBadgeXferAck.parse(
          Uint8List.fromList([0x45, 0x42, 0x58, 0x52, 0x01, 0x09, 0, 0]));
      expect(bad!.succeed, isFalse);
      expect(bad.reason, EBadgeXferError.verify);
    });
  });

  group('0x15 XFER_DONE（FILE_NUM 取代 file_id）', () {
    test('0x01 是 u8 的 FILE_NUM：长度 1 也要能解出来', () {
      final frame = EBadgeCodec.encode(EBadgeCmd.d2hTransferDone, [
        EBadgeTlv.u8(EBadgeTlvDone.fileNum, 2),
        EBadgeTlv.u32(EBadgeTlvDone.size, 2048),
        EBadgeTlv(EBadgeTlvDone.name, digestOf('x')),
      ]);
      final f = EBadgeCodec.decode(frame).frame!;
      final done = EBadgeXferDone.parse(f)!;
      expect(done.fileNum, 2);
      expect(done.size, 2048);
      expect(done.digest!.length, 16);
      expect(done.nameHex.length, 32);
    });

    test('NAME 缺失是合法的（设备没收到合法摘时就省略）', () {
      final frame = EBadgeCodec.encode(EBadgeCmd.d2hTransferDone, [
        EBadgeTlv.u8(EBadgeTlvDone.fileNum, 1),
        EBadgeTlv.u32(EBadgeTlvDone.size, 100),
      ]);
      final f = EBadgeCodec.decode(frame).frame!;
      expect(EBadgeXferDone.parse(f)!.digest, isNull);
    });
  });

  group('绑定组', () {
    test('出厂 token = 16B 原始 MD5，且稳定', () {
      final a = eBadgeDefaultBindToken();
      final b = eBadgeDefaultBindToken();
      expect(a.length, EBadgeLimits.token);
      expect(a, b);
      expect(eBadgeHexDigest(a).length, 32);
    });

    test('F0/F2/F4 的 token TLV 定长 16B', () {
      final token = digestOf('device-token');
      for (final frame in [
        EBadgeRequest.bindOffer(token),
        EBadgeRequest.tokenEcho(token),
        EBadgeRequest.login(token),
      ]) {
        final f = EBadgeCodec.decode(frame).frame!;
        expect(f.value(0x01)!.length, EBadgeLimits.token);
      }
      expect(() => EBadgeRequest.login(Uint8List(8)), throwsArgumentError);
    });

    test('F1 同意时带新 token；拒绝时给理由', () {
      final accept = EBadgeCodec.encode(EBadgeCmd.d2hBindConfirm, [
        EBadgeTlv.u8(EBadgeTlvBind.confirmDecision, EBadgeDecision.accept),
        EBadgeTlv(EBadgeTlvBind.confirmToken, digestOf('new')),
      ]);
      final a = EBadgeBindConfirm.parse(EBadgeCodec.decode(accept).frame!)!;
      expect(a.accepted, isTrue);
      expect(a.token!.length, 16);

      final reject = EBadgeCodec.encode(EBadgeCmd.d2hBindConfirm, [
        EBadgeTlv.u8(EBadgeTlvBind.confirmDecision, EBadgeDecision.reject),
        EBadgeTlv.u8(EBadgeTlvBind.confirmReason, 2),
      ]);
      final r = EBadgeBindConfirm.parse(EBadgeCodec.decode(reject).frame!)!;
      expect(r.accepted, isFalse);
      expect(r.describe(), contains('已绑定'));
    });

    test('F3 极性：0x00 = 成功', () {
      final ok = EBadgeCodec.encode(EBadgeCmd.d2hBindResult,
          [EBadgeTlv.u8(EBadgeTlvBind.resultStatus, 0x00)]);
      expect(
          EBadgeBindResultFrame.parse(EBadgeCodec.decode(ok).frame!)!.succeed,
          isTrue);
      final bad = EBadgeCodec.encode(EBadgeCmd.d2hBindResult,
          [EBadgeTlv.u8(EBadgeTlvBind.resultStatus, 0x01)]);
      expect(
          EBadgeBindResultFrame.parse(EBadgeCodec.decode(bad).frame!)!.succeed,
          isFalse);
    });
  });

  group('0x08 同屏请求', () {
    test('不发 NAME 时只有 TYPE + FPS 两条 TLV', () {
      final f =
          EBadgeCodec.decode(EBadgeRequest.jpgStreamOffer(fps: 24)).frame!;
      expect(f.tlvs.map((t) => t.type).toList(), [0x02, 0x03]);
      expect(f.value(EBadgeTlvStreamOffer.type), [EBadgeFileType.jpegStream]);
      expect(f.value(EBadgeTlvStreamOffer.fps), [24]);
    });

    test('decision=2 在 0x09 里是"协商"，effectiveFps 听设备的', () {
      final frame = EBadgeCodec.encode(EBadgeCmd.d2hJpgStreamDecision, [
        EBadgeTlv.u8(
            EBadgeTlvStreamDecision.decision, EBadgeDecision.negotiate),
        EBadgeTlv.u8(EBadgeTlvStreamDecision.fps, 15),
      ]);
      final d = EBadgeStreamDecision.parse(EBadgeCodec.decode(frame).frame!)!;
      expect(d.negotiated, isTrue);
      expect(d.effectiveFps(40), 15);
    });
  });

  group('0x04 RESULT', () {
    test('V1.3 起 0x00 成功 / 0x01 失败 / 0x02 未就绪 / 0x03 忙', () {
      for (final (code, ok) in [
        (0x00, true),
        (0x01, false),
        (0x02, false),
        (0x03, false)
      ]) {
        final frame = EBadgeCodec.encode(EBadgeCmd.d2hResult, [
          EBadgeTlv.u8(EBadgeTlvResult.resultCmd, EBadgeCmd.h2dLogin),
          EBadgeTlv.u8(EBadgeTlvResult.resultCode, code),
        ]);
        final e = EBadgeResult.parse(EBadgeCodec.decode(frame).frame!)!;
        expect(e.succeed, ok, reason: 'code=$code');
        expect(e.cmd, EBadgeCmd.h2dLogin);
      }
    });
  });

  group('0x1A STORAGE_INFO', () {
    test('0x03–0x05 缺失也能解（设备已把它们改成可选）', () {
      final frame = EBadgeCodec.encode(EBadgeCmd.d2hStorageInfo, [
        EBadgeTlv(EBadgeTlvStorage.total, EBadgeCodec.u64le(8 * 1024 * 1024)),
        EBadgeTlv(EBadgeTlvStorage.free, EBadgeCodec.u64le(1024 * 1024)),
      ]);
      final s = EBadgeStorageInfo.parse(EBadgeCodec.decode(frame).frame!)!;
      expect(s.total, 8 * 1024 * 1024);
      expect(s.fsMargin, EBadgeLimits.fsMargin);
      // 1 MiB 可用：100 KiB 装得下，2 MiB 装不下（都要额外留 FS_MARGIN）。
      expect(s.canFit(100 * 1024), isTrue);
      expect(s.canFit(2 * 1024 * 1024), isFalse);
    });
  });

  group('错误码', () {
    test('0x0C / 0x0D / 0x0E 有名字与建议', () {
      expect(
          EBadgeXferError.name(EBadgeXferError.alreadyExist), 'ALREADY_EXIST');
      expect(EBadgeXferError.name(EBadgeXferError.fontGlyphMissing),
          'FONT_GLYPH_MISSING');
      expect(EBadgeXferError.hint(EBadgeXferError.lowBattery), contains('30%'));
    });
  });
}
