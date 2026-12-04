import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/watch_god_mode_protocol.dart';

void main() {
  test('builds the five system-config update keys', () {
    expect(WatchGodModeProtocol.buildRequest(5000),
        [0x15, 0x00, 0x01, 0x00, 0x04, 0x00, 0x00, 0x13, 0x88]);
    expect(
      WatchGodModeProtocol.buildData(0, Uint8List.fromList([0xAA, 0xBB])),
      [0x15, 0x00, 0x03, 0x00, 0x04, 0x00, 0x00, 0xAA, 0xBB],
    );
    expect(WatchGodModeProtocol.buildEnd(0x12345678),
        [0x15, 0x00, 0x04, 0x00, 0x04, 0x12, 0x34, 0x56, 0x78]);
  });

  test('parses READY and RESULT responses', () {
    final ready = WatchGodModeProtocol.parseReady(
      Uint8List.fromList([0x15, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00]),
    );
    expect(ready, isNotNull);
    expect(ready!.status, WatchGodModeProtocol.readyOk);
    expect(ready.chunkSize, 1024);

    expect(
      WatchGodModeProtocol.parseResult(
        Uint8List.fromList([0x15, 0x00, 0x05, 0x00, 0x01, 0x00]),
      ),
      WatchGodModeProtocol.resultOk,
    );
  });

  test('computes the standard CRC-32 vector', () {
    expect(
      WatchGodModeProtocol.crc32(Uint8List.fromList('123456789'.codeUnits)),
      0xCBF43926,
    );
  });
}
