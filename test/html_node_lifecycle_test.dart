import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';

void main() {
  const key = 'fixture';
  late JsEngineHost first;
  late JsEngineHost second;

  setUp(() {
    first = JsEngineHost(sourceKey: key);
    second = JsEngineHost(sourceKey: key);
  });
  tearDown(() {
    first.dispose();
    second.dispose();
    disposeBudget(key);
  });

  Object? send(JsEngineHost host, String op, {int? handle}) => dispatchMessage(
        {
          'method': 'html',
          'op': op,
          if (op == 'parse') 'html': '<p>测试</p>',
          if (op == 'querySelector') ...{
            'parentHandle': handle,
            'selector': 'p'
          },
          if (handle != null) 'handle': handle,
        },
        sourceKey: host.sourceKey,
        htmlNodes: host.htmlNodes,
      );

  test('同名引擎隔离文档和子节点，销毁可重复且不影响另一实例', () {
    final doc = send(first, 'parse') as int;
    final child = send(first, 'querySelector', handle: doc) as int;
    final other = send(second, 'parse') as int;
    expect(send(first, 'text', handle: child), '测试');
    expect(() => send(second, 'text', handle: child), throwsArgumentError);
    first.dispose();
    first.dispose();
    for (final id in [doc, child]) {
      expect(() => first.htmlNodes.nodeOf(id), throwsArgumentError);
    }
    expect(send(second, 'querySelector', handle: other), isA<int>());
    expect(other, isNot(doc));
  });

  test('单个句柄释放不影响文档和后续新句柄', () {
    final doc = send(first, 'parse') as int;
    final child = send(first, 'querySelector', handle: doc) as int;
    send(first, 'dispose', handle: child);
    final newChild = send(first, 'querySelector', handle: doc) as int;
    expect(newChild, isNot(child));
    expect(() => send(first, 'text', handle: child), throwsArgumentError);
    expect(send(first, 'text', handle: newChild), '测试');
  });

  test('独立分发的句柄随本源预算回收', () {
    final id = dispatchMessage(
      {'method': 'html', 'op': 'parse', 'html': '<p>测试</p>'},
      sourceKey: key,
    );
    disposeBudget(key);
    expect(
      () => dispatchMessage(
        {'method': 'html', 'op': 'text', 'handle': id},
        sourceKey: key,
      ),
      throwsArgumentError,
    );
  });
}
