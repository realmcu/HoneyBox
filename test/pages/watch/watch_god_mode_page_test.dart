import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/watch/pages/watch_god_mode_page.dart';

void main() {
  test('parses spaced, prefixed and packed hex frames', () {
    expect(parseHexFrame('02 00 30 00 01 01'), [2, 0, 0x30, 0, 1, 1]);
    expect(parseHexFrame('0x02003000 0101'), [2, 0, 0x30, 0, 1, 1]);
    expect(parseHexFrame('02:00:30:00:01:01'), [2, 0, 0x30, 0, 1, 1]);
  });

  test('rejects empty, odd and non-hex input', () {
    expect(parseHexFrame(''), isNull);
    expect(parseHexFrame('0x'), isNull);
    expect(parseHexFrame('02 0'), isNull);
    expect(parseHexFrame('02 0G'), isNull);
  });

  test('formats frames as upper-case hex bytes', () {
    expect(
      formatFrame(Uint8List.fromList([0x0a, 0xff, 0x00])),
      '0A FF 00',
    );
  });
}
