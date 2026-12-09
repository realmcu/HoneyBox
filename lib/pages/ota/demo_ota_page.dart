import 'package:flutter/material.dart';
import '../shared/placeholder_scaffold.dart';

/// demo 样机的 OTA 升级 —— **留空**。
///
/// 卡片在功能网格里保留（它属于 demo 那一套功能划分），但页内先给个占位：
/// 之前这张卡的路由 `/ota` 压根没注册，点进来只会报 "Could not find a
/// generator for route"，比空白页更让人不知所措。
class DemoOtaPage extends StatelessWidget {
  const DemoOtaPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const PlaceholderScaffold(
      title: 'OTA 升级',
      icon: Icons.system_update_alt,
    );
  }
}
