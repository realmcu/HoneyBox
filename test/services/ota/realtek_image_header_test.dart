import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/ota/realtek_image_header.dart';

Uint8List _rawSdkImage({int payloadLength = 16, bool corrupt = false}) {
  final bytes = Uint8List(1024 + payloadLength);
  final data = ByteData.sublistView(bytes);
  bytes[0] = 9; // RTL8762D
  bytes[1] = 0;
  data.setUint16(2, 0x0901, Endian.little);
  data.setUint16(4, 0x2793, Endian.little); // AppPatch
  data.setUint16(6, 0, Endian.little); // SHA-256 mode
  data.setUint32(8, payloadLength, Endian.little);
  bytes.setRange(12, 28, const [
    0x1d,
    0x6a,
    0x69,
    0xf1,
    0x2f,
    0x38,
    0xea,
    0x11,
    0x82,
    0xa7,
    0x67,
    0x37,
    0x0a,
    0x3c,
    0xa3,
    0x2e,
  ]);
  data.setUint32(0x60, 0x00000001, Endian.little);
  data.setUint32(0x64, 0x12345678, Endian.little);
  bytes.setRange(0x68, 0x70, ascii.encode('sdk#####'));
  data.setUint32(28, 0x0082C000, Endian.little);
  data.setUint32(32, 0x00200000, Endian.little);
  data.setUint32(36, payloadLength, Endian.little);
  data.setUint32(40, 0x0082C000, Endian.little);
  bytes.setRange(1024, 1024 + payloadLength, List.filled(payloadLength, 0x5a));
  final digest = sha256.convert([
    ...bytes.sublist(12, 372),
    ...bytes.sublist(404, 752),
    ...bytes.sublist(1008, 1024 + payloadLength),
  ]).bytes;
  bytes.setRange(372, 404, corrupt ? List.filled(32, 0) : digest);
  return bytes;
}

void main() {
  test('parses a raw RTL8762D app.bin image header', () {
    final header = RealtekImageHeader.parse(_rawSdkImage());

    expect(header.isRawImage, isTrue);
    expect(header.status, RealtekHeaderStatus.pass);
    expect(header.icType, 9);
    expect(header.partNumber, 'RTL8762D');
    expect(header.imageId, 0x2793);
    expect(header.version, 1);
    expect(header.payloadLength, 16);
    expect(header.imageSize, 1040);
    expect(header.flashAddress, 0x0082C000);
    expect(header.customerName, 'sdk#####');
    expect(header.sha256Valid, isTrue);
  });

  test('blocks a raw image with a bad digest', () {
    final header = RealtekImageHeader.parse(_rawSdkImage(corrupt: true));
    expect(header.isRawImage, isTrue);
    expect(header.status, RealtekHeaderStatus.block);
    expect(header.sha256Valid, isFalse);
  });
}
