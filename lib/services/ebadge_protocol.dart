/// eBadge 设备通讯协议 —— 纯编解码层。
///
/// 依据：设备端工程 `eBadge_8773g_8711f_zt/app/ziyew/proto/ebadge_cmd.h`
/// （基线 V1.3 + V1.5/V1.6 多文件批 + 2026-09/10/11 本地修订；即 wiki
/// `eBadge设备通讯协议.md` 的 V1.7 口径）。**代码是唯一权威**：wiki 在 AP IP /
/// SSID 规则等细节上滞后于固件。
///
/// 与 APP 旧实现（V1.3）的三处硬切，升级固件时必须同步，否则症状很隐蔽：
///
/// 1. **文件身份 = 定长 16B 原始 MD5 内容摘要**（不是文件名、不是 32 字符 hex）。
///    0x02/0x08/0x0A/0x10/0x0E/0x15/0xE0/0xE5 全线统一；PEER_NAME 是显示名，
///    仍是 UTF-8。
/// 2. **Offer 的 TYPE 是功能包号 0x80–0x86**，数据面 14B EBXF 头里才是基础类型
///    （jpeg=0x01 / json=0x09 / mjpeg=0x08…）。两层刻意分开。
/// 3. **数据面 14B EBXF（无 version、无 name，含 file_id）+ 多文件批**；
///    EBXR 极性 `0x00=成功`。旧的 40B 头会被读成 `file_id=1` 直接拒。
///
/// 另有两条"不通就完全不可用"的链路约定，见 [EBadgeCmd] 的 F 组与本文件末尾
/// [kEBadgeAuthWindow]：设备在 GAP 连上后 3 秒内必须收到 F3 成功，否则断开；
/// 未登录链路除 F0/F4 外全部回 `0x04 RESULT=NOT_READY`。
///
/// 纯函数 + 常量，无 BLE 依赖，可直接单测。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

// ---------------------------------------------------------------------------
// GATT
// ---------------------------------------------------------------------------

/// eBadge 私有服务与收发特征。RX/TX 是**站在设备视角**命名的：RX 是设备接收端
/// = app 要写的那根；TX 是设备发送端 = app 订阅 notify 的那根。
class EBadgeGatt {
  EBadgeGatt._();

  static const String service = 'f48affc0-f69a-11e8-8eb2-f2801f1b9fd1';

  /// H→D：app 写入（Write / Write Without Response）。
  static const String rxWrite = 'f48affc1-f69a-11e8-8eb2-f2801f1b9fd1';

  /// D→H：app 订阅 notify。连接后**必须**使能。
  static const String txNotify = 'f48affc2-f69a-11e8-8eb2-f2801f1b9fd1';

  /// 设备侧扩展的可读特征（探活用，协议未强制）。
  static const String status = 'f48affc3-f69a-11e8-8eb2-f2801f1b9fd1';
}

// ---------------------------------------------------------------------------
// 帧结构
// ---------------------------------------------------------------------------

const int kEBadgeVersion = 0x01;

/// 帧头第 3 字节固定量：只是"随后 2 字节为参数区长度"的标记。
const int kEBadgeParamsLengthMarker = 0x80;

/// 帧头长度：ver(1) + cmd(1) + 0x80(1) + params_len(2)。
const int kEBadgeHeaderLength = 5;

/// 参数区上限。设备侧 `EBADGE_PARAMS_MAX = 512`，超了会被判坏帧并重新同步。
const int kEBadgeParamsMax = 512;

/// GAP 连上后设备给的认证窗口（毫秒）。窗口内没收到 F3 成功就断链。
const Duration kEBadgeAuthWindow = Duration(milliseconds: 3000);

// ---------------------------------------------------------------------------
// 命令表
// ---------------------------------------------------------------------------

/// eBadge 命令字节。`h2d` = App 写 RX，`d2h` = 设备 TX Notify。
class EBadgeCmd {
  EBadgeCmd._();

  // 基础
  static const int h2dSetTime = 0x01;
  static const int h2dSendFile = 0x02;
  static const int h2dSendMsg = 0x03;
  static const int d2hResult = 0x04;
  static const int d2hCtrlCamera = 0x05;
  static const int h2dSetName = 0x06;
  static const int h2dSysInfo = 0x07; // 查询与上报同号

  // 同屏预览（Wi-Fi 图片流）
  static const int h2dJpgStreamOffer = 0x08;
  static const int d2hJpgStreamDecision = 0x09;

  // BLE 传文件（控制面；数据面 GATT 0x0C 或 L2CAP CoC）
  static const int h2dBtOffer = 0x0A;
  static const int d2hBtDecision = 0x0B;
  static const int h2dBtData = 0x0C;
  static const int d2hBtProgress = 0x0D;
  static const int d2hBtDone = 0x0E;
  static const int d2hBtFail = 0x0F;

  // Wi-Fi 传文件（SoftAP + TCP）
  static const int h2dTransferOffer = 0x10;
  static const int d2hTransferDecision = 0x11;
  static const int h2dGetApInfo = 0x12;
  static const int d2hApInfo = 0x13;
  static const int d2hTransferProgress = 0x14;
  static const int d2hTransferDone = 0x15;
  static const int d2hTransferFail = 0x16;

  // 状态查询
  static const int h2dGetBattery = 0x17;
  static const int d2hBattery = 0x18;
  static const int h2dGetStorage = 0x19;
  static const int d2hStorageInfo = 0x1A;
  static const int d2hScreenOffTime = 0x1B;
  static const int h2dGetScreenOff = 0x1C;
  static const int h2dSetScreenOff = 0x1D;

  // 素材切换/上报
  static const int h2dAssetSwitch = 0x1E;
  static const int d2hAssetReport = 0x1F;

  // 星语下发状态
  static const int h2dGetStarWords = 0x20;
  static const int d2hStarWordsInfo = 0x21;

  // 8711F 固件升级（号段 = 文件传输 + 0xD0）
  static const int h2dOtaOffer = 0xE0;
  static const int d2hOtaDecision = 0xE1;
  static const int d2hOtaProgress = 0xE4;
  static const int d2hOtaDone = 0xE5;
  static const int d2hOtaFail = 0xE6;

  // 绑定 / 登录 / 维护
  static const int h2dBindOffer = 0xF0;
  static const int d2hBindConfirm = 0xF1;
  static const int h2dTokenEcho = 0xF2;
  static const int d2hBindResult = 0xF3;
  static const int h2dLogin = 0xF4;
  static const int h2dUnbind = 0xF5;
  static const int h2dClearData = 0xF6;
  static const int h2dFactoryReset = 0xF7;

  /// 协议外私有调试通道。设备端 `EB_CMD_DEBUG`。
  static const int h2dDebug = 0xFF;

  /// 协议保留段：0x22–0x2F 未定义。0x05–0x07 / 0x0A–0x0F / 0x1B–0x21 已被
  /// V1.5/V1.6 与本地修订分配，不再是保留段（V1.3 时代的判断要反过来读）。
  static bool isReserved(int cmd) => cmd >= 0x22 && cmd <= 0x2F;

  /// 是否需要登录（设备端门禁：未登录只放行 F0/F2/F4 与 0x0A–0x10）。
  static bool requiresLogin(int cmd) {
    if (cmd == h2dBindOffer || cmd == h2dLogin) return false;
    if (cmd >= h2dBtOffer && cmd <= h2dTransferOffer) return false;
    return true;
  }

  static String name(int cmd) => switch (cmd) {
        h2dSetTime => 'SET_TIME',
        h2dSendFile => 'SEND_FILE',
        h2dSendMsg => 'SEND_MSG',
        d2hResult => 'RESULT',
        d2hCtrlCamera => 'CTRL_CAMERA',
        h2dSetName => 'SET_NAME',
        h2dSysInfo => 'SYS_INFO',
        h2dJpgStreamOffer => 'STREAM_OFFER',
        d2hJpgStreamDecision => 'STREAM_DECISION',
        h2dBtOffer => 'BT_OFFER',
        d2hBtDecision => 'BT_DECISION',
        h2dBtData => 'BT_DATA',
        d2hBtProgress => 'BT_PROGRESS',
        d2hBtDone => 'BT_DONE',
        d2hBtFail => 'BT_FAIL',
        h2dTransferOffer => 'XFER_OFFER',
        d2hTransferDecision => 'XFER_DECISION',
        h2dGetApInfo => 'GET_AP_INFO',
        d2hApInfo => 'AP_INFO',
        d2hTransferProgress => 'XFER_PROGRESS',
        d2hTransferDone => 'XFER_DONE',
        d2hTransferFail => 'XFER_FAIL',
        h2dGetBattery => 'GET_BATTERY',
        d2hBattery => 'BATTERY',
        h2dGetStorage => 'GET_STORAGE',
        d2hStorageInfo => 'STORAGE_INFO',
        d2hScreenOffTime => 'SCREEN_OFF_TIME',
        h2dGetScreenOff => 'GET_SCREEN_OFF',
        h2dSetScreenOff => 'SET_SCREEN_OFF',
        h2dAssetSwitch => 'ASSET_SWITCH',
        d2hAssetReport => 'ASSET_REPORT',
        h2dGetStarWords => 'GET_STAR_WORDS',
        d2hStarWordsInfo => 'STAR_WORDS_INFO',
        h2dOtaOffer => 'OTA_OFFER',
        d2hOtaDecision => 'OTA_DECISION',
        d2hOtaProgress => 'OTA_PROGRESS',
        d2hOtaDone => 'OTA_DONE',
        d2hOtaFail => 'OTA_FAIL',
        h2dBindOffer => 'BIND_OFFER',
        d2hBindConfirm => 'BIND_CONFIRM',
        h2dTokenEcho => 'TOKEN_ECHO',
        d2hBindResult => 'BIND_RESULT',
        h2dLogin => 'LOGIN',
        h2dUnbind => 'UNBIND',
        h2dClearData => 'CLEAR_DATA',
        h2dFactoryReset => 'FACTORY_RESET',
        h2dDebug => 'DEBUG',
        _ => isReserved(cmd) ? 'RESERVED' : 'UNKNOWN',
      };
}

// ---------------------------------------------------------------------------
// TLV type 表 —— 按命令分组（§2.4：type 在该命令上下文内解释）
// ---------------------------------------------------------------------------

/// 0x01 SET_TIME
abstract class EBadgeTlvSetTime {
  static const int dateTime = 0x01; // len=8
}

/// 0x02 SEND_FILE
abstract class EBadgeTlvSendFile {
  static const int digest = 0x01; // 定长 16B 原始 MD5
  static const int fileType = 0x02; // 基础类型
  static const int fileDate = 0x03; // ≤23B UTF-8（可选）
  static const int fileLength = 0x04; // uint32 LE，必填
}

/// 0x03 SEND_MSG
abstract class EBadgeTlvSendMsg {
  static const int appName = 0x01;
  static const int title = 0x02;
  static const int text = 0x03;
  static const int date = 0x04;
}

/// 0x04 RESULT
abstract class EBadgeTlvResult {
  static const int resultCmd = 0x01;
  static const int resultCode = 0x02;
}

/// 0x05 CTRL_CAMERA（D→H）
abstract class EBadgeTlvCamera {
  static const int cmd = 0x01; // 1 拍照 / 2 倒计时(设备本地武装) / 3 录 / 4 停 / 5 退出
}

/// 0x06 SET_NAME
abstract class EBadgeTlvSetName {
  static const int name = 0x01; // 定长 16B
}

/// 0x07 SYS_INFO（D→H 上报）
abstract class EBadgeTlvSysInfo {
  static const int name = 0x01; // 16B
  static const int sn = 0x02; // 20B
  static const int hwVersion = 0x03; // u16 LE
  static const int swVersion = 0x04; // 3B：major/minor/patch
  static const int mac = 0x05; // 6B，MSB 在前
  static const int productModel = 0x06; // ASCII
  static const int wifiSwVersion = 0x07; // 2B：major/minor
}

/// 0x08 STREAM_OFFER
abstract class EBadgeTlvStreamOffer {
  static const int name = 0x01; // 可选，16B 原始 MD5（仅日志）
  static const int type = 0x02; // 必须 0x04
  static const int fps = 0x03; // u8
}

/// 0x09 STREAM_DECISION
abstract class EBadgeTlvStreamDecision {
  static const int decision = 0x01; // 0/1/2(协商)
  static const int reason = 0x02;
  static const int fps = 0x03;
}

/// 0x0A BT_OFFER（同 0x10 结构）
abstract class EBadgeTlvBtOffer {
  static const int name = 0x01; // 16B 原始 MD5（末文件）
  static const int type = 0x02; // 功能包 0x80–0x86
  static const int num = 0x03; // u8
  static const int size = 0x04; // u32，批总长
  static const int isVip = 0x05;
  static const int from = 0x06; // 0=APP / 1=设备
  static const int peerName = 0x07; // UTF-8 ≤23B
}

/// 0x0B BT_DECISION
abstract class EBadgeTlvBtDecision {
  static const int decision = 0x01;
  static const int reason = 0x02;
  static const int pkgSize = 0x03; // u16 LE
}

/// 0x0C BT_DATA
abstract class EBadgeTlvBtData {
  static const int fileHead = 0x01; // 14B EBXF，仅每文件首包
  static const int offset = 0x02; // u32 LE
  static const int data = 0x03;
}

/// 0x0D BT_PROGRESS
abstract class EBadgeTlvBtProgress {
  static const int recv = 0x01;
  static const int total = 0x02;
  static const int win = 0x03; // 仅 CoC
}

/// 0x0E BT_DONE
abstract class EBadgeTlvBtDone {
  static const int fileNum = 0x01;
  static const int size = 0x02;
  static const int name = 0x03; // 可选 16B 原始 MD5
  static const int flags = 0x04; // bit0 = 已存在
}

/// 0x0F BT_FAIL
abstract class EBadgeTlvBtFail {
  static const int reason = 0x01;
  static const int detail = 0x02;
}

/// 0x10 XFER_OFFER
abstract class EBadgeTlvOffer {
  static const int name = 0x01;
  static const int type = 0x02;
  static const int num = 0x03;
  static const int size = 0x04;
  static const int isVip = 0x05;
  static const int from = 0x06;
  static const int peerName = 0x07;
}

/// 0x11 XFER_DECISION
abstract class EBadgeTlvDecision {
  static const int decision = 0x01; // 0/1/2(超时)
  static const int reason = 0x02;
}

/// 0x13 AP_INFO
abstract class EBadgeTlvApInfo {
  static const int ssid = 0x01;
  static const int password = 0x02;
  static const int channel = 0x03;
  static const int ipv4 = 0x04;
  static const int port = 0x05;
  static const int proto = 0x06;
  static const int security = 0x07;
}

/// 0x14 XFER_PROGRESS
abstract class EBadgeTlvProgress {
  static const int recv = 0x01;
  static const int total = 0x02;
}

/// 0x15 XFER_DONE
abstract class EBadgeTlvDone {
  static const int fileNum = 0x01; // u8（**不再是 file_id u16**）
  static const int size = 0x02;
  static const int name = 0x03; // 可选 16B 原始 MD5
}

/// 0x16 XFER_FAIL
abstract class EBadgeTlvFail {
  static const int reason = 0x01;
  static const int detail = 0x02;
}

/// 0x18 BATTERY
abstract class EBadgeTlvBattery {
  static const int percent = 0x01;
  static const int charge = 0x02;
}

/// 0x1A STORAGE_INFO
abstract class EBadgeTlvStorage {
  static const int total = 0x01;
  static const int free = 0x02;
  static const int wpCount = 0x03;
  static const int wpUsed = 0x04;
  static const int fsMargin = 0x05;
}

/// 0x1B / 0x1C / 0x1D 熄屏时间
abstract class EBadgeTlvScreenOff {
  static const int seconds = 0x01; // u32 LE 秒
}

/// 0x1E / 0x1F 素材
abstract class EBadgeTlvAsset {
  static const int md5 = 0x01; // 16B 原始 MD5
  static const int type = 0x02; // 0x1E 里的可选提示
}

/// 0x21 STAR_WORDS_INFO
abstract class EBadgeTlvStar {
  static const int present = 0x01;
  static const int constellation = 0x02;
  static const int dateFrom = 0x03;
  static const int dateTo = 0x04;
  static const int days = 0x05;
  static const int dateToday = 0x06;
  static const int todayHit = 0x07;
  static const int jsonMd5 = 0x08;
  static const int fontPresent = 0x09;
  static const int screenOn = 0x0A;
}

/// 0xE0 OTA_OFFER —— **沿用 V1.4 布局**：0x03=SIZE、0x04=CRC32。
/// 注意与 0x10 的 0x03=NUM/0x04=SIZE 不同，两条命令各自解释自己的 type。
abstract class EBadgeTlvOtaOffer {
  static const int name = 0x01; // 16B 原始 MD5
  static const int type = 0x02; // 必须 0x06 BIN
  static const int size = 0x03; // u32
  static const int crc32 = 0x04; // u32
}

/// 0xE1 OTA_DECISION
abstract class EBadgeTlvOtaDecision {
  static const int decision = 0x01;
  static const int reason = 0x02;
}

/// 0xE4 OTA_PROGRESS
abstract class EBadgeTlvOtaProgress {
  static const int recv = 0x01;
  static const int total = 0x02;
}

/// 0xE5 OTA_DONE —— 0x01 不用（没有 file_id 概念）。
abstract class EBadgeTlvOtaDone {
  static const int size = 0x02; // u32，必选
  static const int name = 0x03; // 16B 原始 MD5
}

/// 0xE6 OTA_FAIL
abstract class EBadgeTlvOtaFail {
  static const int reason = 0x01;
  static const int detail = 0x02;
}

/// 0xF0–0xF7 绑定组
abstract class EBadgeTlvBind {
  static const int offerToken = 0x01; // F0
  static const int confirmDecision = 0x01; // F1
  static const int confirmToken = 0x02; // F1
  static const int confirmReason = 0x03; // F1
  static const int echoToken = 0x01; // F2
  static const int resultStatus = 0x01; // F3
  static const int loginToken = 0x01; // F4
}

/// 0xFF DEBUG
abstract class EBadgeTlvDebug {
  static const int subcmd = 0x01; // len=1
  static const int valueBase = 0x02;
}

// ---------------------------------------------------------------------------
// 枚举与码表
// ---------------------------------------------------------------------------

/// 0x04 通用结果码（`0x00` = 成功）。
abstract class EBadgeResultCode {
  static const int succeed = 0x00;
  static const int failed = 0x01;
  static const int notReady = 0x02;
  static const int busy = 0x03;

  static String name(int v) => switch (v) {
        succeed => 'SUCCEED',
        failed => 'FAILED',
        notReady => 'NOT_READY',
        busy => 'BUSY',
        _ => 'UNKNOWN(0x${v.toRadixString(16)})',
      };
}

/// 0xF3 绑定/登录结果（极性与通用结果码一致：0=成功）。
abstract class EBadgeBindResult {
  static String name(int v) => switch (v) {
        0x00 => 'SUCCEED',
        0x01 => 'FAILED',
        _ => 'UNKNOWN(0x${v.toRadixString(16)})',
      };
}

/// §2.6 传图错误码。
abstract class EBadgeXferError {
  static const int userReject = 0x01;
  static const int userTimeout = 0x02;
  static const int storageFull = 0x03;
  static const int fmtUnsupported = 0x04;
  static const int tooLarge = 0x05;
  static const int apStart = 0x06;
  static const int staTimeout = 0x07;
  static const int ioTimeout = 0x08;
  static const int verify = 0x09;
  static const int busy = 0x0A;
  static const int cancelled = 0x0B;
  static const int alreadyExist = 0x0C;
  static const int fontGlyphMissing = 0x0D;
  static const int lowBattery = 0x0E;

  static String name(int v) => switch (v) {
        userReject => 'USER_REJECT',
        userTimeout => 'USER_TIMEOUT',
        storageFull => 'STORAGE_FULL',
        fmtUnsupported => 'FMT_UNSUPPORTED',
        tooLarge => 'TOO_LARGE',
        apStart => 'AP_START',
        staTimeout => 'STA_TIMEOUT',
        ioTimeout => 'IO_TIMEOUT',
        verify => 'VERIFY',
        busy => 'BUSY',
        cancelled => 'CANCELLED',
        alreadyExist => 'ALREADY_EXIST',
        fontGlyphMissing => 'FONT_GLYPH_MISSING',
        lowBattery => 'LOW_BATTERY',
        _ => 'UNKNOWN(0x${v.toRadixString(16)})',
      };

  /// 给用户的一句话建议 —— 有些错误原样重试没有意义。
  static String hint(int v) => switch (v) {
        storageFull => '设备空间不足，先删素材或换更小的文件',
        tooLarge => '超过设备上限（单文件 2 MiB）',
        fmtUnsupported => '设备不接受该功能包类型',
        busy => '设备正有别的会话（传文件/同屏/OTA），等一下再试',
        alreadyExist => '设备已持有该素材，未传正文',
        fontGlyphMissing => '随发字库缺字形，需换字体重新下发',
        lowBattery => '设备电量低于 30% 且未充电，充电后重试',
        _ => '',
      };
}

/// §2.7 基础文件类型（数据面 14B 头里填这一层）。
abstract class EBadgeFileType {
  static const int unspecified = 0x00;
  static const int jpeg = 0x01;
  static const int png = 0x02;
  static const int gif = 0x03;
  static const int jpegStream = 0x04;
  static const int video = 0x05;
  static const int bin = 0x06;
  static const int text = 0x07;
  static const int mjpeg = 0x08;
  static const int json = 0x09;
  static const int font = 0x0a;

  /// 数据面 14B 头允许的基础类型（0x00/0x04/≥0x80 非法）。
  static bool legalInHeader(int v) =>
      (v >= jpeg && v <= gif) || (v >= video && v <= font);

  static String name(int v) => switch (v) {
        unspecified => 'UNSPECIFIED',
        jpeg => 'JPEG',
        png => 'PNG',
        gif => 'GIF',
        jpegStream => 'JPEG_STREAM',
        video => 'VIDEO',
        bin => 'BIN',
        text => 'TEXT',
        mjpeg => 'MJPEG',
        json => 'JSON',
        font => 'FONT',
        _ => 'UNKNOWN(0x${v.toRadixString(16)})',
      };
}

/// §2.7 功能包类型 —— Offer 的 TYPE 填这一层。
abstract class EBadgePkgType {
  static const int starWords = 0x80;
  static const int stillImage = 0x81;
  static const int dynVideo = 0x82;
  static const int textSolid = 0x83;
  static const int textImage = 0x84;
  static const int tearBadge = 0x85;
  static const int petVideo = 0x86;

  static bool isValid(int v) => v >= starWords && v <= petVideo;

  static String name(int v) => switch (v) {
        starWords => '星语',
        stillImage => '静态图片',
        dynVideo => '动态视频',
        textSolid => '应援·纯色',
        textImage => '应援·背景图',
        tearBadge => '撕拉吧唧',
        petVideo => '萌宠视频',
        _ => 'UNKNOWN(0x${v.toRadixString(16)})',
      };

  /// 该功能包内**第 [slot] 槽**的数据面基础类型（组 14B 头用）。
  ///
  /// 逐槽不同，不是按包一刀切：0x80 是 JSON + FONT，0x84 的 NUM=3 中间夹一件
  /// 字体，0x86 两段都是 AVI。镜像固件 `resource/asset_rules.c` 的
  /// `asset_slot_base_type()`。
  ///
  /// **0x86 是 AVI 不是 MJPEG**：固件自 2026-09-18 起把萌宠两段都按通用 VIDEO
  /// 收（`asset_rules.c:105-109` 原话 "not the MJPEG wallpaper codec"），而
  /// `ebadge_cmd.h` 的布局注释还写着 mjpeg —— 以代码为准。
  static int slotBaseType(int pkg, int num, int slot) => switch (pkg) {
        starWords ||
        textSolid =>
          slot == 0 ? EBadgeFileType.json : EBadgeFileType.font,
        textImage => slot == 0
            ? EBadgeFileType.json
            : (num == 2
                ? EBadgeFileType.jpeg
                : (slot == 1 ? EBadgeFileType.font : EBadgeFileType.jpeg)),
        dynVideo || petVideo => EBadgeFileType.video,
        stillImage || tearBadge => EBadgeFileType.jpeg,
        _ => EBadgeFileType.unspecified,
      };

  /// 该功能包内每个成员的数据面基础类型（用于组 14B 头）。
  ///
  /// 只在「NUM 取 [typicalNum]」这一种组合下有意义；NUM 可变的包请直接用
  /// [slotBaseType] 逐槽取。
  static int memberType(int pkg) => slotBaseType(pkg, typicalNum(pkg), 0);

  /// 常见成员数（UI 默认值；实际以 Offer 的 NUM 为准）。
  static int typicalNum(int pkg) => switch (pkg) {
        tearBadge => 3,
        starWords || textImage || petVideo => 2,
        textSolid => 1,
        _ => 1,
      };
}

/// decision 取值。0x11 的 2 = 超时，0x09 的 2 = 协商。
abstract class EBadgeDecision {
  static const int reject = 0;
  static const int accept = 1;
  static const int timeout = 2;
  static const int negotiate = 2;

  static String name(int v) => switch (v) {
        reject => 'REJECT',
        accept => 'ACCEPT',
        timeout => 'TIMEOUT',
        _ => 'UNKNOWN($v)',
      };

  static String nameForStream(int v) => switch (v) {
        reject => 'REJECT',
        accept => 'ACCEPT',
        negotiate => 'NEGOTIATE',
        _ => 'UNKNOWN($v)',
      };
}

/// 0x18 charge 取值。
abstract class EBadgeChargeState {
  static const int notCharging = 0;
  static const int charging = 1;
  static const int full = 2;

  static String name(int v) => switch (v) {
        notCharging => 'NOT_CHARGING',
        charging => 'CHARGING',
        full => 'FULL',
        _ => 'UNKNOWN($v)',
      };
}

/// 0x05 圆屏遥控取值。
abstract class EBadgeCameraCmd {
  static const int shot = 1;
  static const int countdown = 2; // 设备本地武装 5s 后自行发 1，**从不上行**
  static const int recStart = 3;
  static const int recStop = 4;
  static const int exit = 5;

  static String name(int v) => switch (v) {
        shot => '拍照',
        countdown => '倒计时拍照',
        recStart => '开始录像',
        recStop => '停止录像',
        exit => '退出同屏',
        _ => 'UNKNOWN($v)',
      };
}

/// 长度与容量上限。
abstract class EBadgeLimits {
  /// 文件身份 = 16 个原始字节（MD5 摘要）。
  static const int digest = 16;

  /// 绑定 token 也是 16 原始字节。
  static const int token = 16;

  /// 设备名定长 16B（NUL 填充）。
  static const int deviceName = 16;

  static const int dateString = 23;
  static const int msgField = 23;
  static const int peerName = 23;
  static const int apSsid = 32;
  static const int apPassword = 63;
  static const int failDetail = 23;

  /// §2.9 文件系统元数据余量，定稿固定值。
  static const int fsMargin = 4096;

  /// 0x02 SEND_FILE 单文件上限（设备 EB_MAX_SEND_FILE_BYTES）。
  static const int sendFileMax = 64 * 1024;

  /// 数据面单文件上限：文档 2 MiB，固件批上限 5 MiB。
  static const int singleFileMax = 2 * 1024 * 1024;
  static const int batchMax = 5 * 1024 * 1024;

  /// 一次 Offer 的最大文件数（设备 XS_OFFER_NUM_MAX）。
  static const int numMax = 16;
}

/// 同屏预览帧率窗口与协商值。
const int kEBadgeStreamFpsMin = 1;
const int kEBadgeStreamFpsMax = 30;
const int kEBadgeStreamFpsPreferred = 15;

/// 熄屏时间四档（秒）。
abstract class EBadgeScreenOffTiers {
  static const int m30 = 1800;
  static const int h1 = 3600;
  static const int h2 = 7200;
  static const int h4 = 14400;

  static const List<int> all = [m30, h1, h2, h4];

  static String label(int seconds) => switch (seconds) {
        m30 => '30 分钟',
        h1 => '1 小时',
        h2 => '2 小时',
        h4 => '4 小时',
        _ => '$seconds 秒',
      };
}

/// 出厂默认绑定 token 的推导口令 —— **口令写在设备端源码里，全设备共用**。
/// 这里只存口令、在用到时现算摘要，避免把 16 字节常量抄进两份代码。
const String kEBadgeDefaultBindPassphrase = '@def*ziyew*ault&';

// ---------------------------------------------------------------------------
// MD5 与 CRC32
// ---------------------------------------------------------------------------

/// 16 字节原始 MD5 摘要 —— 文件身份、绑定 token、素材 MD5 全线共用这一形态。
Uint8List eBadgeMd5(List<int> data) =>
    Uint8List.fromList(crypto.md5.convert(data).bytes);

/// 出厂默认绑定 token（16B）。
Uint8List eBadgeDefaultBindToken() =>
    eBadgeMd5(utf8.encode(kEBadgeDefaultBindPassphrase));

/// 32 字符小写 hex —— 仅日志/UI 展示用，线上永远是原始字节。
String eBadgeHexDigest(Uint8List digest) =>
    digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// IEEE 802.3 CRC32（反射多项式 0xEDB88320）—— EBXF 头与 .bin 校验共用。
int eBadgeCrc32(List<int> data) {
  var crc = 0xFFFFFFFF;
  for (final b in data) {
    crc ^= b & 0xFF;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

// ---------------------------------------------------------------------------
// TLV / 帧
// ---------------------------------------------------------------------------

class EBadgeTlv {
  const EBadgeTlv(this.type, this.value);

  /// 用 u8 组一条 TLV（最常用）。
  EBadgeTlv.u8(this.type, int v) : value = Uint8List.fromList([v & 0xFF]);

  /// 用 u16 LE 组一条 TLV。
  EBadgeTlv.u16(this.type, int v)
      : value = Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

  /// 用 u32 LE 组一条 TLV。
  EBadgeTlv.u32(this.type, int v)
      : value = Uint8List.fromList([
          v & 0xFF,
          (v >> 8) & 0xFF,
          (v >> 16) & 0xFF,
          (v >> 24) & 0xFF,
        ]);

  final int type;
  final Uint8List value;

  int get encodedLength => 3 + value.length;

  @override
  String toString() =>
      'TLV(0x${type.toRadixString(16).padLeft(2, '0')}, ${value.length}B)';
}

class EBadgeFrame {
  EBadgeFrame({
    required this.ver,
    required this.cmd,
    required this.params,
    required this.tlvs,
    required this.raw,
  });

  final int ver;
  final int cmd;
  final Uint8List params;
  final List<EBadgeTlv> tlvs;
  final Uint8List raw;

  String get cmdName => EBadgeCmd.name(cmd);

  Uint8List? value(int type) {
    for (final t in tlvs) {
      if (t.type == type) return t.value;
    }
    return null;
  }

  /// 取一条定长要求的 TLV：不存在或长度不符都返回 null。
  Uint8List? valueExact(int type, int len) {
    final v = value(type);
    return (v != null && v.length == len) ? v : null;
  }

  bool get isResult => cmd == EBadgeCmd.d2hResult;

  @override
  String toString() =>
      'EBadgeFrame(ver=$ver, cmd=0x${cmd.toRadixString(16).padLeft(2, '0')} $cmdName, ${tlvs.length} TLV)';
}

enum EBadgeParseError {
  /// 字节数不足一个完整帧，继续等后续 notify。
  incomplete,

  /// ver 不是 0x01。
  badVersion,

  /// 帧头第 3 字节不是 0x80。
  badMarker,

  /// params_len 超过设备上限（512）。
  paramsTooLong,

  /// 某条 TLV 的 length 越过了参数区边界。
  tlvOverflow,
}

class EBadgeDecodeResult {
  const EBadgeDecodeResult.ok(this.frame, this.consumed) : error = null;
  const EBadgeDecodeResult.fail(this.error, this.consumed) : frame = null;

  final EBadgeFrame? frame;
  final EBadgeParseError? error;
  final int consumed;

  bool get isOk => frame != null;
}

/// 帧与 TLV 的编解码。所有多字节整数一律小端（§2.1）。
class EBadgeCodec {
  EBadgeCodec._();

  static Uint8List u8(int v) => Uint8List.fromList([v & 0xFF]);

  static Uint8List u16le(int v) =>
      Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

  static Uint8List u32le(int v) => Uint8List.fromList([
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ]);

  static Uint8List u64le(int v) => Uint8List.fromList([
        for (var i = 0; i < 8; i++) (v >> (8 * i)) & 0xFF,
      ]);

  static int readU16le(Uint8List b, [int o = 0]) => b[o] | (b[o + 1] << 8);

  static int readU32le(Uint8List b, [int o = 0]) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

  static int readU64le(Uint8List b, [int o = 0]) {
    var v = 0;
    for (var i = 7; i >= 0; i--) {
      v = (v << 8) | b[o + i];
    }
    return v;
  }

  /// UTF-8 编码并校验字节上限。超限抛 —— 静默截断会让设备收到半个 UTF-8。
  static Uint8List str(String s, int maxBytes, String field) {
    final bytes = Uint8List.fromList(utf8.encode(s));
    if (bytes.length > maxBytes) {
      throw ArgumentError.value(
        s,
        field,
        '${bytes.length} 字节超过协议上限 $maxBytes 字节（UTF-8 按字节计）',
      );
    }
    return bytes;
  }

  /// 按码点裁剪到字节上限（只用于名字来自协议管不到的地方，如 OTA 包名）。
  static String fitStr(String s, int maxBytes) {
    if (utf8.encode(s).length <= maxBytes) return s;
    final out = StringBuffer();
    var used = 0;
    for (final r in s.runes) {
      final n = utf8.encode(String.fromCharCode(r)).length;
      if (used + n > maxBytes) break;
      out.writeCharCode(r);
      used += n;
    }
    return out.toString();
  }

  /// 定长字段：UTF-8 编码后**恰为** [len] 字节，不足补 0x00。
  static Uint8List fixedStr(String s, int len, String field) {
    final bytes = utf8.encode(s);
    if (bytes.length > len) {
      throw ArgumentError.value(s, field, '${bytes.length} 字节超过定长 $len');
    }
    final out = Uint8List(len)..setRange(0, bytes.length, bytes);
    return out;
  }

  /// 拼一帧：`[ver, cmd, 0x80, params_len LE] + TLV`。
  static Uint8List encode(int cmd, List<EBadgeTlv> tlvs) {
    var paramsLen = 0;
    for (final t in tlvs) {
      paramsLen += t.encodedLength;
    }
    if (paramsLen > kEBadgeParamsMax) {
      throw ArgumentError.value(
        paramsLen,
        'paramsLen',
        '设备参数区上限 $kEBadgeParamsMax 字节',
      );
    }

    final out = Uint8List(kEBadgeHeaderLength + paramsLen);
    out[0] = kEBadgeVersion;
    out[1] = cmd & 0xFF;
    out[2] = kEBadgeParamsLengthMarker;
    out[3] = paramsLen & 0xFF;
    out[4] = (paramsLen >> 8) & 0xFF;

    var o = kEBadgeHeaderLength;
    for (final t in tlvs) {
      out[o++] = t.type & 0xFF;
      out[o++] = t.value.length & 0xFF;
      out[o++] = (t.value.length >> 8) & 0xFF;
      out.setRange(o, o + t.value.length, t.value);
      o += t.value.length;
    }
    return out;
  }

  static EBadgeDecodeResult decode(Uint8List buf) {
    if (buf.length < kEBadgeHeaderLength) {
      return const EBadgeDecodeResult.fail(EBadgeParseError.incomplete, 0);
    }
    if (buf[0] != kEBadgeVersion) {
      return const EBadgeDecodeResult.fail(EBadgeParseError.badVersion, 1);
    }
    if (buf[2] != kEBadgeParamsLengthMarker) {
      return const EBadgeDecodeResult.fail(EBadgeParseError.badMarker, 1);
    }

    final paramsLen = buf[3] | (buf[4] << 8);
    if (paramsLen > kEBadgeParamsMax) {
      // 超上限说明已经不同步了：整帧丢掉，让设备侧的重新同步对齐。
      return const EBadgeDecodeResult.fail(
        EBadgeParseError.paramsTooLong,
        kEBadgeHeaderLength,
      );
    }
    final total = kEBadgeHeaderLength + paramsLen;
    if (buf.length < total) {
      return const EBadgeDecodeResult.fail(EBadgeParseError.incomplete, 0);
    }

    final params = Uint8List.sublistView(buf, kEBadgeHeaderLength, total);
    final tlvs = <EBadgeTlv>[];
    var o = 0;
    while (o < params.length) {
      if (o + 3 > params.length) {
        return EBadgeDecodeResult.fail(EBadgeParseError.tlvOverflow, total);
      }
      final type = params[o];
      final len = params[o + 1] | (params[o + 2] << 8);
      if (o + 3 + len > params.length) {
        return EBadgeDecodeResult.fail(EBadgeParseError.tlvOverflow, total);
      }
      tlvs.add(EBadgeTlv(
        type,
        Uint8List.fromList(Uint8List.sublistView(params, o + 3, o + 3 + len)),
      ));
      o += 3 + len;
    }

    return EBadgeDecodeResult.ok(
      EBadgeFrame(
        ver: buf[0],
        cmd: buf[1],
        params: Uint8List.fromList(params),
        tlvs: tlvs,
        raw: Uint8List.fromList(Uint8List.sublistView(buf, 0, total)),
      ),
      total,
    );
  }

  static String hex(Uint8List b, {int? max}) {
    final limit = max ?? b.length;
    final shown = b.length <= limit ? b : Uint8List.sublistView(b, 0, limit);
    final s = shown
        .map((x) => x.toRadixString(16).toUpperCase().padLeft(2, '0'))
        .join(' ');
    return b.length <= limit ? s : '$s … (共 ${b.length}B)';
  }
}

// ---------------------------------------------------------------------------
// H→D 组包器
// ---------------------------------------------------------------------------

/// App → 设备 的命令组包。每个方法返回可直接写入 RX 的整帧。
class EBadgeRequest {
  EBadgeRequest._();

  /// 0x01 SET_TIME。星期 1=周一…7=周日（Dart 的 `weekday` 恰好同构）。
  static Uint8List setTime(DateTime when) {
    final v = Uint8List(8);
    v[0] = when.year & 0xFF;
    v[1] = (when.year >> 8) & 0xFF;
    v[2] = when.month;
    v[3] = when.day;
    v[4] = when.hour;
    v[5] = when.minute;
    v[6] = when.second;
    v[7] = when.weekday;
    return EBadgeCodec.encode(
      EBadgeCmd.h2dSetTime,
      [EBadgeTlv(EBadgeTlvSetTime.dateTime, v)],
    );
  }

  /// 0x02 SEND_FILE 的元数据帧。正文要在**同一 RX 流**紧跟裸字节写过去。
  ///
  /// [digest] 必须恰为 16 字节：固件对长度强校验，不符直接 RESULT FAILED。
  static Uint8List sendFileMeta({
    required Uint8List digest,
    required int fileType,
    required int length,
    String? date,
  }) {
    if (digest.length != EBadgeLimits.digest) {
      throw ArgumentError.value(digest.length, 'digest', '文件身份必须是 16 字节原始 MD5');
    }
    if (length <= 0 || length > EBadgeLimits.sendFileMax) {
      throw ArgumentError.value(
          length, 'length', 'SEND_FILE 正文 1..${EBadgeLimits.sendFileMax} 字节');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dSendFile, [
      EBadgeTlv(EBadgeTlvSendFile.digest, digest),
      EBadgeTlv.u8(EBadgeTlvSendFile.fileType, fileType),
      if (date != null)
        EBadgeTlv(EBadgeTlvSendFile.fileDate,
            EBadgeCodec.str(date, EBadgeLimits.dateString, 'date')),
      EBadgeTlv.u32(EBadgeTlvSendFile.fileLength, length),
    ]);
  }

  /// 0x03 SEND_MSG。
  static Uint8List sendMsg({
    required String appName,
    required String title,
    required String text,
    String? date,
  }) {
    return EBadgeCodec.encode(EBadgeCmd.h2dSendMsg, [
      EBadgeTlv(EBadgeTlvSendMsg.appName,
          EBadgeCodec.str(appName, EBadgeLimits.msgField, 'appName')),
      EBadgeTlv(EBadgeTlvSendMsg.title,
          EBadgeCodec.str(title, EBadgeLimits.msgField, 'title')),
      EBadgeTlv(EBadgeTlvSendMsg.text,
          EBadgeCodec.str(text, EBadgeLimits.msgField, 'text')),
      if (date != null)
        EBadgeTlv(EBadgeTlvSendMsg.date,
            EBadgeCodec.str(date, EBadgeLimits.dateString, 'date')),
    ]);
  }

  /// 0x08 JPG_STREAM_OFFER。
  ///
  /// [digest] 可选：设备只把它打进日志，不做会话关联也不回显；[fps] 建议留在
  /// 1..30 窗口内，超了设备会回 decision=2 协商 15。
  static Uint8List jpgStreamOffer({
    Uint8List? digest,
    required int fps,
  }) {
    if (fps < 1 || fps > 0xFF) {
      throw ArgumentError.value(fps, 'fps', 'fps 是 uint8，取值 1–255');
    }
    if (digest != null && digest.length != EBadgeLimits.digest) {
      throw ArgumentError.value(digest.length, 'digest', '必须 16 字节或留空');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dJpgStreamOffer, [
      if (digest != null) EBadgeTlv(EBadgeTlvStreamOffer.name, digest),
      EBadgeTlv.u8(EBadgeTlvStreamOffer.type, EBadgeFileType.jpegStream),
      EBadgeTlv.u8(EBadgeTlvStreamOffer.fps, fps),
    ]);
  }

  /// 0x10 TRANSFER_OFFER（V1.6 多文件批）。
  ///
  /// [digest] 是批次**末文件**的 16B 摘要；[size] 是批内所有正文之和；
  /// CRC 不在 Offer 里（每个文件的 14B 头自带）。
  static Uint8List transferOffer({
    required Uint8List digest,
    required int pkgType,
    required int num,
    required int size,
    int isVip = 0,
    int from = 0,
    String? peerName,
  }) =>
      _offer(
          EBadgeCmd.h2dTransferOffer,
          EBadgeTlvOffer.name,
          EBadgeTlvOffer.type,
          EBadgeTlvOffer.num,
          EBadgeTlvOffer.size,
          EBadgeTlvOffer.isVip,
          EBadgeTlvOffer.from,
          EBadgeTlvOffer.peerName,
          digest: digest,
          pkgType: pkgType,
          num: num,
          size: size,
          isVip: isVip,
          from: from,
          peerName: peerName);

  /// 0x0A BT_OFFER —— 与 0x10 结构相同，只是数据面走 BLE。
  static Uint8List btOffer({
    required Uint8List digest,
    required int pkgType,
    required int num,
    required int size,
    int isVip = 0,
    int from = 0,
    String? peerName,
  }) =>
      _offer(
          EBadgeCmd.h2dBtOffer,
          EBadgeTlvBtOffer.name,
          EBadgeTlvBtOffer.type,
          EBadgeTlvBtOffer.num,
          EBadgeTlvBtOffer.size,
          EBadgeTlvBtOffer.isVip,
          EBadgeTlvBtOffer.from,
          EBadgeTlvBtOffer.peerName,
          digest: digest,
          pkgType: pkgType,
          num: num,
          size: size,
          isVip: isVip,
          from: from,
          peerName: peerName);

  static Uint8List _offer(
    int cmd,
    int tName,
    int tType,
    int tNum,
    int tSize,
    int tVip,
    int tFrom,
    int tPeer, {
    required Uint8List digest,
    required int pkgType,
    required int num,
    required int size,
    required int isVip,
    required int from,
    required String? peerName,
  }) {
    if (digest.length != EBadgeLimits.digest) {
      throw ArgumentError.value(digest.length, 'digest', '必须 16 字节原始 MD5');
    }
    if (!EBadgePkgType.isValid(pkgType)) {
      throw ArgumentError.value(pkgType, 'pkgType', '必须是功能包 0x80–0x86');
    }
    if (num < 1 || num > EBadgeLimits.numMax) {
      throw ArgumentError.value(num, 'num', '1..${EBadgeLimits.numMax}');
    }
    if (size <= 0 || size > EBadgeLimits.batchMax) {
      throw ArgumentError.value(size, 'size', '1..${EBadgeLimits.batchMax} 字节');
    }
    return EBadgeCodec.encode(cmd, [
      EBadgeTlv(tName, digest),
      EBadgeTlv.u8(tType, pkgType),
      EBadgeTlv.u8(tNum, num),
      EBadgeTlv.u32(tSize, size),
      EBadgeTlv.u8(tVip, isVip & 0xFF),
      if (from != 0) EBadgeTlv.u8(tFrom, from),
      if (peerName != null && peerName.isNotEmpty)
        EBadgeTlv(tPeer,
            EBadgeCodec.str(peerName, EBadgeLimits.peerName, 'peerName')),
    ]);
  }

  /// 0x0C BT_DATA：一个文件的**首包**带 [fileHead]（14B EBXF），后续包不带；
  /// [offset] 是文件内偏移，每文件从 0 起。
  static Uint8List btData({
    Uint8List? fileHead,
    required int offset,
    required Uint8List data,
  }) {
    if (fileHead != null && fileHead.length != EBadgeXferHeader.length) {
      throw ArgumentError.value(fileHead.length, 'fileHead',
          'EBXF 头固定 ${EBadgeXferHeader.length} 字节');
    }
    if (data.isEmpty) {
      throw ArgumentError.value(data.length, 'data', '数据包不能为空');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dBtData, [
      if (fileHead != null) EBadgeTlv(EBadgeTlvBtData.fileHead, fileHead),
      EBadgeTlv.u32(EBadgeTlvBtData.offset, offset),
      EBadgeTlv(EBadgeTlvBtData.data, data),
    ]);
  }

  /// 0x12 GET_AP_INFO（无参数）。
  static Uint8List getApInfo() =>
      EBadgeCodec.encode(EBadgeCmd.h2dGetApInfo, const []);

  /// 0x17 GET_BATTERY（无参数）。
  static Uint8List getBattery() =>
      EBadgeCodec.encode(EBadgeCmd.h2dGetBattery, const []);

  /// 0x19 GET_STORAGE（无参数）。
  static Uint8List getStorage() =>
      EBadgeCodec.encode(EBadgeCmd.h2dGetStorage, const []);

  /// 0x06 SET_NAME：定长 16B，不足补 0x00。需登录。
  static Uint8List setDeviceName(String name) =>
      EBadgeCodec.encode(EBadgeCmd.h2dSetName, [
        EBadgeTlv(EBadgeTlvSetName.name,
            EBadgeCodec.fixedStr(name, EBadgeLimits.deviceName, 'name')),
      ]);

  /// 0x07 SYS_INFO 查询（无参数，设备用同号 Notify 应答）。
  static Uint8List getSysInfo() =>
      EBadgeCodec.encode(EBadgeCmd.h2dSysInfo, const []);

  /// 0x1C GET_SCREEN_OFF（无参数，用 0x1B 应答）。
  static Uint8List getScreenOff() =>
      EBadgeCodec.encode(EBadgeCmd.h2dGetScreenOff, const []);

  /// 0x1D SET_SCREEN_OFF（秒，四档）。
  static Uint8List setScreenOff(int seconds) {
    if (seconds <= 0) {
      throw ArgumentError.value(seconds, 'seconds', '必须为正数秒');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dSetScreenOff, [
      EBadgeTlv.u32(EBadgeTlvScreenOff.seconds, seconds),
    ]);
  }

  /// 0x1E ASSET_SWITCH：目标是某个已入库素材的 16B MD5。
  static Uint8List assetSwitch(Uint8List digest, {int? pkgType}) {
    if (digest.length != EBadgeLimits.digest) {
      throw ArgumentError.value(digest.length, 'digest', '必须 16 字节原始 MD5');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dAssetSwitch, [
      EBadgeTlv(EBadgeTlvAsset.md5, digest),
      if (pkgType != null) EBadgeTlv.u8(EBadgeTlvAsset.type, pkgType),
    ]);
  }

  /// 0x20 GET_STAR_WORDS（无参数，需登录，用 0x21 应答）。
  static Uint8List getStarWords() =>
      EBadgeCodec.encode(EBadgeCmd.h2dGetStarWords, const []);

  /// 0xE0 OTA_OFFER：**V1.4 布局**（0x03=SIZE、0x04=CRC32），type 恒为 BIN。
  static Uint8List otaOffer({
    required Uint8List digest,
    required int size,
    required int crc32,
  }) {
    if (digest.length != EBadgeLimits.digest) {
      throw ArgumentError.value(digest.length, 'digest', '必须 16 字节原始 MD5');
    }
    if (size <= 0 || size > 0xFFFFFFFF) {
      throw ArgumentError.value(size, 'size', 'OTA size 是 uint32，且不得为 0');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dOtaOffer, [
      EBadgeTlv(EBadgeTlvOtaOffer.name, digest),
      EBadgeTlv.u8(EBadgeTlvOtaOffer.type, EBadgeFileType.bin),
      EBadgeTlv.u32(EBadgeTlvOtaOffer.size, size),
      EBadgeTlv.u32(EBadgeTlvOtaOffer.crc32, crc32),
    ]);
  }

  // ── 绑定组（0xF0–0xF7）────────────────────────────────────────────

  static Uint8List bindOffer(Uint8List token) =>
      _token(EBadgeCmd.h2dBindOffer, EBadgeTlvBind.offerToken, token);

  static Uint8List tokenEcho(Uint8List token) =>
      _token(EBadgeCmd.h2dTokenEcho, EBadgeTlvBind.echoToken, token);

  static Uint8List login(Uint8List token) =>
      _token(EBadgeCmd.h2dLogin, EBadgeTlvBind.loginToken, token);

  static Uint8List _token(int cmd, int type, Uint8List token) {
    if (token.length != EBadgeLimits.token) {
      throw ArgumentError.value(
          token.length, 'token', 'token 必须是 ${EBadgeLimits.token} 字节原始摘要');
    }
    return EBadgeCodec.encode(cmd, [EBadgeTlv(type, token)]);
  }

  /// 0xF5 解绑 / 0xF6 清数据 / 0xF7 恢复出厂 —— 均无参数，统一答 0x04。
  static Uint8List unbind() =>
      EBadgeCodec.encode(EBadgeCmd.h2dUnbind, const []);

  static Uint8List clearData() =>
      EBadgeCodec.encode(EBadgeCmd.h2dClearData, const []);

  static Uint8List factoryReset() =>
      EBadgeCodec.encode(EBadgeCmd.h2dFactoryReset, const []);

  /// 0xFF DEBUG：第一条 TLV 固定 subcmd，后续值 TLV 从 0x02 递增。
  static Uint8List debug(int subcmd, {List<List<int>> values = const []}) {
    if (subcmd < 0x01 || subcmd > 0xFF) {
      throw ArgumentError.value(subcmd, 'subcmd', 'subcmd 是 uint8，从 0x01 起');
    }
    return EBadgeCodec.encode(EBadgeCmd.h2dDebug, [
      EBadgeTlv.u8(EBadgeTlvDebug.subcmd, subcmd),
      for (var i = 0; i < values.length; i++)
        EBadgeTlv(EBadgeTlvDebug.valueBase + i, Uint8List.fromList(values[i])),
    ]);
  }
}

// ---------------------------------------------------------------------------
// D→H 解包器
// ---------------------------------------------------------------------------

/// 0x04 RESULT
class EBadgeResult {
  const EBadgeResult({required this.cmd, required this.code});
  final int cmd;
  final int code;

  bool get succeed => code == EBadgeResultCode.succeed;

  static EBadgeResult? parse(EBadgeFrame f) {
    final c = f.value(EBadgeTlvResult.resultCmd);
    final r = f.value(EBadgeTlvResult.resultCode);
    if (c == null || c.isEmpty || r == null || r.isEmpty) return null;
    return EBadgeResult(cmd: c[0], code: r[0]);
  }

  String describe() =>
      '0x${cmd.toRadixString(16).padLeft(2, '0')} ${EBadgeCmd.name(cmd)}: '
      '${EBadgeResultCode.name(code)}';
}

/// 0x11 / 0xE1 DECISION
class EBadgeTransferDecision {
  const EBadgeTransferDecision({required this.decision, this.reason});
  final int decision;
  final int? reason;

  bool get accepted => decision == EBadgeDecision.accept;

  static EBadgeTransferDecision? parse(EBadgeFrame f) {
    final d = f.value(EBadgeTlvDecision.decision);
    if (d == null || d.isEmpty) return null;
    final r = f.value(EBadgeTlvDecision.reason);
    return EBadgeTransferDecision(
      decision: d[0],
      reason: (r != null && r.isNotEmpty) ? r[0] : null,
    );
  }
}

/// 0x0B BT_DECISION（多一个 PKG_SIZE）
class EBadgeBtDecision extends EBadgeTransferDecision {
  const EBadgeBtDecision({
    required super.decision,
    super.reason,
    this.pkgSize,
  });

  /// 协商的数据包净荷上限（设备对 APP 路径给 200）。
  final int? pkgSize;

  static EBadgeBtDecision? parse(EBadgeFrame f) {
    final d = f.value(EBadgeTlvBtDecision.decision);
    if (d == null || d.isEmpty) return null;
    final r = f.value(EBadgeTlvBtDecision.reason);
    final p = f.value(EBadgeTlvBtDecision.pkgSize);
    return EBadgeBtDecision(
      decision: d[0],
      reason: (r != null && r.isNotEmpty) ? r[0] : null,
      pkgSize: (p != null && p.length >= 2) ? EBadgeCodec.readU16le(p) : null,
    );
  }
}

/// 0x09 STREAM_DECISION
class EBadgeStreamDecision {
  const EBadgeStreamDecision({required this.decision, this.reason, this.fps});
  final int decision;
  final int? reason;
  final int? fps;

  bool get accepted => decision == EBadgeDecision.accept;
  bool get negotiated => decision == EBadgeDecision.negotiate;

  int effectiveFps(int requested) => fps ?? requested;

  static EBadgeStreamDecision? parse(EBadgeFrame f) {
    final d = f.value(EBadgeTlvStreamDecision.decision);
    if (d == null || d.isEmpty) return null;
    final r = f.value(EBadgeTlvStreamDecision.reason);
    final p = f.value(EBadgeTlvStreamDecision.fps);
    return EBadgeStreamDecision(
      decision: d[0],
      reason: (r != null && r.isNotEmpty) ? r[0] : null,
      fps: (p != null && p.isNotEmpty) ? p[0] : null,
    );
  }
}

/// 0x13 AP_INFO
class EBadgeApInfo {
  const EBadgeApInfo({
    required this.ssid,
    required this.password,
    required this.channel,
    required this.ipv4,
    required this.port,
    required this.proto,
    required this.security,
  });

  final String ssid;
  final String password;
  final int channel;
  final String ipv4;
  final int port;
  final int proto;
  final int security;

  bool get isOpen => security == 0;

  static EBadgeApInfo? parse(EBadgeFrame f) {
    final ssid = f.value(EBadgeTlvApInfo.ssid);
    final pwd = f.value(EBadgeTlvApInfo.password);
    final ch = f.value(EBadgeTlvApInfo.channel);
    final ip = f.value(EBadgeTlvApInfo.ipv4);
    final port = f.value(EBadgeTlvApInfo.port);
    final proto = f.value(EBadgeTlvApInfo.proto);
    final sec = f.value(EBadgeTlvApInfo.security);
    if (ssid == null ||
        pwd == null ||
        ch == null ||
        ch.isEmpty ||
        ip == null ||
        ip.length < 4 ||
        port == null ||
        port.length < 2 ||
        proto == null ||
        proto.isEmpty ||
        sec == null ||
        sec.isEmpty) {
      return null;
    }
    return EBadgeApInfo(
      ssid: utf8.decode(ssid, allowMalformed: true),
      password: utf8.decode(pwd, allowMalformed: true),
      channel: ch[0],
      // AP_INFO 的 IPv4 是网络序（C0 A8 04 01 = 192.168.4.1）。
      ipv4: '${ip[0]}.${ip[1]}.${ip[2]}.${ip[3]}',
      port: EBadgeCodec.readU16le(port),
      proto: proto[0],
      security: sec[0],
    );
  }
}

/// 0x14 / 0xE4 PROGRESS
class EBadgeProgress {
  const EBadgeProgress({required this.recv, required this.total});
  final int recv;
  final int total;

  double get fraction => total == 0 ? 0 : recv / total;

  static EBadgeProgress? parse(EBadgeFrame f) {
    final r = f.value(EBadgeTlvProgress.recv);
    final t = f.value(EBadgeTlvProgress.total);
    if (r == null || r.length < 4 || t == null || t.length < 4) return null;
    return EBadgeProgress(
      recv: EBadgeCodec.readU32le(r),
      total: EBadgeCodec.readU32le(t),
    );
  }
}

/// 0x0D BT_PROGRESS（多一个仅 CoC 面的 WIN）
class EBadgeBtProgress extends EBadgeProgress {
  const EBadgeBtProgress({
    required super.recv,
    required super.total,
    this.win,
  });

  final int? win;

  static EBadgeBtProgress? parse(EBadgeFrame f) {
    final r = f.value(EBadgeTlvBtProgress.recv);
    final t = f.value(EBadgeTlvBtProgress.total);
    if (r == null || r.length < 4 || t == null || t.length < 4) return null;
    final w = f.value(EBadgeTlvBtProgress.win);
    return EBadgeBtProgress(
      recv: EBadgeCodec.readU32le(r),
      total: EBadgeCodec.readU32le(t),
      win: (w != null && w.isNotEmpty) ? w[0] : null,
    );
  }
}

/// 0x15 XFER_DONE：`FILE_NUM(u8) + SIZE(u32) + NAME(16B raw, 可选)`。
///
/// **0x01 不再是 file_id u16**：旧实现要求它 ≥2 字节，导致设备已成功而 APP
/// 解出 null、等满 20s 报超时失败。
class EBadgeXferDone {
  const EBadgeXferDone(
      {required this.fileNum, required this.size, this.digest});

  final int fileNum;
  final int size;

  /// 末文件的 16B 摘要；设备省略时为空。
  final Uint8List? digest;

  String get nameHex => digest == null ? '' : eBadgeHexDigest(digest!);

  String describe() {
    final d = digest == null ? '' : ' name=${eBadgeHexDigest(digest!)}';
    return 'file_num=$fileNum size=${size}B$d';
  }

  static EBadgeXferDone? parse(EBadgeFrame f) {
    final n = f.value(EBadgeTlvDone.fileNum);
    final s = f.value(EBadgeTlvDone.size);
    if (n == null || n.isEmpty || s == null || s.length < 4) return null;
    final d = f.valueExact(EBadgeTlvDone.name, EBadgeLimits.digest);
    return EBadgeXferDone(
      fileNum: n[0],
      size: EBadgeCodec.readU32le(s),
      digest: d == null ? null : Uint8List.fromList(d),
    );
  }
}

/// 0x0E BT_DONE（比 0x15 多一个 FLAGS）
class EBadgeBtDone extends EBadgeXferDone {
  const EBadgeBtDone({
    required super.fileNum,
    required super.size,
    super.digest,
    this.alreadyExists = false,
  });

  /// bit0：设备已持有该素材，本批未传正文。
  final bool alreadyExists;

  static EBadgeBtDone? parse(EBadgeFrame f) {
    final n = f.value(EBadgeTlvBtDone.fileNum);
    final s = f.value(EBadgeTlvBtDone.size);
    if (n == null || n.isEmpty || s == null || s.length < 4) return null;
    final d = f.valueExact(EBadgeTlvBtDone.name, EBadgeLimits.digest);
    final fl = f.value(EBadgeTlvBtDone.flags);
    return EBadgeBtDone(
      fileNum: n[0],
      size: EBadgeCodec.readU32le(s),
      digest: d == null ? null : Uint8List.fromList(d),
      alreadyExists: fl != null && fl.isNotEmpty && (fl[0] & 0x01) != 0,
    );
  }
}

/// 0xE5 OTA_DONE：`SIZE(u32, 必选) + NAME(16B raw, 可选)`；0x01 不用。
class EBadgeOtaDone {
  const EBadgeOtaDone({required this.size, this.digest});
  final int size;
  final Uint8List? digest;

  String describe() {
    final d = digest == null ? '' : ' name=${eBadgeHexDigest(digest!)}';
    return 'size=${size}B$d';
  }

  static EBadgeOtaDone? parse(EBadgeFrame f) {
    final s = f.value(EBadgeTlvOtaDone.size);
    if (s == null || s.length < 4) return null;
    final d = f.valueExact(EBadgeTlvOtaDone.name, EBadgeLimits.digest);
    return EBadgeOtaDone(
      size: EBadgeCodec.readU32le(s),
      digest: d == null ? null : Uint8List.fromList(d),
    );
  }
}

/// 0x16 / 0x0F / 0xE6 FAIL（同一布局）
class EBadgeTransferFail {
  const EBadgeTransferFail({required this.reason, this.detail});
  final int reason;
  final String? detail;

  static EBadgeTransferFail? parse(EBadgeFrame f) {
    // 三个命令族的 reason 都在 0x01。
    final r = f.value(0x01);
    if (r == null || r.isEmpty) return null;
    final d = f.value(0x02);
    return EBadgeTransferFail(
      reason: r[0],
      detail: d == null ? null : utf8.decode(d, allowMalformed: true),
    );
  }
}

/// 0x18 BATTERY
class EBadgeBattery {
  const EBadgeBattery({required this.percent, required this.charge});
  final int percent;
  final int charge;

  static EBadgeBattery? parse(EBadgeFrame f) {
    final p = f.value(EBadgeTlvBattery.percent);
    final c = f.value(EBadgeTlvBattery.charge);
    if (p == null || p.isEmpty || c == null || c.isEmpty) return null;
    return EBadgeBattery(percent: p[0], charge: c[0]);
  }
}

/// 0x1A STORAGE_INFO（0x03–0x05 设备可选，缺失按 0/4096 处理）
class EBadgeStorageInfo {
  const EBadgeStorageInfo({
    required this.total,
    required this.free,
    required this.wpCount,
    required this.wpUsed,
    required this.fsMargin,
  });

  final int total;
  final int free;
  final int wpCount;
  final int wpUsed;
  final int fsMargin;

  bool canFit(int needBytes) => free >= needBytes + fsMargin;

  static EBadgeStorageInfo? parse(EBadgeFrame f) {
    final t = f.value(EBadgeTlvStorage.total);
    final fr = f.value(EBadgeTlvStorage.free);
    if (t == null || t.length < 8 || fr == null || fr.length < 8) return null;
    final c = f.value(EBadgeTlvStorage.wpCount);
    final u = f.value(EBadgeTlvStorage.wpUsed);
    final m = f.value(EBadgeTlvStorage.fsMargin);
    return EBadgeStorageInfo(
      total: EBadgeCodec.readU64le(t),
      free: EBadgeCodec.readU64le(fr),
      wpCount: (c != null && c.length >= 2) ? EBadgeCodec.readU16le(c) : 0,
      wpUsed: (u != null && u.length >= 8) ? EBadgeCodec.readU64le(u) : 0,
      fsMargin: (m != null && m.length >= 4)
          ? EBadgeCodec.readU32le(m)
          : EBadgeLimits.fsMargin,
    );
  }
}

/// 0x07 SYS_INFO
class EBadgeSysInfo {
  const EBadgeSysInfo({
    required this.name,
    required this.sn,
    required this.hwVersion,
    required this.swVersion,
    required this.mac,
    required this.productModel,
    required this.wifiSwVersion,
  });

  final String name;
  final String sn;
  final int hwVersion;
  final String swVersion; // major.minor.patch
  final String mac; // AA:BB:CC:DD:EE:FF
  final String productModel;
  final String wifiSwVersion;

  static EBadgeSysInfo? parse(EBadgeFrame f) {
    final n = f.value(EBadgeTlvSysInfo.name);
    final sn = f.value(EBadgeTlvSysInfo.sn);
    if (n == null || n.isEmpty || sn == null) return null;

    String str(Uint8List b) =>
        utf8.decode(b, allowMalformed: true).replaceAll('\u0000', '');

    final hw = f.valueExact(EBadgeTlvSysInfo.hwVersion, 2);
    final sw = f.valueExact(EBadgeTlvSysInfo.swVersion, 3);
    final mac = f.valueExact(EBadgeTlvSysInfo.mac, 6);
    final model = f.value(EBadgeTlvSysInfo.productModel);
    final wifi = f.valueExact(EBadgeTlvSysInfo.wifiSwVersion, 2);

    return EBadgeSysInfo(
      name: str(n),
      sn: str(sn),
      hwVersion: hw == null ? 0 : EBadgeCodec.readU16le(hw),
      swVersion: sw == null ? '?' : '${sw[0]}.${sw[1]}.${sw[2]}',
      mac: mac == null
          ? ''
          : mac
              .map((b) => b.toRadixString(16).toUpperCase().padLeft(2, '0'))
              .join(':'),
      productModel: model == null ? '' : str(model),
      wifiSwVersion: wifi == null ? '' : '${wifi[0]}.${wifi[1]}',
    );
  }
}

/// 0x1B SCREEN_OFF_TIME
class EBadgeScreenOff {
  const EBadgeScreenOff(this.seconds);
  final int seconds;

  static EBadgeScreenOff? parse(EBadgeFrame f) {
    final v = f.value(EBadgeTlvScreenOff.seconds);
    if (v == null || v.length < 4) return null;
    return EBadgeScreenOff(EBadgeCodec.readU32le(v));
  }
}

/// 0x1F ASSET_REPORT
class EBadgeAssetReport {
  const EBadgeAssetReport(this.digest);
  final Uint8List digest;

  /// 无素材时设备发 16 个 0 字节。
  bool get isNone => digest.every((b) => b == 0);

  String get hex => eBadgeHexDigest(digest);

  static EBadgeAssetReport? parse(EBadgeFrame f) {
    final d = f.valueExact(EBadgeTlvAsset.md5, EBadgeLimits.digest);
    return d == null ? null : EBadgeAssetReport(Uint8List.fromList(d));
  }
}

/// 0x21 STAR_WORDS_INFO
class EBadgeStarInfo {
  const EBadgeStarInfo({
    required this.present,
    this.constellation,
    this.dateFrom,
    this.dateTo,
    this.days,
    required this.dateToday,
    this.todayHit,
    this.jsonDigest,
    this.fontPresent,
    this.screenOn,
  });

  final bool present;
  final String? constellation;
  final String? dateFrom;
  final String? dateTo;
  final int? days;
  final String dateToday;
  final bool? todayHit;
  final Uint8List? jsonDigest;
  final bool? fontPresent;
  final bool? screenOn;

  static String _date(Uint8List b) =>
      '${EBadgeCodec.readU16le(b)}-${b[2].toString().padLeft(2, '0')}-'
      '${b[3].toString().padLeft(2, '0')}';

  static EBadgeStarInfo? parse(EBadgeFrame f) {
    final p = f.value(EBadgeTlvStar.present);
    final today = f.valueExact(EBadgeTlvStar.dateToday, 4);
    if (p == null || p.isEmpty || today == null) return null;
    final from = f.valueExact(EBadgeTlvStar.dateFrom, 4);
    final to = f.valueExact(EBadgeTlvStar.dateTo, 4);
    final cons = f.value(EBadgeTlvStar.constellation);
    final days = f.value(EBadgeTlvStar.days);
    final hit = f.value(EBadgeTlvStar.todayHit);
    final md5 = f.valueExact(EBadgeTlvStar.jsonMd5, EBadgeLimits.digest);
    final font = f.value(EBadgeTlvStar.fontPresent);
    final screen = f.value(EBadgeTlvStar.screenOn);
    return EBadgeStarInfo(
      present: p[0] != 0,
      constellation:
          cons == null ? null : utf8.decode(cons, allowMalformed: true),
      dateFrom: from == null ? null : _date(from),
      dateTo: to == null ? null : _date(to),
      days: (days != null && days.isNotEmpty) ? days[0] : null,
      dateToday: _date(today),
      todayHit: (hit != null && hit.isNotEmpty) ? hit[0] != 0 : null,
      jsonDigest: md5 == null ? null : Uint8List.fromList(md5),
      fontPresent: (font != null && font.isNotEmpty) ? font[0] != 0 : null,
      screenOn: (screen != null && screen.isNotEmpty) ? screen[0] != 0 : null,
    );
  }
}

/// 0x05 CTRL_CAMERA
class EBadgeCameraRemote {
  const EBadgeCameraRemote(this.cmd);
  final int cmd;

  static EBadgeCameraRemote? parse(EBadgeFrame f) {
    final c = f.value(EBadgeTlvCamera.cmd);
    if (c == null || c.isEmpty) return null;
    return EBadgeCameraRemote(c[0]);
  }
}

/// 0xF1 BIND_CONFIRM
class EBadgeBindConfirm {
  const EBadgeBindConfirm({required this.decision, this.token, this.reason});
  final int decision;
  final Uint8List? token;
  final int? reason;

  bool get accepted => decision == EBadgeDecision.accept;

  String describe() {
    if (accepted) {
      return 'ACCEPT token=${token == null ? '缺失' : eBadgeHexDigest(token!)}';
    }
    final why = switch (reason) {
      1 => '出厂 token 不匹配',
      2 => '设备已绑定（须先解绑）',
      null => '未给原因',
      _ => 'reason=$reason',
    };
    return 'REJECT $why';
  }

  static EBadgeBindConfirm? parse(EBadgeFrame f) {
    final d = f.value(EBadgeTlvBind.confirmDecision);
    if (d == null || d.isEmpty) return null;
    final t = f.valueExact(EBadgeTlvBind.confirmToken, EBadgeLimits.token);
    final r = f.value(EBadgeTlvBind.confirmReason);
    return EBadgeBindConfirm(
      decision: d[0],
      token: t == null ? null : Uint8List.fromList(t),
      reason: (r != null && r.isNotEmpty) ? r[0] : null,
    );
  }
}

/// 0xF3 BIND_RESULT（只应答 F2/F4，只有状态）
class EBadgeBindResultFrame {
  const EBadgeBindResultFrame(this.status);
  final int status;

  bool get succeed => status == 0x00;

  static EBadgeBindResultFrame? parse(EBadgeFrame f) {
    final s = f.value(EBadgeTlvBind.resultStatus);
    if (s == null || s.isEmpty) return null;
    return EBadgeBindResultFrame(s[0]);
  }
}

// ---------------------------------------------------------------------------
// Wi-Fi / BLE 数据面帧
// ---------------------------------------------------------------------------

/// 数据面 **14B EBXF** 头（文件传输 / OTA 共用）。
///
/// `magic(4) | file_id(1) | file_type(1) | size(u32) | crc32(u32)`。
/// 没有 version、没有 name：文件身份只在 BLE 面的 16B 摘要里。
class EBadgeXferHeader {
  static const int length = 14;
  static const List<int> magic = [0x45, 0x42, 0x58, 0x46]; // 'EBXF'

  static Uint8List build({
    required int fileId,
    required int fileType,
    required int size,
    required int crc32,
  }) {
    final h = Uint8List(length);
    h.setRange(0, 4, magic);
    h[4] = fileId & 0xFF;
    h[5] = fileType & 0xFF;
    h.setRange(6, 10, EBadgeCodec.u32le(size));
    h.setRange(10, 14, EBadgeCodec.u32le(crc32));
    return h;
  }

  static ({int fileId, int fileType, int size, int crc32})? parse(Uint8List b) {
    if (b.length < length) return null;
    for (var i = 0; i < 4; i++) {
      if (b[i] != magic[i]) return null;
    }
    return (
      fileId: b[4],
      fileType: b[5],
      size: EBadgeCodec.readU32le(b, 6),
      crc32: EBadgeCodec.readU32le(b, 10),
    );
  }
}

/// 同屏预览的 14B 流帧头 —— magic 与 EBXF 相同，靠 **ver 字节**区分；
/// 每帧重复一次，size/crc32 都是**本帧**的。
class EBadgeStreamHeader {
  static const int length = 14;
  static const List<int> magic = EBadgeXferHeader.magic;

  static Uint8List build({
    int fileType = EBadgeFileType.jpegStream,
    required int size,
    required int crc32,
  }) {
    final h = Uint8List(length);
    h.setRange(0, 4, magic);
    h[4] = kEBadgeVersion;
    h[5] = fileType & 0xFF;
    h.setRange(6, 10, EBadgeCodec.u32le(size));
    h.setRange(10, 14, EBadgeCodec.u32le(crc32));
    return h;
  }

  static ({int fileType, int size, int crc32})? parse(Uint8List b) {
    if (b.length < length) return null;
    for (var i = 0; i < 4; i++) {
      if (b[i] != magic[i]) return null;
    }
    if (b[4] != kEBadgeVersion) return null;
    return (
      fileType: b[5],
      size: EBadgeCodec.readU32le(b, 6),
      crc32: EBadgeCodec.readU32le(b, 10),
    );
  }
}

/// 一批里的一个成员：正文 + 数据面要填的基础类型。
///
/// 功能包号（0x80–0x86）只出现在 Offer；数据面 14B 头里填**基础类型**
/// （jpeg=0x01 / json=0x09 / mjpeg=0x08…）。
class EBadgeXferMember {
  EBadgeXferMember(
      {required this.body, required this.fileType, this.label = ''});

  final Uint8List body;
  final int fileType;
  final String label;

  late final int crc32 = eBadgeCrc32(body);
}

/// 8 字节 EBXR 应答（§5.3）。**极性：0x00=成功**。
class EBadgeXferAck {
  const EBadgeXferAck({required this.status, required this.reason});

  static const int length = 8;
  static const List<int> magic = [0x45, 0x42, 0x58, 0x52]; // 'EBXR'

  final int status;
  final int reason;

  bool get succeed => status == 0x00;

  static EBadgeXferAck? parse(Uint8List b) {
    if (b.length < length) return null;
    for (var i = 0; i < 4; i++) {
      if (b[i] != magic[i]) return null;
    }
    return EBadgeXferAck(status: b[4], reason: b[5]);
  }

  String describe() => succeed
      ? 'EBXR OK'
      : 'EBXR 失败 reason=0x${reason.toRadixString(16).padLeft(2, '0')} '
          '${EBadgeXferError.name(reason)}';
}

// ---------------------------------------------------------------------------
// 人类可读摘要 —— 日志区直接用
// ---------------------------------------------------------------------------

String eBadgeDescribe(EBadgeFrame f) {
  switch (f.cmd) {
    case EBadgeCmd.d2hResult:
      final r = EBadgeResult.parse(f);
      return r == null ? 'RESULT(参数缺失)' : 'RESULT ← ${r.describe()}';

    case EBadgeCmd.d2hCtrlCamera:
      final c = EBadgeCameraRemote.parse(f);
      return c == null
          ? 'CTRL_CAMERA(缺 cmd)'
          : 'CTRL_CAMERA:${EBadgeCameraCmd.name(c.cmd)}';

    case EBadgeCmd.h2dSysInfo:
      final s = EBadgeSysInfo.parse(f);
      if (s == null) return 'SYS_INFO(参数缺失)';
      return 'SYS_INFO:${s.name} SN=${s.sn} HW=0x'
          '${s.hwVersion.toRadixString(16).padLeft(4, '0')} SW=${s.swVersion} '
          'MAC=${s.mac} 型号=${s.productModel} WiFi=${s.wifiSwVersion}';

    case EBadgeCmd.d2hJpgStreamDecision:
      final s = EBadgeStreamDecision.parse(f);
      if (s == null) return 'STREAM_DECISION(参数缺失)';
      final reason =
          s.reason == null ? '' : ',reason=${EBadgeXferError.name(s.reason!)}';
      final fps = s.fps == null ? '' : ',fps=${s.fps}';
      return 'STREAM_DECISION:${EBadgeDecision.nameForStream(s.decision)}'
          '$reason$fps';

    case EBadgeCmd.d2hBtDecision:
      final d = EBadgeBtDecision.parse(f);
      if (d == null) return 'BT_DECISION(参数缺失)';
      final reason =
          d.reason == null ? '' : ',reason=${EBadgeXferError.name(d.reason!)}';
      final pk = d.pkgSize == null ? '' : ',PKG_SIZE=${d.pkgSize}';
      return 'BT_DECISION:${EBadgeDecision.name(d.decision)}$reason$pk';

    case EBadgeCmd.d2hTransferDecision:
    case EBadgeCmd.d2hOtaDecision:
      final tag =
          f.cmd == EBadgeCmd.d2hOtaDecision ? 'OTA_DECISION' : 'DECISION';
      final d = EBadgeTransferDecision.parse(f);
      if (d == null) return '$tag(参数缺失)';
      final reason =
          d.reason == null ? '' : ',reason=${EBadgeXferError.name(d.reason!)}';
      return '$tag:${EBadgeDecision.name(d.decision)}$reason';

    case EBadgeCmd.d2hApInfo:
      final a = EBadgeApInfo.parse(f);
      if (a == null) return 'AP_INFO(参数缺失)';
      return 'AP_INFO:SSID=${a.ssid} 密码=${a.password} ch=${a.channel} '
          '${a.ipv4}:${a.port} ${a.security == 0 ? 'Open' : 'WPA2-PSK'}';

    case EBadgeCmd.d2hTransferProgress:
    case EBadgeCmd.d2hOtaProgress:
      final tag =
          f.cmd == EBadgeCmd.d2hOtaProgress ? 'OTA_PROGRESS' : 'PROGRESS';
      final p = EBadgeProgress.parse(f);
      if (p == null) return '$tag(参数缺失)';
      return '$tag:${p.recv}/${p.total} '
          '(${(p.fraction * 100).toStringAsFixed(1)}%)';

    case EBadgeCmd.d2hBtProgress:
      final p = EBadgeBtProgress.parse(f);
      if (p == null) return 'BT_PROGRESS(参数缺失)';
      final win = p.win == null ? '' : ' win=${p.win}';
      return 'BT_PROGRESS:${p.recv}/${p.total}'
          ' (${(p.fraction * 100).toStringAsFixed(1)}%)$win';

    case EBadgeCmd.d2hTransferDone:
      final d = EBadgeXferDone.parse(f);
      return d == null ? 'DONE(参数缺失)' : 'DONE:${d.describe()}';

    case EBadgeCmd.d2hBtDone:
      final d = EBadgeBtDone.parse(f);
      if (d == null) return 'BT_DONE(参数缺失)';
      return 'BT_DONE:${d.describe()}'
          '${d.alreadyExists ? ' [设备已持有]' : ''}';

    case EBadgeCmd.d2hOtaDone:
      final d = EBadgeOtaDone.parse(f);
      return d == null ? 'OTA_DONE(缺 size)' : 'OTA_DONE:${d.describe()}';

    case EBadgeCmd.d2hTransferFail:
    case EBadgeCmd.d2hBtFail:
    case EBadgeCmd.d2hOtaFail:
      final tag = switch (f.cmd) {
        EBadgeCmd.d2hBtFail => 'BT_FAIL',
        EBadgeCmd.d2hOtaFail => 'OTA_FAIL',
        _ => 'FAIL',
      };
      final x = EBadgeTransferFail.parse(f);
      if (x == null) return '$tag(参数缺失)';
      final detail =
          (x.detail == null || x.detail!.isEmpty) ? '' : ' — ${x.detail}';
      return '$tag:${EBadgeXferError.name(x.reason)}$detail';

    case EBadgeCmd.d2hBattery:
      final b = EBadgeBattery.parse(f);
      if (b == null) return 'BATTERY(参数缺失)';
      return 'BATTERY:${b.percent}% ${EBadgeChargeState.name(b.charge)}';

    case EBadgeCmd.d2hStorageInfo:
      final s = EBadgeStorageInfo.parse(f);
      if (s == null) return 'STORAGE(参数缺失)';
      String mib(int b) => '${(b / 1048576).toStringAsFixed(2)}MiB';
      return 'STORAGE:总 ${mib(s.total)} 可用 ${mib(s.free)} '
          '素材 ${s.wpCount} 个占 ${mib(s.wpUsed)} margin=${s.fsMargin}';

    case EBadgeCmd.d2hScreenOffTime:
      final s = EBadgeScreenOff.parse(f);
      return s == null
          ? 'SCREEN_OFF(参数缺失)'
          : 'SCREEN_OFF:${EBadgeScreenOffTiers.label(s.seconds)} '
              '(${s.seconds}s)';

    case EBadgeCmd.d2hAssetReport:
      final a = EBadgeAssetReport.parse(f);
      if (a == null) return 'ASSET_REPORT(参数缺失)';
      return 'ASSET_REPORT:${a.isNone ? '无当前素材' : a.hex}';

    case EBadgeCmd.d2hStarWordsInfo:
      final s = EBadgeStarInfo.parse(f);
      if (s == null) return 'STAR(参数缺失)';
      if (!s.present) return 'STAR:未下发，设备日期 ${s.dateToday}';
      return 'STAR:${s.constellation ?? '?'} ${s.dateFrom}~${s.dateTo} '
          '${s.days}条 今日${s.todayHit == true ? '命中' : '未命中'} '
          '${s.fontPresent == true ? '带字库' : '无字库'}'
          '${s.screenOn == false ? ' 主屏关' : ''}';

    case EBadgeCmd.d2hBindConfirm:
      final c = EBadgeBindConfirm.parse(f);
      return c == null ? 'BIND_CONFIRM(参数缺失)' : 'BIND_CONFIRM:${c.describe()}';

    case EBadgeCmd.d2hBindResult:
      final r = EBadgeBindResultFrame.parse(f);
      return r == null
          ? 'BIND_RESULT(参数缺失)'
          : 'BIND_RESULT:${EBadgeBindResult.name(r.status)}';

    case EBadgeCmd.h2dOtaOffer:
      final onm = f.valueExact(EBadgeTlvOtaOffer.name, EBadgeLimits.digest);
      final oty = f.value(EBadgeTlvOtaOffer.type);
      final osz = f.valueExact(EBadgeTlvOtaOffer.size, 4);
      final ocrc = f.valueExact(EBadgeTlvOtaOffer.crc32, 4);
      return 'OTA_OFFER:name=${onm == null ? '缺失' : eBadgeHexDigest(onm)} '
          'type=${oty == null ? '?' : EBadgeFileType.name(oty[0])} '
          'size=${osz == null ? '?' : '${EBadgeCodec.readU32le(osz)}B'} '
          'crc32=${ocrc == null ? '?' : '0x${EBadgeCodec.readU32le(ocrc).toRadixString(16).toUpperCase().padLeft(8, '0')}'}';

    case EBadgeCmd.h2dDebug:
      final sc = f.value(EBadgeTlvDebug.subcmd);
      final head = (sc == null || sc.isEmpty)
          ? 'DEBUG(缺 subcmd)'
          : 'DEBUG:subcmd=0x${sc[0].toRadixString(16).toUpperCase().padLeft(2, '0')}';
      final rest = f.tlvs.where((t) => t.type != EBadgeTlvDebug.subcmd);
      if (rest.isEmpty) return head;
      return '$head,${rest.map((t) => '0x'
          '${t.type.toRadixString(16).toUpperCase().padLeft(2, '0')}='
          '${EBadgeCodec.hex(t.value, max: 16)}').join(' ')}';

    default:
      return '${f.cmdName}:${f.tlvs.length} 条 TLV';
  }
}

// ---------------------------------------------------------------------------
// 合规校验 —— 调试页据此把违规帧标红
// ---------------------------------------------------------------------------

class EBadgeViolation {
  const EBadgeViolation(this.hint);
  final String hint;

  @override
  String toString() => hint;
}

/// 检查一帧是否符合当前协议（设备端 `ebadge_cmd.h` 的硬约束）。
///
/// 只查明文规定的硬约束：误报会让红字失去意义。与 [EBadgeParseError] 的分工是
/// 「结构 vs 语义」——后者在 decode 阶段就报，这里查解得出来但内容不合规。
List<EBadgeViolation> eBadgeValidate(EBadgeFrame f) {
  final out = <EBadgeViolation>[];

  if (f.ver != kEBadgeVersion) {
    out.add(EBadgeViolation('ver=0x${_hx(f.ver)},协议要求 0x01'));
  }
  if (EBadgeCmd.isReserved(f.cmd)) {
    out.add(EBadgeViolation('cmd=0x${_hx(f.cmd)} 落在保留段 0x22–0x2F'));
  } else if (EBadgeCmd.name(f.cmd) == 'UNKNOWN') {
    out.add(EBadgeViolation('cmd=0x${_hx(f.cmd)} 不在命令表内'));
  }
  if (f.params.length > kEBadgeParamsMax) {
    out.add(EBadgeViolation('参数区 ${f.params.length}B 超过 ${kEBadgeParamsMax}B'));
  }

  final seen = <int>{};
  for (final t in f.tlvs) {
    if (!seen.add(t.type)) {
      out.add(EBadgeViolation('TLV type 0x${_hx(t.type)} 重复出现，接收方取值未定义'));
    }
  }

  void need(int type, String label) {
    if (f.value(type) == null) {
      out.add(EBadgeViolation('缺必选 $label(type 0x${_hx(type)})'));
    }
  }

  void exact(int type, String label, int len) {
    final v = f.value(type);
    if (v != null && v.length != len) {
      out.add(EBadgeViolation('$label 长度 ${v.length}B，应为 ${len}B'));
    }
  }

  void cap(int type, String label, int max) {
    final v = f.value(type);
    if (v != null && v.length > max) {
      out.add(EBadgeViolation('$label ${v.length}B 超出上限 ${max}B'));
    }
  }

  void digest(int type, String label) =>
      exact(type, label, EBadgeLimits.digest);

  void offer(int tName, int tType, int tNum, int tSize, int tVip) {
    need(tType, 'TYPE');
    need(tNum, 'NUM');
    need(tSize, 'SIZE');
    digest(tName, 'NAME');
    exact(tSize, 'SIZE', 4);
    final ty = f.value(tType);
    if (ty != null && ty.isNotEmpty && !EBadgePkgType.isValid(ty[0])) {
      out.add(
          EBadgeViolation('TYPE=0x${_hx(ty[0])} 不在功能包 0x80–0x86 内（数据面头的类型另填）'));
    }
    final n = f.value(tNum);
    if (n != null && n.isNotEmpty && (n[0] < 1 || n[0] > EBadgeLimits.numMax)) {
      out.add(EBadgeViolation('NUM=${n[0]} 越界（1..${EBadgeLimits.numMax}）'));
    }
    final vip = f.value(tVip);
    if (vip != null && vip.isNotEmpty && vip[0] > 1) {
      out.add(EBadgeViolation('IS_VIP=${vip[0]} 只定义 0/1'));
    }
  }

  switch (f.cmd) {
    case EBadgeCmd.h2dSetTime:
      need(EBadgeTlvSetTime.dateTime, 'DATE_TIME');
      exact(EBadgeTlvSetTime.dateTime, 'DATE_TIME', 8);

    case EBadgeCmd.h2dSendFile:
      need(EBadgeTlvSendFile.digest, 'FILE_NAME(digest)');
      need(EBadgeTlvSendFile.fileType, 'FILE_TYPE');
      need(EBadgeTlvSendFile.fileLength, 'FILE_LENGTH');
      digest(EBadgeTlvSendFile.digest, 'FILE_NAME(digest)');
      exact(EBadgeTlvSendFile.fileLength, 'FILE_LENGTH', 4);
      cap(EBadgeTlvSendFile.fileDate, 'FILE_DATE', EBadgeLimits.dateString);
      final ft = f.value(EBadgeTlvSendFile.fileType);
      if (ft != null && ft.isNotEmpty && !EBadgeFileType.legalInHeader(ft[0])) {
        out.add(EBadgeViolation('FILE_TYPE=0x${_hx(ft[0])} 不在基础类型表内'));
      }

    case EBadgeCmd.h2dSendMsg:
      need(EBadgeTlvSendMsg.appName, 'APP_NAME');
      need(EBadgeTlvSendMsg.title, 'TITLE');
      need(EBadgeTlvSendMsg.text, 'TEXT');
      for (final t in [
        EBadgeTlvSendMsg.appName,
        EBadgeTlvSendMsg.title,
        EBadgeTlvSendMsg.text,
        EBadgeTlvSendMsg.date
      ]) {
        cap(t, 'MSG 字段', EBadgeLimits.msgField);
      }

    case EBadgeCmd.h2dSetName:
      need(EBadgeTlvSetName.name, 'DEVICE_NAME');
      exact(EBadgeTlvSetName.name, 'DEVICE_NAME', EBadgeLimits.deviceName);

    case EBadgeCmd.h2dSysInfo:
      // 同号复用：带了 0x01 就是设备的上报，否则是 H→D 的无参数查询。
      if (f.value(EBadgeTlvSysInfo.name) != null) {
        _checkSysInfoReport(f, out);
      } else if (f.tlvs.isNotEmpty) {
        out.add(const EBadgeViolation('0x07 查询无参数，却带了 TLV'));
      }

    case EBadgeCmd.h2dJpgStreamOffer:
      need(EBadgeTlvStreamOffer.type, 'TYPE');
      need(EBadgeTlvStreamOffer.fps, 'FPS');
      digest(EBadgeTlvStreamOffer.name, 'NAME');
      final st = f.value(EBadgeTlvStreamOffer.type);
      if (st != null && st.isNotEmpty && st[0] != EBadgeFileType.jpegStream) {
        out.add(EBadgeViolation('TYPE=0x${_hx(st[0])}，同屏必须为 0x04 JPEG_STREAM'));
      }
      final sf = f.value(EBadgeTlvStreamOffer.fps);
      if (sf != null && sf.isNotEmpty && sf[0] == 0) {
        out.add(const EBadgeViolation('fps=0，推流帧率至少为 1'));
      } else if (sf != null &&
          sf.isNotEmpty &&
          (sf[0] < kEBadgeStreamFpsMin || sf[0] > kEBadgeStreamFpsMax)) {
        // 不是错误：设备会回 decision=2 协商。只提示，不标红。
      }

    case EBadgeCmd.d2hJpgStreamDecision:
      need(EBadgeTlvStreamDecision.decision, 'DECISION');
      final sd = f.value(EBadgeTlvStreamDecision.decision);
      if (sd != null && sd.isNotEmpty) {
        if (sd[0] > EBadgeDecision.negotiate) {
          out.add(EBadgeViolation('decision=${sd[0]}，只定义 0(拒绝)/1(同意)/2(协商)'));
        }
        if (sd[0] != EBadgeDecision.reject &&
            f.value(EBadgeTlvStreamDecision.fps) == null) {
          out.add(const EBadgeViolation('同意/协商却缺 FPS，App 无从推流'));
        }
      }

    case EBadgeCmd.h2dBtOffer:
      offer(EBadgeTlvBtOffer.name, EBadgeTlvBtOffer.type, EBadgeTlvBtOffer.num,
          EBadgeTlvBtOffer.size, EBadgeTlvBtOffer.isVip);
      cap(EBadgeTlvBtOffer.peerName, 'PEER_NAME', EBadgeLimits.peerName);

    case EBadgeCmd.h2dBtData:
      need(EBadgeTlvBtData.offset, 'OFFSET');
      need(EBadgeTlvBtData.data, 'DATA');
      exact(EBadgeTlvBtData.offset, 'OFFSET', 4);
      exact(EBadgeTlvBtData.fileHead, 'FILE_HEAD', EBadgeXferHeader.length);

    case EBadgeCmd.d2hBtDecision:
      need(EBadgeTlvBtDecision.decision, 'DECISION');
      exact(EBadgeTlvBtDecision.pkgSize, 'PKG_SIZE', 2);

    case EBadgeCmd.d2hBtDone:
      need(EBadgeTlvBtDone.fileNum, 'FILE_NUM');
      need(EBadgeTlvBtDone.size, 'SIZE');
      exact(EBadgeTlvBtDone.size, 'SIZE', 4);
      digest(EBadgeTlvBtDone.name, 'NAME');

    case EBadgeCmd.h2dTransferOffer:
      offer(EBadgeTlvOffer.name, EBadgeTlvOffer.type, EBadgeTlvOffer.num,
          EBadgeTlvOffer.size, EBadgeTlvOffer.isVip);
      cap(EBadgeTlvOffer.peerName, 'PEER_NAME', EBadgeLimits.peerName);

    case EBadgeCmd.d2hTransferDecision:
    case EBadgeCmd.d2hOtaDecision:
      need(EBadgeTlvDecision.decision, 'DECISION');
      final d = f.value(EBadgeTlvDecision.decision);
      if (d != null && d.isNotEmpty && d[0] > EBadgeDecision.timeout) {
        out.add(EBadgeViolation('decision=${d[0]}，只定义 0(拒绝)/1(同意)/2(超时)'));
      }

    case EBadgeCmd.d2hApInfo:
      need(EBadgeTlvApInfo.ssid, 'SSID');
      need(EBadgeTlvApInfo.channel, 'CHANNEL');
      need(EBadgeTlvApInfo.ipv4, 'IPV4');
      need(EBadgeTlvApInfo.port, 'PORT');
      need(EBadgeTlvApInfo.proto, 'PROTO');
      need(EBadgeTlvApInfo.security, 'SECURITY');
      cap(EBadgeTlvApInfo.ssid, 'SSID', EBadgeLimits.apSsid);
      cap(EBadgeTlvApInfo.password, 'PASSWORD', EBadgeLimits.apPassword);
      exact(EBadgeTlvApInfo.ipv4, 'IPV4', 4);
      exact(EBadgeTlvApInfo.port, 'PORT', 2);
      final proto = f.value(EBadgeTlvApInfo.proto);
      if (proto != null && proto.isNotEmpty && proto[0] != 0x01) {
        out.add(EBadgeViolation('proto=0x${_hx(proto[0])}，唯一合法值是 0x01 裸 TCP'));
      }
      final sec = f.value(EBadgeTlvApInfo.security);
      if (sec != null && sec.isNotEmpty && sec[0] > 1) {
        out.add(EBadgeViolation('security=${sec[0]}，只定义 0=Open / 1=WPA2-PSK'));
      }

    case EBadgeCmd.d2hTransferProgress:
    case EBadgeCmd.d2hOtaProgress:
      need(EBadgeTlvProgress.recv, 'RECV');
      need(EBadgeTlvProgress.total, 'TOTAL');
      exact(EBadgeTlvProgress.recv, 'RECV', 4);
      exact(EBadgeTlvProgress.total, 'TOTAL', 4);

    case EBadgeCmd.d2hBtProgress:
      need(EBadgeTlvBtProgress.recv, 'RECV');
      need(EBadgeTlvBtProgress.total, 'TOTAL');
      exact(EBadgeTlvBtProgress.recv, 'RECV', 4);
      exact(EBadgeTlvBtProgress.total, 'TOTAL', 4);
      exact(EBadgeTlvBtProgress.win, 'WIN', 1);

    case EBadgeCmd.d2hTransferDone:
      need(EBadgeTlvDone.fileNum, 'FILE_NUM');
      need(EBadgeTlvDone.size, 'SIZE');
      exact(EBadgeTlvDone.fileNum, 'FILE_NUM', 1);
      exact(EBadgeTlvDone.size, 'SIZE', 4);
      digest(EBadgeTlvDone.name, 'NAME');

    case EBadgeCmd.d2hOtaDone:
      need(EBadgeTlvOtaDone.size, 'SIZE');
      exact(EBadgeTlvOtaDone.size, 'SIZE', 4);
      digest(EBadgeTlvOtaDone.name, 'NAME');

    case EBadgeCmd.d2hTransferFail:
    case EBadgeCmd.d2hBtFail:
    case EBadgeCmd.d2hOtaFail:
      need(0x01, 'REASON');
      cap(0x02, 'DETAIL', EBadgeLimits.failDetail);

    case EBadgeCmd.d2hBattery:
      need(EBadgeTlvBattery.percent, 'PERCENT');
      need(EBadgeTlvBattery.charge, 'CHARGE');
      final pc = f.value(EBadgeTlvBattery.percent);
      if (pc != null && pc.isNotEmpty && pc[0] > 100) {
        out.add(EBadgeViolation('percent=${pc[0]}，应在 0–100'));
      }

    case EBadgeCmd.d2hStorageInfo:
      need(EBadgeTlvStorage.total, 'TOTAL');
      need(EBadgeTlvStorage.free, 'FREE');
      exact(EBadgeTlvStorage.total, 'TOTAL', 8);
      exact(EBadgeTlvStorage.free, 'FREE', 8);

    case EBadgeCmd.d2hScreenOffTime:
      need(EBadgeTlvScreenOff.seconds, 'SCREEN_OFF_TIME');
      exact(EBadgeTlvScreenOff.seconds, 'SCREEN_OFF_TIME', 4);

    case EBadgeCmd.h2dSetScreenOff:
      need(EBadgeTlvScreenOff.seconds, 'SCREEN_OFF_TIME');
      exact(EBadgeTlvScreenOff.seconds, 'SCREEN_OFF_TIME', 4);

    case EBadgeCmd.h2dAssetSwitch:
      need(EBadgeTlvAsset.md5, 'ASSET_MD5');
      digest(EBadgeTlvAsset.md5, 'ASSET_MD5');

    case EBadgeCmd.d2hAssetReport:
      need(EBadgeTlvAsset.md5, 'ASSET_MD5');
      digest(EBadgeTlvAsset.md5, 'ASSET_MD5');

    case EBadgeCmd.d2hStarWordsInfo:
      need(EBadgeTlvStar.present, 'PRESENT');
      need(EBadgeTlvStar.dateToday, 'DATE_TODAY');
      exact(EBadgeTlvStar.dateToday, 'DATE_TODAY', 4);

    case EBadgeCmd.d2hCtrlCamera:
      need(EBadgeTlvCamera.cmd, 'REMOTE_CAMERA_CMD');
      final cc = f.value(EBadgeTlvCamera.cmd);
      if (cc != null && cc.isNotEmpty && (cc[0] < 1 || cc[0] > 5)) {
        out.add(EBadgeViolation('cmd=${cc[0]}，只定义 1–5'));
      }

    case EBadgeCmd.h2dOtaOffer:
      need(EBadgeTlvOtaOffer.type, 'TYPE');
      need(EBadgeTlvOtaOffer.size, 'SIZE');
      need(EBadgeTlvOtaOffer.crc32, 'CRC32');
      digest(EBadgeTlvOtaOffer.name, 'NAME');
      exact(EBadgeTlvOtaOffer.size, 'SIZE', 4);
      exact(EBadgeTlvOtaOffer.crc32, 'CRC32', 4);
      final oty = f.value(EBadgeTlvOtaOffer.type);
      if (oty != null && oty.isNotEmpty && oty[0] != EBadgeFileType.bin) {
        out.add(EBadgeViolation('TYPE=0x${_hx(oty[0])}，OTA 恒为 BIN(0x06)'));
      }

    case EBadgeCmd.d2hBindConfirm:
      need(EBadgeTlvBind.confirmDecision, 'BIND_DECISION');
      exact(EBadgeTlvBind.confirmToken, 'BIND_TOKEN', EBadgeLimits.token);

    case EBadgeCmd.d2hBindResult:
      need(EBadgeTlvBind.resultStatus, 'BIND_STATUS');
      exact(EBadgeTlvBind.resultStatus, 'BIND_STATUS', 1);

    case EBadgeCmd.h2dBindOffer:
      need(EBadgeTlvBind.offerToken, 'BIND_OFFER');
      exact(EBadgeTlvBind.offerToken, 'BIND_OFFER', EBadgeLimits.token);

    case EBadgeCmd.h2dTokenEcho:
      need(EBadgeTlvBind.echoToken, 'BIND_TOKEN_CONFIRM');
      exact(EBadgeTlvBind.echoToken, 'BIND_TOKEN_CONFIRM', EBadgeLimits.token);

    case EBadgeCmd.h2dLogin:
      need(EBadgeTlvBind.loginToken, 'BIND_TOKEN_AUTH');
      exact(EBadgeTlvBind.loginToken, 'BIND_TOKEN_AUTH', EBadgeLimits.token);

    case EBadgeCmd.h2dUnbind:
    case EBadgeCmd.h2dClearData:
    case EBadgeCmd.h2dFactoryReset:
      if (f.tlvs.isNotEmpty) {
        out.add(EBadgeViolation('${f.cmdName} 是无参数命令，却带了 '
            '${f.tlvs.length} 条 TLV'));
      }

    case EBadgeCmd.h2dGetApInfo:
    case EBadgeCmd.h2dGetBattery:
    case EBadgeCmd.h2dGetStorage:
    case EBadgeCmd.h2dGetScreenOff:
    case EBadgeCmd.h2dGetStarWords:
      if (f.tlvs.isNotEmpty) {
        out.add(
            EBadgeViolation('${f.cmdName} 是无参数命令，却带了 ${f.tlvs.length} 条 TLV'));
      }

    case EBadgeCmd.h2dDebug:
      final sc = f.value(EBadgeTlvDebug.subcmd);
      if (sc == null) {
        out.add(const EBadgeViolation('DEBUG 缺 subcmd(type 0x01)'));
      } else if (sc.length != 1) {
        out.add(EBadgeViolation('DEBUG subcmd 长度 ${sc.length}B，约定 1B'));
      } else if (sc[0] == 0x00) {
        out.add(const EBadgeViolation('DEBUG subcmd=0x00，约定从 0x01 起'));
      }

    default:
      break;
  }

  return out;
}

/// 0x07 上报的必选字段检查（与请求同号，故单独拎出来）。
void _checkSysInfoReport(EBadgeFrame f, List<EBadgeViolation> out) {
  if (f.value(EBadgeTlvSysInfo.sn) == null) {
    out.add(const EBadgeViolation('SYS_INFO 缺 SN'));
  }
  final hw = f.value(EBadgeTlvSysInfo.hwVersion);
  if (hw != null && hw.length != 2) {
    out.add(EBadgeViolation('SYS_INFO HW 长度 ${hw.length}B，应为 2B'));
  }
  final sw = f.value(EBadgeTlvSysInfo.swVersion);
  if (sw != null && sw.length != 3) {
    out.add(EBadgeViolation(
        'SYS_INFO SW 长度 ${sw.length}B，应为 3B(major/minor/patch)'));
  }
}

String _hx(int v) => v.toRadixString(16).toUpperCase().padLeft(2, '0');
