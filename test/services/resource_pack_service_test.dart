import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/resource_pack_service.dart';

/// 只测「Release body 那一行」的解析与校验口径 —— 下载/解压走网络与文件系统，
/// 在设备上验证。格式错了必须在这里就被挡住，不能等装完才发现。
void main() {
  const sha =
      'ee895170f1bceb1af875315a16a420baa46fe06b6fcb1c11cd5fa5fc7e3f5a58';

  group('EBADGE-ASSETS 行', () {
    test('正式包：pack / minApp / channel / sha 全部解析出来', () {
      final info = ResourcePackService.parseMetaLine(
        '## HoneyBox v0.8.24\n\n'
        'EBADGE-ASSETS: pack=3 minApp=0.8.24 channel=stable sha256=$sha\n',
        zipUrl: 'https://example/assets-pack.zip',
        tag: 'v0.8.24',
      );
      expect(info, isNotNull);
      expect(info!.pack, 3);
      expect(info.minApp, '0.8.24');
      expect(info.channel, 'stable');
      expect(info.isStable, isTrue);
      expect(info.sha256, sha);
      expect(info.zipUrl, 'https://example/assets-pack.zip');
      expect(info.tag, 'v0.8.24');
    });

    test('调试包：channel=dev 能被认出来（不是 stable）', () {
      final info = ResourcePackService.parseMetaLine(
        'EBADGE-ASSETS: pack=4 minApp=0.8.24 channel=dev sha256=$sha',
        zipUrl: 'u',
        tag: 'assets-v4-rc1',
      );
      expect(info, isNotNull);
      expect(info!.isStable, isFalse);
      expect(info.tag, 'assets-v4-rc1');
    });

    test('大小写不敏感，sha 统一小写', () {
      final info = ResourcePackService.parseMetaLine(
        'ebadge-assets: PACK=2 minApp=1.0.0 channel=STABLE sha256=${sha.toUpperCase()}',
        zipUrl: 'u',
        tag: 't',
      );
      expect(info!.pack, 2);
      expect(info.channel, 'stable');
      expect(info.sha256, sha);
    });

    test('没有这一行 / sha 位数不对 → null（不是装错包）', () {
      expect(
        ResourcePackService.parseMetaLine('普通发布说明', zipUrl: 'u', tag: 't'),
        isNull,
      );
      expect(
        ResourcePackService.parseMetaLine(
          'EBADGE-ASSETS: pack=3 minApp=0.8.24 channel=stable sha256=deadbeef',
          zipUrl: 'u',
          tag: 't',
        ),
        isNull,
      );
    });
  });

  group('minApp 闸门', () {
    ResourcePackInfo info(String minApp) => ResourcePackInfo(
          pack: 1,
          minApp: minApp,
          channel: 'stable',
          sha256: sha,
          zipUrl: 'u',
          tag: 't',
        );

    test('当前版本 >= minApp 才允许安装', () {
      expect(ResourcePackService.compatible(info('0.8.23'), '0.8.23'), isTrue);
      expect(ResourcePackService.compatible(info('0.8.24'), '0.8.23'), isFalse);
      expect(ResourcePackService.compatible(info('0.8.10'), '0.8.23'), isTrue);
      expect(ResourcePackService.compatible(info('0.9.0'), '0.8.99'), isFalse);
    });

    test('段数不同按 0 补齐（0.8 == 0.8.0）', () {
      expect(ResourcePackService.compatible(info('0.8'), '0.8.0'), isTrue);
      expect(ResourcePackService.compatible(info('0.8.0'), '0.8'), isTrue);
      expect(ResourcePackService.compatible(info('0.8.1'), '0.8'), isFalse);
    });
  });

  group('sha256Hex', () {
    test('空输入等于标准空串摘要', () {
      expect(
        sha256Hex(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('小写 64 位 hex', () {
      final v = sha256Hex(const [1, 2, 3]);
      expect(v.length, 64);
      expect(v, equals(v.toLowerCase()));
    });
  });
}
