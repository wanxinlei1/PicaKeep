// ignore_for_file: avoid_unused_constructor_params, unused_element, no_leading_underscores_for_local_identifiers

part of 'settings_page.dart';

Widget buildExploreSettings(double width, BuildContext context) {
  return buildTwoColumnLayout(width, [
    // 分区依据 = **该设置实际改变页面上的哪一块**（用户第 4 点：「按实际功能
    // 区块分区」）。所以「浏览列表 / 布局」「卡片显示」「插画瀑布流」是三个
    // 独立分区，而不是笼统的"漫画卡片"。
    //
    // ⚠️ 历史沿革：本页原来只有 6 个分区（启动与列表 / 漫画卡片 / 在线浏览 /
    // 阅读器 / 内容过滤 / 其它）。本轮重新分区**只动分区标题的归属**，
    // 不增删任何设置项，也不改变各设置项的 `settingsIndex`
    // （移动设置项位置会改变用户已习惯的入口，24 号计划决策 4 明确禁止）。
    SettingsTitle('启动与运行'.tl),
    SelectSetting(
      title: "初始页面".tl,
      settingsIndex: 23,
      values: const ["0", "1"],
      titles: ["我".tl, "收藏".tl],
    ),
    SettingsTitle('列表与视图'.tl),
    SelectSetting(
      title: "漫画列表显示方式".tl,
      settingsIndex: 25,
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
      values: const ["0", "1"],
      titles: ["连续".tl, "分页".tl],
    ),
    SettingsTitle('卡片显示'.tl),
    SelectSetting(
      title: "漫画块显示模式".tl,
      settingsIndex: 44,
      values: const ["0", "1"],
      titles: ["详细".tl, "简略".tl],
      onChanged: (value) {
        appdata.appSettings.comicTileDisplayType = int.parse(value);
      },
    ),
    ListTile(
      title: Text("漫画块大小".tl),
      subtitle: const _ComicTileSizeSlider(),
    ),
    SelectSetting(
      title: "漫画块缩略图布局".tl,
      settingsIndex: 66,
      values: const ["0", "1"],
      titles: ["覆盖".tl, "容纳".tl],
    ),
    SwitchSetting(
      title: "显示收藏状态".tl,
      settingsIndex: 72,
    ),
    SwitchSetting(
      title: "显示阅读位置".tl,
      settingsIndex: 73,
    ),
    NewPageSetting(
      title: "卡片信息显示".tl,
      page: const ComicCardDisplaySetting(),
    ),
    NewPageSetting(
      title: "动效设置".tl,
      page: const CoverMotionSettingsPage(),
    ),
    // 瀑布流（`settings[156]`）现在同时作用于：本地插画的瀑布流视图、Pixiv
    // 搜索结果、相关作品/相关推荐、以及 Pixiv 平台收藏。标题只写"插画列表"
    // 会让用户在搜索页看到列数变化时找不到对应的设置项，故改为覆盖全部分支。
    SettingsTitle('瀑布流列表'.tl),
    const IllustFolderRetentionTile(),
    SelectSetting(
      title: "瀑布流列数".tl,
      settingsIndex: illustWaterfallColumnsSettingIndex,
      values: const ["2", "3"],
      titles: const ["2", "3"],
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
    ),
    SelectSetting(
      title: "视图切换按钮位置".tl,
      settingsIndex: illustViewSwitcherPositionSettingIndex,
      values: const [illustViewSwitcherRight, illustViewSwitcherLeft],
      titles: ["靠右".tl, "靠左".tl],
      // 按钮位置现在由 `Scaffold.floatingActionButtonLocation` 决定，
      // 而它在图集页的 `build` 里读 —— 设置页 pop 回去不重建那一页，
      // 不通知就会出现"选了靠左、返回后还在右边"。
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
    ),
    // 搜索关键词是否同时匹配作品标签（`settings[163]`，19 号）。
    // 默认关：保持 56 号搜索面板"只按标题/作者搜"的结果不变。
    SwitchSetting(
      title: "搜索同时匹配标签".tl,
      settingsIndex: illustSearchMatchTagsSettingIndex,
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
    ),
    // 卡片底部显示哪些信息（`settings[158]`）。交互形态与「下载目录名模板」
    // 一致（勾选 + 拖拽排序 + 预览），用户明确要求"和下载命名一样可以自由选择"。
    const _IllustCardInfoTile(),
    ListTile(
      leading: const Icon(Icons.sell_outlined),
      title: Text('瀑布流卡片标签'.tl),
      subtitle: Text('推荐页、搜索结果、相关作品与平台收藏卡片的标签，以及平台收藏图标'.tl),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => showWaterfallTagSettings(context),
    ),
    SettingsTitle('在线浏览'.tl),
    // 探索页缓存策略（`settings[175]`）。放在「在线浏览」而不是「列表与视图」：
    // 它管的是**在线探索页的会话生命周期**（切源/切主 tab 是否重拉），不是本地
    // 列表的排版与列数。三档语义由用户裁决，默认关闭（不静默改变现有体验）。
    //
    // 副标题必须如实：档位 2 的跨重启恢复只覆盖**列表/榜单**页签（续页能力由 023
    // 接上），各源的首页/推荐是概览型入口，既不写也不读快照、重启后必然重载。
    // 原先笼统写"重启后直接显示上次内容"是对概览入口的空头承诺，故把边界写进
    // 括号里 —— 用户知道哪个页签会保持、哪个不会，才能建立正确预期。
    SelectSetting(
      key: const ValueKey('explore-cache-policy-setting'),
      title: '探索页缓存'.tl,
      subTitle:
          '关闭：每次切换重新加载｜会话内：应用运行期间保持已访问的源与页签｜重启后仍保持：列表与榜单页签含封面、重启后直接显示上次内容（首页/推荐概览仍会重新加载）'
              .tl,
      settingsIndex: exploreCachePolicySettingIndex,
      values: const [
        exploreCachePolicyOff,
        exploreCachePolicySession,
        exploreCachePolicyPersistent,
      ],
      titles: [
        '关闭'.tl,
        '本次会话内保持'.tl,
        '重启后仍保持'.tl,
      ],
      // 探索页现在是保活的：改完档位从设置页返回不会重建，必须主动通知，
      // 否则这一轮不生效、要等下次进探索页。
      onChanged: (_) => notifyExploreCachePolicyChanged(),
    ),
    const FavoriteQueryDisplayOrderTile(),
    const _PixivDetailFeedCountTile(
      key: ValueKey('pixiv-author-preview-count-setting'),
      title: '作者作品预览数量',
      description: '详情作者横排，默认5个',
      authorPreview: true,
    ),
    const _PixivDetailFeedCountTile(
      key: ValueKey('pixiv-related-batch-size-setting'),
      title: '相关推荐每轮数量',
      description: '每轮数量由Pixiv返回，读完后上拉继续推荐',
      authorPreview: false,
    ),
    SwitchSetting(
      key: const ValueKey('pixiv-bookmark-queue-counts-setting'),
      title: '显示 Pixiv 收藏队列数量'.tl,
      subTitle: '在收藏悬浮提示中显示等待、完成和失败数量'.tl,
      settingsIndex: pixivBookmarkQueueCountsSettingIndex,
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
    ),
    SelectSetting(
      title: "浏览时远程图片并发".tl,
      settingsIndex: remoteBrowseImageConcurrencySettingIndex,
      controlWidth: 120,
      values: const [
        "1",
        "2",
        "3",
        "4",
        "5",
        "6",
        "7",
        "8",
        "9",
        "10",
        "11",
        "12"
      ],
      titles: const [
        "1",
        "2",
        "3",
        "4",
        "5",
        "6",
        "7",
        "8",
        "9",
        "10",
        "11",
        "12"
      ],
    ),
    // 052：历史点击的打开方式。归到「浏览」页的「在线浏览」组：它决定的是
    // 历史条目点开后的入口行为（详情页/直接阅读/每次询问），不是阅读器内部
    // 行为，也不该独占 APP 页的一个分组。三档、键值、`settings[178]` 均不变。
    const _HistoryOpenModeTile(),
    SettingsTitle('阅读器'.tl),
    SwitchSetting(
      title: "启用侧边翻页栏".tl,
      settingsIndex: 64,
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
    ),
    SettingsTitle('内容过滤'.tl),
    NewPageSetting(
      title: "关键词屏蔽".tl,
      page: const KeywordBlockingSetting(),
    ),
    SwitchSetting(
      title: "完全隐藏屏蔽的作品".tl,
      settingsIndex: 83,
      onChanged: (_) => App.notifyDisplaySettingsChanged(),
    ),
    SettingsTitle('其它'.tl),
    ListTile(
      title: Text("图片收藏大小".tl),
      subtitle: const _ImageFavoriteSizeSlider(),
    ),
    SwitchSetting(
      title: "检查剪切板中的链接".tl,
      settingsIndex: 61,
    ),
    // 40 号计划 §6.4：「R18（18+）内置源」开关必须是「其它」分区的最后一项。
    // 开启前必须走同意门（30 秒 + 勾选），关闭不弹提示；落盘走
    // `ComicSourcePreferences.saveConfig` 以复用 221 派生归一化与通知链。
    const _R18SourceVisibilitySetting(
      key: ValueKey('r18-source-visibility-setting'),
    ),
  ]);
}

/// 「R18（18+）内置源」设置行（40 号计划 §6.4 / 附录 A）。
///
/// ## 为什么不用 `SwitchSetting`
///
/// `SwitchSetting` 的 `onChanged` 会先把值写进 `appdata.settings` 再回调，
/// 无法拦截「开启前确认」：用户点开又在提示里选择「保持隐藏」时，值已经被
/// 写脏。本行自己持有 [Switch]，只有同意门返回 `true` 后才写盘。
///
/// ## 行为契约
///
/// * 开启：每次手动打开都弹 [showConsentGateDialog]；返回 `true` 才写
///   `settings[221]`，`false`/`null`（跳过、系统返回、遮罩）一律保持关闭且不写盘。
/// * 关闭：不弹提示，直接写 false。
/// * 落盘：`ComicSourcePreferences.saveConfig` 内部会重新归一化 221，并发出
///   `ComicSource.notifyAvailabilityChanged` / `App.notifyDisplaySettingsChanged`
///   与签到同步通知；**不要**直接改 `appdata.settings[221]` 再 `updateSettings`。
class _R18SourceVisibilitySetting extends StatefulWidget {
  const _R18SourceVisibilitySetting({super.key});

  @override
  State<_R18SourceVisibilitySetting> createState() =>
      _R18SourceVisibilitySettingState();
}

class _R18SourceVisibilitySettingState
    extends State<_R18SourceVisibilitySetting> {
  bool _busy = false;

  /// 每次 build 都从 221 读：导入或别处保存后能即时反映，不维护第二份缓存。
  bool get _enabled =>
      ComicSourceSettings.fromSettings(appdata.settings).r18SourcesVisible;

  Future<void> _onChanged(bool next) async {
    if (_busy) return;
    if (!next) {
      // 关闭不需要确认（计划 §2.2 C），直接写盘。
      await _save(false);
      return;
    }
    // 每次手动开启都弹（不是只弹一次）；`?? false` 覆盖系统返回的 null。
    final confirmed = await showConsentGateDialog(
      context: context,
      title: '开启 R18（18+）内置源'.tl,
      intro: ('开启后，下列内置源会重新出现在探索、在线搜索、账号管理、网络收藏、'
              '漫画源设置和 AI 来源列表中。此开关只控制来源入口的显示，'
              '不会改变已下载内容、历史记录或本地收藏。')
          .tl,
      notices: const [
        '本应用不提供、不托管任何内容；在线内容由对应站点提供，请自行判断是否适合浏览。',
        '请确认您已年满 18 周岁，并遵守所在国家或地区的法律法规。',
        '开启后显示 PicACG、禁漫、E-Hentai、nhentai 四个内置来源；'
            'Pixiv 与 Komiic 始终显示，自行添加的声明式来源不受影响。',
        '每次手动开启都会再次显示本提示；关闭开关不需要确认，也不会删除任何数据。',
      ],
      ackLabel: '我已阅读并知晓上述内容，并确认已年满 18 周岁'.tl,
      confirmLabel: '确认开启'.tl,
      skipLabel: '保持隐藏（跳过）'.tl,
      // 计划附录 A.2：点遮罩不能误关，系统返回等价「保持隐藏」。
      barrierDismissible: false,
    ) ??
        false;
    if (!mounted || !confirmed) return;
    await _save(true);
  }

  Future<void> _save(bool value) async {
    setState(() => _busy = true);
    try {
      final config = ComicSourceSettings.fromSettings(appdata.settings);
      config.r18SourcesVisible = value;
      await ComicSourcePreferences.saveConfig(config);
    } catch (error) {
      if (mounted) _showSettingMessage(context, '保存失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return buildResponsiveSettingTile(
      leading: const Icon(Icons.visibility_outlined),
      title: Text('R18（18+）内置源'.tl),
      subtitle: Text(
        ('在来源和扩展列表中显示。默认关闭；关闭时隐藏 PicACG、禁漫、E-Hentai、'
                'nhentai 及其入口，Pixiv、Komiic 与自定义来源不受影响。')
            .tl,
      ),
      trailingWidth: 60,
      trailing: Semantics(
        label: '开启或关闭 R18 内置源的显示'.tl,
        child: Switch(
          key: const ValueKey('r18-source-visibility-switch'),
          value: _enabled,
          onChanged: _busy ? null : _onChanged,
        ),
      ),
    );
  }
}

class _PixivDetailFeedCountTile extends StatefulWidget {
  const _PixivDetailFeedCountTile({
    super.key,
    required this.title,
    required this.description,
    required this.authorPreview,
  });

  final String title;
  final String description;
  final bool authorPreview;

  @override
  State<_PixivDetailFeedCountTile> createState() =>
      _PixivDetailFeedCountTileState();
}

class _PixivDetailFeedCountTileState extends State<_PixivDetailFeedCountTile> {
  bool _saving = false;

  int get _count => widget.authorPreview
      ? readPixivAuthorPreviewCount()
      : readPixivRelatedBatchSize();

  int get _index => widget.authorPreview
      ? pixivAuthorPreviewCountSettingIndex
      : pixivRelatedBatchSizeSettingIndex;

  Future<void> _changeCount() async {
    if (!widget.authorPreview) {
      await _changeRelatedCount();
      return;
    }
    final maximum = widget.authorPreview
        ? pixivAuthorPreviewMaximumCount
        : pixivRelatedMaximumBatchSize;
    final formKey = GlobalKey<FormState>();
    var raw = _count.toString();
    final count = await showDialog<int>(
      context: context,
      builder: (dialogContext) {
        void save() {
          if (formKey.currentState!.validate()) {
            Navigator.of(dialogContext).pop(int.parse(raw.trim()));
          }
        }

        return AlertDialog(
          title: Text(widget.title.tl),
          content: Form(
            key: formKey,
            child: TextFormField(
              key: const ValueKey('pixiv-detail-feed-count-input'),
              initialValue: raw,
              autofocus: true,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                labelText: '数量'.tl,
                helperText: '1–$maximum 个，默认5个'.tl,
              ),
              onChanged: (value) => raw = value,
              onFieldSubmitted: (_) => save(),
              validator: (value) {
                final text = value?.trim() ?? '';
                final number = RegExp(r'^[0-9]+$').hasMatch(text)
                    ? int.tryParse(text)
                    : null;
                return number != null && number >= 1 && number <= maximum
                    ? null
                    : '请输入1到$maximum的整数'.tl;
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text('取消'.tl),
            ),
            FilledButton(onPressed: save, child: Text('保存'.tl)),
          ],
        );
      },
    );
    if (!mounted || count == null || count == _count) return;
    setState(() => _saving = true);
    try {
      final defaults = Appdata().settings;
      if (appdata.settings.length < defaults.length) {
        appdata.settings = [
          ...appdata.settings,
          ...defaults.skip(appdata.settings.length),
        ];
      }
      appdata.settings[_index] = count.toString();
      await appdata.updateSettings();
      App.notifyDisplaySettingsChanged();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeRelatedCount() async {
    final formKey = GlobalKey<FormState>();
    var mode = readPixivRelatedMode();
    var raw = _count.toString();
    int? validCount() {
      final text = raw.trim();
      final number =
          RegExp(r'^[0-9]+$').hasMatch(text) ? int.tryParse(text) : null;
      return number != null &&
              number >= 1 &&
              number <= pixivRelatedMaximumBatchSize
          ? number
          : null;
    }

    final choice = await showDialog<({String mode, int? count})>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final custom = mode == pixivRelatedModeCustom;
          void save() {
            if (!custom) {
              Navigator.of(dialogContext)
                  .pop((mode: pixivRelatedModePixiv, count: null));
            } else if (formKey.currentState!.validate() &&
                validCount() != null) {
              Navigator.of(dialogContext)
                  .pop((mode: pixivRelatedModeCustom, count: validCount()));
            }
          }

          return AlertDialog(
            title: Text(widget.title.tl),
            content: SingleChildScrollView(
              child: RadioGroup<String>(
                key: const ValueKey('pixiv-related-mode-group'),
                groupValue: mode,
                onChanged: (value) => setDialogState(() => mode = value!),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RadioListTile<String>(
                      key: const ValueKey('pixiv-related-mode-pixiv'),
                      title: Text('由Pixiv返回'.tl),
                      value: pixivRelatedModePixiv,
                      contentPadding: EdgeInsets.zero,
                    ),
                    RadioListTile<String>(
                      key: const ValueKey('pixiv-related-mode-custom'),
                      title: Text('自定义数量'.tl),
                      value: pixivRelatedModeCustom,
                      contentPadding: EdgeInsets.zero,
                    ),
                    if (custom)
                      Form(
                        key: formKey,
                        child: TextFormField(
                          key: const ValueKey('pixiv-detail-feed-count-input'),
                          initialValue: raw,
                          autofocus: true,
                          keyboardType: TextInputType.number,
                          textInputAction: TextInputAction.done,
                          autovalidateMode: AutovalidateMode.onUserInteraction,
                          decoration: InputDecoration(
                            labelText: '数量'.tl,
                            helperText: '1–18 个，默认5个'.tl,
                          ),
                          onChanged: (value) =>
                              setDialogState(() => raw = value),
                          onFieldSubmitted: (_) => save(),
                          validator: (_) =>
                              validCount() != null ? null : '请输入1到18的整数'.tl,
                        ),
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
              FilledButton(
                onPressed: !custom || validCount() != null ? save : null,
                child: Text('保存'.tl),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || choice == null) return;
    if (choice.mode == readPixivRelatedMode() &&
        (choice.count == null || choice.count == _count)) {
      return;
    }
    setState(() => _saving = true);
    try {
      final defaults = Appdata().settings;
      if (appdata.settings.length < defaults.length) {
        appdata.settings = [
          ...appdata.settings,
          ...defaults.skip(appdata.settings.length),
        ];
      }
      appdata.settings[pixivRelatedModeSettingIndex] = choice.mode;
      if (choice.count != null) {
        appdata.settings[pixivRelatedBatchSizeSettingIndex] =
            choice.count.toString();
      }
      await appdata.updateSettings();
      App.notifyDisplaySettingsChanged();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListTile(
        title: Text(widget.title.tl),
        subtitle: Text((widget.authorPreview
                ? widget.description
                : readPixivRelatedMode() == pixivRelatedModePixiv
                    ? widget.description
                    : '每轮最多$_count个，读完后上拉继续推荐')
            .tl),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text((!widget.authorPreview &&
                        readPixivRelatedMode() == pixivRelatedModePixiv
                    ? '由Pixiv返回'
                    : '$_count 个')
                .tl),
            const SizedBox(width: 8),
            const Icon(Icons.chevron_right),
          ],
        ),
        enabled: !_saving,
        onTap: _saving ? null : _changeCount,
      );
}

/// Slider whose thumb tracks the finger in real time. The plain inline Slider
/// read its value straight from `appdata.settings`, but `buildExploreSettings`
/// is a stateless function, so dragging triggered no rebuild and the thumb only
/// jumped to the new position when something else rebuilt the page. Holding the
/// drag value in local state and setState-ing on change makes it follow.
class _ComicTileSizeSlider extends StatefulWidget {
  const _ComicTileSizeSlider();

  @override
  State<_ComicTileSizeSlider> createState() => _ComicTileSizeSliderState();
}

class _ComicTileSizeSliderState extends State<_ComicTileSizeSlider> {
  static double _readValue() {
    final parts = appdata.settings[44].split(',');
    final raw = parts.length == 2 ? parts[1] : "1.0";
    return (double.tryParse(raw) ?? 1.0).clamp(0.5, 1.5);
  }

  late double _value = _readValue();

  void _write(double value) {
    var values = appdata.settings[44].split(',');
    if (values.length != 2) {
      values = ['0', '1.0'];
    }
    values[1] = value.toStringAsFixed(2);
    appdata.settings[44] = values.join(',');
    appdata.updateSettings();
  }

  @override
  Widget build(BuildContext context) {
    return Slider(
      value: _value,
      min: 0.5,
      max: 1.5,
      divisions: 20,
      label: _value.toStringAsFixed(2),
      onChanged: (value) {
        setState(() => _value = value);
        _write(value);
      },
    );
  }
}

class _ImageFavoriteSizeSlider extends StatefulWidget {
  const _ImageFavoriteSizeSlider();

  @override
  State<_ImageFavoriteSizeSlider> createState() =>
      _ImageFavoriteSizeSliderState();
}

class _ImageFavoriteSizeSliderState extends State<_ImageFavoriteSizeSlider> {
  late double _value =
      (double.tryParse(appdata.settings[74]) ?? 1.0).clamp(0.5, 1.5);

  void _write(double value) {
    appdata.settings[74] = value.toStringAsFixed(1);
    appdata.updateSettings();
  }

  @override
  Widget build(BuildContext context) {
    return Slider(
      value: _value,
      min: 0.5,
      max: 1.5,
      divisions: 10,
      label: _value.toStringAsFixed(1),
      onChanged: (value) {
        setState(() => _value = value);
        _write(value);
      },
    );
  }
}

/// 052：「点击历史记录时」三档 + **随当前档位变化的说明**。
///
/// 为什么要包一层 StatefulWidget：`SelectSetting` 的 `subTitle` 是构造参数，
/// 单靠它自己的 `setState` 只会更新右侧 `Select` 的选中值，说明文字不会跟着变。
/// 这里在 `onChanged` 里 `setState`，让父级用新的档位重建 `SelectSetting`，
/// 从而做到"选哪一项就显示哪一项的说明"。
class _HistoryOpenModeTile extends StatefulWidget {
  const _HistoryOpenModeTile();

  @override
  State<_HistoryOpenModeTile> createState() => _HistoryOpenModeTileState();
}

class _HistoryOpenModeTileState extends State<_HistoryOpenModeTile> {
  String? get _rawMode => historyOpenModeSettingIndex < appdata.settings.length
      ? appdata.settings[historyOpenModeSettingIndex]
      : null;

  String get _subTitle {
    switch (historyOpenModeFromSetting(_rawMode)) {
      case HistoryOpenMode.detailFirst:
        return '先进详情页，阅读由详情页发起；与旧版本行为一致'.tl;
      case HistoryOpenMode.directRead:
        return '本地/已下载条目直接打开阅读器并定位上次进度；在线条目、仍需解锁或未能匹配本地文件的条目会先进详情页'.tl;
      case HistoryOpenMode.ask:
        return '每次点击先弹菜单：进入详情页 / 继续阅读 / 取消'.tl;
    }
  }

  @override
  Widget build(BuildContext context) {
    return SelectSetting(
      key: const ValueKey('history-open-mode-setting'),
      title: '点击历史记录时'.tl,
      subTitle: _subTitle,
      settingsIndex: historyOpenModeSettingIndex,
      controlWidth: 150,
      values: const [
        historyOpenModeDetailFirst,
        historyOpenModeDirectRead,
        historyOpenModeAsk,
      ],
      titles: [
        '详情页优先'.tl,
        '直接阅读'.tl,
        '每次询问'.tl,
      ],
      // `SelectSetting` 内部已经写入 `appdata.settings[178]`；这里只负责
      // 用新档位重建说明文字，不改任何落库逻辑。
      onChanged: (_) => setState(() {}),
    );
  }
}

class KeywordBlockingSetting extends StatefulWidget {
  const KeywordBlockingSetting({super.key});

  @override
  State<KeywordBlockingSetting> createState() => _KeywordBlockingSettingState();
}

class _KeywordBlockingSettingState extends State<KeywordBlockingSetting> {
  late TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: "关键词屏蔽".tl,
      // The description and editor used to occupy a fixed column above a
      // second viewport. In landscape and large text that upper column could
      // exceed the window before the list received any height. A single
      // scrollable flow keeps every control reachable at every viewport while
      // preserving the same ordering and persistence callbacks.
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                  '全局作用于在线列表已取得的标题、描述与标签，区分大小写；收藏夹、历史和本地资料不受影响。多个词用分号分隔。')),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    controller: _controller,
                    decoration: InputDecoration(hintText: "输入关键词".tl),
                    onSubmitted: _addKeyword,
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                    onPressed: () => _addKeyword(_controller.text),
                    child: Text("添加".tl)),
              ],
            ),
          ),
          for (var index = 0; index < appdata.blockingKeyword.length; index++)
            ListTile(
              title: Text(appdata.blockingKeyword[index]),
              trailing: IconButton(
                  tooltip: '删除屏蔽词',
                  icon: const Icon(Icons.delete),
                  onPressed: () => _removeKeyword(index)),
            ),
        ],
      ),
    );
  }

  void _addKeyword(String keyword) async {
    if (keyword.trim().isEmpty) return;
    if (appdata.blockingKeyword.contains(keyword.trim())) return;
    try {
      await QueryCollections.addBlocking(keyword);
      if (!mounted) return;
      setState(() {});
      _controller.clear();
    } catch (_) {
      if (mounted) {
        showOperationFeedback(context, '屏蔽词保存失败，请重试',
            kind: OperationFeedbackKind.tag,
            status: OperationFeedbackStatus.failed);
      }
    }
  }

  void _removeKeyword(int index) async {
    final keyword = appdata.blockingKeyword[index];
    try {
      await QueryCollections.removeBlocking(keyword);
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) {
        showOperationFeedback(context, '屏蔽词保存失败，请重试',
            kind: OperationFeedbackKind.tag,
            status: OperationFeedbackStatus.failed);
      }
    }
  }
}
