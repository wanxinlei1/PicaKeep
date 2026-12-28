import 'dart:typed_data';

import '../image_loader/stream_image_provider.dart';

/// Internal image output. Bytes and local paths never enter tool JSON/schema.
class AiToolImage {
  const AiToolImage(
      {required this.bytes,
      required this.identity,
      required this.caption,
      required this.isCurrent});
  final Uint8List bytes;
  final String identity;
  final String caption;
  final bool Function() isCurrent;
}

class AiToolResult {
  const AiToolResult({
    required this.ok,
    this.data,
    this.message,
    this.images = const [],
  });

  const AiToolResult.success([this.data, this.message])
      : ok = true,
        images = const [];

  const AiToolResult.failure(this.message, [this.data])
      : ok = false,
        images = const [];

  final bool ok;
  final Object? data;
  final String? message;
  final List<AiToolImage> images;

  Map<String, Object?> toJson() => {
        'ok': ok,
        if (data != null) 'data': data,
        if (message != null) 'message': message,
      };
}

class AiToolExecutionContext {
  const AiToolExecutionContext({
    required this.operationId,
    this.resolveAttachmentPath,
    this.visionEnabled = false,
    this.remainingImageSlots = 0,
    this.imageAbortSignal,
    this.isCurrent,
    this.hasImage,
  });

  final String operationId;
  final bool visionEnabled;
  final int remainingImageSlots;
  final StreamImageAbortSignal? imageAbortSignal;
  final bool Function()? isCurrent;
  final bool Function(String identity)? hasImage;

  /// 会话附件解析：把 turn_context.attachments 里的 ref 解析为本地文件绝对路径。
  /// 只有 AiConversationController 的工具循环会注入；null 表示当前执行环境
  /// 没有附件语境（如调试页直连调用）。
  ///
  /// 15轮05号计划核心安全设计：模型不该拿到绝对路径——工具参数只收 ref
  /// （附件相对路径），ref→绝对路径的白名单解析由 controller 持有：只有
  /// 「用户明确发过的附件」里的 ref 才会被解析，模型编造的任意路径一律
  /// 解析失败，杜绝借工具读任意本地文件。
  final String? Function(String ref)? resolveAttachmentPath;
}

abstract class AiTool {
  const AiTool();

  String get name;
  String get description;
  Map<String, Object?> get parametersSchema;

  Future<AiToolResult> execute(Map<String, dynamic> args);

  /// Registry dispatches through this hook so new context-aware tools can use
  /// a stable call identity while existing tools keep their old API.
  Future<AiToolResult> executeWithContext(
    Map<String, dynamic> args,
    AiToolExecutionContext context,
  ) =>
      execute(args);

  Map<String, Object?> toSchema() => {
        'name': name,
        'description': description,
        'parameters': parametersSchema,
      };
}
