import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';

void _insertHistory(Database db, String target, int time, int page) {
  db.execute('INSERT INTO history VALUES(?,?,?,?,?,?,?,?,?,?)', [
    target,
    'title:$target',
    '',
    '',
    time,
    0,
    1,
    page,
    '',
    10,
  ]);
}

void main() {
  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
  });

  tearDown(() => setManagedDataSourceMode(managedDataSourceModeCurrentOnly));

  test('batch lookup queries requested targets and merges visible databases',
      () {
    final primary = sqlite3.openInMemory();
    final secondary = sqlite3.openInMemory();
    final manager =
        HistoryManager.withDatabasesForTesting(primary, secondary: secondary);
    for (var i = 0; i < 1000; i++) {
      _insertHistory(primary, 'unrelated-primary-$i', i, i);
      _insertHistory(secondary, 'unrelated-secondary-$i', i, i);
    }

    _insertHistory(primary, 'same', 10, 1);
    _insertHistory(secondary, 'same', 20, 2);
    _insertHistory(primary, 'same-time', 25, 7);
    _insertHistory(secondary, 'same-time', 25, 8);
    _insertHistory(primary, 'primary-only', 30, 3);
    _insertHistory(secondary, 'secondary-only', 40, 4);
    const currentTarget = 'local_download::current_download::current';
    const originalTarget = 'local_download::original_download::original';
    _insertHistory(primary, currentTarget, 50, 5);
    _insertHistory(secondary, originalTarget, 60, 6);

    final queries = <({String sql, List<Object?> parameters})>[];
    manager.onLookupForTesting = (sql, parameters) {
      queries.add((sql: sql, parameters: List<Object?>.from(parameters)));
    };

    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    final current = manager.findManySync([
      ' same ',
      'same-time',
      'primary-only',
      'secondary-only',
      currentTarget,
      originalTarget,
      'missing',
      '',
      '  ',
    ]);
    expect(current.keys.toSet(), {
      'same',
      'same-time',
      'primary-only',
      'secondary-only',
      currentTarget,
    });
    expect(current['same']!.page, 2,
        reason: 'batch lookup preserves the newer cross-database record');
    expect(current['same-time']!.page, 7,
        reason: 'equal timestamps retain the primary database record');
    expect(current['primary-only']!.page, 3);
    expect(current['secondary-only']!.page, 4);
    expect(current[currentTarget]!.page, 5);
    expect(current.keys.toList(), [
      currentTarget,
      'secondary-only',
      'primary-only',
      'same-time',
      'same',
    ]);
    expect(queries, hasLength(2));
    for (final query in queries) {
      expect(query.sql.toLowerCase(), contains('where target in ('));
      expect(query.parameters.toSet(), {
        'same',
        'same-time',
        'primary-only',
        'secondary-only',
        currentTarget,
        'missing',
      });
      expect(query.parameters, isNot(contains(originalTarget)));
      expect(query.parameters, everyElement(isNot(startsWith('unrelated-'))));
    }

    final queryPlan = primary.select(
      'EXPLAIN QUERY PLAN SELECT * FROM history WHERE target IN (?, ?, ?)',
      ['same', 'primary-only', 'missing'],
    );
    expect(
        queryPlan.any(
            (row) => row['detail'].toString().toUpperCase().contains('INDEX')),
        isTrue,
        reason: 'target filtering should use the history primary-key index');

    queries.clear();
    setManagedDataSourceMode(managedDataSourceModeOriginalOnly);
    final original = manager.findManySync([currentTarget, originalTarget]);
    expect(original.keys, [originalTarget]);
    expect(original[originalTarget]!.page, 6);
    expect(queries, hasLength(2));
    for (final query in queries) {
      expect(query.parameters, [originalTarget]);
    }

    queries.clear();
    expect(manager.findManySync(['', '  ']), isEmpty);
    expect(queries, isEmpty, reason: 'empty targets must not query either DB');

    manager.dispose();
  });

  test('batch lookup chunks requests below SQLite bind limits', () {
    final db = sqlite3.openInMemory();
    final manager = HistoryManager.withDatabasesForTesting(db);
    final querySizes = <int>[];
    manager.onLookupForTesting = (_, parameters) {
      querySizes.add(parameters.length);
    };

    expect(manager.findManySync(List.generate(501, (index) => 'target-$index')),
        isEmpty);
    expect(querySizes, [500, 1]);

    manager.dispose();
  });
}
