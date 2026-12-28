import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/me_page_download_count_loader.dart';

void main() {
  test('repeated notifications join an active count for the same source',
      () async {
    final result = Completer<int>();
    var calls = 0;
    final values = <int>[];
    final loader = MePageDownloadCountLoader(
      sourceVersion: () => ('root-a', 1),
      resolve: ({required forceRefresh}) {
        calls++;
        return result.future;
      },
      onValue: values.add,
      onError: (error, stack) => fail('$error'),
    );

    final first = loader.load();
    expect(identical(first, loader.load(forceRefresh: true)), isTrue);
    expect(calls, 1);
    result.complete(5);
    await first;
    expect(values, [5]);
  });

  test('a path switch discards the old count and reads the latest root',
      () async {
    var root = 'root-a';
    final first = Completer<int>();
    final latest = Completer<int>();
    final requests = <(String, bool)>[];
    final values = <int>[];
    final loader = MePageDownloadCountLoader(
      sourceVersion: () => root,
      resolve: ({required forceRefresh}) {
        requests.add((root, forceRefresh));
        return root == 'root-a' ? first.future : latest.future;
      },
      onValue: values.add,
      onError: (error, stack) => fail('$error'),
    );

    final loading = loader.load();
    root = 'root-b';
    expect(identical(loading, loader.load(forceRefresh: true)), isTrue);
    root = 'root-c';
    first.complete(542);
    await Future<void>.delayed(Duration.zero);
    expect(values, isEmpty);
    expect(requests, [('root-a', false), ('root-c', true)]);
    latest.complete(3);
    await loading;
    expect(values, [3]);
  });

  test('data changed at the same path also replaces an in-flight snapshot',
      () async {
    var dataVersion = 1;
    final first = Completer<int>();
    final values = <int>[];
    var calls = 0;
    final loader = MePageDownloadCountLoader(
      sourceVersion: () => ('root-a', dataVersion),
      resolve: ({required forceRefresh}) {
        calls++;
        return calls == 1 ? first.future : Future.value(8);
      },
      onValue: values.add,
      onError: (error, stack) => fail('$error'),
    );

    final loading = loader.load();
    dataVersion++;
    first.complete(7);
    await loading;
    expect(calls, 2);
    expect(values, [8]);
  });

  test('an obsolete database failure does not prevent loading the new root',
      () async {
    var root = 'root-a';
    final first = Completer<int>();
    final values = <int>[];
    final errors = <Object>[];
    final loader = MePageDownloadCountLoader(
      sourceVersion: () => root,
      resolve: ({required forceRefresh}) =>
          root == 'root-a' ? first.future : Future.value(4),
      onValue: values.add,
      onError: (error, stack) => errors.add(error),
    );

    final loading = loader.load();
    root = 'root-b';
    first.completeError(StateError('old database closed'));
    await loading;
    expect(errors, isEmpty);
    expect(values, [4]);
  });

  test('current-source errors are reported and the next request can retry',
      () async {
    var calls = 0;
    final values = <int>[];
    final errors = <Object>[];
    final loader = MePageDownloadCountLoader(
      sourceVersion: () => 'root-a',
      resolve: ({required forceRefresh}) {
        calls++;
        return calls == 1
            ? Future.error(StateError('database busy'))
            : Future.value(2);
      },
      onValue: values.add,
      onError: (error, stack) => errors.add(error),
    );

    await loader.load();
    expect(errors, hasLength(1));
    await loader.load(forceRefresh: true);
    expect(calls, 2);
    expect(values, [2]);
  });

  test('disposing during a read prevents publication and further reads',
      () async {
    final first = Completer<int>();
    var calls = 0;
    final values = <int>[];
    final loader = MePageDownloadCountLoader(
      sourceVersion: () => 'root-a',
      resolve: ({required forceRefresh}) {
        calls++;
        return first.future;
      },
      onValue: values.add,
      onError: (error, stack) => fail('$error'),
    );

    final loading = loader.load();
    loader.dispose();
    first.complete(9);
    await loading;
    await loader.load(forceRefresh: true);
    expect(calls, 1);
    expect(values, isEmpty);
  });
}
