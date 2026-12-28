// ignore_for_file: avoid_relative_lib_imports

// PicaKeep「操作任务队列」通知动效 · 真实 Flutter 交互预览入口。
//
// 设计台 / dart_live 打开方式：
//   projectDir = <项目根>
//   mode       = interactive
//   target     = test/preview/feedback_queue/preview.dart
//   kind/size  = app / 390x844（默认）
//
// 入口只做一件事：起一个真实的 MaterialApp，显示 build/feedback-dart-preview
// 里的独立预览稿。预览稿不引用主工程 lib/，所以这里不需要任何应用级初始化。
library;

import 'package:flutter/material.dart';

import '../../../build/feedback-dart-preview/lib/feedback_preview_entry.dart'
    as preview;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  preview.runFeedbackPreview();
}
