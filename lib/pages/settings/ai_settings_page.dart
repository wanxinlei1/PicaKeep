part of 'settings_page.dart';

class AiSettingsPage extends StatefulWidget {
  const AiSettingsPage({this.width = 0, super.key});

  final double width;

  @override
  State<AiSettingsPage> createState() => _AiSettingsPageState();
}

class _AiSettingsPageState extends State<AiSettingsPage> {
  bool _providerExpanded = false;
  bool _showApiKey = false;
  bool _chineseReasoningSaving = false;

  // 15轮03号计划：OCR 配置区折叠态与 API Key 遮蔽态。
  bool _ocrExpanded = false;
  bool _showOcrApiKey = false;

  static const _templateBaseUrls = <String, String>{
    'openai_compat': 'http://localhost:11434/v1',
    'ollama': 'http://localhost:11434',
    'deepseek': 'https://api.deepseek.com',
    'openai': 'https://api.openai.com/v1',
    'custom': '',
  };

  /// Base URL 留空时按模板展示的占位提示（仅提示，不写入 settings；
  /// DeepSeek 模板留空时 [LlmClient.chat] 会在实际请求时 fallback 到该地址）。
  static const _templateBaseUrlHints = <String, String>{
    'openai_compat': 'http://localhost:11434/v1',
    'ollama': 'http://localhost:11434',
    'deepseek': 'https://api.deepseek.com',
    'openai': 'https://api.openai.com/v1',
    'custom': 'http://localhost:11434/v1',
  };

  /// DeepSeek 模板下的 Model ID 候选项；[_ModelIdAutocompleteField] 用它做下拉
  /// 建议，同时仍允许直接输入其他任意值。
  static const _deepseekModelPresets = <String>[
    'deepseek-v4-flash',
    'deepseek-v4-pro',
  ];

  bool get _anyCapabilityEnabled {
    return [
          aiCapabilitySearchOnlineSettingIndex,
          aiCapabilityDownloadComicSettingIndex,
          aiCapabilitySearchLocalSettingIndex,
          aiCapabilityQueryLocalLibrarySettingIndex,
          aiCapabilityResolveLocalItemsSettingIndex,
          aiCapabilityGetDownloadStatusSettingIndex,
          aiCapabilityQueryRemoteLibrarySettingIndex,
          aiCapabilityGetComicDetailSettingIndex,
          aiCapabilitySearchByImageSettingIndex,
          aiCapabilityReadAppLogsSettingIndex,
          aiCapabilityJsSourceSettingIndex,
        ].any((idx) => appdata.settings[idx] == '1') ||
        AiToolPluginStore.loadedRecords.any(
            (record) => record.enabled && record.plugin.kind == 'http_json') ||
        AiToolPluginStore.instance.maintenanceEnabled;
  }

  /// 40 号计划 §6.5.7：固定来源标签（只读）列表按当前可见源过滤。
  ///
  /// `aiPromptSourceTagToSource` 是协议常量，映射本身不能改；过滤遍历复用
  /// [visibleAiPromptSourceTagNames]，唯一谓词是 [ComicSourceSettings.isSourceListed]。
  List<String> get _visiblePromptSourceTagNames =>
      visibleAiPromptSourceTagNames(
        ComicSourceSettings.fromSettings(appdata.settings).isSourceListed,
      );

  void _setSetting(int index, String value) {
    setState(() {
      appdata.settings[index] = value;
    });
    appdata.updateSettings();
    if (index == showAiTabSettingIndex) {
      App.serviceConfigVersion.value++;
    }
  }

  void _toggleCapability(int index) {
    _setSetting(index, appdata.settings[index] == '1' ? '0' : '1');
  }

  Widget _buildSwitch({
    Key? key,
    required String title,
    String? subtitle,
    required int settingIndex,
    Widget? leading,
  }) {
    return SwitchListTile(
      key: key,
      secondary: leading,
      title: Text(title),
      subtitle: subtitle != null ? Text(subtitle) : null,
      value: appdata.settings[settingIndex] == '1',
      onChanged: (_) => _toggleCapability(settingIndex),
    );
  }

  // ── 127 号计划：AI 使用 JS 自定源（能力开关 193 + 已选源 194）─────────────

  /// 当前可选的 JS 源（已安装且启用，按显示名/key 排），显示名取 `ComicSource.name`。
  ///
  /// 只在 build / 打开面板时现读：源装/卸、启用/停用后回到设置页即反映最新集合，
  /// 不需要额外缓存或监听。
  List<_AiJsSourceOption> _availableAiJsSourceOptions() => <_AiJsSourceOption>[
        for (final key in aiAvailableJsSourceKeys())
          _AiJsSourceOption(key: key, name: ComicSource.find(key)?.name ?? key),
      ];

  /// 能力开关下的二级项：`选择 JS 源（已选/可用）`，点开底部悬浮多选面板。
  ///
  /// 没有已安装且启用的 JS 源时整行禁用并说明去处（不弹空面板）；`selectedCount`
  /// 只数「已选 ∩ 可用」——194 里为临时停用/已卸载源保留的旧勾选不计入，
  /// 也不显示成已选，避免出现「列表里看不到却算已选」的困惑。
  Widget _buildJsSourcePickerTile() {
    final options = _availableAiJsSourceOptions();
    if (options.isEmpty) {
      return ListTile(
        key: const ValueKey('ai-js-source-picker'),
        enabled: false,
        leading: const Icon(Icons.tune_outlined),
        title: Text('选择 JS 源'.tl),
        subtitle: Text(
          '还没有已安装且启用的 JS 源；请先在「漫画源 → 自定源」中安装并启用'.tl,
        ),
      );
    }
    final available = <String>{for (final option in options) option.key};
    final selectedCount =
        loadAiSelectedJsSourceKeys().where(available.contains).length;
    return ListTile(
      key: const ValueKey('ai-js-source-picker'),
      leading: const Icon(Icons.tune_outlined),
      title: Text('选择 JS 源（$selectedCount/${options.length}）'.tl),
      subtitle: Text('仅勾选的 JS 源会提供给 AI；源停用或卸载后自动排除'.tl),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _openAiJsSourcePicker(options),
    );
  }

  Future<void> _openAiJsSourcePicker(List<_AiJsSourceOption> options) async {
    final result = await _showAiJsSourcePickerSheet(
      context,
      options: options,
      selectedKeys: loadAiSelectedJsSourceKeys(),
    );
    if (result == null || !mounted) return;
    try {
      // 先落盘成功再刷新 UI（save 内失败会回滚槽值并 rethrow）。
      await saveAiSelectedJsSourceKeys(result);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存 JS 源选择失败：$error')),
      );
      return;
    }
    if (mounted) setState(() {});
  }

  /// 112 号计划：AI 工具与思考折叠显示（192）。
  ///
  /// ⚠️ 不复用 [_buildSwitch]：那个用 `settings[i] == '1'` 判断当前值，而 192 的
  /// **空串按「开」**（老盘兼容，见 [readAiToolRunFold] 注释），直接比较会把升级
  /// 用户显示成「关」。保存仍走 [_setSetting]（写 `'1'`/`'0'` + `updateSettings()`）。
  Widget _buildToolRunFoldTile() {
    return SwitchListTile(
      key: const ValueKey('ai-tool-run-fold-setting'),
      secondary: const Icon(Icons.unfold_less),
      title: Text('折叠工具与思考步骤'.tl),
      subtitle: Text('把连续的工具调用与思考过程合并成一条，点击展开；关闭则逐条显示'.tl),
      value: readAiToolRunFold(),
      onChanged: (enabled) =>
          _setSetting(aiToolRunFoldSettingIndex, enabled ? '1' : '0'),
    );
  }

  Widget _buildMaxToolRoundsTile() {
    const options = <String, String>{
      '5': '5 轮（默认）',
      '8': '8 轮',
      '12': '12 轮',
      '20': '20 轮',
      '0': '不限制',
    };
    final current = appdata.settings[aiMaxToolRoundsSettingIndex];
    final displayValue = options.containsKey(current) ? current : '5';
    return ListTile(
      leading: const Icon(Icons.loop_outlined),
      title: Text('最大工具调用轮次'.tl),
      subtitle: Text('每次对话最多进行多少轮工具调用；不限制时由模型自行判断结束'.tl),
      trailing: DropdownButton<String>(
        value: displayValue,
        underline: const SizedBox.shrink(),
        items: options.entries
            .map(
              (e) => DropdownMenuItem<String>(
                value: e.key,
                child: Text(e.value),
              ),
            )
            .toList(),
        onChanged: (v) {
          if (v != null) _setSetting(aiMaxToolRoundsSettingIndex, v);
        },
      ),
    );
  }

  /// 17号计划步骤 10：迷你索引条刻度上限。
  /// 结构照抄 [_buildMaxToolRoundsTile]，'0' 表示不限制（与 aiMaxToolRounds 同约定）。
  Widget _buildIndexBarMaxTicksTile() {
    const options = <String, String>{
      '4': '4 条',
      '6': '6 条（默认）',
      '8': '8 条',
      '12': '12 条',
      '24': '24 条',
      '0': '不限制',
    };
    final current = appdata.settings[aiIndexBarMaxTicksSettingIndex];
    final displayValue = options.containsKey(current) ? current : '6';
    return ListTile(
      leading: const Icon(Icons.drag_handle),
      title: Text('索引条刻度上限'.tl),
      subtitle: Text('只影响聊天页右边缘迷你索引条的横线数量；索引面板内始终列出全部'.tl),
      trailing: DropdownButton<String>(
        value: displayValue,
        underline: const SizedBox.shrink(),
        items: options.entries
            .map(
              (e) => DropdownMenuItem<String>(
                value: e.key,
                child: Text(e.value),
              ),
            )
            .toList(),
        onChanged: (v) {
          if (v != null) _setSetting(aiIndexBarMaxTicksSettingIndex, v);
        },
      ),
    );
  }

  Widget _buildSectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: Theme.of(context).colorScheme.primary,
            ),
      ),
    );
  }

  Widget _buildProviderSection() {
    final template = appdata.settings[aiProviderTemplateSettingIndex];
    final baseUrlHint = _templateBaseUrlHints[template] ??
        _templateBaseUrlHints['openai_compat']!;
    final modelPresets =
        template == 'deepseek' ? _deepseekModelPresets : const <String>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          title: Text('Provider 配置'.tl),
          subtitle: _anyCapabilityEnabled
              ? null
              : Text('请先开启至少一项能力'.tl,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12,
                  )),
          trailing: _anyCapabilityEnabled
              ? Icon(
                  _providerExpanded ? Icons.expand_less : Icons.expand_more,
                )
              : null,
          onTap: _anyCapabilityEnabled
              ? () => setState(() {
                    _providerExpanded = !_providerExpanded;
                  })
              : null,
        ),
        if (_anyCapabilityEnabled && _providerExpanded) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: DropdownButtonFormField<String>(
              decoration: InputDecoration(
                labelText: 'Provider 模板'.tl,
                border: const OutlineInputBorder(),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              ),
              initialValue: template.isEmpty ? null : template,
              hint: Text('请选择'.tl),
              items: const [
                DropdownMenuItem(
                    value: 'openai_compat',
                    child: Text('OpenAI 兼容 (Ollama 等)')),
                DropdownMenuItem(value: 'ollama', child: Text('Ollama')),
                DropdownMenuItem(value: 'deepseek', child: Text('DeepSeek')),
                DropdownMenuItem(value: 'openai', child: Text('OpenAI')),
                DropdownMenuItem(value: 'custom', child: Text('自定义')),
              ],
              onChanged: (value) {
                if (value == null) return;
                final defaultUrl = _templateBaseUrls[value] ?? '';
                setState(() {
                  appdata.settings[aiProviderTemplateSettingIndex] = value;
                  if (defaultUrl.isNotEmpty) {
                    appdata.settings[aiBaseUrlSettingIndex] = defaultUrl;
                  }
                });
                appdata.updateSettings();
              },
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _EditableSettingField(
              label: 'Base URL'.tl,
              settingIndex: aiBaseUrlSettingIndex,
              hint: baseUrlHint,
              onChanged: (v) {
                setState(() {
                  appdata.settings[aiBaseUrlSettingIndex] = v;
                });
                appdata.updateSettings();
              },
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _ObscurableSettingField(
              label: 'API Key'.tl,
              settingIndex: aiApiKeySettingIndex,
              obscure: !_showApiKey,
              onToggleObscure: () => setState(() => _showApiKey = !_showApiKey),
              onChanged: (v) {
                setState(() {
                  appdata.settings[aiApiKeySettingIndex] = v;
                });
                appdata.updateSettings();
              },
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _ModelIdField(
              settingIndex: aiModelIdSettingIndex,
              presets: modelPresets,
              hint: modelPresets.isEmpty ? 'gpt-4o-mini' : modelPresets.first,
              onChanged: (v) {
                setState(() {
                  appdata.settings[aiModelIdSettingIndex] = v;
                });
                appdata.updateSettings();
              },
            ),
          ),
          // 15轮03号计划：视觉开关（属主模型属性，放 Provider 配置区内）。
          _buildSwitch(
            title: '当前模型支持图片识别（视觉）'.tl,
            subtitle:
                '由你声明当前模型支持视觉。开启后可发送用户图片及按需获取的详情封面；关闭后用户图片经 OCR，封面仅保留文字详情'.tl,
            settingIndex: aiModelSupportsVisionSettingIndex,
            leading: const Icon(Icons.remove_red_eye_outlined),
          ),
          // 15轮06号计划：思考两个独立开关（请求侧 / 展示侧）。
          _buildSwitch(
            title: '开启思考'.tl,
            subtitle:
                '关闭时请求带 thinking:disabled；仅 DeepSeek 等支持该字段的服务生效，其他服务如报错请保持开启'
                    .tl,
            settingIndex: aiThinkingEnabledSettingIndex,
            leading: const Icon(Icons.psychology_outlined),
          ),
          _buildSwitch(
            title: '显示思考过程'.tl,
            subtitle: '在会话中流式展示并可展开思考；关闭后仍会接收并保存思考内容'.tl,
            settingIndex: aiShowReasoningSettingIndex,
            leading: const Icon(Icons.visibility_outlined),
          ),
          // 112 号计划：与 188 同组（都把「思考在会话里怎么呈现」作为一个开关）。
          _buildToolRunFoldTile(),
          SwitchListTile(
            key: const ValueKey('ai-chinese-reasoning-setting'),
            secondary: const Icon(Icons.translate),
            title: Text('思考使用中文'.tl),
            subtitle: Text('向模型请求使用中文思考，具体语言由模型决定'.tl),
            value: isAiChineseReasoningEnabled,
            onChanged: _chineseReasoningSaving
                ? null
                : (enabled) async {
                    setState(() => _chineseReasoningSaving = true);
                    try {
                      await setAiChineseReasoningEnabled(enabled);
                    } catch (_) {
                      if (mounted) {
                        showOperationFeedback(context, '思考语言保存失败，请重试',
                            status: OperationFeedbackStatus.failed);
                      }
                    } finally {
                      if (mounted) {
                        setState(() => _chineseReasoningSaving = false);
                      }
                    }
                  },
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _EditableSettingField(
              label: '其他参数（JSON）'.tl,
              settingIndex: aiModelParamsSettingIndex,
              hint: '{"temperature": 0.7}',
              maxLines: 3,
              onChanged: (v) {
                setState(() {
                  appdata.settings[aiModelParamsSettingIndex] = v;
                });
                appdata.updateSettings();
              },
            ),
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  final AiPromptTagSettingsController _promptTagSettings =
      AiPromptTagSettingsController.instance;

  // ── 15轮03号计划：OCR 接口配置区 ──────────────────────────────────────────

  /// 三个预设模板（决策F，写死为 const）。端点/字段名/取值路径取自各项目公开
  /// 文档（Umi-OCR HTTP API、PaddleOCR hubserving、PaddleX 服务化部署），
  /// 未对真实服务实测，属待验证假设；实测有误时另开计划改表即可。
  static const _ocrTemplatePresets = <String, Map<String, Object?>>{
    'umi': {
      'baseUrl': 'http://127.0.0.1:1224/api/ocr',
      'imageField': 'base64',
      'imageEncoding': 'b64',
      'extraBody': {
        'options': {'data.format': 'text'},
      },
      'resultPath': 'data',
    },
    'paddle_hub': {
      'baseUrl': 'http://127.0.0.1:8866/predict/ocr_system',
      'imageField': 'images',
      'imageEncoding': 'b64_array',
      'extraBody': <String, Object?>{},
      'resultPath': 'results[0][*].text',
    },
    'paddlex': {
      'baseUrl': 'http://127.0.0.1:8080/ocr',
      'imageField': 'file',
      'imageEncoding': 'b64',
      'extraBody': {'fileType': 1},
      'resultPath': 'result.ocrResults[0].prunedResult.rec_texts[*]',
    },
  };

  /// 读 144 号槽位的 OCR 配置 JSON；坏 JSON/非 Map 一律回退空表（防御式）。
  Map<String, dynamic> _readOcrConfig() {
    try {
      final decoded = jsonDecode(appdata.settings[aiOcrConfigSettingIndex]);
      if (decoded is Map<String, dynamic>) return Map.of(decoded);
    } catch (_) {}
    return <String, dynamic>{};
  }

  /// 所有 OCR 字段读写都走 144 这一个 JSON（合并写回）。
  void _updateOcrConfig(String key, Object? value) {
    final config = _readOcrConfig();
    config[key] = value;
    _setSetting(aiOcrConfigSettingIndex, jsonEncode(config));
  }

  /// 选中预设模板：一次性回填 template/imageField/imageEncoding/extraBody/
  /// resultPath，并在端点为空时填默认端点（思路同 Provider 模板回填）。
  void _applyOcrTemplate(String template) {
    final config = _readOcrConfig();
    config['template'] = template;
    final preset = _ocrTemplatePresets[template];
    if (preset != null) {
      config['imageField'] = preset['imageField'];
      config['imageEncoding'] = preset['imageEncoding'];
      config['extraBody'] = preset['extraBody'];
      config['resultPath'] = preset['resultPath'];
      final currentUrl = config['baseUrl'];
      if (currentUrl is! String || currentUrl.trim().isEmpty) {
        config['baseUrl'] = preset['baseUrl'];
      }
    }
    _setSetting(aiOcrConfigSettingIndex, jsonEncode(config));
  }

  Widget _buildOcrSection() {
    final config = _readOcrConfig();
    final type = config['type'] == 'generic' ? 'generic' : 'vision';
    final template = _ocrTemplatePresets.containsKey(config['template'])
        ? config['template'] as String
        : '';
    final extraBody = config['extraBody'];
    final extraBodyText = extraBody is Map
        ? jsonEncode(extraBody)
        : (extraBody?.toString() ?? '{}');
    String stringOf(String key) {
      final value = config[key];
      return value is String ? value : '';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          title: Text('OCR 接口（图片转文字兜底）'.tl),
          subtitle: _anyCapabilityEnabled
              ? null
              : Text('请先开启至少一项能力'.tl,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12,
                  )),
          trailing: _anyCapabilityEnabled
              ? Icon(_ocrExpanded ? Icons.expand_less : Icons.expand_more)
              : null,
          onTap: _anyCapabilityEnabled
              ? () => setState(() {
                    _ocrExpanded = !_ocrExpanded;
                  })
              : null,
        ),
        if (_anyCapabilityEnabled && _ocrExpanded) ...[
          SwitchListTile(
            secondary: const Icon(Icons.document_scanner_outlined),
            title: Text('启用 OCR 兜底'.tl),
            subtitle: Text('模型未声明支持视觉时，先把图片经 OCR 转成文字随消息发送'.tl),
            value: config['enabled'] == true,
            onChanged: (v) => _updateOcrConfig('enabled', v),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: DropdownButtonFormField<String>(
              decoration: InputDecoration(
                labelText: '接口类型'.tl,
                border: const OutlineInputBorder(),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              ),
              initialValue: type,
              items: const [
                DropdownMenuItem(value: 'vision', child: Text('OpenAI 兼容视觉模型')),
                DropdownMenuItem(
                    value: 'generic', child: Text('通用 OCR HTTP 服务')),
              ],
              onChanged: (v) {
                if (v != null) _updateOcrConfig('type', v);
              },
            ),
          ),
          const SizedBox(height: 12),
          if (type == 'vision') ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: 'Base URL'.tl,
                value: stringOf('baseUrl'),
                hint: 'http://localhost:11434/v1',
                onChanged: (v) => _updateOcrConfig('baseUrl', v),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: 'API Key'.tl,
                value: stringOf('apiKey'),
                obscure: !_showOcrApiKey,
                onToggleObscure: () =>
                    setState(() => _showOcrApiKey = !_showOcrApiKey),
                onChanged: (v) => _updateOcrConfig('apiKey', v),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: '模型名'.tl,
                value: stringOf('modelId'),
                hint: 'qwen-vl-max / llava 等',
                onChanged: (v) => _updateOcrConfig('modelId', v),
              ),
            ),
          ] else ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DropdownButtonFormField<String>(
                decoration: InputDecoration(
                  labelText: '服务模板'.tl,
                  border: const OutlineInputBorder(),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                initialValue: template,
                items: const [
                  DropdownMenuItem(value: '', child: Text('自定义')),
                  DropdownMenuItem(value: 'umi', child: Text('Umi-OCR')),
                  DropdownMenuItem(
                      value: 'paddle_hub',
                      child: Text('PaddleOCR hub serving')),
                  DropdownMenuItem(value: 'paddlex', child: Text('PaddleX')),
                ],
                onChanged: (v) {
                  if (v != null) _applyOcrTemplate(v);
                },
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: '端点 URL（完整，不拼接）'.tl,
                value: stringOf('baseUrl'),
                hint: 'http://127.0.0.1:1224/api/ocr',
                onChanged: (v) => _updateOcrConfig('baseUrl', v),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: '鉴权头（Header名:值，可空）'.tl,
                value: stringOf('authHeader'),
                hint: 'Authorization:Bearer xxx',
                onChanged: (v) => _updateOcrConfig('authHeader', v),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: '图片字段名'.tl,
                value: stringOf('imageField'),
                hint: 'base64',
                onChanged: (v) => _updateOcrConfig('imageField', v),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DropdownButtonFormField<String>(
                decoration: InputDecoration(
                  labelText: '编码形态'.tl,
                  border: const OutlineInputBorder(),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                initialValue: const {'b64', 'b64_array', 'data_uri'}
                        .contains(config['imageEncoding'])
                    ? config['imageEncoding'] as String
                    : 'b64',
                items: const [
                  DropdownMenuItem(value: 'b64', child: Text('纯 base64')),
                  DropdownMenuItem(
                      value: 'b64_array', child: Text('base64 包数组')),
                  DropdownMenuItem(
                      value: 'data_uri', child: Text('data URI 带前缀')),
                ],
                onChanged: (v) {
                  if (v != null) _updateOcrConfig('imageEncoding', v);
                },
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: '额外请求体 JSON'.tl,
                value: extraBodyText,
                hint: '{"options":{"data.format":"text"}}',
                maxLines: 3,
                // 合法 JSON 对象存 Map；中间态/非法 JSON 原样存字符串保住用户
                // 输入（AiOcrConfig.fromSettings 对非 Map 防御式回退空表）。
                onChanged: (v) {
                  Object? parsed;
                  try {
                    parsed = jsonDecode(v);
                  } catch (_) {
                    parsed = null;
                  }
                  _updateOcrConfig('extraBody', parsed is Map ? parsed : v);
                },
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OcrTextField(
                label: '结果取值路径'.tl,
                value: stringOf('resultPath'),
                hint: 'data 或 results[0][*].text',
                onChanged: (v) => _updateOcrConfig('resultPath', v),
              ),
            ),
          ],
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    unawaited(_initializePromptTagSettings());
    AiToolPluginStore.instance.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _initializePromptTagSettings() async {
    try {
      await _promptTagSettings.initialize();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('读取提示词标签失败：$error')),
      );
    }
  }

  String? _validatePromptTagName(String value, {String? originalName}) {
    return validateAiPromptTagName(
      value,
      existingNames: _promptTagSettings.tags.map((tag) => tag.name),
      originalName: originalName,
    )?.tl;
  }

  Future<void> _runPromptTagMutation(
    FutureOr<void> Function() mutation,
    String failureMessage,
  ) async {
    try {
      await mutation();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$failureMessage：$error')),
      );
    }
  }

  Future<void> _showPromptTagEditor({AiPromptTag? original}) async {
    final nameController = TextEditingController(text: original?.name ?? '');
    final promptController =
        TextEditingController(text: original?.prompt ?? '');
    String? nameError;
    String? promptError;
    final result = await showDialog<AiPromptTag>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          void submit() {
            final nextNameError = _validatePromptTagName(
              nameController.text,
              originalName: original?.name,
            );
            final nextPromptError =
                promptController.text.trim().isEmpty ? '完整提示词内容不能为空'.tl : null;
            if (nextNameError != null || nextPromptError != null) {
              setDialogState(() {
                nameError = nextNameError;
                promptError = nextPromptError;
              });
              return;
            }
            Navigator.of(dialogContext).pop(
              AiPromptTag(
                name: normalizeAiPromptTagName(nameController.text),
                prompt: promptController.text.trim(),
              ),
            );
          }

          return AlertDialog(
            title: Text(original == null ? '新增普通标签'.tl : '编辑普通标签'.tl),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: nameController,
                      autofocus: true,
                      decoration: InputDecoration(
                        labelText: '标签名称'.tl,
                        hintText: '例如：搜角色（可输入前导 #）'.tl,
                        errorText: nameError,
                        border: const OutlineInputBorder(),
                      ),
                      textInputAction: TextInputAction.next,
                      onChanged: (_) {
                        if (nameError != null) {
                          setDialogState(() => nameError = null);
                        }
                      },
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: promptController,
                      minLines: 4,
                      maxLines: 8,
                      decoration: InputDecoration(
                        labelText: '完整提示词'.tl,
                        hintText: '输入选择该标签后提供给 AI 的完整引导内容'.tl,
                        errorText: promptError,
                        alignLabelWithHint: true,
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (_) {
                        if (promptError != null) {
                          setDialogState(() => promptError = null);
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text('取消'.tl),
              ),
              FilledButton(onPressed: submit, child: Text('保存'.tl)),
            ],
          );
        },
      ),
    );
    nameController.dispose();
    promptController.dispose();
    if (result == null || !mounted) return;
    await _runPromptTagMutation(
      () => original == null
          ? _promptTagSettings.addTag(result)
          : _promptTagSettings.updateTag(original.name, result),
      original == null ? '新增标签失败'.tl : '编辑标签失败'.tl,
    );
  }

  Future<void> _confirmDeletePromptTag(AiPromptTag tag) async {
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text('删除普通标签'.tl),
            content: Text(
              '确定删除 #${tag.name}？此操作不会修改已保存到会话中的长期标签快照。'.tl,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text('取消'.tl),
              ),
              FilledButton.tonal(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text('删除'.tl),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    await _runPromptTagMutation(
      () => _promptTagSettings.deleteTag(tag.name),
      '删除标签失败'.tl,
    );
  }

  Future<void> _confirmRestoreDefaultPromptTags() async {
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text('恢复默认普通标签'.tl),
            content: Text(
              '这会用内置的默认普通标签集合替换当前普通标签列表，现有自定义标签将被移除。是否继续？'.tl,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text('取消'.tl),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text('恢复默认'.tl),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    await _runPromptTagMutation(
      _promptTagSettings.restoreDefaults,
      '恢复默认标签失败'.tl,
    );
  }

  Widget _buildPromptTagSection() {
    return AnimatedBuilder(
      animation: _promptTagSettings,
      builder: (context, _) {
        final tags = _promptTagSettings.tags;
        final initialized = _promptTagSettings.isInitialized;
        final migrationIssue =
            _promptTagSettings.defaultsMigrationBlockedReason ??
                _promptTagSettings.defaultsMigrationError;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSectionTitle('提示词标签'.tl),
            if (!initialized && migrationIssue == null)
              const LinearProgressIndicator()
            else if (initialized && _promptTagSettings.loadError != null)
              ListTile(
                leading: Icon(
                  Icons.warning_amber_rounded,
                  color: Theme.of(context).colorScheme.error,
                ),
                title: Text('已保存的标签数据无法解析'.tl),
                subtitle: Text(
                  '当前暂时显示空列表，原始数据不会被静默覆盖；可点击“恢复默认”重新建立默认普通标签。'.tl,
                ),
              ),
            // 06 S1：默认项补装失败/被阻断必须可观察，并给出显式重试入口。
            // 失败时不会标成功，所以重启或点重试都会再走一次提交。
            if (migrationIssue != null)
              ListTile(
                key: const ValueKey('ai-prompt-tags-migration-issue'),
                leading: Icon(
                  Icons.sync_problem_outlined,
                  color: Theme.of(context).colorScheme.error,
                ),
                title: Text(initialized ? '默认普通标签补装未完成'.tl : '提示词标签尚未就绪'.tl),
                subtitle: Text(
                  migrationIssue.tl,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: TextButton(
                  onPressed: () => _runPromptTagMutation(
                    _promptTagSettings.retryPendingDefaultsMigration,
                    '重试补装默认普通标签失败'.tl,
                  ),
                  child: Text('重试'.tl),
                ),
              ),
            SwitchListTile(
              secondary: const Icon(Icons.all_inclusive),
              title: Text('长期生效'.tl),
              subtitle: Text(
                (_promptTagSettings.longTermEnabled
                        ? '已开启：新选择会写入当前会话，之后轮次和重开会话继续有效。'
                        : '已关闭：新选择仅对当前一次完整回复/工具循环有效。')
                    .tl,
              ),
              value: _promptTagSettings.longTermEnabled,
              onChanged: initialized
                  ? (value) => _runPromptTagMutation(
                        () => _promptTagSettings.setLongTermEnabled(value),
                        '更新长期生效设置失败'.tl,
                      )
                  : null,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text(
                '关闭开关只影响后续选择，不会自动清除已写入会话的长期标签或来源；请在聊天快捷面板中显式清除。'.tl,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.public_outlined),
              title: Text('固定来源标签（只读）'.tl),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    for (final name in _visiblePromptSourceTagNames)
                      InputChip(
                        label: Text("#$name"),
                        onPressed: null,
                        tooltip: '固定来源协议，不可编辑'.tl,
                      ),
                    Text(
                      '不选 = 全部来源'.tl,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.end,
                children: [
                  Text(
                    '普通标签'.tl,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  TextButton.icon(
                    onPressed:
                        initialized ? _confirmRestoreDefaultPromptTags : null,
                    icon: const Icon(Icons.restore),
                    label: Text('恢复默认'.tl),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: initialized ? _showPromptTagEditor : null,
                    icon: const Icon(Icons.add),
                    label: Text('新增'.tl),
                  ),
                ],
              ),
            ),
            if (initialized && tags.isEmpty)
              ListTile(
                leading: const Icon(Icons.label_off_outlined),
                title: Text('暂无普通标签'.tl),
                subtitle: Text('可新增自定义标签，或恢复默认普通标签。'.tl),
              )
            else if (initialized)
              for (final tag in tags)
                ListTile(
                  leading: const Icon(Icons.tag),
                  title: Text('#${tag.name}'),
                  subtitle: Text(
                    tag.prompt,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Wrap(
                    spacing: 0,
                    children: [
                      IconButton(
                        tooltip: '编辑'.tl,
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => _showPromptTagEditor(original: tag),
                      ),
                      IconButton(
                        tooltip: '删除'.tl,
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => _confirmDeletePromptTag(tag),
                      ),
                    ],
                  ),
                ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return buildTwoColumnLayout(widget.width, [
      _buildSectionTitle('底栏'.tl),
      _buildSwitch(
        title: '显示 AI 标签页'.tl,
        settingIndex: showAiTabSettingIndex,
        leading: const Icon(Icons.smart_toy_outlined),
      ),
      const Divider(),
      _buildSectionTitle('能力开关'.tl),
      _buildSwitch(
        title: '在线搜索'.tl,
        settingIndex: aiCapabilitySearchOnlineSettingIndex,
        leading: const Icon(Icons.travel_explore),
      ),
      _buildSwitch(
        key: const ValueKey('ai-js-source-switch'),
        title: 'JS 自定源'.tl,
        subtitle: '允许 AI 搜索 / 详情 / 下载已选中的 JS 自定源'.tl,
        settingIndex: aiCapabilityJsSourceSettingIndex,
        leading: const Icon(Icons.widgets_outlined),
      ),
      // 127 号计划：仅在总开关开启时展开二级项；关掉只收起，194 的选择保留。
      if (appdata.settings[aiCapabilityJsSourceSettingIndex] == '1')
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 32),
          child: _buildJsSourcePickerTile(),
        ),
      _buildSwitch(
        title: '下载漫画'.tl,
        subtitle: '开启「允许AI自动下载」后无需确认，直接加入下载队列'.tl,
        settingIndex: aiCapabilityDownloadComicSettingIndex,
        leading: const Icon(Icons.download_outlined),
      ),
      // 16轮05：仅当下载能力主开关开启时显示子toggle
      if (appdata.settings[aiCapabilityDownloadComicSettingIndex] == '1')
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 32),
          child: _buildSwitch(
            title: '允许AI自动下载'.tl,
            subtitle: '开启后直接加入下载队列；关闭后需你确认才下载'.tl,
            settingIndex: aiAutoDownloadEnabledSettingIndex,
            leading: const Icon(Icons.bolt_outlined),
          ),
        ),
      _buildSwitch(
        title: '本地库问答'.tl,
        settingIndex: aiCapabilityQueryLocalLibrarySettingIndex,
        leading: const Icon(Icons.library_books_outlined),
      ),
      _buildSwitch(
        title: '批量解析'.tl,
        settingIndex: aiCapabilityResolveLocalItemsSettingIndex,
        leading: const Icon(Icons.format_list_bulleted),
      ),
      _buildSwitch(
        title: '查询下载状态'.tl,
        settingIndex: aiCapabilityGetDownloadStatusSettingIndex,
        leading: const Icon(Icons.info_outline),
      ),
      _buildSwitch(
        title: '读取应用日志'.tl,
        subtitle: 'read_app_logs：允许 AI 读取脱敏后的运行日志（可能含漫画标题、URL、错误栈）；默认关闭'.tl,
        settingIndex: aiCapabilityReadAppLogsSettingIndex,
        leading: const Icon(Icons.receipt_long_outlined),
      ),
      _buildSwitch(
        title: '查看详情（不下载）'.tl,
        subtitle: 'get_comic_detail：按源和ID查看漫画完整详情，不加入下载队列'.tl,
        settingIndex: aiCapabilityGetComicDetailSettingIndex,
        leading: const Icon(Icons.visibility_outlined),
      ),
      _buildSwitch(
        title: '远程库查询'.tl,
        subtitle: '查询远程服务器已下载漫画（需已连接远程服务）'.tl,
        settingIndex: aiCapabilityQueryRemoteLibrarySettingIndex,
        leading: const Icon(Icons.cloud_done_outlined),
      ),
      _buildSwitch(
        title: '展示搜索清单'.tl,
        subtitle: 'display_result_list：将筛选后的漫画以清单卡片展示'.tl,
        settingIndex: aiCapabilityDisplayResultListSettingIndex,
        leading: const Icon(Icons.list_alt_outlined),
      ),
      _buildSwitch(
        title: '收藏管理'.tl,
        subtitle: 'manage_favorites：创建/删除收藏夹，添加/移除收藏'.tl,
        settingIndex: aiCapabilityManageFavoritesSettingIndex,
        leading: const Icon(Icons.bookmark_add_outlined),
      ),
      _buildSwitch(
        title: '以图搜源'.tl,
        subtitle:
            'search_by_image：对聊天中发送的图片在 soutubot.moe 反向搜索（需通过 Cloudflare 验证）'
                .tl,
        settingIndex: aiCapabilitySearchByImageSettingIndex,
        leading: const Icon(Icons.image_search_outlined),
      ),
      ListTile(
        leading: const Icon(Icons.extension_outlined),
        title: const Text('AI 工具插件'),
        subtitle: const Text('导入工具、诊断连接与恢复版本'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () async {
          await Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => const AiToolPluginsPage(),
          ));
          if (mounted) setState(() {});
        },
      ),
      _buildMaxToolRoundsTile(),
      const Divider(),
      // 17号计划步骤 10：消息索引相关设置。
      _buildSectionTitle('消息索引'.tl),
      _buildSwitch(
        title: '消息索引仅显示用户对话'.tl,
        subtitle: '关闭后 AI 回复也会进入索引面板'.tl,
        settingIndex: aiIndexUserOnlySettingIndex,
        leading: const Icon(Icons.person_outline),
      ),
      _buildIndexBarMaxTicksTile(),
      const Divider(),
      _buildProviderSection(),
      const Divider(),
      // 15轮03号计划：OCR 接口配置区。
      _buildOcrSection(),
      const Divider(),
      _buildPromptTagSection(),
      const Divider(),
      _buildSectionTitle('调试'.tl),
      ListTile(
        leading: const Icon(Icons.build_outlined),
        title: Text('AI 工具调试'.tl),
        subtitle: Text('查看工具列表、测试调用、检查开关状态'.tl),
        trailing: const Icon(Icons.chevron_right),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (ctx) => const AiToolDebugPage(),
            ),
          );
        },
      ),
    ]);
  }
}

class _EditableSettingField extends StatefulWidget {
  const _EditableSettingField({
    required this.label,
    required this.settingIndex,
    this.hint = '',
    this.maxLines = 1,
    required this.onChanged,
  });

  final String label;
  final int settingIndex;
  final String hint;
  final int maxLines;
  final ValueChanged<String> onChanged;

  @override
  State<_EditableSettingField> createState() => _EditableSettingFieldState();
}

class _EditableSettingFieldState extends State<_EditableSettingField> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: appdata.settings[widget.settingIndex]);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _ctrl,
      maxLines: widget.maxLines,
      decoration: InputDecoration(
        labelText: widget.label,
        hintText: widget.hint,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
      onChanged: widget.onChanged,
    );
  }
}

class _ObscurableSettingField extends StatefulWidget {
  const _ObscurableSettingField({
    required this.label,
    required this.settingIndex,
    required this.obscure,
    required this.onToggleObscure,
    required this.onChanged,
  });

  final String label;
  final int settingIndex;
  final bool obscure;
  final VoidCallback onToggleObscure;
  final ValueChanged<String> onChanged;

  @override
  State<_ObscurableSettingField> createState() =>
      _ObscurableSettingFieldState();
}

class _ObscurableSettingFieldState extends State<_ObscurableSettingField> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: appdata.settings[widget.settingIndex]);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _ctrl,
      obscureText: widget.obscure,
      decoration: InputDecoration(
        labelText: widget.label,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        suffixIcon: IconButton(
          icon: Icon(widget.obscure ? Icons.visibility_off : Icons.visibility),
          onPressed: widget.onToggleObscure,
        ),
      ),
      onChanged: widget.onChanged,
    );
  }
}

/// Model ID 输入框：`presets` 非空时表现为"文本框 + 聚焦/输入即弹出候选下拉"
/// （类似 Provider 模板下拉框的框内展开体验），同时保留自由输入任意值的能力；
/// `presets` 为空时退化为普通文本框。切换 Provider 模板导致 `presets`/底层
/// setting 值变化时，通过 [didUpdateWidget] 同步文本框显示，不需要外部改 key。
class _ModelIdField extends StatefulWidget {
  const _ModelIdField({
    required this.settingIndex,
    required this.presets,
    this.hint = '',
    required this.onChanged,
  });

  final int settingIndex;
  final List<String> presets;
  final String hint;
  final ValueChanged<String> onChanged;

  @override
  State<_ModelIdField> createState() => _ModelIdFieldState();
}

class _ModelIdFieldState extends State<_ModelIdField> {
  late TextEditingController _ctrl;
  late FocusNode _focusNode;

  // 15轮06号计划：模型列表拉取态。拉到了就只显示拉取结果（决策5），
  // 失败退回预置/手输并在 helperText 提示。
  List<String>? _fetchedModels;
  bool _loading = false;
  String? _fetchError;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: appdata.settings[widget.settingIndex]);
    _focusNode = FocusNode();
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void didUpdateWidget(_ModelIdField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final current = appdata.settings[widget.settingIndex];
    if (_ctrl.text != current) {
      _ctrl.text = current;
    }
    // 切模板（presets 变化）时作废上一模板的拉取结果。
    // 本文件是 settings_page.dart 的 part，不能自带 import；material 的
    // re-export 不含 foundation 的 listEquals，故手写等价比较。
    if (!_sameStringList(widget.presets, oldWidget.presets)) {
      _fetchedModels = null;
      _fetchError = null;
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    _ctrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    // “展开就自动获取”：下拉靠聚焦触发，聚焦瞬间即拉取。缓存 + in-flight
    // 去重保证反复聚焦不重复请求（成功 10 分钟 / 失败 30 秒内直接命中）。
    if (_focusNode.hasFocus) _triggerFetch();
  }

  Future<void> _triggerFetch() async {
    setState(() {
      _loading = true;
      _fetchError = null;
    });
    final result = await ModelListClient.fetch();
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result.ok) {
        _fetchedModels = result.models; // 决策5：成功后只显示拉取到的
        _fetchError = null;
      } else {
        _fetchedModels = null; // 失败退回预置/手输
        _fetchError = result.error;
      }
    });
    _refreshOptionsView();
  }

  /// 拉取结果就绪后强制 RawAutocomplete 重跑 optionsBuilder：
  /// RawAutocomplete 只监听 controller/focus 变化，外部 setState 不会刷新
  /// 已弹出的候选层。用 composing 微扰（同文本、不同 composing）触发两次
  /// value 变更再复原，文本与光标不动。
  void _refreshOptionsView() {
    if (!_focusNode.hasFocus) return;
    final value = _ctrl.value;
    _ctrl.value = value.copyWith(composing: const TextRange(start: 0, end: 0));
    _ctrl.value = value;
  }

  List<String> get _effectivePresets =>
      (_fetchedModels != null && _fetchedModels!.isNotEmpty)
          ? _fetchedModels!
          : widget.presets;

  static bool _sameStringList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    // 15轮06号计划：所有模板都可能拉到列表，统一走 RawAutocomplete
    // （options 为空时候选层本来就不显示，行为等同普通输入框）。
    return RawAutocomplete<String>(
      textEditingController: _ctrl,
      focusNode: _focusNode,
      optionsBuilder: (textEditingValue) {
        final presets = _effectivePresets;
        final query = textEditingValue.text.trim().toLowerCase();
        // 文本为空，或当前文本本身就是某个预设的完整值（意味着用户是刚选中/
        // 尚未主动做过筛选输入），都展示全部预设，而不是按 contains 收窄成
        // 只剩自己一项——否则点开下拉会看不到另一个预设选项。
        final isExactPreset = presets.any((p) => p.toLowerCase() == query);
        if (query.isEmpty || isExactPreset) return presets;
        return presets.where((p) => p.toLowerCase().contains(query));
      },
      onSelected: widget.onChanged,
      fieldViewBuilder: (context, controller, focusNode, onSubmitted) {
        return TextField(
          controller: controller,
          focusNode: focusNode,
          decoration: InputDecoration(
            labelText: 'Model ID'.tl,
            hintText: widget.hint,
            border: const OutlineInputBorder(),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            helperText:
                _fetchError == null ? null : '模型列表获取失败：$_fetchError（可手动输入）',
            helperMaxLines: 2,
            helperStyle: TextStyle(
                color: Theme.of(context).colorScheme.error, fontSize: 11),
            suffixIcon: _loading
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                // 点箭头：已展开则折叠（unfocus），未展开则聚焦+拉取。
                : IconButton(
                    icon: const Icon(Icons.arrow_drop_down),
                    onPressed: () {
                      if (_focusNode.hasFocus) {
                        _focusNode.unfocus();
                      } else {
                        _focusNode.requestFocus();
                        _triggerFetch();
                      }
                    },
                  ),
          ),
          onChanged: widget.onChanged,
        );
      },
      optionsViewBuilder: (context, onSelected, options) {
        return Align(
          alignment: Alignment.topLeft,
          child: Material(
            elevation: 4,
            borderRadius: BorderRadius.circular(4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200),
              child: ListView.builder(
                padding: EdgeInsets.zero,
                shrinkWrap: true,
                itemCount: options.length,
                itemBuilder: (context, index) {
                  final option = options.elementAt(index);
                  return ListTile(
                    dense: true,
                    title: Text(option),
                    onTap: () => onSelected(option),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 15轮03号计划：OCR 配置 JSON 子字段的文本框。
/// 既有 [_EditableSettingField]/[_ObscurableSettingField] 绑定整个 settingIndex
/// 槽位，不能复用于 JSON 子字段；本组件把 `settingIndex` 换成 `value` 初值 +
/// `onChanged` 回调，并加可选 `obscure`/`onToggleObscure` 覆盖 API Key 场景。
/// 模板回填等外部改值经 [didUpdateWidget] 同步显示；用户自己键入时
/// `value == _ctrl.text`，不会重置光标。
class _OcrTextField extends StatefulWidget {
  const _OcrTextField({
    required this.label,
    required this.value,
    this.hint = '',
    this.maxLines = 1,
    this.obscure = false,
    this.onToggleObscure,
    required this.onChanged,
  });

  final String label;
  final String value;
  final String hint;
  final int maxLines;
  final bool obscure;
  final VoidCallback? onToggleObscure;
  final ValueChanged<String> onChanged;

  @override
  State<_OcrTextField> createState() => _OcrTextFieldState();
}

class _OcrTextFieldState extends State<_OcrTextField> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value);
  }

  @override
  void didUpdateWidget(_OcrTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != oldWidget.value && widget.value != _ctrl.text) {
      _ctrl.text = widget.value;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _ctrl,
      maxLines: widget.obscure ? 1 : widget.maxLines,
      obscureText: widget.obscure,
      decoration: InputDecoration(
        labelText: widget.label,
        hintText: widget.hint,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        suffixIcon: widget.onToggleObscure == null
            ? null
            : IconButton(
                icon: Icon(
                  widget.obscure ? Icons.visibility_off : Icons.visibility,
                ),
                onPressed: widget.onToggleObscure,
              ),
      ),
      onChanged: widget.onChanged,
    );
  }
}

/// 127 号计划：AI 设置页「选择给 AI 使用的 JS 源」面板里的一个候选源。
///
/// 只描述显示需要的信息（sourceKey + 显示名），面板因此不认识 `ComicSource`
/// 注册表；调用方从 `aiAvailableJsSourceKeys()` 取 key、用 `ComicSource.name`
/// 填显示名，与在线搜索页源选择 chip 一致（label 用显示名，sourceKey 放 tooltip）。
@immutable
class _AiJsSourceOption {
  const _AiJsSourceOption({required this.key, required this.name});

  /// `ComicSource.key`（`custom_js_<key>`，保留大小写）。
  final String key;

  /// `ComicSource.name`（注册层已消歧的显示名）。
  final String name;
}

/// 打开「选择给 AI 使用的 JS 源」底部悬浮面板。
///
/// 返回用户确认后的完整勾选集合（可能含不在 [options] 里的旧选择，见
/// [_AiJsSourcePickerSheetState]）；取消（点遮罩 / 返回键 / 下拖关闭）返回 null。
Future<Set<String>?> _showAiJsSourcePickerSheet(
  BuildContext context, {
  required List<_AiJsSourceOption> options,
  required Iterable<String> selectedKeys,
}) {
  return showModalBottomSheet<Set<String>>(
    context: context,
    // 与本地收藏的收藏夹选择器同型：常驻头 + 可滚列表 + 常驻底栏，必须放开
    // 高度限制，否则 DraggableScrollableSheet 拿不到可用高度（列表被压扁）。
    isScrollControlled: true,
    builder: (_) => _AiJsSourcePickerSheet(
      options: options,
      selectedKeys: selectedKeys,
    ),
  );
}

/// 底部悬浮的 JS 源多选面板（形态参考 `showLocalFolderCopySheet`）。
///
/// 顶部把手 + 标题/说明 + 全选/清空 + `OptionChip` 多选（在线搜索页同款，label 用
/// 源显示名）+ 底栏「确定（N）」。不自己落盘：确认只把勾选集合回传，保存与失败
/// 提示由设置页 `_openAiJsSourcePicker` 负责（面板关闭后仍能弹 SnackBar）。
class _AiJsSourcePickerSheet extends StatefulWidget {
  const _AiJsSourcePickerSheet({
    required this.options,
    required this.selectedKeys,
  });

  /// 当前可用（已安装且启用）的 JS 源，顺序即 chip 顺序。
  final List<_AiJsSourceOption> options;

  /// 194 里已保存的全部 sourceKey（可能包含当前不可用源的旧勾选）。
  final Iterable<String> selectedKeys;

  @override
  State<_AiJsSourcePickerSheet> createState() => _AiJsSourcePickerSheetState();
}

class _AiJsSourcePickerSheetState extends State<_AiJsSourcePickerSheet> {
  late final Set<String> _optionKeys;

  /// 工作集 = 已保存的全部勾选（含当前不可用源）。「清空」会连它们一起清掉；
  /// 「全选」只补齐当前可用源；确认时原样回传，临时停用/卸载的源保留记录，
  /// 重新可用后自动恢复——与 `aiActiveJsSourceKeys()` 的「已选 ∩ 可用」一致。
  late final Set<String> _selected;

  @override
  void initState() {
    super.initState();
    _optionKeys = <String>{for (final option in widget.options) option.key};
    _selected = widget.selectedKeys
        .map((key) => key.trim())
        .where((key) => key.isNotEmpty)
        .toSet();
  }

  /// 当前可见（可用）勾选数：`选择 JS 源（N/M）` / `确定（N）` / 底部说明都用它。
  int get _selectedVisibleCount =>
      _selected.where(_optionKeys.contains).length;

  /// 194 里保留的、当前不可用源的已选记录数（不显示成 chip，但要让用户知情）。
  int get _hiddenSelectedCount => _selected.length - _selectedVisibleCount;

  void _toggle(String key) {
    setState(() {
      if (!_selected.remove(key)) _selected.add(key);
    });
  }

  void _selectAll() {
    setState(() => _selected.addAll(_optionKeys));
  }

  void _clear() {
    setState(_selected.clear);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selectedCount = _selectedVisibleCount;
    final hiddenCount = _hiddenSelectedCount;
    final summary = selectedCount == 0
        ? '未选择任何 JS 源：AI 不会使用 JS 源'
        : '已选 $selectedCount / ${widget.options.length} 个源'
            '${hiddenCount > 0 ? '；另有 $hiddenCount 个已选源当前不可用（保留记录）' : ''}';
    return DraggableScrollableSheet(
      key: const ValueKey('ai-js-source-sheet'),
      // 与本地收藏的收藏夹选择器同档：常驻头 + 列表 + 底栏，0.62 给 chip 区留够高度。
      initialChildSize: 0.62,
      minChildSize: 0.3,
      maxChildSize: 0.9,
      expand: false,
      builder: (BuildContext context, ScrollController scrollController) =>
          Column(
        children: [
          // ── 手把（与本地收藏选择器同口径：36 × 4、全圆角、outlineVariant）──
          const SizedBox(height: 8),
          Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(
              color: scheme.outlineVariant,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 12, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '选择给 AI 使用的 JS 源'.tl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton(
                  key: const ValueKey('ai-js-source-select-all'),
                  onPressed: widget.options.isEmpty ? null : _selectAll,
                  child: Text('全选'.tl),
                ),
                TextButton(
                  key: const ValueKey('ai-js-source-clear'),
                  onPressed: _selected.isEmpty ? null : _clear,
                  child: Text('清空'.tl),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '仅勾选的源会提供给 AI；只列出已安装且启用的 JS 源（长按 chip 可看 sourceKey）。'
                    .tl,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ),
          Expanded(
            child: widget.options.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Text(
                        '还没有已安装且启用的 JS 源'.tl,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  )
                : ListView(
                    controller: scrollController,
                    // 与在线搜索页的源选择区一致：Wrap + OptionChip（48dp 点击区）。
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 0,
                        children: [
                          for (final option in widget.options)
                            OptionChip(
                              key: ValueKey(('ai-js-source', option.key)),
                              label: option.name,
                              tooltip: option.key,
                              selected: _selected.contains(option.key),
                              onTap: () => _toggle(option.key),
                            ),
                        ],
                      ),
                    ],
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                summary.tl,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Divider(height: 1, color: scheme.outlineVariant),
          ),
          SafeArea(
            top: false,
            // 底栏口径与本地收藏选择器一致：左右 16、上 12、下 20，按钮 56 高。
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const ValueKey('ai-js-source-confirm'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(56),
                  ),
                  // 空选也允许确认（= 暂不给 AI 用任何 JS 源；与「清空」一致）。
                  onPressed: () => Navigator.of(context).pop(
                    <String>{..._selected},
                  ),
                  child: Text('确定（$selectedCount）'.tl),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
