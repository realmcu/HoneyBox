import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

const int rtl87x3gImageHeaderSize = 0x400;
const int rtl87x3gControlHeaderOffset = 196;
const int rtl87x3gControlHeaderSize = 16;
const int rtl87x3gMcuAppImageId = 0x2793;
const int rtl87x3gUserData1ImageId = 0xFFFE;
const int rtl87x3gIcType = 0x13;
const int rtl87x3gAppBankSize = 0x180000;
const int rtl87x3gUserData1Capacity = 0x00B2F000;

/// Images that own a slot in the OTA bank, with the partition capacity taken
/// from `flash_map.ini` `[OTABank]`. OCCD (0x278E) and the pre-images that live
/// outside the bank are not listed: the firmware refuses those ids.
const Map<int, String> rtl87x3gOtaImageNames = {
  0x2793: 'MCUAPP',
  0x2794: 'DSP System',
  0x2795: 'DSP APP',
  0x2796: 'APP Config',
  0x2797: 'DSP Config',
  0x2798: 'ANC/VPData',
  0x279C: 'Sys Patch',
  0x279D: 'Stack Patch',
  rtl87x3gUserData1ImageId: 'USER_DATA1',
};

const Map<int, int> rtl87x3gOtaImageCapacity = {
  0x2793: rtl87x3gAppBankSize,
  0x2794: 0x0009E000,
  0x2795: 0x00040000,
  0x2796: 0x00002000,
  0x2797: 0x0000A000,
  0x2798: 0x00032000,
  0x279C: 0x00022000,
  0x279D: 0x00032000,
  rtl87x3gUserData1ImageId: rtl87x3gUserData1Capacity,
};

/// A bare RTL87x3G DFU image: MCUAPP, USER_DATA1, or another image that owns
/// a slot in the OTA bank (DSP app/sys, DSP/APP config, patches, VPData).
///
/// The file already contains the 1 KiB `IMGHDR` image header. It is not the
/// 512-byte MP wrapper used by the existing RTL8762/S200 path.
final class Rtl87x3gFirmwareImage {
  final Uint8List bytes;
  final int controlFlags;
  final int icType;
  final int secureVersion;
  final int imageId;
  final int headerLength;
  final int payloadLength;
  final int imageSize;
  final int version;
  final int version64;
  final int commitId;

  bool get isMcuApp => imageId == rtl87x3gMcuAppImageId;
  bool get isUserData1 => imageId == rtl87x3gUserData1ImageId;
  bool get isSupportedOtaImage => rtl87x3gOtaImageNames.containsKey(imageId);
  int get maxImageSize =>
      rtl87x3gOtaImageCapacity[imageId] ?? rtl87x3gAppBankSize;
  String get kindName => rtl87x3gOtaImageNames[imageId] ?? 'UNKNOWN';

  /// Image bytes with a valid IMG-header SHA256.
  ///
  /// The watch verifies `SHA256(header[0x80..0x400) + payload)` against the
  /// digest stored at header[0x60..0x80] before switching banks (the
  /// not-ready bit at 0xC5 is cleared for the check). MP packaging stamps the
  /// version into the header after that digest was produced, which would make
  /// an MP-wrapped image fail validation. Recomputing it here lets both bare
  /// and MP-wrapped files flash; the DFU wire still carries only the IMG
  /// header and payload.
  Uint8List get otaBytes {
    final copy = Uint8List.fromList(bytes);
    final covered = Uint8List.fromList(
      copy.sublist(0x80, rtl87x3gImageHeaderSize + payloadLength),
    );
    covered[0xC5 - 0x80] &= 0xBF;
    copy.setRange(0x60, 0x80, crypto.sha256.convert(covered).bytes);
    return copy;
  }

  const Rtl87x3gFirmwareImage({
    required this.bytes,
    required this.controlFlags,
    required this.icType,
    required this.secureVersion,
    required this.imageId,
    required this.headerLength,
    required this.payloadLength,
    required this.imageSize,
    required this.version,
    required this.version64,
    required this.commitId,
  });

  Uint8List get controlHeader => Uint8List.fromList(
        bytes.sublist(
          rtl87x3gControlHeaderOffset,
          rtl87x3gControlHeaderOffset + rtl87x3gControlHeaderSize,
        ),
      );

  static Rtl87x3gFirmwareImage parse(Uint8List source) {
    if (source.length < rtl87x3gImageHeaderSize) {
      throw const FormatException('固件小于 RTL87x3G 的 1 KiB 镜像头');
    }
    if (String.fromCharCodes(source.sublist(0, 6)) != 'IMGHDR') {
      throw const FormatException('不是 RTL87x3G 的 IMGHDR 固件');
    }
    final data = ByteData.sublistView(source);
    final flags = data.getUint32(rtl87x3gControlHeaderOffset, Endian.little);
    final ic = source[rtl87x3gControlHeaderOffset + 4];
    final secure = source[rtl87x3gControlHeaderOffset + 5];
    final imageId = data.getUint16(
      rtl87x3gControlHeaderOffset + 6,
      Endian.little,
    );
    final headerLength = data.getUint32(
      rtl87x3gControlHeaderOffset + 8,
      Endian.little,
    );
    final payload = data.getUint32(
      rtl87x3gControlHeaderOffset + 12,
      Endian.little,
    );
    if (!rtl87x3gOtaImageNames.containsKey(imageId)) {
      throw FormatException(
        '不支持的镜像 ID（OTA bank 内没有该镜像的分区）：'
        '0x${imageId.toRadixString(16)}',
      );
    }
    if (ic != rtl87x3gIcType) {
      throw FormatException(
        '固件芯片类型不是 RTL8773G(0x13)：0x${ic.toRadixString(16)}',
      );
    }
    final expectedSize = rtl87x3gImageHeaderSize + payload;
    if (expectedSize != source.length) {
      throw FormatException('镜像长度不一致：控制头要求 $expectedSize，文件为 ${source.length}');
    }
    final maxImageSize = imageId == rtl87x3gUserData1ImageId
        ? rtl87x3gUserData1Capacity
        : rtl87x3gAppBankSize;
    if (source.length > maxImageSize) {
      throw FormatException(
        '镜像超过分区容量：${source.length} > $maxImageSize',
      );
    }
    final version64 = data.getUint64(280, Endian.little);
    final version = ((version64 >> 56) & 0xff) |
        (((version64 >> 48) & 0xff) << 8) |
        (((version64 >> 32) & 0xffff) << 16);
    final commitId = data.getUint32(288, Endian.little);
    return Rtl87x3gFirmwareImage(
      bytes: source,
      controlFlags: flags,
      icType: ic,
      secureVersion: secure,
      imageId: imageId,
      headerLength: headerLength,
      payloadLength: payload,
      imageSize: source.length,
      version: version,
      version64: version64,
      commitId: commitId,
    );
  }

  /// Parse either a bare `IMGHDR` DFU image or a Realtek MP-wrapped package.
  ///
  /// The bundled images use the MP package; the OTA transport writes only the
  /// IMG header + romfs payload contained in it. Bare images are still accepted
  /// for files picked by the user.
  static Rtl87x3gFirmwareImage parseOtaFile(Uint8List source) {
    final isBareImage = source.length >= 6 &&
        String.fromCharCodes(source.sublist(0, 6)) == 'IMGHDR';
    return isBareImage ? parse(source) : Rtl87x3gOtaPackage.parse(source).image;
  }

  /// XOR of big-endian 16-bit words.
  ///
  /// The watch's `dfu_checkbufcrc` divides the length by two, so an odd block
  /// ignores its trailing unpaired byte instead of rejecting it. A USER_DATA1
  /// image whose payload is odd ends with exactly such a block.
  static int blockChecksum(List<int> block) {
    var checksum = 0;
    for (var i = 0; i + 1 < block.length; i += 2) {
      checksum ^= (block[i] << 8) | block[i + 1];
    }
    return checksum & 0xffff;
  }
}

/// Realtek MP-wrapped OTA file (`app_MP-*.bin`).
///
/// The 512-byte MP header carries package metadata; the actual DFU image is
/// the complete IMGHDR image beginning at offset 512.
final class Rtl87x3gOtaPackage {
  final Uint8List fileBytes;
  final Rtl87x3gFirmwareImage image;
  final int mpImageId;
  final int mpImageSize;
  final Map<int, List<int>> tlvs;

  const Rtl87x3gOtaPackage({
    required this.fileBytes,
    required this.image,
    required this.mpImageId,
    required this.mpImageSize,
    required this.tlvs,
  });

  static Rtl87x3gOtaPackage parse(Uint8List source) {
    const mpHeaderSize = 512;
    if (source.length < mpHeaderSize + rtl87x3gImageHeaderSize) {
      throw const FormatException('MP OTA 文件过短');
    }
    if (source[0] != 0x01 || source[1] != 0x00) {
      throw const FormatException('不是 Realtek MP 包：缺少 01 00 头');
    }
    final tlvs = <int, List<int>>{};
    var offset = 0;
    var terminated = false;
    while (offset + 2 <= mpHeaderSize) {
      final id = source[offset] | (source[offset + 1] << 8);
      // 0x0000 terminates the list; erased flash padding (0xFFFF) does too.
      // The VPData package is padded this way after its last real TLV.
      if (id == 0 || id == 0xFFFF) {
        terminated = true;
        break;
      }
      if (offset + 3 > mpHeaderSize) {
        throw const FormatException('MP TLV 头截断');
      }
      final length = source[offset + 2];
      if (offset + 3 + length > mpHeaderSize || tlvs.containsKey(id)) {
        throw FormatException('MP TLV 长度越界或重复：0x${id.toRadixString(16)}');
      }
      tlvs[id] = List<int>.unmodifiable(
        source.sublist(offset + 3, offset + 3 + length),
      );
      offset += 3 + length;
    }
    if (!terminated) {
      throw const FormatException('MP TLV 缺少结束标记');
    }
    int number(int id, int expectedLength) {
      final value = tlvs[id];
      if (value == null || value.length != expectedLength) {
        throw FormatException('MP 字段 0x${id.toRadixString(16)} 缺失或长度错误');
      }
      var result = 0;
      for (var i = 0; i < value.length; i++) {
        result |= value[i] << (8 * i);
      }
      return result;
    }

    final mpImageId = number(0x12, 2);
    final mpImageSize = number(0x14, 4);
    if (mpImageSize > source.length - mpHeaderSize) {
      throw FormatException(
        'MP ImageSize=$mpImageSize 超过文件剩余 ${source.length - mpHeaderSize}',
      );
    }
    // Some packages ship trailing padding after the image (the DSP config
    // image is 612 bytes longer than its MP ImageSize); flash whatever the
    // MP header declares and ignore the padding.
    final imageBytes = Uint8List.sublistView(
      source,
      mpHeaderSize,
      mpHeaderSize + mpImageSize,
    );
    final image = Rtl87x3gFirmwareImage.parse(imageBytes);
    if (mpImageId != image.imageId) {
      throw FormatException(
        'MP ImageID=0x${mpImageId.toRadixString(16)} 与镜像 '
        '0x${image.imageId.toRadixString(16)} 不一致',
      );
    }
    return Rtl87x3gOtaPackage(
      fileBytes: source,
      image: image,
      mpImageId: mpImageId,
      mpImageSize: mpImageSize,
      tlvs: Map.unmodifiable(tlvs),
    );
  }
}
