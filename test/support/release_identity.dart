/// 对外发布身份的真实值：测试夹具统一引用这里，不各自写字面量。
///
/// 背景：关于页 / 更新检查的测试夹具过去写的是现实中不存在的假包名，夹具与
/// 生产不一致时测试仍然全绿，反而误导后来人。
///
/// `test/release_identity_test.dart` 会把这里的值与生产侧对齐：Android 构建配置
/// （`android/app/build.gradle.kts` 的 `applicationId` / `namespace`）、
/// `AndroidManifest.xml` 的 `package`、以及 Dart 侧通道前缀；换包名时两边必须
/// 一起改，否则该测试立即红灯。
const String kAndroidPackageName = 'shiki.picakeep';