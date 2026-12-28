import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/components/select.dart' show Select;
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';
import 'package:picakeep/foundation/source_settings_host.dart';
import 'package:picakeep/network/res.dart';

/// 非内置源（JS / 声明式）的设置列表，按 venera 风格渲染。
///
/// ## 为什么单独抽这个组件
///
/// 内置源的设置是**本仓自定义的槽位**（`settings[132]` 那种），有专属语义和定制
/// UI（API 分流、图片品质、签到……），必须原样保留；而非内置源的设置是
/// **源自己声明的**，形态直接来自 venera 的 JS API：`select` / `switch` /
/// `input`（外加 `callback`）。用 venera 同一套朴素 `ListTile` 渲染，既省事，
/// 也最接近源作者的预期——源的标题、选项文本、默认值都是照着 venera 写的。
///
/// ## 渲染规则（对齐 venera `comic_source_page.dart:908-996`）
///
/// - `select` → `ListTile` + 右侧下拉（`components/select.dart` 的 `Select`，
///   是本仓既有的"右侧小下拉"形态）；
/// - `switch` → `ListTile` + `Switch`（**不用** `SwitchListTile`：venera 是
///   title 在左、开关在最右，`SwitchListTile` 的开关位置随平台走，桌面端会
///   贴到标题右边）；
/// - `input` → `ListTile`，副标题是当前值（单行省略），右侧编辑图标；
/// - `callback` → `ListTile` + 按钮（按钮文字取源的 `buttonText`，缺省「执行」）。
///   函数本体不在索引里（安装期已净化），但运行中的源实例上还能取到；点击时由
///   `SourceSettingsHost.invokeCallback` 现取现调。只有安装期**明确探到没有
///   函数**（`hasCallback == false`）才不画——老源索引里没有这一位，函数本体却
///   一直在磁盘 `.js` 里，跳过会让用户不重装源就永远用不到这个功能；
/// - 未知 `type` → 跳过并记 warning（**不抛错**：一个源声明错了类型，不该让
///   整个设置页打不开）。
///
/// ⚠️ 本组件是 `StatefulWidget` 且以**自身状态**为准：`source_settings.host`
/// 的数据源（`ComicSource.data` / `JsSources` 的内存缓存）不是 `Listenable`，
/// 改了不会通知 UI。所以每次选择/切换先 `setState` 再异步落盘，落盘失败的提示
/// 由调用方通过 [onSaveError] 统一处理（与设置页的 SnackBar 风格一致）。
class SourceSettingsList extends StatefulWidget {
  const SourceSettingsList({
    super.key,
    required this.host,
    this.busy = false,
    this.emptyHint,
    this.onSaveError,
    this.onEditInput,
  });

  /// 设置数据源（JS 源有实现；声明式源暂为只读的空数据源）。
  final SourceSettingsHost host;

  /// 外部忙碌态（如页面正在初始化）：为 true 时所有控件禁用。
  final bool busy;

  /// 源没有任何可渲染的设置项时要不要说明；null（默认）= 什么都不画。
  ///
  /// ## 为什么默认改成「不画」（2026-12-12 用户要求）
  ///
  /// 用户原话：「我们这里不是还有一行字吗，这个可以去除掉」——指的就是
  /// 「该源没有提供可调整的设置」这句灰字。它对用户没有信息量：源本来就没声明设置，
  /// 多一行灰字只是噪音，还会让展开区看着比别的源"多一块"。
  ///
  /// 参数能力**保留**（别的调用方/将来可能需要一句说明时才传），两个页面都不传。
  /// ⚠️ 注意与「装信息还没装载完成」区分：那是调用方在构造本组件**之前**渲染的
  /// 「设置项暂不可用 / 请重新安装」分支（`host.isAvailable == false`），走不到这里
  /// ——「确实没有设置」与「暂时读不到」永远不能合并成同一种空态。
  final String? emptyHint;

  /// 保存失败后的统一处理；为 null 时只记日志。
  final void Function(Object error)? onSaveError;

  /// 自定义 `input` 项的编辑对话（返回 null 表示取消）。
  ///
  /// 抽成注入点而不是写死 `AlertDialog`，因为两个消费方的风格不同：设置页用页面
  /// 级对话框，账号页/测试用最小实现。默认实现见 [_editInputDialog]。
  final Future<String?> Function(
    BuildContext context,
    SourceSettingDeclaration declaration,
    String current,
  )? onEditInput;

  @override
  State<SourceSettingsList> createState() => _SourceSettingsListState();
}

class _SourceSettingsListState extends State<SourceSettingsList> {
  /// 正在保存 / 正在执行的设置键集合（只禁用该项，不阻塞整个列表）。
  ///
  /// 两类占用的语义不同（保存 vs 执行 callback），但互斥粒度一致：同一项不许
  /// 并发操作。复用一份集合避免同一项既在保存又在执行；按钮禁用与副标题提示
  /// 都从这里读。
  final Set<String> _busyKeys = {};

  /// 输入项的即时值：用户确认后先显示新值，落盘失败再回滚。
  final Map<String, String> _pendingInput = {};

  SourceSettingsHost get _host => widget.host;

  /// 把一段**源声明文案**翻成当前界面语言。
  ///
  /// 源可以在类里声明 `translation = {'zh_CN': {'Refresh Domain List': '刷新域名列表'}}`
  /// （venera JS API），设置项的标题 / 按钮文字 / 选项文本写的是英文原文，展示时
  /// 由宿主查表替换。翻译纯展示、不改落盘值：源的 `loadSetting` 只认键与值。
  ///
  /// 取不到源 key（声明式源未来接入、或测试夹具用了别的 label）时原样返回——
  /// 翻译是增强，不该成为面板打不开的理由。
  String _translated(String text) {
    final jsKey = jsKeyOfSourceKey(_host.sourceLabel);
    if (jsKey == null) return text;
    return JsSources.translateSourceText(jsKey, text);
  }

  /// 生成一份标题已翻译的声明副本。
  ///
  /// 默认输入对话框（[defaultSourceSettingInputDialog]）只认 [SourceSettingDeclaration]，
  /// 而它的标题来自声明本身；这里复制一份只替换标题，避免为了一个标题翻译去改
  /// 对话框的公共签名（测试与其它调用方都在用）。
  SourceSettingDeclaration _translatedDeclaration(
      SourceSettingDeclaration declaration) {
    final translated = _translated(declaration.title);
    if (translated == declaration.title) return declaration;
    return SourceSettingDeclaration(
      key: declaration.key,
      type: declaration.type,
      title: translated,
      defaultValue: declaration.defaultValue,
      options: declaration.options,
      validatorPattern: declaration.validatorPattern,
      buttonText: declaration.buttonText,
      hasCallback: declaration.hasCallback,
    );
  }

  Future<void> _save(String key, Object? value) async {
    if (_busyKeys.contains(key)) return;
    final previous = _host.savedSettings[key];
    setState(() => _busyKeys.add(key));
    try {
      await _host.writeSetting(key, value);
    } catch (error) {
      Log.warning('源设置', '${_host.sourceLabel} 保存 $key 失败：$error');
      // 回滚显示：数据源没存进去，界面就不能停在新值上。
      if (mounted) {
        setState(() {
          if (previous == null) {
            _pendingInput.remove(key);
          } else {
            _pendingInput[key] = '$previous';
          }
        });
      }
      widget.onSaveError?.call(error);
    } finally {
      if (mounted) setState(() => _busyKeys.remove(key));
    }
  }

  Future<void> _editInput(SourceSettingDeclaration declaration, String current) async {
    final editor = widget.onEditInput ?? defaultSourceSettingInputDialog;
    final value = await editor(context, _translatedDeclaration(declaration), current);
    if (value == null || value == current) return;
    if (!mounted) return;
    setState(() => _pendingInput[declaration.key] = value);
    await _save(declaration.key, value);
  }

  /// 执行一个 callback 设置项，并把结果用 SnackBar 告诉用户。
  ///
  /// 失败原因取 `Res.errorMessage`（不是 `onSaveError`）：`onSaveError` 是「设置
  /// 保存失败」的语义，执行源函数失败跟保存无关，混用会让调用方弹错提示。
  ///
  /// 防连点：`_busyKeys` 先占位再发起调用，按钮同时置灰；即使两次点击在同一帧
  /// 内进来，第二次也会被这里的判据挡掉。
  Future<void> _invokeCallback(SourceSettingDeclaration declaration) async {
    final key = declaration.key;
    if (_busyKeys.contains(key)) return;
    setState(() => _busyKeys.add(key));
    late final Res<bool> result;
    try {
      result = await _host.invokeCallback(key);
    } catch (error) {
      // 宿主实现本该把错误转成 Res.error；这里再兜一层，绝不让异常冒进 UI。
      Log.warning('源设置', '${_host.sourceLabel} 执行 $key 失败：$error');
      result = Res.error('执行失败：$error');
    } finally {
      if (mounted) setState(() => _busyKeys.remove(key));
    }
    if (!mounted) return;
    final jsKey = jsKeyOfSourceKey(_host.sourceLabel);
    final message = result.success
        ? '「${_translated(declaration.title)}」已执行'
        // 源抛出的错误原文里有它自己的英文提示（`Custom domain is not set` 等），
        // 展示前过一遍该源的 translation 表；宿主包的外层中文原样保留。
        : (jsKey == null
            ? result.errorMessageWithoutNull
            : JsSources.translateSourceMessage(
                jsKey, result.errorMessageWithoutNull));
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
  }

  @override
  Widget build(BuildContext context) {
    final declarations = _host.declarations;
    final children = <Widget>[];
    for (final declaration in declarations) {
      final tile = _buildTile(declaration);
      // 未知类型 / 确定没有函数的 callback：_buildTile 返回 null（已记日志），
      // 整行不出现。
      if (tile != null) children.add(tile);
    }
    if (children.isEmpty) {
      // 源没有声明任何设置，或声明的全部项都不支持（如只有一个安装期已确认
      // 没有函数的 callback）：
      // - 默认**什么都不画**（[emptyHint] 为 null）：用户明确要求去掉那句灰字，
      //   源本来就没有设置，说一句「没有设置」只是噪音；
      // - 传了 [emptyHint] 的调用方仍然得到那句说明（保留参数能力）。
      //
      // ⚠️ 「安装信息还没装载完成」不是这种情况：那是调用方在构造本组件之前就
      // 分流掉的另一条分支（`host.isAvailable == false`）。
      final hint = widget.emptyHint;
      if (hint == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
        child: Text(
          hint,
          textAlign: TextAlign.center,
          style: TextStyle(color: Theme.of(context).colorScheme.outline),
        ),
      );
    }
    return Column(mainAxisSize: MainAxisSize.min, children: children);
  }

  Widget? _buildTile(SourceSettingDeclaration declaration) {
    switch (declaration.type) {
      case 'select':
        return _buildSelect(declaration);
      case 'switch':
        return _buildSwitch(declaration);
      case 'input':
        return _buildInput(declaration);
      case 'callback':
        return _buildCallback(declaration);
      default:
        Log.warning('源设置',
            '${_host.sourceLabel} 的 ${declaration.key} 声明了未知 type「${declaration.type}」，已跳过');
        return null;
    }
  }

  Widget _buildSelect(SourceSettingDeclaration declaration) {
    final enabled = !widget.busy && !_busyKeys.contains(declaration.key);
    if (declaration.options.isEmpty) {
      // 声明了 select 却没给 options：无法渲染下拉，给一行只读说明。
      return ListTile(
        title: Text(_translated(declaration.title)),
        subtitle: const Text('源没有为该设置项提供选项'),
      );
    }
    final current = _host.valueOf(declaration);
    // Select 用字符串形态定位：选项值可能是数字，统一比字符串更稳。
    final values = <String>[];
    for (final option in declaration.options) {
      if (!values.contains(option.value)) values.add(option.value);
    }
    final titles = <String>[
      for (final value in values)
        // 选项文本同样是源声明文案（wnacg 的 `Custom Domain` / jm 的 `Refresh`），
        // 必须过 translation 表；没有译文的（域名、数字）原样显示。
        _translated(declaration.options
            .firstWhere((option) => option.value == value)
            .label),
    ];
    final normalized = current == null ? '' : '$current';
    return ListTile(
      title: Text(_translated(declaration.title)),
      trailing: Select(
        initialValue: values.contains(normalized) ? normalized : '',
        values: values,
        titles: titles,
        width: 132,
        enabled: enabled,
        onChanged: (value) {
          // 落盘取选项的**原始值**：源的 loadSetting 会拿它去比较
          //（`jm.js` 的 apiDomain 期望字符串，别的源可能写数字）。
          final option = declaration.options.firstWhere(
            (option) => option.value == value,
            orElse: () => declaration.options.first,
          );
          _save(declaration.key, option.rawValue);
        },
      ),
    );
  }

  Widget _buildSwitch(SourceSettingDeclaration declaration) {
    final enabled = !widget.busy && !_busyKeys.contains(declaration.key);
    return ListTile(
      title: Text(_translated(declaration.title)),
      trailing: Switch(
        value: _host.valueOf(declaration) == true,
        onChanged: enabled ? (value) => _save(declaration.key, value) : null,
      ),
    );
  }

  Widget _buildInput(SourceSettingDeclaration declaration) {
    final enabled = !widget.busy && !_busyKeys.contains(declaration.key);
    final raw = _pendingInput[declaration.key] ?? _host.valueOf(declaration);
    final current = raw == null ? '' : '$raw';
    return ListTile(
      title: Text(_translated(declaration.title)),
      subtitle: Text(
        current.isEmpty ? '未设置' : current,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: IconButton(
        icon: const Icon(Icons.edit),
        tooltip: '编辑',
        onPressed: enabled ? () => _editInput(declaration, current) : null,
      ),
    );
  }

  /// 渲染 `callback` 类型的设置项：一行标题 + 右侧执行按钮。
  ///
  /// - 只有明确探到源里没有函数（`canInvokeCallback == false`）才跳过；老源
  ///   （`hasCallback == null`）照画——函数本体一直在磁盘 `.js` 里，跳过等于让
  ///   用户不重装源就永远用不到；
  /// - 执行中按钮让位给进度圈、副标题写「正在执行…」并禁用：源函数可能要联网
  ///   （刷新域名 / 签到），没有反馈用户会以为点了没反应；
  /// - 成功 / 失败都弹 SnackBar；失败文案直接用宿主给的 `Res` 原因。
  Widget? _buildCallback(SourceSettingDeclaration declaration) {
    if (!declaration.canInvokeCallback) {
      Log.info('源设置',
          '${_host.sourceLabel} 的 ${declaration.key} 安装时已确认源里没有对应函数，已跳过');
      return null;
    }
    final running = _busyKeys.contains(declaration.key);
    final enabled = !widget.busy && !running;
    final buttonText = declaration.buttonText;
    // 源没写 buttonText，或写了个空串：用通用「执行」。
    final label = buttonText == null || buttonText.trim().isEmpty
        ? '执行'
        : _translated(buttonText);
    return ListTile(
      title: Text(_translated(declaration.title)),
      subtitle: running ? const Text('正在执行…') : null,
      trailing: running
          // 尺寸与按钮大致相当，避免执行中整行左右跳动。
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : TextButton(
              onPressed: enabled ? () => _invokeCallback(declaration) : null,
              child: Text(label),
            ),
    );
  }
}

/// 默认的 `input` 编辑对话：标题是设置项标题，输入框带 validator 即时校验。
///
/// 为什么不复用 `js_source/host/host_ui.dart` 的 `showInputDialog`：那条链路是
/// 源在自己的运行期弹窗（`UI.showInputDialog`），参数形态是 JS 消息映射；这里是
/// 宿主自己的面板，需要 validator（源码里带 `validator` 正则的设置项不少，
/// 如 `picacg.js` 的 API 地址、`komga.js` 的站点 URL）。
Future<String?> defaultSourceSettingInputDialog(
  BuildContext context,
  SourceSettingDeclaration declaration,
  String current,
) =>
    showDialog<String>(
      context: context,
      builder: (dialogContext) => _SourceSettingInputDialog(
        title: declaration.title,
        initialValue: current,
        validator: declaration.compiledValidator,
      ),
    );

class _SourceSettingInputDialog extends StatefulWidget {
  const _SourceSettingInputDialog({
    required this.title,
    required this.initialValue,
    this.validator,
  });

  final String title;
  final String initialValue;
  final RegExp? validator;

  @override
  State<_SourceSettingInputDialog> createState() =>
      _SourceSettingInputDialogState();
}

class _SourceSettingInputDialogState extends State<_SourceSettingInputDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialValue);
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text.trim();
    final validator = widget.validator;
    // 校验只拦"明显不合规"的输入：正则由源提供，宁可放过不可误杀——
    // 真正的约束在源侧（源会拿这个值拼 URL），这里不让用户输错后一头雾水。
    if (validator != null && value.isNotEmpty && !validator.hasMatch(value)) {
      setState(() => _error = '格式不符合该源的要求');
      return;
    }
    Navigator.of(context).pop(_controller.text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: '留空表示使用源默认值',
            errorText: _error,
          ),
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: (_) => _submit(),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
          FilledButton(onPressed: _submit, child: const Text('确定')),
        ],
      );
}

