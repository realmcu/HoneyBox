import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/ebadge/ebadge_json_builder.dart';

/// 快捷生成的 JSON 必须能过设备侧的**严格**解析器，所以这里逐条钉住
/// `cheer_schema.c` / `res_star_json.c` 的硬性要求，而不是只比字符串。
void main() {
  group('应援 JSON（0x83/0x84）', () {
    Map<String, dynamic> build({
      String text = '生日快乐',
      int fontSize = 48,
      int textColor = 0xFFFFFFFF,
      int bgColor = 0xFF000000,
      String bgFx = 'none',
      String textFx = 'scroll',
    }) =>
        jsonDecode(buildCheerJson(
          text: text,
          fontSize: fontSize,
          textColor: textColor,
          bgColor: bgColor,
          bgFx: bgFx,
          textFx: textFx,
        )) as Map<String, dynamic>;

    // 设备侧必填 text + fontSize，缺一个就 MALFORMED。
    test('包含必填字段 text / fontSize', () {
      final m = build();
      expect(m['text'], '生日快乐');
      expect(m['fontSize'], 48);
    });

    // color_parse 只认 "#RRGGBB" 且**大写**，长度必须恰好 7。
    test('颜色是 #RRGGBB 大写', () {
      final m = build(textColor: 0xFFFF8800, bgColor: 0xFF0a0b0c);
      expect(m['textColor'], '#FF8800');
      expect(m['bgColor'], '#0A0B0C');
      for (final k in ['textColor', 'bgColor']) {
        final v = m[k] as String;
        expect(v.length, 7, reason: k);
        expect(v, startsWith('#'));
        expect(v, equals(v.toUpperCase()), reason: '$k 必须全大写');
      }
    });

    // 枚举只能取设备认识的那几个；拼错一个字就是 MALFORMED。
    test('动效取值在设备枚举内', () {
      const bg = ['none', 'breathe', 'pulse', 'open', 'blur', 'rotate'];
      const fx = ['static', 'scroll', 'multiline', 'blink', 'rainbow'];
      final m = build(bgFx: 'pulse', textFx: 'rainbow');
      expect(bg, contains(m['bgFx']));
      expect(fx, contains(m['textFx']));
    });

    // 不能出现设备不认识的键：cheer_schema 对未知字段直接判 MALFORMED。
    test('只有设备认识的键', () {
      const known = {
        'text',
        'fontSize',
        'textColor',
        'strokeColor',
        'bgColor',
        'bgFx',
        'textFx',
      };
      expect(build().keys.toSet().difference(known), isEmpty);
    });

    // fontSize 的合法区间是 16..250，越界设备回 CHEER_ERR_RANGE。
    test('字号落在 16..250 内', () {
      expect(build(fontSize: 16)['fontSize'], 16);
      expect(build(fontSize: 250)['fontSize'], 250);
    });
  });

  group('星语 JSON（0x80）', () {
    Map<String, dynamic> build({
      String zodiac = '双子座',
      DateTime? start,
      int days = 3,
      String title = '今日星语',
      String content = '一切顺利',
    }) =>
        jsonDecode(buildStarJson(
          zodiac: zodiac,
          start: start ?? DateTime(2026, 9, 3),
          days: days,
          title: title,
          content: content,
        )) as Map<String, dynamic>;

    test('days 必须等于 list 长度', () {
      final m = build(days: 5);
      expect(m['days'], 5);
      expect((m['list'] as List).length, 5);
    });

    test('日期从起始日逐天递增且是 YYYY-MM-DD', () {
      final m = build(start: DateTime(2026, 12, 30), days: 3);
      final dates = [
        for (final e in m['list'] as List) (e as Map)['date'] as String,
      ];
      expect(dates, ['2026-12-30', '2026-12-31', '2027-01-01']);
      for (final d in dates) {
        expect(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(d), isTrue, reason: d);
      }
    });

    // 设备只认这 12 个中文名，多一个字/少一个字都不行。
    test('星座用设备认识的 12 个中文名', () {
      const names = [
        '白羊座',
        '金牛座',
        '双子座',
        '巨蟹座',
        '狮子座',
        '处女座',
        '天秤座',
        '天蝎座',
        '射手座',
        '摩羯座',
        '水瓶座',
        '双鱼座',
      ];
      expect(names, contains(build()['constellation']));
    });

    test('每条都带 date / title / content', () {
      final list = build(days: 2)['list'] as List;
      for (final e in list) {
        final m = e as Map;
        expect(m.keys.toSet(), {'date', 'title', 'content'});
      }
    });

    test('1..31 天都能生成', () {
      expect((build(days: 1)['list'] as List), hasLength(1));
      expect((build(days: 31)['list'] as List), hasLength(31));
    });
  });
}
