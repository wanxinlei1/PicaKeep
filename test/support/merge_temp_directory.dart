import 'dart:io';

/// Windows 的系统临时目录可能使用 8.3 短名，合并预检会把它识别为路径别名。
/// 只解析测试目录的父路径，保留用例在内部构造的符号链接和越界路径。
Future<Directory> createMergeTempDirectory(String prefix) async {
  final parent = await Directory.systemTemp.resolveSymbolicLinks();
  return Directory(parent).createTemp(prefix);
}
