import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/i18n/app_strings.dart';
import 'package:honeybox/pages/device/device_features.dart';
import 'package:honeybox/services/device_type_store.dart';

/// 只测「哪类设备列哪些卡片」这个纯函数与它的目录常量。
/// `DeviceTypeBindingStore` 的读写走 `getApplicationSupportDirectory`(平台通道),
/// 不在这里测;它的纯解码逻辑在 device_type_store_test.dart 里。
void main() {
  group('两类设备的功能目录', () {
    // 需求本身:Demo 用当前页面上除「协议调试」之外的那几张卡。
    test('Demo 列出业务功能卡,但不含协议调试', () {
      final routes =
          deviceFeaturesFor(DeviceType.demo).map((f) => f.route).toList();
      expect(routes, [
        '/image',
        '/danmaku',
        '/video',
        '/slideshow',
        '/stream',
        '/ota',
      ]);
      expect(routes, isNot(contains('/ebadge-debug')));
    });

    // 需求本身:Xpy 的卡片按设备端命令族划分,其中「传文件」再按固件的 7 种功能包
    // (0x80–0x86)各开一页 —— 因为设备的收包校验是逐槽比对的,一种包一页才不会
    // 选错组合。
    test('Xpy 列出 5 个命令族页 + 7 个传文件页', () {
      final routes =
          deviceFeaturesFor(DeviceType.xpy).map((f) => f.route).toList();
      expect(routes, [
        '/ebadge-bind',
        '/ebadge-xfer-still',
        '/ebadge-xfer-video',
        '/ebadge-xfer-star',
        '/ebadge-xfer-text-solid',
        '/ebadge-xfer-text-image',
        '/ebadge-xfer-tear',
        '/ebadge-xfer-pet',
        '/ebadge-stream',
        '/ebadge-ota',
        '/ebadge-info',
        '/ebadge-raw',
      ]);
      // 总览页不再是卡片(只有路由),不该出现在目录里。
      expect(routes, isNot(contains('/ebadge-debug')));
      // 旧的「一页通用传文件」入口必须消失,否则两条路都能发同一种包。
      expect(routes, isNot(contains('/ebadge-xfer')));
    });

    // 两张清单加起来必须正好是全部目录 —— 有卡片谁都不给就等于从界面上消失了,
    // 而这种「少了张卡」没人会当成 bug 报上来。
    test('每一张卡片都至少属于一类设备', () {
      final reachable = DeviceType.values
          .expand((t) => deviceFeaturesFor(t))
          .map((f) => f.route)
          .toSet();
      expect(reachable, kDeviceFeatures.map((f) => f.route).toSet());
    });

    // Xpy 的六张卡与 Demo 的业务卡必须真的分成两组 —— 混着给就是"点进去设备
    // 不认这条命令"的那类 bug。
    test('所有协议功能页只对 Xpy 可见', () {
      final miRoutes = deviceFeaturesFor(DeviceType.xpy).map((f) => f.route);
      for (final r in miRoutes) {
        expect(r.startsWith('/ebadge-'), isTrue, reason: r);
        final f = kDeviceFeatures.firstWhere((e) => e.route == r);
        expect(f.showsFor(DeviceType.demo), isFalse, reason: r);
      }
      for (final r in deviceFeaturesFor(DeviceType.demo).map((f) => f.route)) {
        expect(r.startsWith('/ebadge-'), isFalse, reason: r);
      }
    });
  });

  group('目录自身的约束', () {
    // 路由重复的话,同一张卡会在网格里出现两次,点哪个都跳同一页 —— 看着像渲染
    // 出了 bug。
    test('路由不重复', () {
      final routes = kDeviceFeatures.map((f) => f.route).toList();
      expect(routes.toSet().length, routes.length);
    });

    test('每张卡都有标题和图标', () {
      // 标题来自 AppStrings(中英各一份),这里只保证每个 id 都翻得出非空文案。
      for (final f in kDeviceFeatures) {
        expect(const ZhStrings().featureTitle(f.id), isNotEmpty,
            reason: f.route);
        expect(const EnStrings().featureTitle(f.id), isNotEmpty,
            reason: f.route);
        expect(f.types, isNotEmpty, reason: f.route);
      }
    });

    // 顺序是界面上的展示顺序(两列网格按行填),所以 Demo 那几张的相对顺序要与
    // 改造之前一致 —— 用户的手指记着位置。
    test('列出时保持目录顺序', () {
      final all = deviceFeaturesFor(DeviceType.demo).map((f) => f.route);
      final expected = kDeviceFeatures
          .where((f) => f.showsFor(DeviceType.demo))
          .map((f) => f.route);
      expect(all.toList(), expected.toList());
    });
  });

  group('设备类型', () {
    // 需求本身:默认 Demo。
    test('认不出的名字退回 Demo', () {
      expect(DeviceType.byName(null), DeviceType.demo);
      expect(DeviceType.byName(''), DeviceType.demo);
      expect(DeviceType.byName('xpy'), DeviceType.xpy);
      // 脱敏前存下的 `mi` 仍认作 xpy —— 否则升级一次 App，已绑定的设备会
      // 悄悄退回 Demo。
      expect(DeviceType.byName('mi'), DeviceType.xpy, reason: 'legacy 名称');
      expect(DeviceType.byName('Xpy'), DeviceType.demo,
          reason: '认的是 name,不是 label');
    });

    test('两类都在,标签就是界面上显示的那两个字', () {
      expect(DeviceType.values.map((t) => t.name), ['demo', 'xpy']);
      expect(DeviceType.demo.label, 'Demo');
      expect(DeviceType.xpy.label, 'Xpy');
    });
  });
}
