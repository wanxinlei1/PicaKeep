import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/search_query.dart';
import 'package:picakeep/network/eh_network/eh_search_request.dart';
import 'package:picakeep/network/eh_network/eh_list_parsing.dart';
import 'package:picakeep/tools/tags_translation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('legacy languages and explicit clauses keep one effective constraint',
      () {
    expect(SearchLanguage.fromLegacy(1), SearchLanguage.chinese);
    expect(SearchLanguage.fromLegacy(2), SearchLanguage.english);
    expect(SearchLanguage.fromLegacy(3), SearchLanguage.japanese);
    expect(
        buildEffectiveSearchKeyword('sample', SearchLanguage.defaultPreference,
            supportsLanguage: true, defaultLanguageIndex: 2),
        'sample language:english');
    expect(
        buildEffectiveSearchKeyword(
            'sample language:japanese', SearchLanguage.defaultPreference,
            supportsLanguage: true, defaultLanguageIndex: 1),
        'sample language:japanese');
    expect(
        buildEffectiveSearchKeyword(
            'sample language:japanese', SearchLanguage.unrestricted,
            supportsLanguage: true),
        'sample');
    expect(
        buildEffectiveSearchKeyword('', SearchLanguage.chinese,
            supportsLanguage: true),
        'language:chinese');
    expect(
        buildEffectiveSearchKeyword('sample', SearchLanguage.chinese,
            supportsLanguage: false),
        'sample');
    expect(
        () => buildEffectiveSearchKeyword(
            'language:chinese OR language:english', SearchLanguage.japanese,
            supportsLanguage: true),
        throwsFormatException);
  });
  test('language parser refuses clauses nested within user quotes', () {
    expect(() => buildEffectiveSearchKeyword('title:"sample language:english another"', SearchLanguage.unrestricted, supportsLanguage:true), throwsFormatException);
  });
  test('EH combinations preserve zero/null and all included categories', () {
    const filters = EhSearchFilters(
        categoryMask: 6,
        startPages: 0,
        endPages: 20,
        minStars: 0,
        expunged: true);
    expect(filters.fCats, 1017);
    expect(filters.validationError, isNull);
    expect(const EhSearchFilters(categoryMask: 0).validationError, isNotNull);
    expect(const EhSearchFilters(startPages: 8, endPages: 7).validationError,
        isNotNull);
    final uri = buildEhSearchUri(
        'https://e-hentai.org', 'sample & # + 中文 "full color"',
        fCats: filters.fCats,
        startPages: filters.startPages,
        endPages: filters.endPages,
        minStars: filters.minStars,
        expunged: 1);
    // 默认路径（开关关闭）：只有条件参数，与 036 之前逐字一致。
    expect(uri.queryParameters, {
      'f_search': 'sample & # + 中文 "full color"',
      'f_cats': '1017',
      'f_spf': '0',
      'f_spt': '20',
      'f_srdd': '0',
      'f_sh': 'on',
    });
    // 打开开关后才追加三旁路参数。
    expect(
        buildEhSearchUri(
                'https://e-hentai.org', 'sample & # + 中文 "full color"',
                fCats: filters.fCats,
                startPages: filters.startPages,
                endPages: filters.endPages,
                minStars: filters.minStars,
                expunged: 1,
                bypassSiteFilters: true)
            .queryParameters,
        {
          'f_search': 'sample & # + 中文 "full color"',
          'f_cats': '1017',
          'f_spf': '0',
          'f_spt': '20',
          'f_srdd': '0',
          'f_sh': 'on',
          'f_sft': 'on',
          'f_sfu': 'on',
          'f_sfl': 'on',
        });
    // 默认无筛选参数时恰好只有 f_search；打开后为 f_search + 三参数。
    expect(
        buildEhSearchUri('https://e-hentai.org', 'sample')
            .queryParameters,
        {'f_search': 'sample'});
    expect(
        buildEhSearchUri('https://e-hentai.org', 'sample',
                bypassSiteFilters: true)
            .queryParameters,
        {
          'f_search': 'sample',
          'f_sft': 'on',
          'f_sfu': 'on',
          'f_sfl': 'on',
        });
  });
  test('EH site bypass is opt-in and defaults to off', () {
    final params =
        buildEhSearchUri('https://e-hentai.org', 'sample').queryParameters;
    expect(params.containsKey('f_sft'), isFalse);
    expect(params.containsKey('f_sfu'), isFalse);
    expect(params.containsKey('f_sfl'), isFalse);
    final optedIn = buildEhSearchUri('https://e-hentai.org', 'sample',
            bypassSiteFilters: true)
        .queryParameters;
    expect(optedIn['f_sft'], 'on');
    expect(optedIn['f_sfu'], 'on');
    expect(optedIn['f_sfl'], 'on');
    expect(ehSiteFilterBypassParams, {
      'f_sft': 'on',
      'f_sfu': 'on',
      'f_sfl': 'on',
    });
  });
  test('EH search keeps original filter order and appends bypass only when on',
      () {
    List<String> keys(Uri uri) =>
        uri.query.split('&').map((segment) => segment.split('=').first).toList();
    expect(
        keys(buildEhSearchUri(
          'https://e-hentai.org',
          'sample',
          fCats: 1017,
          startPages: 0,
          endPages: 20,
          minStars: 0,
          expunged: 1,
        )),
        [
          'f_search',
          'f_cats',
          'f_spf',
          'f_spt',
          'f_srdd',
          'f_sh',
        ]);
    expect(
        keys(buildEhSearchUri(
          'https://e-hentai.org',
          'sample',
          fCats: 1017,
          startPages: 0,
          endPages: 20,
          minStars: 0,
          expunged: 1,
          bypassSiteFilters: true,
        )),
        [
          'f_search',
          'f_cats',
          'f_spf',
          'f_spt',
          'f_srdd',
          'f_sh',
          'f_sft',
          'f_sfu',
          'f_sfl',
        ]);
  });
  test('EH search preserves pure expressions verbatim; bypass is opt-in', () {
    const expression = 'artist:"dokuneko noil" language:chinese';
    final params =
        buildEhSearchUri('https://e-hentai.org', expression).queryParameters;
    expect(params['f_search'], expression);
    expect(params.containsKey('f_sft'), isFalse);
    final optedIn = buildEhSearchUri('https://e-hentai.org', expression,
            bypassSiteFilters: true)
        .queryParameters;
    expect(optedIn['f_search'], expression);
    expect(optedIn['f_sft'], 'on');
    expect(optedIn['f_sfu'], 'on');
    expect(optedIn['f_sfl'], 'on');
  });
  test('EH search alias normalization is unaffected by bypass params', () {
    final params = buildEhSearchUri(
            'https://e-hentai.org', 'artist:"sample | alternate"',
            bypassSiteFilters: true)
        .queryParameters;
    expect(params['f_search'], 'artist:"sample\$"');
    expect(params['f_sft'], 'on');
    expect(params['f_sfu'], 'on');
    expect(params['f_sfl'], 'on');
  });
  test('EH cursor bypass patch preserves existing params and is idempotent', () {
    final original = Uri.parse('https://e-hentai.org/?f_search=x&next=2');
    final once = applyEhSiteFilterBypass(original);
    expect(once.queryParameters['f_search'], 'x');
    expect(once.queryParameters['next'], '2');
    expect(once.queryParameters['f_sft'], 'on');
    expect(once.queryParameters['f_sfu'], 'on');
    expect(once.queryParameters['f_sfl'], 'on');
    expect(applyEhSiteFilterBypass(once), once);
    // 已带三参数（哪怕不是 on）时覆盖为 on。
    final stale = applyEhSiteFilterBypass(
        Uri.parse('https://e-hentai.org/?f_search=x&f_sft=off'));
    expect(stale.queryParameters['f_sft'], 'on');
    expect(stale.queryParameters['f_search'], 'x');
  });
  test('EH aliases are narrow and bare pipes never index missing namespace',
      () {
    expect(
        normalizeEhSearchAliases('sample | alternate'), 'sample | alternate');
    expect(normalizeEhSearchAliases('artist:"sample | alternate"'),
        'artist:"sample\$"');
    expect(normalizeEhSearchAliases('artist:sample:alternate | other'),
        'artist:sample:alternate | other');
  });
  test(
      'display translation preserves namespace raw input and non-Chinese locale',
      () {
    setTagTranslationsForTesting({
      'female': {'full color': '全彩'}
    });
    const raw = 'female:full color';
    expect(displayOnlineTag(raw, 'ehentai', const Locale('zh', 'CN')), '全彩');
    expect(displayOnlineTag(raw, 'ehentai', const Locale('en')), raw);
    expect(displayOnlineTag('full color', 'nhentai', const Locale('zh')), '全彩');
    expect(displayOnlineTag('123', 'nhentai', const Locale('zh')), '123');
    expect(
        displayOnlineTag('female:unknown:value', 'ehentai', const Locale('zh')),
        'female:unknown:value');
    resetTagTranslationsForTesting();
  });
  test('real EH parser distinguishes real half-star from absent styles', () {
    String html(String style) =>
        '''<table class="itg gltc"><tr class="gtr0"><td><div class="cn">Manga</div></td><td><div id="posted_1">2020-01-01 00:00</div><div class="ir" style="$style"></div></td><td><a href="/g/1/abcd/"><div class="glink">sample</div></a></td><td>sample uploader</td></tr></table>''';
    final known = parseEhGalleryList(html('background-position:-64px -21px'),
            responseUri: 'https://e-hentai.org/')
        .galleries
        .single;
    expect(known.starsKnown, isTrue);
    expect(known.stars, .5);
    final unknown =
        parseEhGalleryList(html(''), responseUri: 'https://e-hentai.org/')
            .galleries
            .single;
    expect(unknown.starsKnown, isFalse);
  });
  test(
      'simplified and traditional assets load asynchronously and invalidate fallback cache',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler('flutter/assets', (message) async {
      final path = utf8.decode(message!.buffer
          .asUint8List(message.offsetInBytes, message.lengthInBytes));
      final json = jsonEncode({
        'female': {'full color': path.endsWith('tags_tw.json') ? '全彩繁' : '全彩简'}
      });
      return ByteData.sublistView(Uint8List.fromList(utf8.encode(json)));
    });
    addTearDown(() {
      messenger.setMockMessageHandler('flutter/assets', null);
      resetTagTranslationsForTesting();
    });
    resetTagTranslationsForTesting();
    expect(
        displayOnlineTag(
            'female:full color', 'ehentai', const Locale('zh', 'TW')),
        'female:full color');
    final revision = tagTranslationChanges.value;
    await Future.wait([loadTagTranslations(), loadTagTranslationsTW()]);
    expect(tagTranslationChanges.value, greaterThan(revision));
    expect(
        displayOnlineTag(
            'female:full color', 'ehentai', const Locale('zh', 'CN')),
        '全彩简');
    expect(
        displayOnlineTag(
            'female:full color', 'ehentai', const Locale('zh', 'TW')),
        '全彩繁');
    expect(displayOnlineTag('female:full color', 'ehentai', const Locale('en')),
        'female:full color');
  });
}
