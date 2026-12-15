// device_features.dart
//
// 功能选择界面(DevicePage)上的卡片目录。
//
// 目录单独成文件,是因为**「哪类设备有哪些功能」是两类设备之间唯一的差别** —— 页面
// 本身(顶部设备栏、网格布局、返回/断开)对两者完全一致。把它抽出来之后,加一类
// 设备或给某类设备加一张卡片都不用碰页面结构,也才测得住:卡片集合是这段需求的
// 主体,藏在页面的私有常量里就没法在不搭整棵 widget 树的情况下验证。
//
// 两类设备的卡片划分依据不同:
//   demo  —— 业务功能(图片/弹幕/视频/轮播/投屏/OTA),跑的是老协议栈;
//   mi    —— **按设备端命令族**划分:绑定登录 / 传文件 / 同屏预览 / OTA /
//            设备信息与设置 / 原始命令。App 本身是协议调试工具,卡片多寡跟着
//            固件有哪些功能走,而不是跟着产品功能走。

import 'package:flutter/material.dart';

import '../../services/device_type_store.dart';

/// Stable identifier for a feature card; the label comes from `AppStrings`.
enum DeviceFeatureId {
  // demo
  image,
  danmaku,
  video,
  slideshow,
  stream,
  ota,
  // mi（eBadge 私有协议）
  xpyBind,
  // 传文件按固件的 7 种功能包（EB_PKG_TYPE_0x80–0x86）各开一页。规格表见
  // `ebadge_xfer_spec.dart`：每页的槽位/类型/几何都写死，选错组合在点发送之前
  // 就不成立。
  xpyXferStill,
  xpyXferVideo,
  xpyXferStar,
  xpyXferTextSolid,
  xpyXferTextImage,
  xpyXferTear,
  xpyXferPet,
  xpyStream,
  xpyOta,
  xpyInfo,
  xpyRaw,
}

/// 一张功能卡片:图标 + 标题 + 路由,以及它对该类设备是否可见。
class DeviceFeature {
  const DeviceFeature({
    required this.icon,
    required this.id,
    required this.route,
    required this.types,
  });

  final IconData icon;

  /// Which label to render (`AppStrings.featureTitle`).
  final DeviceFeatureId id;

  /// 命名路由,参数统一是 `{deviceName, deviceId}`(见 `app.dart`)。
  final String route;

  /// 这张卡片对哪些设备类型可见。
  final Set<DeviceType> types;

  bool showsFor(DeviceType type) => types.contains(type);
}

/// 全部功能卡片,按界面上的展示顺序。
const List<DeviceFeature> kDeviceFeatures = [
  // ── demo 样机 ────────────────────────────────────────────────────────
  DeviceFeature(
    icon: Icons.image_outlined,
    id: DeviceFeatureId.image,
    route: '/image',
    types: {DeviceType.demo},
  ),
  DeviceFeature(
    icon: Icons.chat_bubble_outline,
    id: DeviceFeatureId.danmaku,
    route: '/danmaku',
    types: {DeviceType.demo},
  ),
  DeviceFeature(
    icon: Icons.movie_creation_outlined,
    id: DeviceFeatureId.video,
    route: '/video',
    types: {DeviceType.demo},
  ),
  DeviceFeature(
    icon: Icons.burst_mode_outlined,
    id: DeviceFeatureId.slideshow,
    route: '/slideshow',
    types: {DeviceType.demo},
  ),
  DeviceFeature(
    icon: Icons.airplay,
    id: DeviceFeatureId.stream,
    route: '/stream',
    types: {DeviceType.demo},
  ),
  DeviceFeature(
    icon: Icons.system_update_alt,
    id: DeviceFeatureId.ota,
    route: '/ota',
    types: {DeviceType.demo},
  ),

  // ── Xpy 徽章：按固件命令族划分，一张卡 = 一组命令 ────────────────────
  //
  // 设备端固件把命令分成这几族，卡片照着分，点进去就能把该族每条命令跑一遍。
  // 绑定/登录排第一：设备在 GAP 连上后 3 秒内要 F3 成功，否则断链；未登录链路
  // 除 F0/F4 外全回 NOT_READY，所以它既是功能也是其它五页的前置。
  DeviceFeature(
    icon: Icons.key_outlined,
    id: DeviceFeatureId.xpyBind,
    route: '/ebadge-bind',
    types: {DeviceType.xpy},
  ),
  // 传文件:固件收包是「按包类型逐槽比对」的,所以一种功能包一页 ——
  // 一张卡承载两种包时,页内还得再选一次类型,而那一步正是最容易选错的。
  // 顺序按「画面类 → 文字类 → 互动类」排,与固件里的包号顺序不同。
  DeviceFeature(
    icon: Icons.image_outlined,
    id: DeviceFeatureId.xpyXferStill,
    route: '/ebadge-xfer-still',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.movie_creation_outlined,
    id: DeviceFeatureId.xpyXferVideo,
    route: '/ebadge-xfer-video',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.auto_awesome_outlined,
    id: DeviceFeatureId.xpyXferStar,
    route: '/ebadge-xfer-star',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.text_fields_outlined,
    id: DeviceFeatureId.xpyXferTextSolid,
    route: '/ebadge-xfer-text-solid',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.wallpaper_outlined,
    id: DeviceFeatureId.xpyXferTextImage,
    route: '/ebadge-xfer-text-image',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.content_cut_outlined,
    id: DeviceFeatureId.xpyXferTear,
    route: '/ebadge-xfer-tear',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.pets_outlined,
    id: DeviceFeatureId.xpyXferPet,
    route: '/ebadge-xfer-pet',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.cast_outlined,
    id: DeviceFeatureId.xpyStream,
    route: '/ebadge-stream',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.system_update_alt_outlined,
    id: DeviceFeatureId.xpyOta,
    route: '/ebadge-ota',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.info_outline,
    id: DeviceFeatureId.xpyInfo,
    route: '/ebadge-info',
    types: {DeviceType.xpy},
  ),
  DeviceFeature(
    icon: Icons.terminal,
    id: DeviceFeatureId.xpyRaw,
    route: '/ebadge-raw',
    types: {DeviceType.xpy},
  ),
];

/// [type] 这类设备该列出的卡片,保持 [kDeviceFeatures] 的顺序。
List<DeviceFeature> deviceFeaturesFor(DeviceType type) =>
    kDeviceFeatures.where((f) => f.showsFor(type)).toList(growable: false);
