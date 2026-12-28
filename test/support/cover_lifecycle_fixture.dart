import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:sqlite3/open.dart';

/// 使用项目随附 SQLite，并在删除临时数据根前释放账本句柄。
void configureCoverLifecycleSqlite() {
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }
}

Future<void> closeCoverLifecycleFixture() async {
  await flushWorkCoverPreparation();
  await flushLocalCoverOwnerPublications();
  await coverOwnerBindingsSettledForTesting();
  await (await CoverLifecycleStore.forCurrentRoot()).close();
}
