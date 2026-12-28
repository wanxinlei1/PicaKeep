# ============================================================================
# libtorrent4j（Android 应用内 BT 引擎）：SWIG / JNI 反射兼容规则
# ============================================================================
# 背景：Flutter Gradle 插件对 release 构建强制 isMinifyEnabled=true（R8），
# 并会自动把本文件加入 release 的 proguardFiles（FlutterPlugin.kt:277-279）。
#
# libtorrent4j 的 Java 侧由 SWIG 生成：native 层 `libtorrent_jni.swig_module_init`
# 通过 JNI **按符号名精确匹配**回调 `org.libtorrent4j.swig.libtorrent_jni` 里的
# 静态方法（`SwigDirector_*`）。R8 重命名/裁剪这些方法后，真机首次构造
# SessionManager 会抛：
#   NoSuchMethodError: no static method
#   "Lorg/libtorrent4j/swig/libtorrent_jni;.SwigDirector_alert_notify_callback_on_alert(...)V"
# 症状：磁力引擎可用性探测失败 → EH 下载选项显示「当前平台暂不支持磁力下载」。
#
# 必须整包保留，不要改成按类名白名单精简：SWIG 会随 libtorrent4j 版本新增
# 回调方法，白名单漏一个就会在真机上静默失效。
-keep class org.libtorrent4j.** { *; }
-dontwarn org.libtorrent4j.**
