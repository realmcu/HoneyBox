import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/pages/ota/watch_rtl87x3g_ota_page.dart';
import 'package:honeybox/providers/watch_ota_result_provider.dart';
import 'package:honeybox/services/ota/ota_session.dart';
import 'package:honeybox/services/ota/rtl87x3g_firmware_image.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('matches the watch across a rotated random address', () {
    expect(
      sameBleAddressSuffix('02:1A:3D:A7:97:61', '02:55:13:A7:97:61'),
      isTrue,
    );
    expect(
      sameBleAddressSuffix('02:1A:3D:A7:97:61', '02:55:13:A7:97:62'),
      isFalse,
    );
    expect(sameBleAddressSuffix('n/a', '02:55:13:A7:97:61'), isFalse);
  });

  test('bundled Watch firmware is a Realtek MP OTA image', () async {
    final directory = await Directory.systemTemp.createTemp('watch-ota-asset-');
    addTearDown(() => directory.delete(recursive: true));

    final path = await stageWatchRtl87x3gBundledFirmware(
      directory: directory,
    );
    final bytes = await File(path).readAsBytes();

    expect(bytes.length, greaterThan(1500000));
    expect(bytes.sublist(0, 2), [0x01, 0x00]);
    expect(
        String.fromCharCodes(bytes.sublist(0x13, 0x1A)), contains('RTL8773'));

    // The bundled file must be the Realtek MP OTA package the device expects,
    // not the bare download image.
    final package = Rtl87x3gOtaPackage.parse(bytes);
    expect(package.mpImageSize, greaterThan(0));
    expect(package.image.icType, rtl87x3gIcType);
    expect(package.image.imageId, rtl87x3gMcuAppImageId);
  });

  test('bundled Watch UI resource ships with a valid header hash', () async {
    final directory =
        await Directory.systemTemp.createTemp('watch-ota-user-data-');
    addTearDown(() => directory.delete(recursive: true));

    final path = await stageWatchRtl87x3gBundledFirmware(
      directory: directory,
      userData: true,
    );
    final bytes = await File(path).readAsBytes();
    final image = Rtl87x3gFirmwareImage.parseOtaFile(bytes);

    expect(image.imageSize, greaterThan(6000000));
    expect(image.icType, rtl87x3gIcType);
    expect(image.imageId, rtl87x3gUserData1ImageId);
    final ota = image.otaBytes;
    final covered = Uint8List.fromList(
      ota.sublist(0x80, rtl87x3gImageHeaderSize + image.payloadLength),
    );
    covered[0xC5 - 0x80] &= 0xBF;
    expect(ota.sublist(0x60, 0x80), crypto.sha256.convert(covered).bytes);
  });

  group('watchOtaResultMessage', () {
    test('reports a verified upgrade as success', () {
      expect(
        watchOtaResultMessage(OtaOutcome.verified, '已核验', reconnected: true),
        'Watch 固件升级成功',
      );
    });

    test('carries the failure reason through', () {
      expect(
        watchOtaResultMessage(OtaOutcome.failed, '阶段超时', reconnected: true),
        'Watch 固件升级失败：阶段超时',
      );
    });

    test('flags a device that did not reconnect', () {
      expect(
        watchOtaResultMessage(OtaOutcome.verified, '已核验', reconnected: false),
        'Watch 固件升级成功（设备未自动重连，请重新扫描连接）',
      );
    });

    test('distinguishes an unverified flash from a failure', () {
      expect(
        watchOtaResultMessage(OtaOutcome.pendingVerification, '无法连接设备',
            reconnected: true),
        '固件已写入，版本待核验：无法连接设备',
      );
    });

    test('treats a written UI resource as a warning, not a failure', () {
      const result = WatchOtaResult(
        outcome: OtaOutcome.pendingVerification,
        detail: 'UI 资源已写入，设备正在重启',
        reconnected: true,
        resourceOta: true,
      );
      expect(result.severity, WatchOtaSeverity.warning);
      expect(result.message, 'UI 资源已写入，重启后请核对界面');
    });

    test('keeps the app firmware wording for a pending version check', () {
      const result = WatchOtaResult(
        outcome: OtaOutcome.pendingVerification,
        detail: 'SDK 报告升级完成，设备版本待核验',
        reconnected: true,
      );
      expect(result.severity, WatchOtaSeverity.warning);
      expect(result.message, startsWith('固件已写入，版本待核验：'));
    });

    test('only real failures use the failure severity', () {
      const result = WatchOtaResult(
        outcome: OtaOutcome.failed,
        detail: '阶段超时',
        reconnected: true,
        resourceOta: true,
      );
      expect(result.severity, WatchOtaSeverity.failure);
      expect(result.message, 'Watch UI 资源升级失败：阶段超时');
    });
  });
}
