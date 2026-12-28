# 网页控制台 · 远程响应流

核实范围为 `lib/server/web_console/remote_proxy_handler.dart` 的响应交接及本机回环测试。

- `handleRemoteProxyRequest` 每次建立独立的 `HttpClient`。Shelf 在处理函数返回后才消费成功响应的正文。成功交接时使用正常关闭，在途连接可继续传输，读完或取消后释放。此时禁止强制关闭或先把整份正文读入内存。
- 没有交接正文的请求超时、异常及非成功状态继续强制关闭。错误正文最多保留 64 KiB，404 保持原状态，其他上游错误映射到 502。
- `test/remote_proxy_stream_test.dart` 在本机检查两段响应、Range、取消、截断及 404。外部网络可达性和移动设备行为需要另验。详见 128 号记录。
