import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/shared/update_flow.dart';

/// 延迟文字要**永不变长**：毫秒级最长 5 个字符（`999ms`），秒级最长 ~4 个
/// （`1.2s` / `12s`）。这是状态行不溢出的前提 —— 网络差时延迟可以上千毫秒，
/// 原样打印 `12345ms` 就会把右侧顶出去。
void main() {
  group('延迟格式', () {
    test('毫秒级保持 ms', () {
      expect(formatLatency(0), '0ms');
      expect(formatLatency(87), '87ms');
      expect(formatLatency(999), '999ms');
    });

    test('1 秒以上换单位并保留一位小数', () {
      expect(formatLatency(1000), '1.0s');
      expect(formatLatency(1234), '1.2s');
      expect(formatLatency(9999), '10.0s');
    });

    test('十秒以上去掉小数', () {
      expect(formatLatency(10000), '10s');
      expect(formatLatency(12345), '12s');
      expect(formatLatency(60000), '60s');
    });

    test('任何取值都不超过 6 个字符（状态行不会因此被撑开）', () {
      for (final ms in [0, 1, 999, 1000, 1999, 9999, 10000, 99999, 3600000]) {
        expect(formatLatency(ms).length, lessThanOrEqualTo(6), reason: '$ms');
      }
    });
  });
}
