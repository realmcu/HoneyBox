// ebadge_bind.dart
//
// eBadge 绑定 / 登录 / 维护（命令组 0xF0–0xF7）。
//
// **这条链路是 mi 固件所有其它命令的前置**，不是可选功能：
//
//   - 设备在 GAP 连上后 **3000ms** 内必须收到 F3 成功（登录或绑定成功），否则
//     主动断开链路（`bind_session.c` 的 auth gate）。所以登录必须尽早发，
//     详见 [EBadgeBindSession.autoLogin] 的调用时机。
//   - 未登录/S 未绑定链路，除 F0/F2/F4 与 0x0A–0x10 外，全部回
//     `0x04 RESULT = NOT_READY`。
//
// 两个 token 都是 **16 字节原始 MD5**（不是 32 字符 hex）：
//   - 出厂 token：`MD5(EB_BIND_DEFAULT_TOKEN_PASSPHRASE)`，全设备相同，只用于 F0；
//   - 设备 token：F1 下发，App 自行保存，之后每次连接用它 F4 登录。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'ebadge_link.dart';
import 'ebadge_protocol.dart';

/// 绑定链路的状态。只表示**本进程对这台设备的认知**，设备侧登录态随链路消亡。
enum EBadgeBindState {
  /// 还没试过登录/绑定。
  unknown,

  /// 正在登录或绑定。
  working,

  /// 已登录（本次链路）。
  authed,

  /// 本地没有 token，或设备的 token 与本地不符（需要重新绑定）。
  unbound,

  /// 登录/绑定失败（见 [EBadgeBindSession.lastError]）。
  failed,
}

/// 「设备 → 16B token」的本地存储。
///
/// 与 `DeviceTypeBindingStore` 同形：静态读写、失败一律吞掉、整份表缓存在内存。
/// 落盘用 hex 字符串（JSON 装不下 bytes 的优雅形态），读回来再转 16 字节。
class EBadgeBindTokenStore {
  EBadgeBindTokenStore._();

  static const _fileName = 'ebadge_bind_tokens.json';

  static Map<String, String>? _cache;
  static Future<Map<String, String>>? _inflight;

  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  static Future<Map<String, String>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    final pending = _inflight;
    if (pending != null) return pending;
    final future = _read();
    _inflight = future;
    try {
      return await future;
    } finally {
      _inflight = null;
    }
  }

  static Future<Map<String, String>> _read() async {
    var map = <String, String>{};
    try {
      final file = await _file();
      if (await file.exists()) {
        final raw = jsonDecode(await file.readAsString());
        if (raw is Map) {
          raw.forEach((k, v) {
            if (k is String && k.isNotEmpty && v is String && v.length == 32) {
              map[k] = v;
            }
          });
        }
      }
    } catch (_) {
      // 文件不存在 / 坏了 / 平台通道不可用 —— 当成「没绑过」。
    }
    _cache = map;
    return map;
  }

  /// 这台设备上次绑定得到的 token；没有返回 null。
  static Future<Uint8List?> tokenFor(String deviceId) async {
    if (deviceId.isEmpty) return null;
    final hex = (await _load())[deviceId];
    if (hex == null) return null;
    final out = Uint8List(EBadgeLimits.token);
    for (var i = 0; i < EBadgeLimits.token; i++) {
      out[i] = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16) ?? 0;
    }
    return out;
  }

  static Future<void> save(String deviceId, Uint8List token) async {
    if (deviceId.isEmpty || token.length != EBadgeLimits.token) return;
    final map = Map<String, String>.of(await _load());
    map[deviceId] = eBadgeHexDigest(token);
    _cache = map;
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode(map));
    } catch (_) {
      // 见类文档：存不下来最坏是下次要重新绑定。
    }
  }

  static Future<void> forget(String deviceId) async {
    final map = Map<String, String>.of(await _load());
    if (map.remove(deviceId) == null) return;
    _cache = map;
    try {
      final file = await _file();
      await file.writeAsString(jsonEncode(map));
    } catch (_) {}
  }
}

/// 绑定/登录会话。一次性使用：每次连接重新走 [autoLogin]。
class EBadgeBindSession {
  EBadgeBindSession({required this.link, required this.deviceId});

  final EBadgeLink link;
  final String deviceId;

  EBadgeBindState _state = EBadgeBindState.unknown;
  EBadgeBindState get state => _state;

  Uint8List? _token;
  Uint8List? get token => _token;

  String? _lastError;
  String? get lastError => _lastError;

  /// 上一次 [login] 是**被设备拒绝**（收到 F3 FAILED）还是别的失败（超时/没发出去）。
  ///
  /// 只有"被拒绝"才值得就地改走 F0 重绑：超时说明链路本身有问题，再发一条只会
  /// 把 3 秒认证窗口耗光。
  bool _lastLoginRejected = false;

  final _changes = StreamController<EBadgeBindState>.broadcast();
  Stream<EBadgeBindState> get changes => _changes.stream;

  void _set(EBadgeBindState s, {String? error}) {
    _state = s;
    _lastError = error ?? (s == EBadgeBindState.authed ? null : _lastError);
    if (!_changes.isClosed) _changes.add(s);
  }

  /// 连接后**立刻**调用（在 requestMtu 之前）：本地有 token 就走 F4 登录。
  ///
  /// [bindIfUnbound] 为 true 时，本地没有 token 就直接走 F0→F2 绑定一次。
  /// 这对调试台是必需的而不是便利：设备只给 3 秒窗口，未绑定时这两条路都得在
  /// 窗口内走完一条，否则链路必然被设备断开 —— 用户连设备页都留不住，更点不到
  /// 「绑定与登录」。默认 false 保留"只登录、不擅自绑定"的语义，由调用方决定。
  Future<String?> autoLogin({bool bindIfUnbound = false}) async {
    final stored = await EBadgeBindTokenStore.tokenFor(deviceId);
    if (stored != null) {
      final err = await login(token: stored);
      if (err == null) return null;
      // 设备**明确拒绝**了这个 token（F3 FAILED），不是超时。最常见的成因是设备
      // 侧刷过固件 / 恢复过出厂：KV 里的 token 没了，本地这份已经作废。
      //
      // 3 秒门禁还在跑，所以**不换连接**，就地补一次 F0→F2；成功了同一条链路
      // 直接进入已登录态。之前没有这条兜底，用户每次连接都会被设备踢掉，只能
      // 手动去解绑/重绑，而解绑本身又要求已登录 —— 死循环。
      if (!_lastLoginRejected || !bindIfUnbound) return err;
      link.logInfo('设备不认本地 token → 就地重新绑定（F0 → F2）', detail: '旧 token 作废');
      await EBadgeBindTokenStore.forget(deviceId);
      _token = null;
      return bind();
    }
    if (bindIfUnbound) {
      link.logInfo('本机没有该设备的 token → 自动绑定（F0 → F2）');
      return bind();
    }
    _set(EBadgeBindState.unbound);
    link.logInfo('本机没有该设备的绑定 token，需先绑定（0xF0 起）');
    return null;
  }

  /// F4 登录。成功即进入已登录态（本次链路）。
  Future<String?> login({Uint8List? token}) async {
    final tok =
        token ?? _token ?? await EBadgeBindTokenStore.tokenFor(deviceId);
    if (tok == null) {
      _set(EBadgeBindState.unbound);
      return _lastError = '本机没有该设备的绑定 token';
    }
    if (link.state != EBadgeLinkState.ready) {
      _set(EBadgeBindState.failed, error: 'BLE 通道未就绪，无法登录');
      return _lastError;
    }

    _set(EBadgeBindState.working);
    _lastLoginRejected = false;
    final r = await _await(
      send: () => link.send(
        EBadgeRequest.login(tok),
        'LOGIN token=${eBadgeHexDigest(tok)}',
      ),
      waitFor: EBadgeCmd.d2hBindResult,
      parse: EBadgeBindResultFrame.parse,
      what: '登录结果(0xF3)',
      timeout: const Duration(seconds: 5),
    );
    if (r is String) {
      _set(EBadgeBindState.failed, error: r);
      return r;
    }
    final frame = r as EBadgeBindResultFrame;
    if (!frame.succeed) {
      _lastLoginRejected = true;
      _set(EBadgeBindState.failed, error: '设备拒绝了本机的 token（F3 FAILED）');
      return _lastError;
    }
    _token = tok;
    _set(EBadgeBindState.authed);
    link.logInfo('已登录（本次链路）');
    return null;
  }

  /// F0 → F1 → F2 → F3。成功后会保存设备下发的新 token。
  ///
  /// 设备侧：已绑定 → F1 拒绝(reason=2)；出厂 token 不匹配 → 拒绝(reason=1)；
  /// 同意时 F1 带新 token，且整个 F1→F2 只有 **5 秒**、没有重传。
  Future<String?> bind() async {
    if (link.state != EBadgeLinkState.ready) {
      _set(EBadgeBindState.failed, error: 'BLE 通道未就绪，无法绑定');
      return _lastError;
    }

    _set(EBadgeBindState.working);
    final factory = eBadgeDefaultBindToken();
    final r = await _await(
      send: () => link.send(
        EBadgeRequest.bindOffer(factory),
        'BIND_OFFER(出厂 token)',
      ),
      waitFor: EBadgeCmd.d2hBindConfirm,
      parse: EBadgeBindConfirm.parse,
      what: '绑定确认(0xF1)',
      timeout: const Duration(seconds: 6),
    );
    if (r is String) {
      _set(EBadgeBindState.failed, error: r);
      return r;
    }
    final confirm = r as EBadgeBindConfirm;
    if (!confirm.accepted || confirm.token == null) {
      // reason=2（设备已绑定）是唯一**App 无解**的情形：F0 被拒，F5 解绑又要求
      // 已登录，软件层没有出路 —— 必须让用户知道要去设备上操作，而不是反复点。
      final msg = confirm.reason == 2
          ? '设备已被绑定，且不认本机的 token。请先在设备上解绑/恢复出厂，再重新绑定'
              '（${confirm.describe()}）'
          : '设备拒绝绑定：${confirm.describe()}';
      _set(EBadgeBindState.failed, error: msg);
      return msg;
    }

    final newToken = confirm.token!;
    final r2 = await _await(
      send: () => link.send(
        EBadgeRequest.tokenEcho(newToken),
        'TOKEN_ECHO token=${eBadgeHexDigest(newToken)}',
      ),
      waitFor: EBadgeCmd.d2hBindResult,
      parse: EBadgeBindResultFrame.parse,
      what: '绑定结果(0xF3)',
      timeout: const Duration(seconds: 6),
    );
    if (r2 is String) {
      _set(EBadgeBindState.failed, error: r2);
      return r2;
    }
    if (!(r2 as EBadgeBindResultFrame).succeed) {
      const msg = '设备拒绝了 token 回显（F3 失败），绑定未生效';
      _set(EBadgeBindState.failed, error: msg);
      return msg;
    }

    await EBadgeBindTokenStore.save(deviceId, newToken);
    _token = newToken;
    _set(EBadgeBindState.authed);
    link.logInfo('绑定成功，token 已保存', detail: eBadgeHexDigest(newToken));
    return null;
  }

  /// F5 解绑：设备删除 token，**用户素材全部保留**。
  Future<String?> unbind() => _maintenance(
        cmd: EBadgeCmd.h2dUnbind,
        frame: EBadgeRequest.unbind(),
        label: 'UNBIND 解绑',
        forgetToken: true,
      );

  /// F6 清数据（保留绑定）。
  Future<String?> clearData() => _maintenance(
        cmd: EBadgeCmd.h2dClearData,
        frame: EBadgeRequest.clearData(),
        label: 'CLEAR_DATA 清数据',
        forgetToken: false,
      );

  /// F7 恢复出厂（清数据 + 解绑；数据清不掉则保留绑定）。
  Future<String?> factoryReset() => _maintenance(
        cmd: EBadgeCmd.h2dFactoryReset,
        frame: EBadgeRequest.factoryReset(),
        label: 'FACTORY_RESET 恢复出厂',
        forgetToken: true,
      );

  /// F5/F6/F7 共用：无参数请求，统一由 0x04 RESULT 应答（TLV 0x01 = 命令号）。
  Future<String?> _maintenance({
    required int cmd,
    required Uint8List frame,
    required String label,
    required bool forgetToken,
  }) async {
    if (link.state != EBadgeLinkState.ready) {
      return _lastError = 'BLE 通道未就绪，无法执行 $label';
    }
    if (_state != EBadgeBindState.authed) {
      return _lastError = '未登录，设备会回 NOT_READY —— 先登录再执行 $label';
    }

    final r = await _await(
      send: () => link.send(frame, label),
      waitFor: EBadgeCmd.d2hResult,
      parse: EBadgeResult.parse,
      what: '$label 结果(0x04)',
      timeout: const Duration(seconds: 10),
      accept: (v) => v.cmd == cmd,
    );
    if (r is String) {
      _lastError = r;
      return r;
    }
    final res = r as EBadgeResult;
    if (res.code != EBadgeResultCode.succeed) {
      final msg = '$label 失败：${EBadgeResultCode.name(res.code)}'
          '${res.code == EBadgeResultCode.busy ? '（设备有传输/同屏/OTA 在进行）' : ''}';
      _lastError = msg;
      return msg;
    }

    if (forgetToken) {
      await EBadgeBindTokenStore.forget(deviceId);
      _token = null;
      _set(EBadgeBindState.unbound);
    }
    link.logInfo('$label 成功');
    return null;
  }

  /// 链路断开：设备侧登录态随之失效，本对象也做废。
  ///
  /// **不只处理 authed**：如果断链时正卡在 working（F4 已发、0xF3 没回来），
  /// 旧代码什么都不做，状态就永远停在「登录中…」—— 重新进页面时用户看到的就是它。
  /// unbound 保留（"本机没 token"这个结论与链路无关）。
  void onDisconnected() {
    if (_state != EBadgeBindState.unbound &&
        _state != EBadgeBindState.unknown) {
      _set(EBadgeBindState.unknown);
    }
  }

  Future<void> dispose() async {
    await _changes.close();
  }

  /// 等一个 D→H 帧：目标帧到了返回解析结果，超时返回原因字符串。
  Future<Object> _await<T>({
    required Future<bool> Function() send,
    required int waitFor,
    required T? Function(EBadgeFrame) parse,
    required String what,
    required Duration timeout,
    bool Function(T)? accept,
  }) async {
    final got = Completer<T>();
    final sub = link.frames.where((f) => f.cmd == waitFor).listen((f) {
      final v = parse(f);
      if (v == null || got.isCompleted) return;
      if (accept != null && !accept(v)) return;
      got.complete(v);
    });
    try {
      if (!await send()) {
        return '发送失败：$what';
      }
      try {
        final v = await got.future.timeout(timeout);
        return v as Object;
      } on TimeoutException {
        return '等待$what超时（${timeout.inSeconds}s）';
      }
    } finally {
      await sub.cancel();
    }
  }
}
