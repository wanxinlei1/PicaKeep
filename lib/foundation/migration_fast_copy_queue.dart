part of 'migration_fast_copy.dart';

/// Prefers an idle parent directory, but always gives a free worker pending
/// work even when every remaining parent already has an active file.
class _FastCopyQueue {
  _FastCopyQueue(this.files, {required bool spreadDirectories})
      : _spread = spreadDirectories {
    if (_spread) {
      for (final file in files) {
        final parent = p.dirname(file.rel);
        (_byParent[parent] ??= _FastCopyParent()).files.add(file);
      }
      _parents.addAll(_byParent.values);
    }
  }

  final List<_FastCopyFile> files;
  final bool _spread;
  final _byParent = <String, _FastCopyParent>{};
  final _parents = <_FastCopyParent>[];
  int _next = 0;
  int _cursor = 0;

  _FastCopyFile? take() {
    if (!_spread) return _next < files.length ? files[_next++] : null;
    _FastCopyParent? selected;
    var selectedIndex = -1;
    for (var offset = 0; offset < _parents.length; offset++) {
      final index = (_cursor + offset) % _parents.length;
      final parent = _parents[index];
      if (parent.next >= parent.files.length) continue;
      if (selected == null || parent.active < selected.active) {
        selected = parent;
        selectedIndex = index;
        if (parent.active == 0) break;
      }
    }
    if (selected == null) return null;
    _cursor = (selectedIndex + 1) % _parents.length;
    selected.active++;
    return selected.files[selected.next++];
  }

  void release(_FastCopyFile file) {
    if (_spread) _byParent[p.dirname(file.rel)]!.active--;
  }
}

class _FastCopyParent {
  final files = <_FastCopyFile>[];
  int next = 0;
  int active = 0;
}
