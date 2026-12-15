import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/scan_filter_store.dart';

/// 只测纯逻辑：存盘 / 读盘走 `getApplicationSupportDirectory`（平台通道），
/// 在单测里跑不起来；出错的兜底行为靠 [ScanFilterState.fromJson] 的逐字段校验。
void main() {
  group('ScanFilterState 编解码', () {
    test('往返一致', () {
      const s = ScanFilterState(
        query: 'eBadge',
        onlyConnectable: true,
        onlyNamed: false,
        sortBySignal: true,
      );
      final back = ScanFilterState.fromJson(s.toJson());
      expect(back, s);
    });

    test('空条件判定：全默认才算空', () {
      expect(const ScanFilterState().isDefault, isTrue);
      expect(const ScanFilterState(query: 'x').isDefault, isFalse);
      expect(const ScanFilterState(onlyConnectable: true).isDefault, isFalse);
      expect(const ScanFilterState(onlyNamed: true).isDefault, isFalse);
      expect(const ScanFilterState(sortBySignal: true).isDefault, isFalse);
    });

    test('单字段坏了只回退那一个，不整份作废', () {
      final s = ScanFilterState.fromJson({
        'query': 42, // 类型不对
        'onlyConnectable': true,
        'onlyNamed': 'yes', // 类型不对
        'sortBySignal': true,
      });
      expect(s.query, '');
      expect(s.onlyConnectable, isTrue);
      expect(s.onlyNamed, isFalse);
      expect(s.sortBySignal, isTrue);
    });
  });
}
