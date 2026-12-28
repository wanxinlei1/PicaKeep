// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// init.js — JS 源引擎胶水层（完整）。
// 提供：Convert / Utils / console / Network / fetch / Html(HtmlNode·HtmlDocument·
// HtmlElement) / UI / 类型构造器(Comic·ComicDetails·Comment·ImageLoadingConfig·
// Cookie) / Image（像素句柄，供 modifyImage 用） / ComicSource 基类。
//
// 约定：Dart 侧注入全局 sendMessage。普通返回值同步可用；Future 会转成 Promise，
// 调用方需要 await。Convert / Utils 除 delay、setTimeout、getClipboard 外都同步直接调用。

// ---------------------------------------------------------------------------
// APP：venera 引擎注入的全局「应用信息」对象，不是 sendMessage 方法——宿主必须
// 自己提供。源的版本门控写成 `if (!APP || !APP.version) return false;`，APP 未
// 定义时求值 `!APP` 本身就是 ReferenceError，会在 loadInfo 等早期阶段直接抛错
// （实测 manhuagui 详情页失败：isAppVersionAfter → loadInfo）。
//
// 只保留源真正用到的两个字段（version 4 处、locale 1 处，如 manga_dex）。平台
// 信息源走 getPlatform()，不塞进 APP：编造 android/ios 标记会让源走错平台分支。
//
// version 报 1.6.3，对齐 venera 当前版本：报低会被源的 minAppVersion /
// isAppVersionAfter 门控挡掉，报高会让源进入我们没验证过的新分支。
// ---------------------------------------------------------------------------
const APP = {
  version: '1.6.3',
  locale: 'zh_CN',
};

const Convert = {
  encodeUtf8(str)                { return sendMessage({ method: 'convert', func: 'encodeUtf8', args: [str] }); },
  decodeUtf8(bytes)              { return sendMessage({ method: 'convert', func: 'decodeUtf8', args: [bytes] }); },
  encodeBase64(str)              { return sendMessage({ method: 'convert', func: 'encodeBase64', args: [str] }); },
  decodeBase64(str)              { return sendMessage({ method: 'convert', func: 'decodeBase64', args: [str] }); },
  hexEncode(bytes)               { return sendMessage({ method: 'convert', func: 'hexEncode', args: [bytes] }); },
  md5(str)                       { return sendMessage({ method: 'convert', func: 'md5', args: [str] }); },
  sha1(str)                      { return sendMessage({ method: 'convert', func: 'sha1', args: [str] }); },
  sha256(str)                    { return sendMessage({ method: 'convert', func: 'sha256', args: [str] }); },
  sha512(str)                    { return sendMessage({ method: 'convert', func: 'sha512', args: [str] }); },

  hmac(key, value, hash)         { return sendMessage({ method: 'convert', func: 'hmac', args: [key, value, hash] }); },
  hmacString(key, value, hash)   { return sendMessage({ method: 'convert', func: 'hmacString', args: [key, value, hash] }); },

  decryptAesEcb(data, key, padding)               { return sendMessage({ method: 'convert', func: 'decryptAesEcb', args: [data, key, padding] }); },
  decryptAesCbc(data, key, iv, padding)           { return sendMessage({ method: 'convert', func: 'decryptAesCbc', args: [data, key, iv, padding] }); },
  decryptAesCfb(data, key, iv)                    { return sendMessage({ method: 'convert', func: 'decryptAesCfb', args: [data, key, iv] }); },
  decryptAesOfb(data, key, iv)                    { return sendMessage({ method: 'convert', func: 'decryptAesOfb', args: [data, key, iv] }); },
  decryptRsa(data, publicKey)                     { return sendMessage({ method: 'convert', func: 'decryptRsa', args: [data, publicKey] }); },
};

// ---------------------------------------------------------------------------
// Utils：既挂全局函数，也挂到 Utils 对象上，方便不同调用方。
// ---------------------------------------------------------------------------

function createUuid()              { return sendMessage({ method: 'uuid' }); }
function randomInt(min, max)       { return sendMessage({ method: 'random', min, max, isDouble: false }); }
function randomDouble(min, max)    { return sendMessage({ method: 'random', min, max, isDouble: true }); }
function getLocale()               { return sendMessage({ method: 'getLocale' }); }
function getPlatform()             { return sendMessage({ method: 'getPlatform' }); }
function setClipboard(text)        { return sendMessage({ method: 'setClipboard', text }); }
function getClipboard()            { return sendMessage({ method: 'getClipboard' }); }
function delay(time)               { return sendMessage({ method: 'delay', time }); }

// ---------------------------------------------------------------------------
// setTimeout / setInterval：宿主没有内建定时器，全部用「递归 setTimeout」实现。
//
// 为什么必须叫 setTimeout 而不是过去的名字：flutter_qjs 自带的 quickjs-ng 不提供
// 任何定时器（快照里搜不到 setTimeout / setInterval / 任何 Timer intrinsic），
// 而真实源写的都是浏览器命名（mxs.js / copy_manga.js / hot_manga.js 里的
// `new Promise((resolve) => setTimeout(resolve, ms))`）。没有这个名字就是
// ReferenceError，整段能力直接挂掉。
//
// 语义取舍（与 venera 的签名对齐，实现自写）：
// - 真正延时、不做同步近似：否则 `new Promise(r => setTimeout(r, 0))` 会退化成
//   微任务，源里「让出事件循环」的意图失效。
// - 不返回可取消的句柄：宿主侧只有一次性 `delay` 通道、没有 clearTimeout 通道，
//   返回一个数字 id 只会让源码以为能取消。要「取消」请自己用标志位。
// - 回调抛错变成未捕获的 Promise 拒绝，不会影响其它定时器。
// - delay 非数字 / 负数 / 缺省一律按 0 处理：浏览器写法里常出现 NaN 值
//   （如 `Number(delay) * 1000`），直接报错会把整段逻辑带走。
// - 宿主 `delay` 失败（引擎已释放等）时仍然触发回调：本函数只承诺「延时后调用」
//   这一次调用，而不是承诺宿主可用；不触发会让源的 Promise 永远挂住。
// ---------------------------------------------------------------------------

function __normalizeDelay(ms) {
  const value = Number(ms);
  return Number.isFinite(value) && value > 0 ? value : 0;
}

function setTimeout(callback, ms) {
  if (typeof callback !== 'function') return;
  sendMessage({ method: 'delay', time: __normalizeDelay(ms) }).then(
    () => callback(),
    () => callback(),
  );
}

// setInterval 返回的对象：调用 cancel() 后不再排下一次，已排队的那次到点后静默跳过。
class JsTimer {
  #delay;
  #callback;
  #active;

  constructor(callback, delay) {
    this.#callback = callback;
    this.#delay = delay;
    this.#active = true;
    this.#schedule();
  }

  #schedule() {
    setTimeout(() => {
      // 先查状态再回调：cancel() 之后到点的那一次不能再触发源里的逻辑。
      if (!this.#active) return;
      try {
        this.#callback();
      } finally {
        // 放在 finally 里：回调抛错也不能让循环停掉（浏览器语义如此）。
        this.#schedule();
      }
    }, this.#delay);
  }

  cancel() {
    this.#active = false;
  }
}

// 回调不是函数时返回 null（而不是抛错），调用方据此跳过即可。
function setInterval(callback, delay) {
  if (typeof callback !== 'function') return null;
  return new JsTimer(callback, __normalizeDelay(delay));
}

// 兼容浏览器命名的取消入口：接受 setInterval 的返回值，其它值静默忽略。
function clearInterval(timer) {
  if (timer && typeof timer.cancel === 'function') timer.cancel();
}

const Utils = {
  createUuid,
  randomInt,
  randomDouble,
  getLocale,
  getPlatform,
  setClipboard,
  getClipboard,
  delay,
  // 挂一份到 Utils 上：历史上本仓就把它挂在 Utils.setTimeout_，改成标准名后
  // 仍然给 Utils.setTimeout 一个位置，方便老写法迁移。
  setTimeout,
  setInterval,
  clearInterval,
};

// ---------------------------------------------------------------------------
// console 桩：转发到 Dart 侧日志；level 与 Dart 处理器约定一致。
//
// 顶层 log(level, title, content) 是 venera 暴露给源的正式 API（不是 sendMessage
// 方法）。真实源直接调它：manwaba.js 的 this.logger 全部走 log(...)，写错会抛
// ReferenceError。所以这里统一收敛到同一个 Dart 路由，只是多做一层参数归一：
// - level 宽容：warning / warn / error / info / debug 都认（Dart 侧同样宽容）；
// - title 缺省给 'JS Source'，content 缺省给 title（源偶尔只传两个参数）；
// - 非字符串参数 JSON 化，对象直接 String() 出来是 [object Object]，日志没法看。
// ---------------------------------------------------------------------------

function __formatLogPart(value) {
  if (typeof value === 'string') return value;
  if (value === undefined) return 'undefined';
  if (value === null) return 'null';
  if (typeof value === 'object') {
    try {
      return JSON.stringify(value);
    } catch (_) {
      // 循环引用 / BigInt 的兜底：拿不到结构就退回默认字符串化。
      return String(value);
    }
  }
  return String(value);
}

function log(level, title, content) {
  const hasContent = content !== undefined;
  const realLevel = __formatLogPart(level === undefined ? 'info' : level);
  const realTitle = __formatLogPart(hasContent ? title : 'JS Source');
  const realContent = __formatLogPart(hasContent ? content : title);
  return sendMessage({
    method: 'log',
    level: realLevel,
    title: realTitle,
    content: realContent,
    message: realTitle ? `${realTitle}: ${realContent}` : realContent,
  });
}

class __JSConsole {
  static #emit(level, args) {
    const parts = args.map(__formatLogPart);
    return sendMessage({ method: 'log', level, message: parts.join(' ') });
  }

  log(...args) { return __JSConsole.#emit('info', args); }
  info(...args) { return __JSConsole.#emit('info', args); }
  warn(...args) { return __JSConsole.#emit('warn', args); }
  error(...args) { return __JSConsole.#emit('error', args); }
  debug(...args) { return __JSConsole.#emit('debug', args); }
}

const console = new __JSConsole();

// ---------------------------------------------------------------------------
// Network：网络请求与 Cookie 管理，全部转发到 Dart 侧。
// 注意两个易混字段：method 是路由键（'http' / 'cookie'），HTTP 动词在 httpMethod。
// 参数顺序照 doc/js_api.md：sendRequest、fetchBytes 是 method 在最前。
// ---------------------------------------------------------------------------

const Network = {
  get(url, headers) {
    return sendMessage({ method: 'http', action: 'get', url, headers });
  },
  post(url, headers, data) {
    return sendMessage({ method: 'http', action: 'post', url, headers, data });
  },
  put(url, headers, data) {
    return sendMessage({ method: 'http', action: 'put', url, headers, data });
  },
  delete(url, headers) {
    return sendMessage({ method: 'http', action: 'delete', url, headers });
  },
  patch(url, headers, data) {
    return sendMessage({ method: 'http', action: 'patch', url, headers, data });
  },
  sendRequest(method, url, headers, data) {
    return sendMessage({ method: 'http', action: 'sendRequest', httpMethod: method, url, headers, data });
  },
  fetchBytes(method, url, headers, data) {
    return sendMessage({ method: 'http', action: 'fetchBytes', httpMethod: method, url, headers, data });
  },

  // Cookie 三件套：Dart 侧 cookie 路由暂未实现（会抛错），JS 侧先按 doc 签名转发。
  // cookies 为 Cookie 对象数组，交给 Dart 侧写入该 url 所属源的独立 jar。
  setCookies(url, cookies) {
    return sendMessage({ method: 'cookie', action: 'set', url, cookies });
  },
  getCookies(url) {
    return sendMessage({ method: 'cookie', action: 'get', url });
  },
  deleteCookies(url) {
    return sendMessage({ method: 'cookie', action: 'delete', url });
  },
};

// ---------------------------------------------------------------------------
// 全局 fetch：浏览器风格包装，走 Dart 侧 http/fetch（文本返回）。
// 要二进制请改用 Network.fetchBytes —— 这里拿不到 ArrayBuffer。
// ---------------------------------------------------------------------------

function fetch(url, options) {
  const opt = options || {};
  const method = (opt.method || 'GET').toUpperCase();
  const headers = opt.headers || {};
  const data = opt.body;
  return sendMessage({
    method: 'http',
    action: 'fetch',
    httpMethod: method,
    url,
    headers,
    data,
  }).then((res) => ({
    status: res.status,
    headers: res.headers,
    body: res.body,
    ok: res.status >= 200 && res.status < 300,
    text() {
      return Promise.resolve(res.body);
    },
    json() {
      return Promise.resolve(JSON.parse(res.body));
    },
    arrayBuffer() {
      throw new Error('arrayBuffer() 不支持，请改用 Network.fetchBytes');
    },
  }));
}

// ---------------------------------------------------------------------------
// compute：把一段「可求值成函数」的代码字符串扔进后端计算，返回结果。
//
// 签名照 venera doc/js_api.md：compute(func, ...args)，func 是代码字符串（不是函数
// 对象——函数对象没法序列化），它求值出来的函数收到一个参数：args 数组。
// 真实源就是这么写的（comic_walker.js 的 onImageLoad 把 onResponse 拼成字符串，
// 再 `await compute(script, buffer)`）。
//
// ⚠️ 本项目**不并行**，是同步执行 + 首次调用数一次警告。原因写在 Dart 侧的
// dispatch.dart：引擎跑在 UI isolate，没有可承载 JS 的函数池，新起 isolate 也
// 无法把源里的闭包 / 变量搬过去。结果是「语义等价、性能不省」，源拿到正确返回值。
// ---------------------------------------------------------------------------

let __computeWarned = false;

function compute(func, ...args) {
  if (typeof func === 'function') {
    // 非标准写法：直接调用即可，不必绕宿主。
    return func(args);
  }
  if (!__computeWarned) {
    __computeWarned = true;
    console.warn('compute 在本引擎中同步执行（无并行 isolate），耗时计算会占用 UI');
  }
  return sendMessage({ method: 'compute', source: String(func), args });
}

// ---------------------------------------------------------------------------
// Html：宿主侧解析 DOM，JS 侧用整数 handle 引用节点（接口见 doc/js_api.md）。
// 查询未命中返回 null；children / nodes 一律包装成对象数组；nodeType 见 TODO。
// ---------------------------------------------------------------------------

class HtmlNode {
  constructor(handle) {
    this._handle = handle;
  }

  get type() {
    // TODO(dart): 需在 host_html.dart 增加 op:'nodeType'；在此之前按 unknown 处理。
    try {
      const t = sendMessage({ method: 'html', op: 'nodeType', handle: this._handle });
      return t == null ? 'unknown' : String(t);
    } catch (e) {
      return 'unknown';
    }
  }

  // doc 将 text 定义在 HtmlNode 上；HtmlElement 继承此实现。
  get text() {
    return sendMessage({ method: 'html', op: 'text', handle: this._handle });
  }

  toElement() {
    const t = this.type;
    if (t !== 'element' && t !== 'document') return null;
    return new HtmlElement(this._handle);
  }
}

// 把 Dart 返回的 handle 数组包装成对象数组；Ctor 为 HtmlElement 或 HtmlNode。
function wrapHtmlHandles(handles, Ctor) {
  return (handles || []).map((handle) => new Ctor(handle));
}

class HtmlDocument {
  constructor(html) {
    this._handle = sendMessage({ method: 'html', op: 'parse', html });
  }

  querySelector(selector) {
    const handle = sendMessage({ method: 'html', op: 'querySelector', parentHandle: this._handle, selector });
    return handle == null ? null : new HtmlElement(handle);
  }

  querySelectorAll(selector) {
    const handles = sendMessage({ method: 'html', op: 'querySelectorAll', parentHandle: this._handle, selector });
    return wrapHtmlHandles(handles, HtmlElement);
  }

  getElementById(id) {
    const handle = sendMessage({ method: 'html', op: 'getElementById', parentHandle: this._handle, id });
    return handle == null ? null : new HtmlElement(handle);
  }

  dispose() {
    sendMessage({ method: 'html', op: 'dispose', handle: this._handle });
    this._handle = null;
  }
}

class HtmlElement extends HtmlNode {
  // text 继承自 HtmlNode；此处补查询与其余属性转发。
  querySelector(selector) {
    const handle = sendMessage({ method: 'html', op: 'querySelector', parentHandle: this._handle, selector });
    return handle == null ? null : new HtmlElement(handle);
  }

  querySelectorAll(selector) {
    const handles = sendMessage({ method: 'html', op: 'querySelectorAll', parentHandle: this._handle, selector });
    return wrapHtmlHandles(handles, HtmlElement);
  }

  getElementById(id) {
    const handle = sendMessage({ method: 'html', op: 'getElementById', parentHandle: this._handle, id });
    return handle == null ? null : new HtmlElement(handle);
  }

  get attributes() {
    return sendMessage({ method: 'html', op: 'attributes', handle: this._handle });
  }

  get children() {
    return wrapHtmlHandles(sendMessage({ method: 'html', op: 'children', handle: this._handle }), HtmlElement);
  }

  get nodes() {
    return wrapHtmlHandles(sendMessage({ method: 'html', op: 'nodes', handle: this._handle }), HtmlNode);
  }

  get parent() {
    return this._wrapNullable(sendMessage({ method: 'html', op: 'parent', handle: this._handle }));
  }

  get innerHtml() {
    return sendMessage({ method: 'html', op: 'innerHtml', handle: this._handle });
  }

  /**
   * `innerHtml` 的别名：venera doc 写 `innerHtml`，真实源按浏览器习惯写 `innerHTML`
   * （实测 manhuagui.js 的 loadEp），缺别名会 TypeError，故转发到同一实现。
   */
  get innerHTML() {
    return this.innerHtml;
  }

  get classNames() {
    return sendMessage({ method: 'html', op: 'classNames', handle: this._handle });
  }

  get id() {
    return sendMessage({ method: 'html', op: 'id', handle: this._handle });
  }

  get localName() {
    return sendMessage({ method: 'html', op: 'localName', handle: this._handle });
  }

  get previousSibling() {
    return this._wrapNullable(sendMessage({ method: 'html', op: 'previousSibling', handle: this._handle }));
  }

  get nextSibling() {
    return this._wrapNullable(sendMessage({ method: 'html', op: 'nextSibling', handle: this._handle }));
  }

  _wrapNullable(handle) {
    return handle == null ? null : new HtmlElement(handle);
  }
}

// ---------------------------------------------------------------------------
// UI：对源暴露的签名严格照 doc/js_api.md。回调类参数（actions[].callback、
// onCancel、validator）是 JS 函数、无法跨进程传给 Dart，因此全部在 JS 侧持有并调用；
// 发给 Dart 的只有可序列化的数据。
// ---------------------------------------------------------------------------

let __loadingIdSeq = 0;
const __loadingOnCancel = new Map();   // id -> onCancel 回调

const UI = {
  /** 显示一条提示。doc 只有 message，额外接受 duration（毫秒）作为可选扩展。 */
  showMessage(message, duration) {
    return sendMessage({ method: 'UI', type: 'showMessage', message, duration });
  },

  /**
   * 显示对话框。actions 每项是 { text, callback, style }。
   * 只把 text 数组交给宿主；选中后在这里调用对应 callback 再返回。
   */
  showDialog(title, content, actions) {
    const list = Array.isArray(actions) ? actions : [];
    const labels = list.map((a) => (a && a.text != null ? String(a.text) : ''));
    return sendMessage({
      method: 'UI', type: 'showDialog', title, content, actions: labels,
    }).then((index) => {
      if (index == null) return;
      const picked = list[index];
      if (picked && typeof picked.callback === 'function') {
        return picked.callback();
      }
    });
  },

  launchUrl(url) {
    return sendMessage({ method: 'UI', type: 'launchUrl', url });
  },

  /**
   * 显示 loading。doc 返回 number 型 id，且可传 onCancel 回调。
   * 宿主侧 loading 没有取消入口，这里仍返回 id 以符合签名；onCancel 只在
   * 宿主主动取消时才会被调用（P0 宿主不会主动取消，等价于永不触发）。
   */
  showLoading(onCancel) {
    const id = ++__loadingIdSeq;
    if (typeof onCancel === 'function') __loadingOnCancel.set(id, onCancel);
    sendMessage({ method: 'UI', type: 'showLoading' });
    return id;
  },

  cancelLoading(id) {
    __loadingOnCancel.delete(id);
    return sendMessage({ method: 'UI', type: 'cancelLoading' });
  },

  /**
   * 输入对话框。validator 在 JS 侧校验：返回字符串表示错误提示。
   * P0 简化：校验不通过时把错误当提示弹一次并返回 null（不重开对话框）。
   */
  showInputDialog(title, validator) {
    return sendMessage({ method: 'UI', type: 'showInputDialog', title }).then((value) => {
      if (value == null) return null;
      if (typeof validator === 'function') {
        const error = validator(value);
        if (error) {
          UI.showMessage(String(error));
          return null;
        }
      }
      return value;
    });
  },

  /** 选择对话框，返回索引；initialIndex 只是预选高亮，不改变返回值语义。 */
  showSelectDialog(title, options, initialIndex) {
    return sendMessage({
      method: 'UI', type: 'showSelectDialog', title, options, initialIndex,
    });
  },
};

// ---------------------------------------------------------------------------
// 类型构造器：纯 JS 对象，只收拢源传入的字段，不经 sendMessage。
// 构造方式一律是对象字面量（new Comic({ id, title, ... })），与 doc/js_api.md 的 Types 一致，
// 不是位置参数。⚠️ 解构形参会丢掉未列出的字段，源不要往这些对象里塞额外字段。
// 字段顺序照 doc 排，便于逐条对照。
// ---------------------------------------------------------------------------

class Comic {
  // subtitle 与 subTitle 同义（doc：subTitle equal to subtitle），两个都存，两种写法都认。
  constructor({ id, title, subtitle, subTitle, cover, tags, description, maxPage, language, favoriteId, stars } = {}) {
    this.id = id;
    this.title = title;
    this.subtitle = subtitle;
    this.subTitle = subTitle;
    this.cover = cover;
    this.tags = tags;
    this.description = description;
    this.maxPage = maxPage;
    this.language = language;
    this.favoriteId = favoriteId;
    this.stars = stars;
  }
}

class ComicDetails {
  // 与 Comic 不同：只留 subtitle（subTitle 仅作入参兜底），照 doc 原文 `subtitle ?? subTitle`。
  constructor({ title, subtitle, subTitle, cover, description, tags, chapters, isFavorite, subId,
                thumbnails, recommend, commentCount, likesCount, isLiked, uploader, updateTime,
                uploadTime, url, stars, maxPage, comments } = {}) {
    this.title = title;
    this.subtitle = subtitle ?? subTitle;
    this.cover = cover;
    this.description = description;
    this.tags = tags;
    this.chapters = chapters;
    this.isFavorite = isFavorite;
    this.subId = subId;
    this.thumbnails = thumbnails;
    this.recommend = recommend;
    this.commentCount = commentCount;
    this.likesCount = likesCount;
    this.isLiked = isLiked;
    this.uploader = uploader;
    this.updateTime = updateTime;
    this.uploadTime = uploadTime;
    this.url = url;
    this.stars = stars;
    this.maxPage = maxPage;
    this.comments = comments;
  }
}

class Comment {
  constructor({ userName, avatar, content, time, replyCount, id, isLiked, score, voteStatus } = {}) {
    this.userName = userName;
    this.avatar = avatar;
    this.content = content;
    this.time = time;
    this.replyCount = replyCount;
    this.id = id;
    this.isLiked = isLiked;
    this.score = score;
    this.voteStatus = voteStatus;
  }
}

class ImageLoadingConfig {
  // doc 建议源直接写字面量而不是 new；构造器只为兼容保留，字段与字面量同名。
  constructor({ url, method, data, headers, onResponse, modifyImage, onLoadFailed } = {}) {
    this.url = url;
    this.method = method;
    this.data = data;
    this.headers = headers;
    this.onResponse = onResponse;
    this.modifyImage = modifyImage;
    this.onLoadFailed = onLoadFailed;
  }
}

// ---------------------------------------------------------------------------
// Image：图片像素操作句柄。真实像素在宿主 Dart 侧内存表里，这里只持字符串 key——
// jm 单图 2116×3072 ≈ 26MB RGBA，逐次跨 JS/Dart 搬运会爆。
// 供 ImageLoadingConfig.modifyImage 还原 jm 的 6 条横带逆序重排，否则画面花屏。
// ---------------------------------------------------------------------------
class Image {
  constructor(key = null) {
    this.key = key;
  }

  static empty(width, height) {
    return new Image(sendMessage({ method: 'image', function: 'emptyImage', width, height }));
  }

  get width() {
    return sendMessage({ method: 'image', function: 'getWidth', key: this.key });
  }

  get height() {
    return sendMessage({ method: 'image', function: 'getHeight', key: this.key });
  }

  copyRange(x, y, width, height) {
    return new Image(sendMessage({ method: 'image', function: 'copyRange',
      key: this.key, x, y, width, height }));
  }

  copyAndRotate90() {
    return new Image(sendMessage({ method: 'image', function: 'copyAndRotate90', key: this.key }));
  }

  fillImageAt(x, y, image) {
    sendMessage({
      method: 'image', function: 'fillImageAt', key: this.key, x, y, image: image.key,
    });
  }

  fillImageRangeAt(x, y, image, srcX, srcY, width, height) {
    sendMessage({
      method: 'image', function: 'fillImageRangeAt', key: this.key, x, y,
      image: image.key, srcX, srcY, width, height,
    });
  }

  dispose() {
    sendMessage({ method: 'image', function: 'dispose', key: this.key });
    this.key = null;
  }
}

// ---------------------------------------------------------------------------
// __runModifyImage：执行源给的 modifyImage 脚本——它是一段代码字符串（形如
// `\n let modifyImage = (image) => {...}\n`），先用 new Function 求值出函数再调。
// imageKey 是宿主已解码好的原图句柄，返回新图句柄字符串；取不到函数或脚本报错
// 时返回 null，由宿主决定是否退回原图。
// ---------------------------------------------------------------------------
globalThis.__runModifyImage = function (code, imageKey) {
  try {
    const fn = new Function(`${code}\nreturn modifyImage;`)();
    if (typeof fn !== 'function') return null;
    const result = fn(new Image(imageKey));
    return result && typeof result.key === 'string' ? result.key : null;
  } catch (e) {
    return null;
  }
};

class Cookie {
  constructor({ name, value, domain } = {}) {
    this.name = name;
    this.value = value;
    this.domain = domain;
  }
}

// ---------------------------------------------------------------------------
// ComicSource：所有 JS 源的基类。源写成 `class X extends ComicSource`，覆盖
// name / key / version / minAppVersion / url，再按需实现 search / explore / comic
// 等能力。基类只提供每个源都有的字段与宿主存储通道；能力方法这里不定义、也不给
// 空实现，否则「没实现」会被伪装成「支持但返回空」。
//
// ⚠️ 参数名以本仓 Dart 侧协议为准：设置用 settingKey、数据用 dataKey（camelCase）。
// doc/js_api.md 写的是 setting_key / data_key，照抄会因键名不匹配读不到。
// ---------------------------------------------------------------------------

class ComicSource {
  // 源显示名 / 唯一 key / 源版本 / 要求的最低 App 版本 / 源更新地址。
  // key 必须与安装时登记的 key 一致：下面所有存储调用都靠它区分数据归属。
  name = '';
  key = '';
  version = '0.0.0';
  minAppVersion = '0.0.0';
  url = '';

  // ⚠️ 这里**不能**写 `settings = null;` 这样的类字段占位。
  //
  // 源声明设置项有两种写法：
  //   * 类字段：`settings = { ... }`（jm / ehentai / picacg 等）
  //   * getter：`get settings() { return { ... } }`（wnacg.js）
  //
  // 类字段定义在**实例自有属性**上；getter 在**子类原型**上。JS 语义下实例自有
  // 属性优先——若基类在这里写 `settings = null`，它会遮蔽子类的 getter，使
  // `this.settings` / `globalThis.__jsSource.settings` 永远返回 null，wnacg 的
  // getter 永远不会被调用。
  //
  // 后果（真机 12-16）：wnacg 安装时「设置声明 0 项」→ 设置面板不显示、默认域名
  // 扫描不到 → 网页登录地址退化成静态扫描的 wn01.link。
  //
  // venera 的 ComicSource 基类同样**没有** settings 字段（见其 init.js:1132）。
  // 没有声明 settings 的源（ccc 等）访问 `this.settings` 得到 undefined，宿主侧
  // 按「没有设置项」处理（见 sources.dart 的 _settingsDeclarationState）。

  // 读取源数据（任意 JSON 值）；没存过时为 null。
  loadData(dataKey) {
    return sendMessage({ method: 'load_data', key: this.key, dataKey });
  }

  // 保存源数据；data 必须是可 JSON 序列化的值。
  saveData(dataKey, data) {
    return sendMessage({ method: 'save_data', key: this.key, dataKey, data });
  }

  // 删除源数据；键不存在时也不报错。
  deleteData(dataKey) {
    return sendMessage({ method: 'delete_data', key: this.key, dataKey });
  }

  // 读取设置项：用户保存值优先，其次回落到 settings 里声明的 default；两者都没有
  // 时宿主抛错。宿主同步返回时直接得值，返回 Future 时这里是 Promise，源按需 await。
  loadSetting(settingKey) {
    return sendMessage({ method: 'load_setting', key: this.key, settingKey });
  }

  // 是否已登录。同步宿主返回 boolean；若宿主走异步，拿到的就是 Promise。
  get isLogged() {
    return sendMessage({ method: 'isLogged', key: this.key });
  }

    // 漫画能力对象：子类按需实现，宿主统一从 source.comic.xxx 取。
  // 成员包括 loadInfo / loadThumbnails / starRating / loadEp / onImageLoad /
  // onThumbnailLoad / likeComic / loadComments / sendComment 等（见 doc/comic_source.md）。
  // 基类只占位 null，不在顶层提供任何 comic 方法——避免子类覆盖了却取不到。
  comic = null;

  // 其它能力对象，均为 null 表示该源不支持此能力；子类按需赋值。
  // 见 doc/comic_source.md 各章节：account / category / search / tag /
  // favorites / explore / comments。
  account = null;
  category = null;
  search = null;
  tag = null;
  favorites = null;
  explore = null;
}