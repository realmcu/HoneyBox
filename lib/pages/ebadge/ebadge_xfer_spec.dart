// ebadge_xfer_spec.dart
//
// 传文件的**功能包规格表** —— 7 种 `EB_PKG_TYPE_*` 各自的成员槽位、顺序、
// 基础类型与尺寸/容量约束。
//
// 为什么要有这张表:设备的收包校验是「按包类型逐槽比对」的(固件
// `app/ziyew/resource/asset_rules.c:82-136` 的 `asset_slot_base_type` /
// `asset_slot_expected`),槽位错了、类型错了、JPEG 尺寸差一个像素,设备都只回
// 一个 `FMT_UNSUPPORTED`,不会告诉你是哪一项不对。把规格写进代码,页面就能在
// **发出去之前**把「这个组合设备会不会接受」算出来,而不是靠人背表。
//
// 表里每个数字都能在固件里找到出处,注释里标了位置;与头文件注释冲突时以固件
// 代码为准(`ebadge_cmd.h` 的成员布局注释已经落后于 `asset_rules.c`,例如 0x86
// 萌宠写的是 mjpeg、实际代码要求 AVI)。

import '../../services/ebadge_protocol.dart';

/// 功能包走哪条数据面。
///
/// 依据是协议文档 V1.7 的通道分工：蓝牙（0x0A–0x0F）收**所有**素材包，Wi-Fi
/// （0x10）只放 0x82/0x86；0x80 星语固定走 BLE。固件目前只强制了 0x85 一条
/// （`xfer_session.c:1918-1923` 对 Wi-Fi 径直接回 FMT_UNSUPPORTED），0x81 静态
/// 壁纸仍能经 Wi-Fi 收发 —— 文档标了"固件未跟进（§8.2-Q14）"。这里按**文档**定，
/// 界面上把理由写出来，避免有人以为是随便选的。
enum XferTransport { wifi, ble }

/// 槽位里的文件要怎么"加工"再发出去。
enum XferSlotPrep {
  /// 图片:解码 → 居中裁切 → 圆屏遮罩(方图)或纯裁切(非方条) → baseline JPEG。
  roundJpeg,

  /// 视频/GIF:原生逐帧转码成同尺寸、同遮罩的 AVI(Cinepak)。
  video,

  /// 原样透传:JSON / 字体这类内容文件不改一个字节,只是填对基础类型。
  raw,
}

/// 一个成员槽位。索引即数据面上的 `file_id`(0..NUM−1)。
class XferSlot {
  const XferSlot({
    required this.label,
    required this.prep,
    required this.baseType,
    required this.maxBytes,
    this.width,
    this.height,
    this.hint,
  });

  /// 界面上这一槽叫什么("徽章画面"、"撕裂条"、"JSON 配置"…)。
  final String label;

  final XferSlotPrep prep;

  /// 14B EBXF 头里的 `file_type`(基础类型,不是包号)。
  final int baseType;

  /// 单件上限(字节)。超了设备回 `TOO_LARGE`(0x05)。
  final int maxBytes;

  /// 期望几何(像素)。null = 该槽不看尺寸(视频/JSON/字体)。
  ///
  /// 非 null 时**必须严格相等**:固件用 JPEG 的 SOF 读出的宽高与
  /// `asset_slot_jpeg_dims()` 比对,差一个像素就判 PARAM
  /// (`app/ziyew/resource/asset_rules.c:138-162`)。
  final int? width;
  final int? height;

  /// 选文件时的提示语。
  final String? hint;

  String get geometry =>
      (width == null || height == null) ? '' : '$width×$height';
}

/// 同一功能包的一种合法成员组合。
///
/// 好几个包的 NUM 是可变的(0x83 可以只发 JSON,也可以带字体;0x85 可以只发徽章,
/// 也可以发到 4 件)。变体之间的差别就是**槽位表不同** —— 每种组合单独列出来,
/// 页面只让你在"厂商真会发的那几种"里挑,而不是自由加减成员。
class XferVariant {
  const XferVariant({required this.label, required this.slots});

  final String label;
  final List<XferSlot> slots;

  int get num => slots.length;
}

/// 一个功能包的完整规格。
class EBadgeXferSpec {
  const EBadgeXferSpec({
    required this.pkgType,
    required this.title,
    required this.doc,
    required this.variants,
    this.batchMaxBytes,
    required this.transport,
    required this.transportReason,
  });

  /// `EB_PKG_TYPE_*`(0x80–0x86),进 Offer 的 TYPE。
  final int pkgType;

  final String title;

  /// 一句话说明这个包是干什么的,显示在页头。
  final String doc;

  /// 合法组合,第一个是默认。
  final List<XferVariant> variants;

  /// 整批 body 之和的上限(Offer 的 SIZE)。null = 不单独限制。
  final int? batchMaxBytes;

  /// 数据面。**不是用户可选项** —— 通道分工由协议/固件定死。
  final XferTransport transport;

  /// 为什么是这个数据面（显示在页面上，省得有人猜）。
  final String transportReason;

  XferVariant get defaultVariant => variants.first;
}

// ── 固件里的硬约束(全部有出处)────────────────────────────────────────────

/// 素材 JPEG 的正方形几何。`ASSET_JPEG_W/H`,固件按 SOF 严格比对。
const int kXferJpegSide = 466;

/// 撕拉吧唧"撕裂条"槽的几何:很长一条,与内置图案条一致。
/// `ASSET_TEAR_STRIP_W/H`。
const int kXferTearStripW = 164;
const int kXferTearStripH = 466;

/// 普通功能包单件上限 `ASSET_SLOT_MAX_BYTES` = 5 MiB。
const int kXferSlotMaxBytes = 5 * 1024 * 1024;

/// 萌宠单段上限 `ASSET_PET_FILE_MAX_BYTES` = 5 MiB。
const int kXferPetFileMaxBytes = 5 * 1024 * 1024;

/// 萌宠整批上限 `ASSET_PET_SLOT_QUOTA` = 6 MiB(A+B 之和)。
const int kXferPetBatchMaxBytes = 6 * 1024 * 1024;

/// 星语随行字体上限 `STAR_FONT_MAX_BYTES` = 512 KiB。
const int kXferStarFontMaxBytes = 512 * 1024;

/// 应援随行字体上限 `CHEER_FONT_MAX_BYTES` = 128 KiB(必须用紧凑 OFFSET 索引)。
const int kXferCheerFontMaxBytes = 128 * 1024;

/// 应援 JSON 上限 `CHEER_JSON_MAX` = 1024 B。
const int kXferCheerJsonMaxBytes = 1024;

/// 星语 JSON 上限:接收时收在 16 KB PSRAM 窗口里,超了判 `VERIFY`
/// (`xfer_session.c:2503-2512`)。
const int kXferStarJsonMaxBytes = 16 * 1024;

// ── 槽位复用的小零件 ─────────────────────────────────────────────────────

const XferSlot _jsonStar = XferSlot(
  label: '星语 JSON',
  prep: XferSlotPrep.raw,
  baseType: EBadgeFileType.json,
  maxBytes: kXferStarJsonMaxBytes,
  hint: '星语配置(UTF-8 JSON),原样发送',
);

const XferSlot _fontStar = XferSlot(
  label: '随行字体',
  prep: XferSlotPrep.raw,
  baseType: EBadgeFileType.font,
  maxBytes: kXferStarFontMaxBytes,
  hint: '只需覆盖 JSON 用到的字形(≤512 KiB)',
);

const XferSlot _jsonCheer = XferSlot(
  label: '应援 JSON',
  prep: XferSlotPrep.raw,
  baseType: EBadgeFileType.json,
  maxBytes: kXferCheerJsonMaxBytes,
  hint: '≤1024 B;设备按 cheer schema 严格校验',
);

const XferSlot _fontCheer = XferSlot(
  label: '随行字体',
  prep: XferSlotPrep.raw,
  baseType: EBadgeFileType.font,
  maxBytes: kXferCheerFontMaxBytes,
  hint: '≤128 KiB,需紧凑 OFFSET 索引',
);

const XferSlot _stillJpeg = XferSlot(
  label: '画面',
  prep: XferSlotPrep.roundJpeg,
  baseType: EBadgeFileType.jpeg,
  maxBytes: kXferSlotMaxBytes,
  width: kXferJpegSide,
  height: kXferJpegSide,
  hint: '466×466,选进来会重编成圆屏 JPEG',
);

const XferSlot _bgJpeg = XferSlot(
  label: '背景图',
  prep: XferSlotPrep.roundJpeg,
  baseType: EBadgeFileType.jpeg,
  maxBytes: kXferSlotMaxBytes,
  width: kXferJpegSide,
  height: kXferJpegSide,
  hint: '466×466',
);

const XferSlot _tearBadge = XferSlot(
  label: '徽章画面',
  prep: XferSlotPrep.roundJpeg,
  baseType: EBadgeFileType.jpeg,
  maxBytes: kXferSlotMaxBytes,
  width: kXferJpegSide,
  height: kXferJpegSide,
  hint: '466×466',
);

const XferSlot _tearCover = XferSlot(
  label: '封面画面',
  prep: XferSlotPrep.roundJpeg,
  baseType: EBadgeFileType.jpeg,
  maxBytes: kXferSlotMaxBytes,
  width: kXferJpegSide,
  height: kXferJpegSide,
  hint: '466×466',
);

const XferSlot _tearStrip = XferSlot(
  label: '撕裂条',
  prep: XferSlotPrep.roundJpeg,
  baseType: EBadgeFileType.jpeg,
  maxBytes: kXferSlotMaxBytes,
  width: kXferTearStripW,
  height: kXferTearStripH,
  hint: '164×466 长条,居中裁切、不做圆屏遮罩',
);

const XferSlot _tearResult = XferSlot(
  label: '半撕结果',
  prep: XferSlotPrep.roundJpeg,
  baseType: EBadgeFileType.jpeg,
  maxBytes: kXferSlotMaxBytes,
  width: kXferJpegSide,
  height: kXferJpegSide,
  hint: '466×466',
);

const XferSlot _video = XferSlot(
  label: '视频',
  prep: XferSlotPrep.video,
  baseType: EBadgeFileType.video,
  maxBytes: kXferSlotMaxBytes,
  hint: 'mp4/mov/mkv/webm/avi/gif;转成 368 或 480 的 MJPEG AVI',
);

const XferSlot _petA = XferSlot(
  label: '视频 A',
  prep: XferSlotPrep.video,
  baseType: EBadgeFileType.video,
  maxBytes: kXferPetFileMaxBytes,
  hint: '单段 ≤5 MiB',
);

const XferSlot _petB = XferSlot(
  label: '视频 B',
  prep: XferSlotPrep.video,
  baseType: EBadgeFileType.video,
  maxBytes: kXferPetFileMaxBytes,
  hint: '单段 ≤5 MiB',
);

// ── 7 张卡对应的规格(命名常量,路由表按名字引用,不按下标)──────────────

/// 0x80 星语:JSON(id0) + 可选字体(id1)。
const EBadgeXferSpec kXferSpecStar = EBadgeXferSpec(
  pkgType: EBadgePkgType.starWords,
  title: '星语',
  transport: XferTransport.ble,
  transportReason: 'BLE 通道',
  doc: '星语配置，可附带字体。',
  variants: [
    XferVariant(label: '仅配置', slots: [_jsonStar]),
    XferVariant(label: '配置 + 字体', slots: [_jsonStar, _fontStar]),
  ],
);

/// 0x81 静态图片:一张 JPEG。
const EBadgeXferSpec kXferSpecStill = EBadgeXferSpec(
  pkgType: EBadgePkgType.stillImage,
  title: '静态图片',
  transport: XferTransport.ble,
  transportReason: 'BLE 通道',
  doc: '一张 466×466 圆屏图片。',
  variants: [
    XferVariant(label: '单张', slots: [_stillJpeg]),
  ],
);

/// 0x82 动态视频:一段 AVI(MJPEG,帧是 YUV420 JPEG)。
const EBadgeXferSpec kXferSpecVideo = EBadgeXferSpec(
  pkgType: EBadgePkgType.dynVideo,
  title: '动态视频',
  transport: XferTransport.wifi,
  transportReason: 'Wi-Fi 通道',
  doc: '一段视频，边长为 368 或 480。',
  variants: [
    XferVariant(label: '单段', slots: [_video]),
  ],
);

/// 0x83 应援·纯色:JSON(id0) + 可选字体(id1)。
const EBadgeXferSpec kXferSpecTextSolid = EBadgeXferSpec(
  pkgType: EBadgePkgType.textSolid,
  title: '应援·纯色',
  transport: XferTransport.ble,
  transportReason: 'BLE 通道',
  doc: '纯色底应援文字，可附带字体。',
  variants: [
    XferVariant(label: '仅配置', slots: [_jsonCheer]),
    XferVariant(label: '配置 + 字体', slots: [_jsonCheer, _fontCheer]),
  ],
);

/// 0x84 应援·背景图:NUM2 = json+jpeg;NUM3 = json+font+jpeg。
const EBadgeXferSpec kXferSpecTextImage = EBadgeXferSpec(
  pkgType: EBadgePkgType.textImage,
  title: '应援·背景图',
  transport: XferTransport.ble,
  transportReason: 'BLE 通道',
  doc: '应援文字 + 背景图。',
  variants: [
    XferVariant(label: '配置 + 背景图', slots: [_jsonCheer, _bgJpeg]),
    XferVariant(
        label: '配置 + 字体 + 背景图', slots: [_jsonCheer, _fontCheer, _bgJpeg]),
  ],
);

/// 0x85 撕拉吧唧:全 JPEG,槽位随 NUM 变。
const EBadgeXferSpec kXferSpecTear = EBadgeXferSpec(
  pkgType: EBadgePkgType.tearBadge,
  title: '撕拉吧唧',
  transport: XferTransport.ble,
  transportReason: 'BLE 通道（设备强制）',
  doc: '撕拉玩法素材（仅 BLE）。',
  variants: [
    XferVariant(label: '仅徽章 (NUM=1)', slots: [_tearBadge]),
    XferVariant(label: '徽章 + 半撕结果 (NUM=2)', slots: [_tearBadge, _tearResult]),
    XferVariant(
        label: '徽章 + 封面 + 撕裂条 (NUM=3)',
        slots: [_tearBadge, _tearCover, _tearStrip]),
    XferVariant(
        label: '四件套 (NUM=4)',
        slots: [_tearBadge, _tearCover, _tearStrip, _tearResult]),
  ],
);

/// 0x86 萌宠:两段 AVI(A、B)。
const EBadgeXferSpec kXferSpecPet = EBadgeXferSpec(
  pkgType: EBadgePkgType.petVideo,
  title: '萌宠视频',
  transport: XferTransport.wifi,
  transportReason: 'Wi-Fi 通道',
  doc: '萌宠动画 A + B 两段。',
  batchMaxBytes: kXferPetBatchMaxBytes,
  variants: [
    XferVariant(label: 'A + B', slots: [_petA, _petB]),
  ],
);

/// 全部规格,按界面上的展示顺序(画面类 → 文字类 → 互动类)。
const List<EBadgeXferSpec> kEBadgeXferSpecs = [
  kXferSpecStill,
  kXferSpecVideo,
  kXferSpecStar,
  kXferSpecTextSolid,
  kXferSpecTextImage,
  kXferSpecTear,
  kXferSpecPet,
];

/// 按包号取规格;认不出返回 null。
EBadgeXferSpec? ebadgeXferSpecFor(int pkgType) {
  for (final spec in kEBadgeXferSpecs) {
    if (spec.pkgType == pkgType) return spec;
  }
  return null;
}

/// 人读的字节数。
String ebadgeBytesText(int n) {
  if (n < 1024) return '${n}B';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)}KiB';
  return '${(n / (1024 * 1024)).toStringAsFixed(2)}MiB';
}
