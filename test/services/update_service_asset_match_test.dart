// test/services/update_service_asset_match_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:honeybox/services/update_service.dart';

void main() {
  test('picks first .apk asset, ignores source archives', () {
    final assets = [
      {'name': 'v0.9.0.zip', 'browser_download_url': 'https://x/z.zip'},
      {'name': 'v0.9.0.tar.gz', 'browser_download_url': 'https://x/t.tgz'},
      {'name': 'HoneyBox.apk', 'browser_download_url': 'https://x/a.apk'},
    ];
    expect(UpdateService.pickApkUrl(assets), 'https://x/a.apk');
  });

  test('matches legacy ebadge-named apk too', () {
    final assets = [
      {'name': 'ebadge-0.8.5.apk', 'browser_download_url': 'https://x/e.apk'},
    ];
    expect(UpdateService.pickApkUrl(assets), 'https://x/e.apk');
  });

  test('returns empty when no apk asset', () {
    final assets = [
      {'name': 'src.zip', 'browser_download_url': 'https://x/s.zip'},
    ];
    expect(UpdateService.pickApkUrl(assets), '');
  });

  test('skips apk asset with empty url', () {
    final assets = [
      {'name': 'HoneyBox.apk', 'browser_download_url': ''},
      {'name': 'backup.apk', 'browser_download_url': 'https://x/b.apk'},
    ];
    expect(UpdateService.pickApkUrl(assets), 'https://x/b.apk');
  });

  test('finds the lone apk among GitHub\'s flattened assets', () {
    // A tag build attaches every Windows-runner file individually, so the
    // GitHub release lists dozens of loose assets with only one .apk. The
    // picker must still single it out.
    final assets = [
      {'name': 'app.so', 'browser_download_url': 'https://x/app.so'},
      {
        'name': 'flutter_windows.dll',
        'browser_download_url': 'https://x/f.dll'
      },
      {
        'name': 'badge-preset-gif-1.gif',
        'browser_download_url': 'https://x/g.gif'
      },
      {'name': 'icudtl.dat', 'browser_download_url': 'https://x/i.dat'},
      {
        'name': 'HoneyBox.apk',
        'browser_download_url': 'https://x/HoneyBox.apk'
      },
      {
        'name': 'HoneyBox.exe',
        'browser_download_url': 'https://x/HoneyBox.exe'
      },
    ];
    expect(UpdateService.pickApkUrl(assets), 'https://x/HoneyBox.apk');
  });

  group('declared APK digest', () {
    const apkSha =
        '6924d5149a46b22b42edf2200a0e6fba7b3355341b16662047e4c8409c188975';
    const packSha =
        'c301830900f36c9c10c2b85382096c2f176c068aafd29b01699b318d53b2507a';

    test('reads the APK digest the notes declare', () {
      expect(
        UpdateService.parseDeclaredSha256('修复若干问题\n\nSHA-256: $apkSha\n'),
        apkSha,
      );
    });

    test('ignores the resource-pack digest on the EBADGE-ASSETS line', () {
      // v0.8.24 的 notes 就是这样：唯一一处 sha256 属于资源包，拿它校验 APK
      // 会让每次升级都报「安装包校验失败」。
      const notes = '### Downloads\n\n'
          'EBADGE-ASSETS: pack=2 minApp=0.8.24 channel=stable sha256=$packSha\n';
      expect(UpdateService.parseDeclaredSha256(notes), '');
    });

    test('prefers the APK digest when both lines are present', () {
      const notes = 'SHA-256: $apkSha\n\n'
          'EBADGE-ASSETS: pack=2 minApp=0.8.24 channel=stable sha256=$packSha\n';
      expect(UpdateService.parseDeclaredSha256(notes), apkSha);
    });

    test('accepts the `sha256 = <hex>` spelling', () {
      expect(UpdateService.parseDeclaredSha256('sha256 = $apkSha'), apkSha);
    });
  });

  test('builds the correct latest-release API url per source', () {
    expect(
      UpdateService.latestReleaseApi(UpdateSource.github),
      'https://api.github.com/repos/realmcu/HoneyBox/releases/latest',
    );
    expect(
      UpdateService.latestReleaseApi(UpdateSource.gitee),
      'https://gitee.com/api/v5/repos/realmcu/HoneyBox/releases/latest',
    );
  });
}
