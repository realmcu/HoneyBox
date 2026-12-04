import 'dart:typed_data';

import 'ble_cmd_registry.dart';

/// One response to SYSTEM_CONFIG_UPDATE_REQUEST.
class WatchGodModeReady {
  const WatchGodModeReady(this.status, this.chunkSize);

  final int status;
  final int chunkSize;
}

/// God mode (0x15) SYSTEM_CONFIG_UPDATE framing.
///
/// The phone drives the session: REQUEST -> READY -> DATA* -> END -> RESULT.
/// The firmware verifies the whole image with CRC-32 before answering RESULT.
abstract final class WatchGodModeProtocol {
  static const int readyOk = 0x00;
  static const int readyBusy = 0x01;
  static const int readyInvalidSize = 0x02;

  static const int resultOk = 0x00;
  static const int resultCrcMismatch = 0x01;
  static const int resultIncomplete = 0x02;
  static const int resultNoSession = 0x03;

  /// Matches the firmware's accepted image range.
  static const int maxImageBytes = 0x4000;
  static const int preferredChunkSize = 1024;

  static Uint8List buildRequest(int totalSize) => _frame(
        BleCmdWatchGodModeKey.systemConfigUpdateRequest,
        _u32(totalSize),
      );

  static Uint8List buildData(int seq, Uint8List payload) {
    final value = Uint8List(2 + payload.length);
    value[0] = (seq >> 8) & 0xFF;
    value[1] = seq & 0xFF;
    value.setRange(2, value.length, payload);
    return _frame(BleCmdWatchGodModeKey.systemConfigUpdateData, value);
  }

  static Uint8List buildEnd(int crc32) => _frame(
        BleCmdWatchGodModeKey.systemConfigUpdateEnd,
        _u32(crc32),
      );

  static Uint8List _frame(int key, List<int> value) => Uint8List.fromList([
        BleCmd.watchGodMode,
        0x00,
        key,
        (value.length >> 8) & 0xFF,
        value.length & 0xFF,
        ...value,
      ]);

  static List<int> _u32(int value) => [
        (value >> 24) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 8) & 0xFF,
        value & 0xFF,
      ];

  static WatchGodModeReady? parseReady(Uint8List frame) {
    if (frame.length < 8 ||
        frame[0] != BleCmd.watchGodMode ||
        frame[2] != BleCmdWatchGodModeKey.systemConfigUpdateReady) {
      return null;
    }
    final length = (frame[3] << 8) | frame[4];
    if (length < 3 || frame.length != 5 + length) return null;
    return WatchGodModeReady(frame[5], (frame[6] << 8) | frame[7]);
  }

  static int? parseResult(Uint8List frame) {
    if (frame.length < 6 ||
        frame[0] != BleCmd.watchGodMode ||
        frame[2] != BleCmdWatchGodModeKey.systemConfigUpdateResult) {
      return null;
    }
    final length = (frame[3] << 8) | frame[4];
    if (length < 1 || frame.length != 5 + length) return null;
    return frame[5];
  }

  /// Standard CRC-32: poly 0xEDB88320, init 0xFFFFFFFF, final xor 0xFFFFFFFF.
  static int crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (final byte in data) {
      crc ^= byte;
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }
}
