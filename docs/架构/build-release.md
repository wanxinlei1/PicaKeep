# 架构 · 构建与发布

> 现状快照（2026-12-01，版本 1.11.1+19）。范围：CI 矩阵、平台依赖、打包、发布步骤与已知缺口。发布物料与待办见根目录与 assets/ 对应文件（CHANGELOG 位于 assets/）。

## 1. CI 矩阵

- `linux-amd64-deb`：`ubuntu-22.04`；Flutter 3.41.6；CI artifact `picakeep_1.11.1_amd64.deb`。
- `linux-arm64-deb`：`ubuntu-22.04-arm`；Flutter 3.41.6；CI artifact `picakeep_1.11.1_arm64.deb`。
- `windows-x64`：`windows-2022`；Flutter 3.41.6；CI artifact `PicaKeep_Setup_v1.11.1+19.exe`。
- Android：不在 CI 构建；发布者本地构建 `arm64-v8a` APK 后上传。
- 触发：push `v*` tag 或 `workflow_dispatch`；tag/Release 由用户发版时创建。

> 上列为 CI artifact 原始名；发布上传 Release 时统一重命名为历史发布格式，见 §5。

## 2. 工具链与依赖契约

- Flutter 固定 3.41.6 stable；Linux runner 为 Ubuntu 22.04；Windows runner 为 windows-2022。
- Linux 必须安装 `libwebkit2gtk-4.1-dev`（自带 `libsoup-3.0-dev`）；不得安装 `libwebkit2gtk-4.0-dev` 与 `libsoup-3.0-dev` 的组合。`desktop_webview_window/linux/CMakeLists.txt:10-18` 先找 4.1、回落 4.0；`LibSoup` 为 REQUIRED soup3（2.4 回退是死代码）；`webview_window.cc:285` 按 soup3 的 `GDateTime*` 写，4.0 的 `SoupDate*` 会编译失败。
- `.deb` 运行依赖必须包含 `libwebkit2gtk-4.1-0`；支持面为 Ubuntu 22.04+ / Debian 12+。
- Windows 原生 ARM64 暂不提供：Flutter 3.41.6 无 windows-arm64 Dart SDK/engine；详见 `交接待办.md` 第 90 条。

## 3. 构建模式与命令

- 本地开发 / AI：只允许 debug/profile（`flutter build windows --debug`、`flutter build linux --debug`、`flutter build apk --debug`）。
- **profile 与 release 同签名（2026-12-10 起）**：`android/app/build.gradle.kts` 的 `buildTypes` 内给 `profile` 绑定了 `signingConfigs.release`（有 `key.properties` 时）。目的：设备上装的 release 包（`CN=cliallo-shiki`）可被 profile 包**直接 `install -r` 覆盖**，保留用户数据、避免卸载（项目规范禁止卸载）。默认的 `CN=Android Debug` 会 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`。
  - 必须写在 `android { buildTypes { getByName("profile") { … } } }` 内：Flutter 插件在 **apply 阶段**就 `create("profile") { initWith(debug) }`，`android{}` 时它已存在；写在 `gradle.projectsEvaluated{}` 里**拿不到**、会静默保留 debug 签名（实测）。
  - 影响面：仅 app 模块的 profile 产物签名，不改 release、不改 debug、不改 plugin 子项目。
- CI / 发布者：`flutter build linux --release`、`flutter build windows --release`、`flutter build apk --release --target-platform android-arm64`（非 split 单 ABI，避免 versionCode +2000）。

## 4. 打包

- Linux：`bash .github/scripts/package_linux_deb.sh amd64|arm64`；构建产物 `artifacts/picakeep_1.11.1_<arch>.deb`。
- Windows：Inno Setup 读取 pubspec 版本，构建产物 `PicaKeep_Setup_v1.11.1+19.exe`。
- 上传 artifact 必须设置 `if-no-files-found: error`；Linux 构建后必须校验 `.deb` 的 `Depends` 含 `libwebkit2gtk-4.1-0`、`Architecture` 正确。
- 以上为构建 / CI 产物名；上传 Release 时按 §5 统一重命名为历史发布格式。

## 5. 发布检查表（用户手工）

1. 确认 `pubspec.yaml` 版本号与 CHANGELOG / ANNOUNCEMENT / README 一致。
2. 推送 main，`gh workflow run build.yml --ref main`，三个 job 全绿并下载 artifact。
3. 用户确认后创建 `v1.11.1` tag 与 GitHub Release，按以下精确资产名上传（历史发布格式，改名会导致 README 下载链接 404）：
   - `PicaKeep-1.11.1-windows-amd64-setup.exe`（Windows x64）
   - `PicaKeep-1.11.1-linux-amd64.deb`（Linux amd64）
   - `PicaKeep-1.11.1-linux-arm64.deb`（Linux arm64）
   - `PicaKeep-1.11.1-android-arm64-v8a.apk`（Android arm64-v8a，发布者本地构建）
4. 发布后验证检查更新 / 更新日志 / 公告 / 直接下载四条链路。

## 6. 已知缺口

- Windows 原生 ARM64：等待 Flutter 3.44+ 升级专项（`交接待办.md` 第 90 条）。
- `ubuntu-22.04` / `ubuntu-22.04-arm`：GitHub Actions 2027-04-17 退役，到期前迁移 `ubuntu-24.04` 并重验 WebKitGTK 4.1。
- 本机无 Docker/WSL，Linux 只能由 CI 验证。

## 7. 最近验证记录

- 2026-12-01 run `46603699972`（head `f5eb7e8`，修复前基线）：Linux amd64/arm64 因 WebKitGTK 4.0/soup3 类型不匹配失败；`windows-arm64` 因 Flutter 无 ARM64 engine 失败（四 job 中仅 `windows-x64` 成功，整体 success 被 `continue-on-error` 掩盖）。
- 2026-12-01 run `46635282546`（head `ea9da66`，修复后）：`linux-amd64-deb`、`linux-arm64-deb`、`windows-x64` 三个 job 全部 success（run conclusion=success）；`Verify webkit/soup pairing` 输出 webkit2gtk-4.1 `2.50.4` / libsoup-3.0 `3.0.7`；`Verify .deb metadata` 确认 `Depends` 含 `libwebkit2gtk-4.1-0`、Architecture 分别为 `amd64` / `arm64`；三个 CI artifact 已下载核对：`picakeep_1.11.1_amd64.deb`（22,585,114 B）、`picakeep_1.11.1_arm64.deb`（22,428,792 B）、`PicaKeep_Setup_v1.11.1+19.exe`（18,750,405 B）。
