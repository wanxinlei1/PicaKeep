/// 轻提示：统一走 ScaffoldMessenger 的 floating SnackBar。
///
/// 广场页与详情页都有 `Scaffold.bottomNavigationBar`，floating SnackBar 会被
/// Scaffold 自动抬到它上方；样式由 `buildSharePlazaTheme` 的 `snackBarTheme`
/// 统一（inverseSurface / onInverseSurface + 圆角 12）。
library;

import 'package:flutter/material.dart';

void showPlazaMessage(BuildContext context, String message) {
  final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(milliseconds: 2000),
      ),
    );
}
