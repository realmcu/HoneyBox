// ebadge_json_builder.dart
//
// 传文件页的 **JSON 快捷生成**：应援（0x83/0x84）与星语（0x80）的配置本来是
// 手写 JSON，字段名/枚举/颜色格式全都要和设备侧的严格解析器对齐，手打一个字符
// 写错就是一条 `FMT_UNSUPPORTED`。这里用表单拼出同样的字节。
//
// 设备侧的规则（照抄，别凭印象改）:
//   · 应援 `app/ziyew/resource/cheer_schema.c`
//       - 必填 `text`、`fontSize`（16..250）
//       - 颜色必须是 **"#RRGGBB"、大写十六进制**，长度恰好 7
//       - `bgFx` ∈ none/breathe/pulse/open/blur/rotate
//       - `textFx` ∈ static/scroll/multiline/blink/rainbow
//       - **不认识字段直接判 MALFORMED**，所以只输出它认识的键
//       - 整份 ≤1024 B
//   · 星语 `app/ziyew/resource/res_star_json.c`
//       - `constellation` 必须是 12 星座中文名之一
//       - `days` 必须等于 `list` 的长度
//       - 每条 `{date, title, content}`；date 合法日期，title ≤64 B、content ≤256 B
//       - 整份 ≤16 KiB

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../services/ebadge_protocol.dart';
import '../../services/vector_font.dart';
import '../shared/color_picker_dialog.dart';
import 'ebadge_xfer_spec.dart';

/// 生成结果：JSON 正文 + （可选）按内容子集化的内置矢量字体。
class XferJsonResult {
  const XferJsonResult({
    required this.json,
    this.font,
    this.fontPackMissing = false,
    this.fontFromSystem = false,
  });

  final Uint8List json;
  final VectorFontBlob? font;

  /// 没有用上资源包字体（没下载）。
  final bool fontPackMissing;

  /// 字体是从**系统字体**子集化来的（提示文案要区分，免得用户以为用的是 MiSans）。
  final bool fontFromSystem;
}

/// 按功能包打开对应的 JSON 快捷生成表单；用户取消返回 null。
Future<XferJsonResult?> showXferJsonBuilder(
  BuildContext context, {
  required int pkgType,
}) async {
  if (pkgType == EBadgePkgType.starWords) {
    return showDialog<XferJsonResult>(
      context: context,
      builder: (_) => const _StarJsonDialog(),
    );
  }
  return showDialog<XferJsonResult>(
    context: context,
    builder: (_) => const _CheerJsonDialog(),
  );
}

/// 用**内置 MiSans** 按 [texts] 里出现的字做一份矢量字体子集。
///
/// 只带内容真正用到的字形：整份 TTF 有 8 MB，cut 到几十个字之后通常只有几 KB，
/// 正好落在设备对 FONT 成员的上限里（星语 512 KiB / 应援 128 KiB）。
Future<({VectorFontBlob? blob, bool packMissing, bool systemFont})>
    buildDefaultFontFor(Iterable<String> texts) async {
  final cps = codepointsOf(texts);
  if (cps.isEmpty) {
    return (blob: null, packMissing: false, systemFont: false);
  }
  final packed = await loadPackFont();
  if (packed != null) {
    return (
      blob: await buildVectorFontSubset(ttf: packed, codepoints: cps),
      packMissing: false,
      systemFont: false,
    );
  }
  // 没装资源包：**不跳回**，改用系统字体做同一套子集化（能找到的话）。
  final sys = await loadSystemFont();
  if (sys != null) {
    return (
      blob: await buildVectorFontSubset(ttf: sys, codepoints: cps),
      packMissing: true,
      systemFont: true,
    );
  }
  return (blob: null, packMissing: true, systemFont: false);
}

/// 拼一份应援 JSON（0x83/0x84 的 id0）。
///
/// 只输出设备认识的键；颜色写成 `#RRGGBB` 大写（`cheer_schema.c` 的
/// `color_parse` 只接受这一种写法）；文本与 `fontSize` 是必填。
String buildCheerJson({
  required String text,
  required int fontSize,
  required int textColor,
  required int bgColor,
  required String bgFx,
  required String textFx,
}) {
  final json = {
    'text': text,
    'fontSize': fontSize,
    'textColor': _hexRgb(textColor),
    'bgColor': _hexRgb(bgColor),
    'bgFx': bgFx,
    'textFx': textFx,
  };
  return const JsonEncoder.withIndent('  ').convert(json);
}

/// 拼一份星语 JSON（0x80 的 id0）：`days` 必须等于 `list` 长度，日期逐天递增。
String buildStarJson({
  required String zodiac,
  required DateTime start,
  required int days,
  required String title,
  required String content,
}) {
  final list = [
    for (var i = 0; i < days; i++)
      {
        'date': formatStarDate(start.add(Duration(days: i))),
        'title': title,
        'content': content,
      },
  ];
  final json = {'constellation': zodiac, 'days': days, 'list': list};
  return const JsonEncoder.withIndent('  ').convert(json);
}

/// 星语里的 `date` 字段格式：`YYYY-MM-DD`（设备按合法日期校验，年内按月日匹配）。
String formatStarDate(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// `#RRGGBB` 大写（丢掉 alpha）。
String _hexRgb(int argb) =>
    '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

// ── 应援（0x83 / 0x84）────────────────────────────────────────────────────

const _kBgFx = ['none', 'breathe', 'pulse', 'open', 'blur', 'rotate'];
const _kTextFx = ['static', 'scroll', 'multiline', 'blink', 'rainbow'];

class _CheerJsonDialog extends StatefulWidget {
  const _CheerJsonDialog();

  @override
  State<_CheerJsonDialog> createState() => _CheerJsonDialogState();
}

class _CheerJsonDialogState extends State<_CheerJsonDialog> {
  final _text = TextEditingController(text: '生日快乐');
  int _fontSize = 48;
  Color _textColor = Colors.white;
  Color _bgColor = Colors.black;
  String _bgFx = 'none';
  String _textFx = 'static';
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final text = _text.text;
    if (text.isEmpty) {
      setState(() => _error = '文本不能为空');
      return;
    }
    if (utf8.encode(text).length > 255) {
      setState(() => _error = '文本超过 255 字节');
      return;
    }
    final bytes = Uint8List.fromList(utf8.encode(buildCheerJson(
      text: text,
      fontSize: _fontSize,
      textColor: _textColor.toARGB32(),
      bgColor: _bgColor.toARGB32(),
      bgFx: _bgFx,
      textFx: _textFx,
    )));
    if (bytes.length > kXferCheerJsonMaxBytes) {
      setState(() =>
          _error = '生成 ${bytes.length} B，超过设备上限 $kXferCheerJsonMaxBytes B');
      return;
    }
    // 默认字体按正文做子集；资源包没下就只发 JSON（字体槽留空）。
    final fontRes = await buildDefaultFontFor([text]);
    if (!mounted) return;
    Navigator.of(context).pop(XferJsonResult(
      json: bytes,
      font: fontRes.blob,
      fontPackMissing: fontRes.packMissing,
      fontFromSystem: fontRes.systemFont,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('应援 JSON 快捷生成'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _text,
              decoration: const InputDecoration(
                labelText: '文本（≤255 字节）',
                isDense: true,
              ),
              maxLines: 2,
              minLines: 1,
            ),
            const SizedBox(height: 12),
            Text('字号 $_fontSize', style: const TextStyle(fontSize: 12)),
            Slider(
              value: _fontSize.toDouble(),
              min: 16,
              max: 250,
              divisions: 234,
              label: '$_fontSize',
              onChanged: (v) => setState(() => _fontSize = v.round()),
            ),
            Row(
              children: [
                _colorTile(
                    '文字色', _textColor, (c) => setState(() => _textColor = c)),
                const SizedBox(width: 12),
                _colorTile(
                    '背景色', _bgColor, (c) => setState(() => _bgColor = c)),
              ],
            ),
            const SizedBox(height: 12),
            _dropdown(
              '背景动效（bgFx）',
              _bgFx,
              _kBgFx,
              (v) => setState(() => _bgFx = v),
            ),
            const SizedBox(height: 8),
            _dropdown(
              '文字动效（textFx）',
              _textFx,
              _kTextFx,
              (v) => setState(() => _textFx = v),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('生成')),
      ],
    );
  }

  Widget _colorTile(String label, Color value, ValueChanged<Color> onPick) {
    return Expanded(
      child: InkWell(
        onTap: () async {
          // 复用全局取色器：返回 ARGB，去掉 alpha 只看 RGB。
          final picked = await showColorPickerDialog(context, value.toARGB32());
          if (picked != null) onPick(Color(picked));
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: value,
                  border: Border.all(color: Colors.black26),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              const SizedBox(width: 8),
              Text(label, style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _dropdown(
    String label,
    String value,
    List<String> options,
    ValueChanged<String> onChanged,
  ) {
    return Row(
      children: [
        Text(label, style: const TextStyle(fontSize: 12)),
        const SizedBox(width: 8),
        DropdownButton<String>(
          value: value,
          isDense: true,
          items: [
            for (final o in options) DropdownMenuItem(value: o, child: Text(o)),
          ],
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ],
    );
  }
}

// ── 星语（0x80）───────────────────────────────────────────────────────────

const _kZodiac = [
  '白羊座',
  '金牛座',
  '双子座',
  '巨蟹座',
  '狮子座',
  '处女座',
  '天秤座',
  '天蝎座',
  '射手座',
  '摩羯座',
  '水瓶座',
  '双鱼座',
];

class _StarJsonDialog extends StatefulWidget {
  const _StarJsonDialog();

  @override
  State<_StarJsonDialog> createState() => _StarJsonDialogState();
}

class _StarJsonDialogState extends State<_StarJsonDialog> {
  String _zodiac = _kZodiac.first;
  DateTime _start = DateTime.now();
  int _days = 7;
  final _title = TextEditingController(text: '今日星语');
  final _content = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final title = _title.text.trim();
    final content = _content.text.trim();
    if (content.isEmpty) {
      setState(() => _error = '正文不能为空');
      return;
    }
    if (utf8.encode(title).length > 64) {
      setState(() => _error = '标题超过 64 字节');
      return;
    }
    if (utf8.encode(content).length > 256) {
      setState(() => _error = '正文超过 256 字节');
      return;
    }
    final bytes = Uint8List.fromList(utf8.encode(buildStarJson(
      zodiac: _zodiac,
      start: _start,
      days: _days,
      title: title,
      content: content,
    )));
    if (bytes.length > kXferStarJsonMaxBytes) {
      setState(() => _error = '生成 ${bytes.length} B，超过 16 KiB 上限（减少天数或正文）');
      return;
    }
    // 设备要能渲染这些字：星座名、标题、正文一起做子集。
    final fontRes = await buildDefaultFontFor([_zodiac, title, content]);
    if (!mounted) return;
    Navigator.of(context).pop(XferJsonResult(
      json: bytes,
      font: fontRes.blob,
      fontPackMissing: fontRes.packMissing,
      fontFromSystem: fontRes.systemFont,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('星语 JSON 快捷生成'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text('星座', style: TextStyle(fontSize: 12)),
                const SizedBox(width: 8),
                DropdownButton<String>(
                  value: _zodiac,
                  isDense: true,
                  items: [
                    for (final z in _kZodiac)
                      DropdownMenuItem(value: z, child: Text(z)),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _zodiac = v);
                  },
                ),
              ],
            ),
            Row(
              children: [
                const Text('起始日期', style: TextStyle(fontSize: 12)),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: () async {
                    final d = await showDatePicker(
                      context: context,
                      initialDate: _start,
                      firstDate: DateTime(2000),
                      lastDate: DateTime(2100),
                    );
                    if (d != null) setState(() => _start = d);
                  },
                  child: Text(formatStarDate(_start)),
                ),
              ],
            ),
            Text('天数 $_days（days 必须等于 list 长度）',
                style: const TextStyle(fontSize: 12)),
            Slider(
              value: _days.toDouble(),
              min: 1,
              max: 31,
              divisions: 30,
              label: '$_days',
              onChanged: (v) => setState(() => _days = v.round()),
            ),
            TextField(
              controller: _title,
              decoration: const InputDecoration(
                labelText: '标题（≤64 字节，每天相同）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _content,
              decoration: const InputDecoration(
                labelText: '正文（≤256 字节，每天相同）',
                isDense: true,
              ),
              maxLines: 4,
              minLines: 2,
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('生成')),
      ],
    );
  }
}
