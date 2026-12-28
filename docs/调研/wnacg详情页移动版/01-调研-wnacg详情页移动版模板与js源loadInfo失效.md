# 01 调研：wnacg 详情页改版为「移動版」模板，JS 源 loadInfo 旧选择器失效

状态: 已完成（参考、非执行）· 搁置（2026-12-23）→ **已恢复**（2026-12-26 复测：桌面版回来了，见 §九）
类型: 调研
创建时间: 2026-12-23 13:50
作者: 主代理 lead（PicaKeep 日志 + venera 原应用日志 + 本机 curl 实测 + 官方 wnacg.js 源码对照）
关联: `docs/计划/round-01/89-计划-venera导入改造与匹配队列.md` §15（venera 导入即归一，受影响面的上游）

> **一句话**：wnacg 把（手机 UA 的）详情页换成了「移動版」模板，电脑 UA 直接给空页；官方 `wnacg.js` 的
> `loadInfo` 还是旧桌面版选择器（`div.userwrap > h2`），在空页/新模板上都取到 null → TypeError。
> 搜索页模板没变，所以搜索正常；ven 原应用报同一行错，属**源自身过时**，不是 PicaKeep 的回归。
>
> **后续（2026-12-26 复测）：已恢复** —— 桌面 UA 又能拿到 ~36KB 的桌面版页面，`loadInfo` 的旧选择器重新命中；
> 12-23 那次是**站点临时状态（约一天）**，次日恢复桌面版。无需改源，也无需改 PicaKeep。详见 §九。

---

## 一、先说结论

| 问题 | 结论 |
|---|---|
| 为什么「在线详情 / 更新信息」突然失败 | wnacg 详情页改版 → JS 源 `loadInfo` 解析不到标题（`div.userwrap > h2` = null）→ `TypeError at loadInfo (Wnacg:640:34)` |
| 为什么昨晚还行、今天不行 | 昨晚 22:52 同一地址还返回 44KB 正常 HTML；今天 12:03 起返回 `200` + **0 字节**（连 ven 原应用也同错） |
| 为什么换节点没用 | 不是线路问题：**手机 UA** 能拿到 38984 字节的「移動版」页面；**桌面 UA**（各种头）都是 `200` 0 字节 |
| 为什么搜索正常 | 搜索页模板没换；只有详情页换了 |
| 是 PicaKeep 的 bug 吗 | 否。ven 原应用日志同报 `loadInfo (Wnacg:640:34)`；两边用的是同一份官方 wnacg.js（`@main`，最近更新 2026-10-05） |
| 现在怎么办 | **搁置**（用户 2026-12-23 决定）。等官方 venera-configs 更新源，或以后按 §七 的移动版解析自己适配 |
| **现在怎样了（2026-12-26 复测）** | **已恢复**：桌面 UA → `200` / 36109 字节，桌面版回来，`loadInfo` 的旧选择器重新命中 → 是**站点临时状态（约一天）**，次日恢复。无需改源、无需改代码。详见 §九 |

---

## 二、证据链

### 2.1 PicaKeep 日志（`picakeep-log-20261222_225014.txt`）

- 昨晚成功（22:52，桌面模板还能解析）：

```text
22:52:05  [JS网络] wnacg GET https://wnacglink.com/ … 200 bytes=61797
22:52:06  [JS网络] wnacg GET https://www.wn01.shop/photos-index-page-1-aid-396282.html?order=asc&mode=list 200 bytes=44230
22:52:06  … aid-396282.html 200 bytes=44226
22:53:07  … aid-396285.html?order=asc&mode=list 200 bytes=44774
```

- 今天失败（12:03–12:04）：同一形态的请求全部 `200 bytes=0`：

```text
12:03:31  [JS网络] wnacg GET https://www.wn01.shop/photos-index-page-1-aid-398920.html?order=asc&mode=list 200 bytes=0
12:03:33  [LocalFavoriteUpdate] update 823512256/398920 failed: TypeError: cannot read property 'text' of null
              at loadInfo (<wnacg>:640:34)
12:03:37  … aid-329220 … bytes=0  → TypeError 同上
12:03:42  … aid-376139 / aid-305488 … bytes=0 → TypeError 同上
12:03:52  [OnlineComic] detail load failed: raw=JS 源解析页面失败 TypeError: … at loadInfo (<wnacg>:640:34)
12:04:06  … aid-398920 重试 … bytes=0 → 同上
```

- 域名刷新链是正常的（12:04:24–26）：`wn01.link` → `wnacg01.link//` → `wnacglink.com` 200 61797；**只有内容页**是 0 字节。
- 22:50 → 12:04 **同一进程**（日志里没有第二次 `=== PicaKeep 启动`）→ 不是重启/数据/版本变化。

### 2.2 venera 原应用日志（`E:\互传文件夹\log.txt`，用户 13:36 提供）

```text
13:35:13  Response https://wnacg.com/search/?q=天羽&… 200        ← 搜索正常
13:35:14  GET https://wnacg.com/photos-index-page-1-aid-412639.html?order=asc&mode=list  (UA: Chrome/119 桌面)
13:35:16  Response … 200
13:35:16  error Network  TypeError: cannot read property 'text' of null
              at loadInfo (Wnacg:640:34)
…重复 4 次同样报错
```

→ 原应用 + 桌面浏览器 UA **同样失败**（且 `log.txt` 里 Reader 报的是 ven 自己的 `markAsRead` null 异常，与本题无关）。
→ 用户的浏览器实测：**电脑模式 / 电脑 UA 打开详情页就是空白**。

### 2.3 本机 curl 实测（2026-12-23，同一 URL）

目标：`https://www.wnacg.com/photos-index-aid-409665.html`（用户给的「实际页面」）

| 请求 | UA / 头 | 结果 |
|---|---|---|
| 详情页 | 桌面 Chrome（Windows） | `200`，**0 字节** |
| 详情页 + Referer / Accept / Accept-Language / 完整 sec-ch-ua 等 | 桌面 Chrome | `200`，**0 字节** |
| 详情页 + 先取首页 cookie（`_cfuvid`） | 桌面 Chrome | `200`，**0 字节** |
| 详情页 | **移动 Chrome（Android）** | `200`，**38984 字节** → 「紳士漫畫**移動版**」 |
| 首页 `https://www.wnacg.com/` | 桌面 Chrome | `200`，56916 字节（正常） |
| `…/photos-index-page-1-aid-409665.html?order=asc&mode=list` | 桌面 Chrome | `200`，0 字节 |

详情页（桌面 UA）响应头：`200 OK`、`content-type: text/html; charset=utf-8`、`transfer-encoding: chunked`、
`server: cloudflare`、`cf-cache-status: DYNAMIC`、`set-cookie: _cfuvid=…`；
**没有** `cf-mitigated: challenge`、没有 content-length（chunked 空体）→ 不是标准 CF 挑战页，是站点自己返回的空内容。

### 2.4 移动版 HTML 结构（38984 字节，实测）

- 标题：`<div class="BarTit" id="comicName">[ももちあ教 (桃稚ちあ)] 発情ネコのお世話の仕方</div>`
- 封面：`<div class="pic" id="Cover"><img src="////t4.qy0.ru/data/t/3309/28/17631956427158.jpg" …>`
- 作者：`<a class="pd introName" href="/albums-user-uid-468598.html">Altairs</a>`
- 分类：`<a class="pd" href="/albums-index-cate-1.html">同人誌／漢化</a>`
- 话数/收藏：`<span class="date">4 話 · 收藏 409</span>`
- 标签：`<a class="dv-tag" data-tag="原創" href="…">`
- 简介：`div.dv-section` → `dv-desc…`
- 阅读：`<a class="dv-btn-read" id="reader-btn" href="/photos-slide-aid-330928-sid-409665.html">`
  （→ 该页 aid=409665 是「章节/单本」id，系列 aid=330928，4 话）

页面里 `userwrap` / `asTB` / `uwthumb` / `uwconn` / `uwuinfo` / `tagshow` / `sr_pub` 出现次数 **全部为 0**。

---

## 三、对照表：官方 wnacg.js 的 `loadInfo`（桌面版）vs 移动版 HTML

来源：`https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/wnacg.js`（755 行 / 32774 字节；最近提交
2026-10-05 `fix(wnacg): 支持绅士漫画合集阅读并修复收藏夹加载 (#339)`）。
`loadInfo` 在 **633–698 行**；第 640 行即报错处：

```js
633  loadInfo: async (id) => {
635      let res = await Network.get(`${this.baseUrl}/photos-index-page-1-aid-${id}.html?order=asc&mode=list`, {})
636      if (res.status !== 200) { throw `Invalid Status Code ${res.status}` }
639      let document = new HtmlDocument(res.body)
640      let title = document.querySelector("div.userwrap > h2").text     // ← 空页 / 新模板 → null → TypeError
641      let cover = document.querySelector("div.userwrap > div.asTB > div.asTBcell.uwthumb > img").attributes["src"]
644      let labels = document.querySelectorAll("div.asTBcell.uwconn > label")
647      let tagsDom = document.querySelectorAll("div.asTBcell.uwconn a.tagshow")
654      let description = document.querySelector("div.asTBcell.uwconn > p").text
655      let uploader = document.querySelector("div.asTBcell.uwuinfo > a > p").text
646/658-687  isSeries = document.querySelector("#sr_pub") !== null；章节 a[data-chid] / paginator
```

| 字段 | wnacg.js（桌面版选择器） | 移动版 HTML 实际（可读） |
|---|---|---|
| 标题 | `div.userwrap > h2`（640 行）| `div.BarTit#comicName`；`.sub_r` 里也有纯文本标题 |
| 封面 | `div.asTBcell.uwthumb > img` src | `div#Cover > img` src（`////t4.qy0.ru/…`）|
| 分类 | `labels[0].text.split("：")[1]` | `a.pd[href^="/albums-index-cate-"]` |
| 页数 / 话数 | `labels[1]` | `span.date`（`4 話 · 收藏 409`）|
| 标签 | `a.tagshow` | `a.dv-tag[data-tag]` |
| 简介 | `div.asTBcell.uwconn > p` | `div.dv-section` → `dv-desc…` |
| 上传者 | `div.asTBcell.uwuinfo > a > p` | `a.introName` |
| 系列 / 章节 | `#sr_pub`、`a[data-chid]`、`div.f_left.paginator a[href]` | `a#reader-btn` → `/photos-slide-aid-<aid>-sid-<sid>.html`（`4 話`）|
| 阅读页 / 缩略图 | `loadEp` / `loadThumbnails`（旧模板） | **未验证**是否也改 |

---

## 四、根因链

1. wnacg 改版：详情页按 UA 分流 —— 手机 UA 输出「移動版」模板；桌面 UA 输出 **200 空页**（不是 CF 挑战，无 `cf-mitigated`）。
2. `wnacg.js` 的 `loadInfo` 仍按**桌面版**模板解析；JS 网络层默认不带浏览器 UA（Dio 默认 `Dart/…`；日志 `options=0`）→ 拿到空页。
3. 空 body → `querySelector("div.userwrap > h2")` 为 null → `.text` → `TypeError`。
4. 统一详情 `fetchOnlineComicDetail` → JS 源 `getComicInfo` → 同样失败 → 「在线详情」「更新信息」「自动/手动匹配」全部失败。
5. 搜索页模板未换 → 搜索仍正常。
6. ven 原应用（同版本 wnacg.js、桌面 UA）同报错 → **源侧问题，不是 PicaKeep 回归**（本仓 2026-12-22 之后没有改 JS 源相关代码）。

## 五、影响面（PicaKeep）

- venera 导入的 wnacg 收藏（`custom_js_wnacg`）：**在线详情、更新信息、需要详情的匹配**失败。
- 本地详情 / 已下载列表 / 阅读：不依赖源详情 → 正常（本地封面走本地文件）。
- 收藏列表封面：走收藏 `coverPath`（wnacg 网络 URL）→ 拉不到 → 占位；且 `favoriteCoverOwnerIdentity` 对
  `custom_js_*` 的 hash 解析不出 identity → 本地封面也匹配不上（用户已决定「保持这样」：外面占位、本地详情可看本地封面）。
- 其它源（ehentai / nhentai / 其它 JS 源）不受影响（各自站点/模板未变）。

## 六、修复方向（未做，已搁置）

**A. 改 wnacg.js 的 `loadInfo` 适配移动版**（要改源脚本，不在本仓）：
- 请求带手机 UA（`Network.get(url, { headers: { 'User-Agent': '<Android Chrome UA>' } })`）；
- 按 §三 右列选择器解析：`#comicName` / `#Cover img` / `a.introName` / `a.dv-tag[data-tag]` / `span.date` / 简介；
- 章节：`a#reader-btn` 的 `photos-slide-aid-<aid>-sid-<sid>.html`（aid 与请求的 id 可能不同 → 系列/单本要区分）；
- 还要确认 `loadThumbnails` / `loadEp` 是否也用了旧模板。
**B. 等官方 venera-configs 更新 wnacg.js**，再走「源更新」/重导安装。
**C. PicaKeep 内做兼容**（替请求换 UA + 移动版 DOM 适配）——不建议，耦合源实现。

## 七、复现（本机）

```powershell
# 桌面 UA → 200 / 0 字节
curl.exe -sS -L -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' `
  -o NUL -w '%{http_code} %{size_download}' 'https://www.wnacg.com/photos-index-aid-409665.html'

# 移动 UA → 200 / ~39KB「移動版」页面
curl.exe -sS -L -A 'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 Mobile Safari/537.36' `
  -o "$env:TEMP\wnacg_mobile.html" -w '%{http_code} %{size_download}' 'https://www.wnacg.com/photos-index-aid-409665.html'

# 官方源
curl.exe -sS -L -o "$env:TEMP\wnacg_source.js" 'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/wnacg.js'
```

## 八、未做 / 待确认

- `loadThumbnails` / `loadEp` / 章节列表是否也用旧模板 —— 未验证。
- 移动版页面「简介 / 标签 / 章节」的完整提取未逐项写代码验证。
- 官方源是否已修：截至 2026-12-23 13:40，`@main` 的 `wnacg.js` 仍是旧选择器（640 行 `div.userwrap > h2`）。
- **用户决定：搁置，暂不修**（2026-12-23）。等官方源更新，或以后再按 §六 A 适配。

---

## 九、后续：2026-12-26 复测 —— 已恢复（用户 12-26 反馈：「好像已经恢复了，就在当时第二天」）

**复测**（2026-12-26 12:0x，同一 URL `https://www.wnacg.com/photos-index-aid-409665.html`）：

| 请求 | 结果 |
|---|---|
| 桌面 UA（Chrome/Windows） | `200`，**36109 字节** → 桌面版页面回来了 |
| 移动 UA（Android Chrome） | `200`，38713 字节（仍是移动版 `comicName`，无 `userwrap`）|

桌面版恢复后，wnacg.js `loadInfo` 要的东西都在：`userwrap`(1)、`asTBcell`(3)、`uwthumb`(1)、`uwconn`(1)、
`uwuinfo`(2)、`tagshow`(19)、`sr_pub`(2)、`<h2>`：

```html
<div id="bodywrap" class="userwrap">
    <h2>[ももちあ教 (桃稚ちあ)] 発情ネコのお世話の仕方</h2>
    <div class="asTB">
        <div class="asTBcell uwthumb"><img src="////t4.qy0.ru/data/t/3309/28/17631956427158.jpg" …>
```

→ 第 640 行 `document.querySelector("div.userwrap > h2").text` 重新命中，「在线详情 / 更新信息」应恢复。

**定性修正**：12-23 的「详情页移动版模板」是**站点临时状态（约一天）**——当天对桌面 UA 返回 `200` 空页、手机 UA 给
移动版；**次日恢复桌面版**。不是长期改版，也**不需要**改 wnacg.js 或 PicaKeep。

§二–§五 的诊断与证据链（12-23 当天）仍成立；只是结论从「源跟不上页面变化」改为「**站点临时切换，次日已恢复**」。
**处理**：不动代码、不动源；本条以「已恢复」收尾（用户 12-23 已决定搁置）。
