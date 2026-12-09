// resource_pack_service.dart
//
// eBadge 资源包：字体（MiSans）+ demo 示例素材，整体打成一个 zip，挂在 Release 上
// 按需下载。
//
// 版本对应只有**一个真相**：Release body 里那一行
//
//     EBADGE-ASSETS: pack=3 minApp=0.8.24 channel=stable sha256=<zip 的 sha256>
//
// 资产名固定为 `ebadge-assets-pack.zip`（带应用前缀，同 Release 上多应用不撞名），所以不靠文件名
// 区分版本，也就不存在"文件名和 body 对不上"的情况。
//
// 三道闸门，任一不过就拒绝装：
//   1) minApp ≤ 当前 App 版本（旧 App 拿新包会解析不了）；
//   2) pack > 本地已装版本（除非强制重下）；
//   3) zip 的 sha256 与 body 里的一致，且包内 manifest 的逐文件 sha256 全部对得上。
//
// **调试只走 GitHub pre-release**：`--dart-define=ASSET_TAG=<tag>` 直接按 tag 取
// （不碰 `releases/latest` 的过滤语义）；`--dart-define=ASSET_BASE_URL=<dir/>` 则
// 指向本地静态目录（配 `tool/pack_assets.py` 产出的 `ebadge-assets-pack.json`）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../app_info.dart';
import 'update_service.dart' show UpdateSource;
import 'package:crypto/crypto.dart' show sha256;
import 'package:path_provider/path_provider.dart';

/// 远端资源包描述（来自 Release body 的那一行）。
class ResourcePackInfo {
  const ResourcePackInfo({
    required this.pack,
    required this.minApp,
    required this.channel,
    required this.sha256,
    required this.zipUrl,
    required this.tag,
  });

  final int pack;
  final String minApp;
  final String channel;
  final String sha256;
  final String zipUrl;
  final String tag;

  bool get isStable => channel == 'stable';
}

/// 本地已安装状态。
class ResourcePackState {
  const ResourcePackState({this.pack, this.packDir, this.installedAt});

  final int? pack;
  final String? packDir;
  final DateTime? installedAt;

  bool get installed => pack != null && packDir != null;
}

class ResourcePackException implements Exception {
  ResourcePackException(this.message);
  final String message;

  @override
  String toString() => message;
}

class ResourcePackService {
  ResourcePackService._();

  // ── 调试覆盖点（`flutter run --dart-define=...`）──────────────────────────
  static const String baseUrlOverride =
      String.fromEnvironment('ASSET_BASE_URL');
  static const String tagOverride = String.fromEnvironment('ASSET_TAG');

  /// **运行期**覆盖（仅 debug 包用，资源包页里那个输入框写它）。
  ///
  /// `--dart-define` 是编译期注入，改一个 tag 就得重新构建；调试 pre-release 时
  /// 经常要换 tag，用这个字段就能在 App 里直接切，不用重建。
  static String? debugTagOverride;

  static String get effectiveTag =>
      (debugTagOverride ?? '').isNotEmpty ? debugTagOverride! : tagOverride;

  static const String _owner = 'realmcu';
  static const String _repo = 'HoneyBox';

  /// 资产名**带应用前缀**：同一个 Release 上将来会有别的应用的资源包，
  /// 客户端只认自己这一个。
  static const String zipName = 'ebadge-assets-pack.zip';
  static const String manifestName = 'ebadge-assets-pack.json';

  static final RegExp _metaLine = RegExp(
    r'EBADGE-ASSETS:\s*pack=(\d+)\s+minApp=([0-9][0-9.]*)\s+'
    r'channel=(\w+)\s+sha256=([0-9a-f]{64})',
    caseSensitive: false,
  );

  // ── 目录与状态 ────────────────────────────────────────────────────────────

  static Future<Directory> _root() async {
    final dir = await getApplicationSupportDirectory();
    final d = Directory('${dir.path}/ebadge_assets');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static Future<File> _stateFile() async =>
      File('${(await _root()).path}/state.json');

  /// 本地已装版本。读失败等价于"没装"。
  static Future<ResourcePackState> installed() async {
    try {
      final f = await _stateFile();
      if (!await f.exists()) return const ResourcePackState();
      final map = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final pack = (map['pack'] as num?)?.toInt();
      final dir = map['dir'] as String?;
      if (pack == null || dir == null) return const ResourcePackState();
      if (!await Directory(dir).exists()) return const ResourcePackState();
      return ResourcePackState(
        pack: pack,
        packDir: dir,
        installedAt: DateTime.tryParse(map['installedAt'] as String? ?? ''),
      );
    } catch (_) {
      return const ResourcePackState();
    }
  }

  /// 读一份资源：**先查已装资源包**，没有再退回 App 内置 assets。
  ///
  /// [assetPath] 用 Flutter 的写法（`assets/fonts/MiSans-Medium.ttf`）。
  static Future<Uint8List?> loadAsset(String assetPath) async {
    final state = await installed();
    final dir = state.packDir;
    if (dir != null) {
      final rel = assetPath.startsWith('assets/')
          ? assetPath.substring('assets/'.length)
          : assetPath;
      final f = File('$dir/$rel');
      if (await f.exists()) return f.readAsBytes();
    }
    return null;
  }

  /// 删除已装资源包（回到用 App 内置 assets）。
  static Future<void> uninstall() async {
    final state = await installed();
    final dir = state.packDir;
    if (dir != null) {
      try {
        await Directory(dir).delete(recursive: true);
      } catch (_) {}
    }
    try {
      final f = await _stateFile();
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  // ── 远端描述 ──────────────────────────────────────────────────────────────

  /// 这次会去查哪个源（给界面显示用，避免"没有声明资源包"这种无法定位的提示）。
  ///
  /// [source] 只对正式包有意义：**调试（指定 tag / 本地源）只走 GitHub**，
  /// Gitee 侧只放正式发布。
  static String describeSource([UpdateSource source = UpdateSource.github]) {
    if (baseUrlOverride.isNotEmpty) return '本地源 $baseUrlOverride';
    final tag = effectiveTag;
    if (tag.isNotEmpty) return 'GitHub 指定 tag $tag';
    return source == UpdateSource.gitee
        ? 'Gitee releases/latest（正式版）'
        : 'GitHub releases/latest（正式版）';
  }

  /// 某个源的 Release 接口前缀。
  static String _apiBase(UpdateSource source) => source == UpdateSource.gitee
      ? 'https://gitee.com/api/v5/repos/$_owner/$_repo'
      : 'https://api.github.com/repos/$_owner/$_repo';

  /// 远端描述缓存多久。GitHub 未认证接口限额是 **60 次/小时（按出口 IP）**，
  /// 而"进入 eBadge 就检查一次"很容易把它烧光（公司 NAT 下多人共享一个 IP）。
  /// 半小时内不重复请求；请求失败时退回旧缓存 —— 版本晚半小时知道并不影响正确性。
  static const Duration _cacheTtl = Duration(minutes: 30);

  /// 缓存对应的源；切源后旧缓存不能用。
  static UpdateSource? _cachedSource;

  static Future<File> _remoteCacheFile() async =>
      File('${(await _root()).path}/remote.json');

  /// 取远端资源包描述。
  ///
  /// - `ASSET_BASE_URL` 非空：读本地假源的 `ebadge-assets-pack.json`；
  /// - `ASSET_TAG` 非空：按 tag 取（**调试用 pre-release**）；
  /// - 否则：GitHub `releases/latest`，且只接受 `channel=stable`。
  static Future<ResourcePackInfo?> fetchRemote({
    UpdateSource source = UpdateSource.github,
  }) async {
    // 调试源（指定 tag / 本地假源，且只在 GitHub 上）**不走缓存**：改完立刻生效。
    final debugSource = source == UpdateSource.github &&
        (effectiveTag.isNotEmpty || baseUrlOverride.isNotEmpty);
    final cached = await _readRemoteCache();
    final fresh = cached != null &&
        DateTime.now().difference(cached.$1) < _cacheTtl &&
        _cachedSource == source;
    if (fresh && !debugSource) return cached.$2;

    try {
      final info = await _fetchRemoteUncached(source);
      if (info != null) await _writeRemoteCache(info, source);
      return info;
    } catch (e) {
      // 限流/断网：有旧结果就用旧的，没有就把错误抛给调用方（页面会显示）。
      if (cached != null) return cached.$2;
      rethrow;
    }
  }

  static Future<(DateTime, ResourcePackInfo)?> _readRemoteCache() async {
    try {
      final f = await _remoteCacheFile();
      if (!await f.exists()) return null;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final at = DateTime.tryParse(m['fetchedAt'] as String? ?? '');
      _cachedSource = UpdateSource.values.firstWhere(
        (e) => e.name == (m['source'] as String? ?? 'github'),
        orElse: () => UpdateSource.github,
      );
      final info = ResourcePackInfo(
        pack: (m['pack'] as num).toInt(),
        minApp: m['minApp'] as String,
        channel: m['channel'] as String,
        sha256: m['sha256'] as String,
        zipUrl: m['zipUrl'] as String,
        tag: m['tag'] as String,
      );
      return at == null ? null : (at, info);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeRemoteCache(
      ResourcePackInfo info, UpdateSource source) async {
    try {
      final f = await _remoteCacheFile();
      await f.writeAsString(jsonEncode({
        'fetchedAt': DateTime.now().toIso8601String(),
        'source': source.name,
        'pack': info.pack,
        'minApp': info.minApp,
        'channel': info.channel,
        'sha256': info.sha256,
        'zipUrl': info.zipUrl,
        'tag': info.tag,
      }));
    } catch (_) {}
  }

  static Future<ResourcePackInfo?> _fetchRemoteUncached(
      UpdateSource source) async {
    final Map<String, dynamic> release;
    if (baseUrlOverride.isNotEmpty) {
      final url = _join(baseUrlOverride, manifestName);
      release = await _getJson(url);
    } else {
      // 指定 tag 只对 GitHub 生效（调试用）；Gitee 一律走 latest。
      final tag = source == UpdateSource.github ? effectiveTag : '';
      final api = tag.isNotEmpty
          ? '${_apiBase(source)}/releases/tags/$tag'
          : '${_apiBase(source)}/releases/latest';
      release = await _getJson(api);
    }

    final info = parseMetaLine(
      (release['body'] as String?) ?? '',
      zipUrl: _zipUrlOf(release),
      tag: (release['tag_name'] as String?) ?? effectiveTag,
    );
    if (info == null) return null;
    // 正式源只要 stable；调试（tag / 本地假源）不看 channel。
    if (effectiveTag.isEmpty && baseUrlOverride.isEmpty && !info.isStable) {
      return null;
    }
    // prerelease 字段存在且为真 → 不是正式包（GitHub latest 本就不会给，
    // 这里只是不信任平台的过滤行为）。
    if (release['prerelease'] == true &&
        effectiveTag.isEmpty &&
        baseUrlOverride.isEmpty) {
      return null;
    }
    return info;
  }

  /// 解析 Release body 里的 `EBADGE-ASSETS:` 行；没有或格式不对返回 null。
  ///
  /// 抽成公开方法是为了单测能直接喂一段 body —— 格式错了就在**安装之前**挡住，
  /// 而不是等到 sha256 校验失败。
  static ResourcePackInfo? parseMetaLine(
    String body, {
    required String zipUrl,
    required String tag,
  }) {
    final m = _metaLine.firstMatch(body);
    if (m == null) return null;
    return ResourcePackInfo(
      pack: int.parse(m.group(1)!),
      minApp: m.group(2)!,
      channel: m.group(3)!.toLowerCase(),
      sha256: m.group(4)!.toLowerCase(),
      zipUrl: zipUrl,
      tag: tag,
    );
  }

  static String _zipUrlOf(Map<String, dynamic> release) {
    if (baseUrlOverride.isNotEmpty) {
      return _join(baseUrlOverride, zipName);
    }
    final assets = (release['assets'] as List?) ?? const [];
    for (final a in assets) {
      if (a is Map && a['name'] == zipName) {
        return (a['browser_download_url'] as String?) ?? '';
      }
    }
    return '';
  }

  static String _join(String base, String name) =>
      base.endsWith('/') ? '$base$name' : '$base/$name';

  static Future<Map<String, dynamic>> _getJson(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, 'HoneyBox');
      final res = await req.close();
      if (res.statusCode != 200) {
        throw ResourcePackException('HTTP ${res.statusCode}：$url');
      }
      final text = await res.transform(utf8.decoder).join();
      return jsonDecode(text) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  // ── 下载与安装 ────────────────────────────────────────────────────────────

  /// 下载并安装 [info]。返回安装后的版本号。
  ///
  /// [force] 为真时即使版本相同也重下（"强制重新下载"）。
  /// 当前 App 版本是否满足资源包的 `minApp`（闸门 A）。
  ///
  /// 资源包里的字体/素材格式会随协议演进，旧 App 装上新包只会得到解析失败；
  /// 所以宁可在这里挡住，并提示"先升级 App"。
  static bool compatible(ResourcePackInfo info, [String? appVersion]) =>
      _compareVersion(appVersion ?? AppInfo.version, info.minApp) >= 0;

  /// 逐段比较 `X.Y.Z`（缺段按 0 处理）。返回 <0 / 0 / >0。
  static int _compareVersion(String a, String b) {
    final pa = a.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final pb = b.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final va = i < pa.length ? pa[i] : 0;
      final vb = i < pb.length ? pb[i] : 0;
      if (va != vb) return va - vb;
    }
    return 0;
  }

  static Future<int> downloadAndInstall(
    ResourcePackInfo info, {
    bool force = false,
    void Function(int received, int total)? onProgress,
  }) async {
    if (!compatible(info)) {
      throw ResourcePackException(
          '需要 App ${info.minApp} 及以上，当前 ${AppInfo.version}');
    }
    final state = await installed();
    if (!force && state.installed && (state.pack ?? 0) >= info.pack) {
      return state.pack!;
    }
    if (info.zipUrl.isEmpty) {
      throw ResourcePackException('Release 里没有 $zipName 资产');
    }

    final root = await _root();
    final tmp = File('${root.path}/download.tmp');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final req = await client.getUrl(Uri.parse(info.zipUrl));
      req.headers.set(HttpHeaders.userAgentHeader, 'HoneyBox');
      final res = await req.close();
      if (res.statusCode != 200) {
        throw ResourcePackException('下载失败：HTTP ${res.statusCode}');
      }
      final total = res.contentLength;
      final sink = tmp.openWrite();
      var received = 0;
      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.close();

      final sha = await _sha256OfFile(tmp);
      if (sha != info.sha256) {
        throw ResourcePackException('校验失败：资源包 sha256 与 Release 声明不一致');
      }
      // `await` 是必须的：`return future` 会让异常绕过下面的 catch，
      // 校验/安装失败时临时包就留在磁盘上。
      return await _installZip(tmp, info, root);
    } catch (e) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  static Future<int> _installZip(
    File zip,
    ResourcePackInfo info,
    Directory root,
  ) async {
    final bytes = await zip.readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes, verify: false);

    ArchiveFile? manifestFile;
    for (final f in archive.files) {
      if (f.name == 'manifest.json') manifestFile = f;
    }
    if (manifestFile == null) {
      throw ResourcePackException('资源包缺 manifest.json');
    }
    final manifest = jsonDecode(utf8.decode(manifestFile.content as List<int>))
        as Map<String, dynamic>;
    if ((manifest['format'] as num?)?.toInt() != 1) {
      throw ResourcePackException('资源包格式不认识（format=${manifest['format']}）');
    }
    if ((manifest['pack'] as num?)?.toInt() != info.pack) {
      throw ResourcePackException('包内版本与 Release 声明不一致');
    }

    final dir = Directory('${root.path}/packs/${info.pack}');
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);

    final declared = <String, String>{};
    for (final e in (manifest['files'] as List)) {
      final m = e as Map;
      declared[m['path'] as String] = (m['sha256'] as String).toLowerCase();
    }

    for (final f in archive.files) {
      if (f.isFile == false) continue;
      final name = f.name;
      if (name == 'manifest.json') continue;
      final out = File('${dir.path}/$name');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(f.content as List<int>);
      final expected = declared[name];
      if (expected == null) {
        throw ResourcePackException('资源包里有未声明的文件：$name');
      }
      if (await _sha256OfFile(out) != expected) {
        throw ResourcePackException('文件校验失败：$name');
      }
    }
    for (final name in declared.keys) {
      if (!await File('${dir.path}/$name').exists()) {
        throw ResourcePackException('资源包缺文件：$name');
      }
    }

    // 原子切换：先写状态，再删旧版本目录。
    final old = await installed();
    final stateFile = await _stateFile();
    await stateFile.writeAsString(jsonEncode({
      'pack': info.pack,
      'dir': dir.path,
      'tag': info.tag,
      'installedAt': DateTime.now().toIso8601String(),
    }));
    final oldDir = old.packDir;
    if (oldDir != null && oldDir != dir.path) {
      try {
        await Directory(oldDir).delete(recursive: true);
      } catch (_) {}
    }
    return info.pack;
  }

  static Future<String> _sha256OfFile(File file) async {
    // 项目里已有 eBadgeSha256（crypto 包）；这里直接用同一套实现。
    return sha256Hex(await file.readAsBytes());
  }
}

/// 64 位小写 hex 的 SHA-256（`crypto` 包）。抽出来便于单测直接比对。
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();
