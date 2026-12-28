# 下载目录名与存量匹配

核实范围为通用下载目录名和同步、后台列表的历史目录查找。

- `online_download_manager.dart` 的 `_safeName` 使用 `download_list_reader.dart` 的 `sanitizeNewDownloadDirectoryName`。输入为单段名称，清理首尾空白，将控制字符和不兼容的路径字符替换为下划线，保留合法全角符号。超长时在完整 UTF-8 码点处截到最多 240 字节，重新清理尾部空白。空名、单点和双点使用 `unknown`。
- `download.dart` 的 `_resolveDirectoryForId` 与后台列表 `_DownloadDirectories.resolve` 均优先匹配数据库原值，找不到时再尝试历史别名。别名入口 `sanitizeDownloadDirectoryName` 额外保留旧版全角符号替换规则。
- 本次没有批量改名或修改数据库。独立的命名模板不经过本次改动。回归见 `test/download_list_async_test.dart` 和 129 号记录。
