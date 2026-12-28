import 'archive_models.dart';

class ArchiveEpisodesBuildResult {
  const ArchiveEpisodesBuildResult({
    required this.episodeFiles,
    required this.realNames,
  });

  final Map<int, List<String>> episodeFiles;
  final List<String> realNames;
}

/// 封面文件名单的唯一来源；与 `archive_models.dart` 的图片扩展名判定同口径，
/// 只认这 4 个文件名并按小写比较。
const _kArchiveCoverNames = <String>[
  'cover.jpg',
  'cover.jpeg',
  'cover.png',
  'cover.webp',
];

bool _isArchiveCoverEntry(String pathOrUri) {
  final entry = parseArchiveUri(pathOrUri)?.entryPath ?? pathOrUri;
  final name = entry.split('/').last.toLowerCase();
  return _kArchiveCoverNames.contains(name);
}

/// Packaged local downloads contain a separate cover. All page-list consumers
/// use the same exclusion, with the existing cover-only archive fallback.
List<String> archiveReadingPageUris(Iterable<String> archiveUris) {
  final original = archiveUris.toList();
  final pages = original.where((uri) => !_isArchiveCoverEntry(uri)).toList();
  return pages.isNotEmpty ? pages : original;
}

ArchiveEpisodesBuildResult buildArchiveEpisodes(ArchiveIndex index) {
  final allImageEntries = index.imageEntries;
  // 封面不参与章节分组（否则根级封面会自成一组、自成第 1 章）；但整包只有
  // 封面时必须回退到原列表，否则仅封面的包会从 1 章变 0 章。
  final filteredEntries = allImageEntries
      .where((entry) => !_isArchiveCoverEntry(entry.path))
      .toList(growable: false);
  final imageEntries =
      filteredEntries.isEmpty ? allImageEntries : filteredEntries;
  if (imageEntries.isEmpty) {
    return const ArchiveEpisodesBuildResult(
      episodeFiles: <int, List<String>>{},
      realNames: <String>[],
    );
  }

  final prefix = _longestCommonDirectoryPrefix(
    imageEntries.map((entry) => entry.path).toList(growable: false),
  );

  final groups = <String, List<String>>{};
  for (final entry in imageEntries) {
    final stripped =
        prefix.isEmpty ? entry.path : entry.path.substring(prefix.length);
    final slashIndex = stripped.indexOf('/');
    final parent = slashIndex > 0 ? stripped.substring(0, slashIndex) : '';
    groups.putIfAbsent(parent, () => <String>[]).add(
          buildArchiveUri(index.archivePath, entry.path).toString(),
        );
  }

  if (groups.length == 1) {
    final uris = groups.values.first;
    uris.sort(_archiveUriNaturalCompare);
    return ArchiveEpisodesBuildResult(
      episodeFiles: <int, List<String>>{0: uris},
      realNames: <String>[groups.keys.first],
    );
  }

  // 多组统一按连续 1-based 编号（根组占 1，子目录顺延），与读取侧
  // `readEp = 块下标 + 1` 对齐；单组仍保持 `key 0`（平铺/仅封面包不变）。
  final result = <int, List<String>>{};
  final realNames = <String>[];
  final rootUris = groups[''] ?? const <String>[];
  final subdirs = groups.keys.where((key) => key.isNotEmpty).toList()
    ..sort(_naturalCompare);
  final ordered = <String>[
    if (rootUris.isNotEmpty) '',
    ...subdirs,
  ];
  for (var i = 0; i < ordered.length; i++) {
    final name = ordered[i];
    final uris = groups[name]!;
    uris.sort(_archiveUriNaturalCompare);
    result[i + 1] = uris;
    realNames.add(name);
  }

  return ArchiveEpisodesBuildResult(
    episodeFiles: result,
    realNames: realNames,
  );
}

String? pickArchiveCoverEntry(ArchiveIndex index) {
  if (index.imageEntries.isEmpty) {
    return null;
  }
  // 与分组/列页共用同一份封面名单；命中顺序即优先级，选封面逻辑不变。
  for (final candidate in _kArchiveCoverNames) {
    for (final entry in index.imageEntries) {
      final basename = entry.path.split('/').last.toLowerCase();
      if (basename == candidate) {
        return entry.path;
      }
    }
  }

  final episodes = buildArchiveEpisodes(index).episodeFiles;
  if (episodes.isEmpty) {
    return null;
  }
  final keys = episodes.keys.toList()..sort();
  for (final key in keys) {
    final entries = episodes[key];
    if (entries == null || entries.isEmpty) {
      continue;
    }
    final parsed = parseArchiveUri(entries.first);
    if (parsed != null) {
      return parsed.entryPath;
    }
  }
  return null;
}

String _longestCommonDirectoryPrefix(List<String> paths) {
  if (paths.isEmpty) {
    return '';
  }
  final parts = paths.first.split('/');
  final prefixParts = <String>[];
  for (var depth = 0; depth < parts.length - 1; depth++) {
    final candidate = parts[depth];
    if (paths.every((path) {
      final split = path.split('/');
      return split.length > depth && split[depth] == candidate;
    })) {
      prefixParts.add(candidate);
      continue;
    }
    break;
  }
  return prefixParts.isEmpty ? '' : '${prefixParts.join('/')}/';
}

int _archiveUriNaturalCompare(String left, String right) {
  final parsedLeft = parseArchiveUri(left);
  final parsedRight = parseArchiveUri(right);
  if (parsedLeft == null || parsedRight == null) {
    return left.compareTo(right);
  }
  return _naturalCompare(parsedLeft.entryPath, parsedRight.entryPath);
}

int _naturalCompare(String left, String right) {
  final a = _splitNatural(left.toLowerCase());
  final b = _splitNatural(right.toLowerCase());
  final length = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < length; i++) {
    final leftToken = a[i];
    final rightToken = b[i];
    final leftNumber = int.tryParse(leftToken);
    final rightNumber = int.tryParse(rightToken);
    if (leftNumber != null && rightNumber != null) {
      final diff = leftNumber.compareTo(rightNumber);
      if (diff != 0) {
        return diff;
      }
      continue;
    }
    final diff = leftToken.compareTo(rightToken);
    if (diff != 0) {
      return diff;
    }
  }
  return a.length.compareTo(b.length);
}

List<String> _splitNatural(String value) {
  return RegExp(r'\d+|\D+')
      .allMatches(value)
      .map((match) => match.group(0)!)
      .toList(growable: false);
}
