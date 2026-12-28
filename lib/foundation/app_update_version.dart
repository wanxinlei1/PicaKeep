/// A validated Semantic Version plus an optional installation build number.
///
/// [parse] accepts SemVer 2.0.0 (`major.minor.patch[-prerelease][+metadata]`)
/// with an optional single `v` or `V` prefix. Whitespace, missing components,
/// leading zeroes in core numbers or numeric prerelease identifiers, and
/// characters outside SemVer's ASCII identifier alphabet are rejected.
/// [version] preserves the accepted input, including its prefix and metadata.
///
/// [compareTo] first applies SemVer precedence: numeric components compare
/// numerically, numeric prerelease identifiers precede nonnumeric ones,
/// nonnumeric identifiers compare in ASCII order, and a release follows its
/// prereleases. Metadata after `+` never contributes to precedence and is not
/// implicitly treated as [buildNumber].
///
/// Only when SemVer precedence is equal, two ASCII non-negative integer
/// [buildNumber] values break the tie. Leading zeroes are allowed for this
/// separate installation number. Empty or nonnumeric build numbers are kept
/// as supplied but do not break ties; an older SemVer cannot win via its build.
/// Consequently, comparison can return zero for different original strings,
/// and a missing build number is not a numeric zero or a wildcard identity.
class AppUpdateVersion implements Comparable<AppUpdateVersion> {
  AppUpdateVersion._(
    this.version,
    this.buildNumber,
    this._core,
    this._prerelease,
    this._numericBuild,
  );

  /// Parses a complete SemVer, throwing [FormatException] for invalid input.
  factory AppUpdateVersion.parse(String version, {String buildNumber = ''}) {
    final match = _semVer.firstMatch(version);
    // Checking the end explicitly also rejects a final newline: `$` alone can
    // match before a final line terminator on some RegExp implementations.
    if (match == null || match.end != version.length) {
      throw FormatException('Invalid semantic version', version);
    }

    final prerelease = match.group(4)?.split('.') ?? <String>[];
    for (final identifier in prerelease) {
      if (_isNumeric(identifier) &&
          identifier.length > 1 &&
          identifier.startsWith('0')) {
        throw FormatException(
          'Numeric prerelease identifiers must not have leading zeroes',
          version,
        );
      }
    }

    return AppUpdateVersion._(
      version,
      buildNumber,
      [match.group(1)!, match.group(2)!, match.group(3)!],
      prerelease,
      _isNumeric(buildNumber) ? _normalizeNumber(buildNumber) : null,
    );
  }

  /// The original validated version string, including any `v`/`V` and `+...`.
  final String version;

  /// The separately supplied installation build number, preserved unchanged.
  final String buildNumber;

  final List<String> _core;
  final List<String> _prerelease;
  final String? _numericBuild;

  static final RegExp _semVer = RegExp(
    r'^[vV]?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
    r'(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?'
    r'(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$',
  );
  static final RegExp _nonDigit = RegExp(r'[^0-9]');
  static final RegExp _leadingZeroes = RegExp(r'^0+');

  static bool _isNumeric(String value) =>
      value.isNotEmpty && !_nonDigit.hasMatch(value);

  static String _normalizeNumber(String value) {
    final normalized = value.replaceFirst(_leadingZeroes, '');
    return normalized.isEmpty ? '0' : normalized;
  }

  // Both inputs have no leading zeroes. Length then ASCII order gives exact
  // numeric comparison without int/JavaScript precision or overflow limits.
  static int _compareNumbers(String left, String right) {
    final lengthComparison = left.length.compareTo(right.length);
    return lengthComparison != 0 ? lengthComparison : left.compareTo(right);
  }

  /// Returns a negative value if older, zero if tied, or a positive value
  /// if newer, applying SemVer first and eligible installation numbers second.
  @override
  int compareTo(AppUpdateVersion other) {
    for (var index = 0; index < _core.length; index++) {
      final comparison = _compareNumbers(_core[index], other._core[index]);
      if (comparison != 0) return comparison;
    }

    if (_prerelease.isEmpty && other._prerelease.isNotEmpty) return 1;
    if (_prerelease.isNotEmpty && other._prerelease.isEmpty) return -1;

    for (var index = 0;
        index < _prerelease.length && index < other._prerelease.length;
        index++) {
      final left = _prerelease[index];
      final right = other._prerelease[index];
      final leftIsNumeric = _isNumeric(left);
      final rightIsNumeric = _isNumeric(right);
      if (leftIsNumeric != rightIsNumeric) return leftIsNumeric ? -1 : 1;
      final comparison =
          leftIsNumeric ? _compareNumbers(left, right) : left.compareTo(right);
      if (comparison != 0) return comparison;
    }

    final prereleaseLengthComparison =
        _prerelease.length.compareTo(other._prerelease.length);
    if (prereleaseLengthComparison != 0) return prereleaseLengthComparison;

    final leftBuild = _numericBuild;
    final rightBuild = other._numericBuild;
    if (leftBuild != null && rightBuild != null) {
      return _compareNumbers(leftBuild, rightBuild);
    }
    return 0;
  }
}
