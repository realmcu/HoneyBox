import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../services/resource_pack_service.dart';

/// 示例素材清单（图片 / GIF 短视频）。
///
/// **这些文件不随 APK 打包**：它们属于「资源包」，用户按需下载一次（见
/// [ResourcePackService]）。没有资源包时页面留空并给出下载入口 —— 十来个文件
/// 加起来十几 MB，对不碰示例的人来说就是白占体积。
///
/// 路径仍写成 `assets/example/...`：[ResourcePackService.loadAsset] 会把
/// `assets/` 前缀去掉后去资源包目录里找，和 zip 内的 `example/...` 对得上。
class ExampleAssets {
  ExampleAssets._();

  static const List<String> images = [
    'assets/example/img/badge-preset-image-1.png',
    'assets/example/img/badge-preset-image-2.png',
    'assets/example/img/badge-preset-image-3.png',
    'assets/example/img/badge-preset-image-4.png',
    'assets/example/img/badge-preset-image-5.png',
    'assets/example/img/badge-preset-image-6.png',
    'assets/example/img/badge-preset-image-7.png',
    'assets/example/img/badge-preset-image-8.png',
    'assets/example/img/badge-preset-image-9.png',
    'assets/example/img/badge-preset-image-10.png',
  ];

  static const List<String> videos = [
    'assets/example/video/badge-preset-video-1.mov',
    'assets/example/video/badge-preset-video-2.mov',
    'assets/example/video/badge-preset-video-4.mov',
  ];

  static const List<String> gifs = [
    'assets/example/gif/badge-preset-gif-1.gif',
    'assets/example/gif/badge-preset-gif-2.gif',
    'assets/example/gif/badge-preset-gif-3.gif',
    'assets/example/gif/badge-preset-gif-4.gif',
  ];

  /// 示例是否可用 —— 也就是装没装资源包。
  static Future<bool> available() async =>
      (await ResourcePackService.installed()).packDir != null;

  /// 一次读出 [paths] 里**实际存在**的那些，键是传进来的 asset 路径。
  ///
  /// 没装资源包 / 包里缺文件时返回空表（调用方据此显示空态），不抛异常 ——
  /// 示例素材属于锦上添花，缺了不该让页面报错。
  static Future<Map<String, Uint8List>> load(Iterable<String> paths) async {
    final out = <String, Uint8List>{};
    if (!await available()) return out;
    for (final p in paths) {
      final bytes = await ResourcePackService.loadAsset(p);
      if (bytes != null && bytes.isNotEmpty) out[p] = bytes;
    }
    return out;
  }

  /// 只问"在不在"，不读字节 —— 视频那种动辄上 MB、又只需要临时文件路径的素材
  /// 走这条，省一次读盘 + 一份内存副本。
  static Future<List<String>> existing(Iterable<String> paths) async {
    final out = <String>[];
    final state = await ResourcePackService.installed();
    final dir = state.packDir;
    if (dir == null) return out;
    for (final p in paths) {
      final rel = p.startsWith('assets/') ? p.substring('assets/'.length) : p;
      if (await File('$dir/$rel').exists()) out.add(p);
    }
    return out;
  }
}

/// 把资源包里的 [assetPath] 复制到临时目录并返回该文件 —— 供需要真实文件路径的
/// 原生流程（视频取首帧 / 转换）使用。重名文件会被覆盖。
///
/// 没有资源包（或包里没这个文件）时返回 `null`，调用方自己决定怎么提示。
Future<File?> materializeAsset(String assetPath) async {
  final data = await ResourcePackService.loadAsset(assetPath);
  if (data == null) return null;
  final dir = await getTemporaryDirectory();
  final name = assetPath.split('/').last;
  final file = File('${dir.path}/example_$name');
  await file.writeAsBytes(data, flush: true);
  return file;
}

/// 预览区下方的一排圆形示例缩略图：横向滚动，点击回调 [onTap]（索引）。
/// 圆内内容由 [thumbBuilder] 提供（图片直接用 Image.memory，视频首帧另行生成）。
class ExampleStrip extends StatelessWidget {
  final int count;
  final Widget Function(int index) thumbBuilder;
  final void Function(int index) onTap;
  final bool enabled;
  final double size;

  const ExampleStrip({
    super.key,
    required this.count,
    required this.thumbBuilder,
    required this.onTap,
    this.enabled = true,
    this.size = 52,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: SizedBox(
        height: size,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: count,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (context, i) => GestureDetector(
            onTap: enabled ? () => onTap(i) : null,
            child: Container(
              width: size,
              height: size,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                shape: BoxShape.circle,
              ),
              // 边框画在图片之上（foregroundDecoration），而不是作为 decoration
              // 挤占内边距——否则会把图片压进内圈，最外一圈露出底色形成“黑边”。
              foregroundDecoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: cs.outlineVariant),
              ),
              child: SizedBox.expand(child: thumbBuilder(i)),
            ),
          ),
        ),
      ),
    );
  }
}

/// 示例区（标题 + 素材）。素材没加载出来时**留空**，只留一句说明和一个下载
/// 入口 —— 这些文件在资源包里，没装就真的没有东西可点。
class ExampleStripSection extends StatelessWidget {
  /// 实际能用的素材路径（按缩略图排列顺序）。空 = 没有资源包。
  final List<String> paths;

  /// 给某个素材画缩略图（字节/临时文件由页面自己按 [paths] 里的路径取）。
  final Widget Function(String path) thumbBuilder;

  final void Function(String path) onTap;
  final bool enabled;

  const ExampleStripSection({
    super.key,
    required this.paths,
    required this.thumbBuilder,
    required this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('示例', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        if (paths.isEmpty)
          _MissingHint(enabled: enabled)
        else
          ExampleStrip(
            count: paths.length,
            enabled: enabled,
            thumbBuilder: (i) => thumbBuilder(paths[i]),
            onTap: (i) => onTap(paths[i]),
          ),
      ],
    );
  }
}

/// 「示例素材在资源包里」的空态。
class _MissingHint extends StatelessWidget {
  const _MissingHint({required this.enabled});

  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.folder_off_outlined, size: 20, color: cs.outline),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '示例素材在资源包中，下载后即可使用',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: enabled
                ? () => Navigator.of(context).pushNamed('/ebadge-assets')
                : null,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: const Text('去下载'),
          ),
        ],
      ),
    );
  }
}
