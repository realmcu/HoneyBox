import 'package:flutter/material.dart';

import 'widgets/ebadge_page_scaffold.dart';

/// Xpy 的协议功能总览。
///
/// 原来这里是一个两千多行的"什么都有"的调试台；协议按设备端命令族拆成六张卡
/// （绑定与登录 / 传文件 / 同屏预览 / OTA / 设备信息与设置 / 原始命令）之后，
/// 本页只保留一个入口列表 —— 让已经进入某个功能页的人能跳去别的功能，而不用
/// 一路退回设备页。
class EBadgeDebugPage extends StatelessWidget {
  const EBadgeDebugPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  final String deviceName;
  final String deviceId;

  static const _entries = <(String, IconData, String, String)>[
    ('绑定与登录', Icons.key_outlined, '/ebadge-bind', '0xF0–0xF7 · 其它功能的前置'),
    // 传文件按功能包分页(与设备页的卡片一一对应),这里也逐条列出 ——
    // 从任一功能页想直接换到「另一种包」时不用退回设备页。
    (
      '传文件 · 静态图片',
      Icons.image_outlined,
      '/ebadge-xfer-still',
      '0x81 · 1× JPEG 466×466'
    ),
    (
      '传文件 · 动态视频',
      Icons.movie_creation_outlined,
      '/ebadge-xfer-video',
      '0x82 · 1× AVI'
    ),
    (
      '传文件 · 星语',
      Icons.auto_awesome_outlined,
      '/ebadge-xfer-star',
      '0x80 · JSON + 可选字体'
    ),
    (
      '传文件 · 应援·纯色',
      Icons.text_fields_outlined,
      '/ebadge-xfer-text-solid',
      '0x83 · JSON + 可选字体'
    ),
    (
      '传文件 · 应援·背景图',
      Icons.wallpaper_outlined,
      '/ebadge-xfer-text-image',
      '0x84 · JSON + 字体? + 背景图'
    ),
    (
      '传文件 · 撕拉吧唧',
      Icons.content_cut_outlined,
      '/ebadge-xfer-tear',
      '0x85 · 全 JPEG · 仅 BLE'
    ),
    ('传文件 · 萌宠视频', Icons.pets_outlined, '/ebadge-xfer-pet', '0x86 · AVI A+B'),
    ('同屏预览', Icons.cast_outlined, '/ebadge-stream', '0x08/0x09 + 0x05 遥控'),
    ('OTA 升级', Icons.system_update_alt_outlined, '/ebadge-ota', '0xE0–0xE6'),
    ('设备信息与设置', Icons.info_outline, '/ebadge-info', '0x06/0x07/0x17–0x21'),
    ('原始命令', Icons.terminal, '/ebadge-raw', '0x01/0x02/0x03/0xFF + 手输整帧'),
  ];

  @override
  Widget build(BuildContext context) => EBadgePageScaffold(
        title: 'Xpy 协议功能',
        deviceName: deviceName,
        deviceId: deviceId,
        body: (context, session) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            const EBadgeSection('按设备端命令族划分'),
            for (final (title, icon, route, desc) in _entries)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  leading: Icon(icon),
                  title: Text(title),
                  subtitle: Text(desc, style: const TextStyle(fontSize: 12)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).pushNamed(
                    route,
                    arguments: {
                      'deviceName': deviceName,
                      'deviceId': deviceId,
                    },
                  ),
                ),
              ),
            const SizedBox(height: 8),
            Text(
              session.authed
                  ? '已登录，六个功能页都可直接用。'
                  : '未登录：除「绑定与登录」外，设备会把命令回 0x04 NOT_READY。',
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
      );
}
