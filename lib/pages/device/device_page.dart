import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../providers/ble_provider.dart';
import '../../providers/ebadge_session_provider.dart';
import '../../providers/device_type_provider.dart';
import '../../services/device_type_store.dart';
import '../../services/ebadge_bind.dart';
import '../../services/ebadge_session.dart';
import '../../i18n/app_strings.dart';
import '../../theme/app_theme.dart';
import '../shared/app_drawer.dart';
import '../shared/disconnect_dialog.dart';
import 'device_features.dart';
import 'widgets/action_card.dart';

class DevicePage extends ConsumerStatefulWidget {
  final String deviceName;
  final String deviceId;

  const DevicePage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  @override
  ConsumerState<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends ConsumerState<DevicePage>
    with SingleTickerProviderStateMixin {
  late AnimationController _fadeController;
  late Animation<double> _fadeAnimation;

  /// Xpy 设备的协议会话。连上就把链路挂起来并登录 —— 设备的 3 秒认证窗口从
  /// GAP 连接起算，等用户点进某个功能页再登录就来不及了（链路会先被断开）。
  EBadgeSession? _session;

  @override
  void initState() {
    super.initState();
    _fadeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _fadeAnimation = CurvedAnimation(
      parent: _fadeController,
      curve: Curves.easeOut,
    );
    _fadeController.forward();
    _ensureDeviceType();
  }

  @override
  void dispose() {
    _session?.removeListener(_onSessionChanged);
    _fadeController.dispose();
    super.dispose();
  }

  /// 把这台设备的类型读进全局状态（设置页与设备页共用同一份）。
  ///
  /// 读到 xpy 就顺手把协议链路挂起来 —— 设备的认证窗口只有 3 秒，等到用户点开
  /// 某张卡再登录就来不及了。
  Future<void> _ensureDeviceType() async {
    await ref.read(deviceTypesProvider.notifier).ensureLoaded(widget.deviceId);
    if (!mounted) return;
    if (ref.read(deviceTypesProvider)[widget.deviceId] == DeviceType.xpy) {
      _attachProtocol();
    }
  }

  /// 挂载 eBadge 协议链路并**立刻登录**（未绑定时自动绑定一次）。
  ///
  /// 为什么在这里而不是功能页里：设备的认证窗口只有 3 秒，而用户从「连上」到
  /// 「点开某张卡」通常远超 3 秒。功能页里的 ensureAttached 是兜底，这里才是
  /// 真正不丢链路的那一次。
  void _attachProtocol() {
    final session = ref.read(eBadgeSessionProvider(EBadgeSessionArgs(
      deviceId: widget.deviceId,
      deviceName: widget.deviceName,
    )));
    if (!identical(_session, session)) {
      _session?.removeListener(_onSessionChanged);
      session.addListener(_onSessionChanged);
      _session = session;
    }
    // **不能因为 `_session != null` 就直接 return**：会话对象是按设备常驻的，
    // 第二次连接拿到的还是同一个实例。早退就意味着这次连接既不重新订阅、也不发
    // F4，设备 3 秒认证窗口一到就断链。ensureAttached 内部会判断"这条 ACL 还在
    // 不在"，重连时自己重走完整流程。
    session.ensureAttached(autoBind: true);
  }

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  /// 这台设备当前的类型。没读过 / 读不出来时按默认 Demo。
  DeviceType get _currentType =>
      ref.read(deviceTypesProvider)[widget.deviceId] ?? DeviceType.demo;

  /// 切到另一种设备类型。写进全局状态后，设置页和本页立刻一致；落盘是
  /// [DeviceTypesNotifier.set] 的事。
  void _setDeviceType(DeviceType type) {
    ref.read(deviceTypesProvider.notifier).set(widget.deviceId, type);
    if (type == DeviceType.xpy) _attachProtocol();
  }

  /// 顶栏那行协议状态。未登录必须能一眼看到 —— 否则用户只会看到"点了没反应"。
  String _protocolStateText() {
    final s = _session;
    if (s == null || s.attaching) return '协议：连接中…';
    if (!s.attached) return '协议：未挂载';
    return switch (s.bind.state) {
      EBadgeBindState.authed => '协议：已登录',
      EBadgeBindState.working => '协议：登录中…',
      EBadgeBindState.unbound => '协议：未绑定',
      EBadgeBindState.failed => '协议：登录失败',
      EBadgeBindState.unknown => '协议：未登录',
    };
  }

  /// 点顶部设备栏 —— 弹类型选择。
  Future<void> _pickDeviceType() async {
    final picked = await showModalBottomSheet<DeviceType>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => _DeviceTypeSheet(selected: _currentType),
    );
    if (picked == null) return;
    _setDeviceType(picked);
  }

  void _onDisconnectTap() async {
    // 复用共享确认对话框(EBadgeAppRoot 的返回键拦截也走同一份 UI)。
    final confirmed = await showDisconnectConfirmDialog(context);
    if (!confirmed || !mounted) return;
    // Clearing the connection makes the root gate fall back to the scanner
    // automatically.
    ref.read(bleNotifierProvider.notifier).disconnect();
  }

  void _open(String route) {
    Navigator.pushNamed(
      context,
      route,
      arguments: {
        'deviceName': widget.deviceName,
        'deviceId': widget.deviceId,
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    // 订阅全局类型表：设置页（抽屉里的「设备设置」）一改，这里立刻重排卡片。
    // 顺带把「改成 Xpy」这条路径接上协议链路 —— 设置页只写状态，不知道会话的存在。
    ref.listen<Map<String, DeviceType>>(deviceTypesProvider, (prev, next) {
      if (next[widget.deviceId] == DeviceType.xpy) _attachProtocol();
    });
    ref.watch(deviceTypesProvider);
    final DeviceType type = _currentType;
    final features = deviceFeaturesFor(type);
    final canPop = ModalRoute.of(context)?.canPop ?? false;

    return Scaffold(
      drawer: const AppDrawer(),
      // Let a rightward swipe from the left half of the screen open the drawer.
      drawerEdgeDragWidth: MediaQuery.sizeOf(context).width * 0.5,
      appBar: AppBar(
        leading: canPop ? const BackButton() : null,
        title: Text(widget.deviceName),
        actions: [
          TextButton.icon(
            onPressed: _onDisconnectTap,
            // Red icon flags the destructive action; the label stays white.
            icon: Icon(Icons.link_off, size: 18, color: cs.error),
            label: Text(AppStrings.of(context).disconnect),
            style: TextButton.styleFrom(foregroundColor: cs.onPrimary),
          ),
        ],
      ),
      body: FadeTransition(
        opacity: _fadeAnimation,
        // 左右内边距不再包在整块上,而是下放到各段自己身上 —— 中间那条分隔线要
        // 通到屏幕两侧,包在 padding 里就只能画到内容宽度。
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  // 设备栏(「WiFi 配网」左侧这一整块)可点:切换设备类型。
                  // 用 InkWell 而不是把整行包起来 —— 右侧的配网按钮是独立动作,
                  // 落在它的矩形里就该走它自己。
                  Expanded(
                    child: InkWell(
                      onTap: _pickDeviceType,
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: cs.primaryContainer,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Icon(Icons.bluetooth_connected,
                                  color: cs.primary, size: 22),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // 第一行就是那个下拉按钮的标签 —— 直接显示**当前
                                  // 类型名**,旁边挂一个箭头。写「设备类型」再加一行
                                  // 值等于让人先读标签、再读一次值。
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          type.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: tt.titleSmall
                                              ?.copyWith(color: cs.secondary),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      const Icon(Icons.expand_more,
                                          size: 18,
                                          color: AppTheme.textSecondary),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    widget.deviceName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: tt.bodySmall
                                        ?.copyWith(color: cs.outline),
                                  ),
                                  if (type == DeviceType.xpy)
                                    // 这一行也是**重试入口**：挂载/登录失败时点一下重新
                                    // 走一遍 ensureAttached（登录有 5 s 超时，不会又卡住）。
                                    GestureDetector(
                                      onTap: () {
                                        if (_session?.authed == true) return;
                                        _attachProtocol();
                                      },
                                      child: Text(
                                        _protocolStateText(),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: tt.labelSmall?.copyWith(
                                          color: _session?.authed == true
                                              ? cs.primary
                                              : cs.error,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  // 配网按钮不随类型变:它配的是设备的 Wi-Fi,与列哪些功能无关。
                  OutlinedButton.icon(
                    onPressed: () => _open('/wifi'),
                    icon: const Icon(Icons.wifi_tethering, size: 18),
                    label: Text(AppStrings.of(context).deviceWifiSetup),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ],
              ),
            ),
            // 设备栏与功能网格之间的分隔线。通到屏幕两侧,所以直接摆在 Column 里
            // —— 左右内边距已经下放到上下两段自己身上,这里不再需要抵消。
            Divider(height: 1, thickness: 1, color: cs.outline),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: features.isEmpty
                    ? const _NoFeatureHint()
                    // 只有一张卡时,GridView 按宽高比把这张卡拉满两列的宽度,
                    // 手机上就是一块约 300 px 高的大方块 —— 看着像页面坏了。
                    // 这种情形仍旧用同一个 GridView(尺寸、留白都和两张时一致),
                    // 只是把行高钉成一张卡的原始高度。
                    : features.length == 1
                        ? GridView(
                            physics: const BouncingScrollPhysics(),
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              mainAxisSpacing: 12,
                              crossAxisSpacing: 12,
                              mainAxisExtent: _kCardHeight,
                            ),
                            children: features
                                .map((f) => _buildCard(context, f))
                                .toList(),
                          )
                        : GridView.count(
                            crossAxisCount: 2,
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 12,
                            childAspectRatio: 1.25,
                            physics: const BouncingScrollPhysics(),
                            children: features
                                .map((f) => _buildCard(context, f))
                                .toList(),
                          ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCard(BuildContext context, DeviceFeature feature) => ActionCard(
        icon: feature.icon,
        title: AppStrings.of(context).featureTitle(feature.id),
        onTap: () => _open(feature.route),
      );
}

/// 网格里一张卡的标称高度。
///
/// 两列网格用的是宽高比形式(1.25),卡片高度随屏宽变;单张卡时换成定高,所以
/// 这里取一个典型手机宽度(360 dp)下那个宽高比算出来的高度 —— 两种排法的卡片
/// 看起来一样大,切换类型时网格不会「跳」一下。
const double _kCardHeight = (360 - 32 - 12) / 2 / 1.25;

/// 某类设备目前一张卡片都没有时的说明。
///
/// 现在两类设备都至少有一张卡,所以这条分支是给「将来新加的类型还没配功能」留的
/// —— 空白的网格看起来就是页面坏了,而不是「这一类设备还没东西可做」。
class _NoFeatureHint extends StatelessWidget {
  const _NoFeatureHint();

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    return Center(
      child: Text(
        AppStrings.of(context).deviceNoFeatures,
        style: tt.bodyMedium?.copyWith(color: AppTheme.textSecondary),
      ),
    );
  }
}

/// 设备类型选择面板。
class _DeviceTypeSheet extends StatelessWidget {
  const _DeviceTypeSheet({required this.selected});

  final DeviceType selected;

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Text(
              AppStrings.of(context).deviceTypeLabel,
              textAlign: TextAlign.center,
              style: tt.titleMedium,
            ),
          ),
          for (final type in DeviceType.values)
            ListTile(
              leading: Icon(
                type == selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: type == selected
                    ? Theme.of(context).colorScheme.primary
                    : AppTheme.textSecondary,
              ),
              title: Text(type.label, style: tt.bodyLarge),
              subtitle: Text(
                _describe(type, AppStrings.of(context)),
                style: tt.bodySmall?.copyWith(color: AppTheme.textSecondary),
              ),
              onTap: () => Navigator.of(context).pop(type),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  /// 类型的一句话说明 —— 直接说「会列出什么」,而不是产品线代号。
  static String _describe(DeviceType type, AppStrings strings) {
    final titles = deviceFeaturesFor(type)
        .map((f) => strings.featureTitle(f.id))
        .join(' · ');
    return titles.isEmpty ? strings.deviceNoFeatureShort : titles;
  }
}
