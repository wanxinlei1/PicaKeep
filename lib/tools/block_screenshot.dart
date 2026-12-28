import 'package:flutter/services.dart';
import 'package:picakeep/foundation/app.dart';

Future<void> blockScreenshot() async {
  if (!App.isAndroid) return;
  try {
    await const MethodChannel('shiki.picakeep/screenshot')
        .invokeMethod('set');
  } catch (_) {}
}
