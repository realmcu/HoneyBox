import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/ebadge_xfer_config.dart';
import 'package:honeybox/services/round_screen.dart';

/// 只测模型：默认值、逐字段兜底、序列化。
/// `EBadgeXferConfigStore` 的读写走平台通道，不在这里测。
void main() {
  group('默认值', () {
    test('没记过就是默认档：组合 0、质量取视频默认', () {
      const cfg = EBadgeXferConfig();
      expect(cfg.variant, 0);
      expect(cfg.videoQuality, kRoundVideoQuality);
      expect(cfg.imageQuality, kStillImageQuality);
      // 视频默认带圆外纯黑：圆屏设备上四角带内容很显眼。
      expect(cfg.videoRoundMask, isTrue);
    });
  });

  group('序列化', () {
    test('存读一轮不丢', () {
      const cfg = EBadgeXferConfig(
        variant: 2,
        videoQuality: 65,
        imageQuality: 80,
        videoRoundMask: false,
      );
      final back = EBadgeXferConfig.fromJson(cfg.toJson());
      expect(back.variant, 2);
      expect(back.videoQuality, 65);
      expect(back.imageQuality, 80);
      expect(back.videoRoundMask, isFalse);
    });

    // 逐字段兜底：某一项类型不对只丢那一项。整份作废的话，用户上次选的组合和
    // 数据面会一起没了，而那正是记它的理由。
    test('类型不对的字段只丢自己，其余照旧', () {
      final back = EBadgeXferConfig.fromJson(const {
        'variant': 'two',
        'videoQuality': 90,
      });
      expect(back.variant, 0);
      expect(back.videoQuality, 90);
    });

    test('缺字段时用默认，不抛', () {
      final back = EBadgeXferConfig.fromJson(const {});
      expect(back.variant, 0);
      expect(back.videoQuality, kRoundVideoQuality);
      // 旧配置没有这个键 —— 按默认（开）处理，而不是关。
      expect(back.videoRoundMask, isTrue);
    });

    // 质量会直接喂给 libjpeg，0 或 1000 都是无效值 —— 夹到区间，而不是把整份
    // 配置退回默认（那会把另外两项也带走）。
    test('越界的质量夹到 1..100', () {
      expect(
        EBadgeXferConfig.fromJson(const {'videoQuality': 0}).videoQuality,
        1,
      );
      expect(
        EBadgeXferConfig.fromJson(const {'imageQuality': 300}).imageQuality,
        100,
      );
      expect(
        EBadgeXferConfig.fromJson(const {'videoQuality': 999}).videoQuality,
        100,
      );
    });

    // 负的组合下标没有任何意义（组合是从 0 开始的下标）。
    test('负的组合下标退回 0', () {
      expect(EBadgeXferConfig.fromJson(const {'variant': -3}).variant, 0);
    });

    test('小数被截成整数', () {
      expect(
        EBadgeXferConfig.fromJson(const {'videoQuality': 72.9}).videoQuality,
        72,
      );
    });
  });

  group('copyWith', () {
    test('只改指定的那一项', () {
      const base = EBadgeXferConfig(variant: 1, videoQuality: 70);
      final a = base.copyWith(videoQuality: 55);
      expect(a.videoQuality, 55);
      expect(a.variant, 1);
    });
  });
}
