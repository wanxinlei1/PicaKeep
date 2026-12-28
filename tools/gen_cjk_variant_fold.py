#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 `lib/foundation/cjk_variant_fold.dart`（本地搜索 CJK 字型折叠表）。

## 数据来源

两份数据字典来自 OpenCC（Apache-2.0）master：

- `TSCharacters.txt`（繁→简）：4148 条单字映射
  https://raw.githubusercontent.com/BYVoid/OpenCC/master/data/dictionary/TSCharacters.txt
- `JPShinjitaiCharacters.txt`（日新字→旧字/正体）：403 条单字映射
  https://raw.githubusercontent.com/BYVoid/OpenCC/master/data/dictionary/JPShinjitaiCharacters.txt

默认从本机 `%TEMP%/opencc/` 读取；文件缺失时按上面的 URL 重新下载（依次尝试
raw.githubusercontent.com、cdn.jsdelivr.net）。两份文件都按下面的 SHA-256 固定
校验；OpenCC master 更新后需同步更新常量再重新生成（保证提交产物可复现）。

许可证归属：OpenCC 为 Apache-2.0；生成的 Dart 文件是这两份字典的派生折叠表，
文件头与代码注释保留来源 URL、文件哈希与许可证说明。

## 折叠规则（2026-12-15 复审修订）

折叠目标 = **TS 可化简到的简体/通用规范形**；若落点仍是旧异体或会改掉常见简体，
逐条裁决（保持常用简体自身，并把旧异体反向归并到常用简体）。

1. **TS（繁→简）**：候选格式 `key\\tc1 c2 ...`。取首候选 `c1`；但 **`c1 == key`
   时不映射**。原因：OpenCC 把「默认保持原样」的字（含 `@tofu-risk` 罕见推导形，
   如 `㑮\\t㑮 𫝈`）排成自映射首候选；按「取第一个 != key」的字面规则会把
   `坏→坯`、`沈→沉`、`么→幺`、`像→象`、`俱→具`、`覆→复` 等常用简体字改掉，
   并把 927 条罕见推导形拉进表。尊重默认候选。
2. **JP（日新→旧字/正体）**：
   - 先排除与自身相同的候选；
   - **优先取「可经 TS/手工异体表化简为不同字」的候选**（`渋→澀→涩`、
     `郷→鄉→乡`、`闘→鬥→斗`、`挙→舉→举`、`弁→辯→辩`、`叙→敘→叙`）；
     若多个候选都能化简，取首个（`奨→奖`、`湿→湿`、`鶏→鸡`）；
   - 若都不能化简，回落「首个非自身候选」（`値→值`、`兎→兔`、`欠→缺`、
     `缶→罐`）；
   - 若结果与原字相同（`内→內→内`、`猫→貓→猫`、`才→纔→才`），不映射。
   - 显式覆盖：`予→预`（JP 表 `予→豫` 落点不是简体；`預→预` 才是目标）；
     `沪` 保持自身（不采用 JP 表 `沪→濾`，避免中文「沪」被折成「滤」）。
3. **手工异体表（`EXTRA_VARIANTS`，22 条；不覆盖 TS 首候选规则）**：
   - 未被选中的纯异体：`敍→叙`、`澁→涩`、`鄕→乡`、`鬭→斗`、`擧→举`、
     `姊→姐`、`鑛→矿`；
   - 常见简体保持自身后的旧异体回并：`硏→研`、`愼→慎`、`晄→晃`、`槪→概`、
     `甁→瓶`、`飜→翻`、`萠→萌`、`襃→褒`、`郞→郎`；
   - 冲突/落选旧异体：`倂→并`、`竝→并`、`緖→绪`、`衞→卫`、`餠→饼`、
     `颕→颖`；
   - **不映射**：`辨`、`瓣`（不同义，不并入 `辩`）；`豫`（不与 `预` 合并）。
4. **合并**：TS 结果优先于 JP/手工异体（`連`：TS→连 / JP→联，取连；`頴`：
   TS→颕 / JP→颖，再经 `颕→颖` 收敛到颖）。其余按 TS > 手工异体 > JP。
5. **不动点收敛**：链式映射迭代到不动点（`戱→戯→戏`、`薴→苧→苎`、
   `蕓→芸→艺`、`頴→颕→颖`），保证等价类收敛；脚本断言无环、无自映射。
6. **常见简体保护（避免过量合并）**：`研、慎、晃、概、瓶、翻、萌、褒、郎、沪`
   保持自身。JP 表本会把它们折成旧异体（`研→硏`、`慎→愼`、`晃→晄`、
   `概→槪`、`瓶→甁`、`翻→飜`、`萌→萠`、`褒→襃`、`郎→郞`）或异字
   （`沪→滤`）；真实表若照折会改动 `研究/慎重/かわらじま晃/固定概念/瓶诘/翻译/
   萌单/郎…` 等值。对应旧异体已由手工异体表反向归并。
7. **已知过量合并**（标准简体字被折到另一个字；只多召回、不漏命中）：
   `欠→缺`、`缶→罐`、`予→预`、`弁→辩`、`芸→艺`、`姊→姐`、`乾→干`、
   `浜→滨`、`糸→丝`。真实表影响条数与样例由脚本读取 `assets/tags.json` 后
   写进生成文件头：**同时统计源侧（源字）与目标侧（目标字）**——单看源侧会
   低估误召回面（如 `姊→姐` 源侧 1 条、目标侧 35 条；合并后两侧值互相可命中）；
   统计口径为 CN 表 value 含该字的条数，括号内为 artist。

## 用法

    python tools/gen_cjk_variant_fold.py
    python tools/gen_cjk_variant_fold.py --ts <path> --jp <path> --out <path>

脚本末尾会核对 V1 全部样例（原 18 字 + 复审新增映射、保护字、旧异体、冲突字、
真机/真实表场景串）；不通过则直接失败退出，不写输出文件。
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import sys
import tempfile
import urllib.request
from pathlib import Path

# 数据源版本锚点（OpenCC master，2026-12-15 拉取时计算）。
SOURCE_TS_SHA256 = "9ff46a7d30e5765375eb13d33f2b03a34d298913caf2b120380679f33ae1642d"
SOURCE_JP_SHA256 = "12cec7250b873ef52b36d8f92218d4f92c0aaf5d8cd7c58fe42d9785bdcdc43a"
SOURCE_TS_URL = (
    "https://raw.githubusercontent.com/BYVoid/OpenCC/master/data/dictionary/TSCharacters.txt"
)
SOURCE_JP_URL = (
    "https://raw.githubusercontent.com/BYVoid/OpenCC/master/data/dictionary/"
    "JPShinjitaiCharacters.txt"
)
SOURCE_TS_URL_CDN = (
    "https://cdn.jsdelivr.net/gh/BYVoid/OpenCC@master/data/dictionary/TSCharacters.txt"
)
SOURCE_JP_URL_CDN = (
    "https://cdn.jsdelivr.net/gh/BYVoid/OpenCC@master/data/dictionary/"
    "JPShinjitaiCharacters.txt"
)
SOURCE_LICENSE = "Apache-2.0（OpenCC，https://github.com/BYVoid/OpenCC）"

# 手工异体表：只在 TS 未覆盖时生效（脚本断言与 TS 键、JP 键、自身值均不冲突）。
# 分组见模块文档第 3 条。
EXTRA_VARIANTS = {
    # 未被选中的纯异体（JP 多候选里落选 / 旧字形）→ 常用简体
    "敍": "叙",
    "澁": "涩",
    "鄕": "乡",
    "鬭": "斗",
    "擧": "举",
    "姊": "姐",
    "鑛": "矿",
    # 常见简体保持自身后，把对应旧异体反向归并到常用简体（避免搜旧异体时漏）
    "硏": "研",
    "愼": "慎",
    "晄": "晃",
    "槪": "概",
    "甁": "瓶",
    "飜": "翻",
    "萠": "萌",
    "襃": "褒",
    "郞": "郎",
    # 冲突/落选旧异体（TS 或 JP 已选到常用字时，旧形也归并过去）
    "倂": "并",
    "竝": "并",
    "緖": "绪",
    "衞": "卫",
    "餠": "饼",
    "颕": "颖",
}

# JP 显式覆盖/保护（见模块文档第 2 条）。
JP_OVERRIDES = {"予": "预"}
JP_PROTECT = {"沪"}

# 常见简体保护：真实表里这些字本身是常用简体，JP 表若照折会改成旧异体/异字。
COMMON_SIMPLIFIED_PROTECTED = ["研", "慎", "晃", "概", "瓶", "翻", "萌", "褒", "郎", "沪"]

# 已知过量合并（标准简体字 → 另一个字）：只多召回、不漏命中。
OVER_MERGE_PAIRS = [
    ("欠", "缺"),
    ("缶", "罐"),
    ("予", "预"),
    ("弁", "辩"),
    ("芸", "艺"),
    ("姊", "姐"),
    ("乾", "干"),
    ("浜", "滨"),
    ("糸", "丝"),
]

# 保护裁决的审计：若照 JP 表映射，本会改动的「字 → 旧落点」。
PROTECTED_AUDIT_PAIRS = [
    ("研", "硏"),
    ("慎", "愼"),
    ("晃", "晄"),
    ("概", "槪"),
    ("瓶", "甁"),
    ("翻", "飜"),
    ("萌", "萠"),
    ("褒", "襃"),
    ("郎", "郞"),
    ("沪", "滤"),
]

# V1 验收样例（原 18 字 + 复审新增）。
REQUIRED_SAMPLES = {
    # 原 18 字
    "長": "长",
    "瀬": "濑",
    "瀨": "濑",
    "徹": "彻",
    "桜": "樱",
    "沢": "泽",
    "広": "广",
    "黒": "黑",
    "竜": "龙",
    "亜": "亚",
    "絵": "绘",
    "値": "值",
    "兎": "兔",
    "万": "万",
    "与": "与",
    "両": "两",
    "並": "并",
    "乗": "乘",
    # 复审：JP 候选/例外/常见简体保护/旧异体/冲突
    "予": "预",
    "渋": "涩",
    "澁": "涩",
    "郷": "乡",
    "鄕": "乡",
    "闘": "斗",
    "鬭": "斗",
    "挙": "举",
    "擧": "举",
    "弁": "辩",
    "鉱": "矿",
    "姉": "姐",
    "研": "研",
    "敍": "叙",
    "敘": "叙",
    "叙": "叙",
    "慎": "慎",
    "晃": "晃",
    "概": "概",
    "瓶": "瓶",
    "翻": "翻",
    "萌": "萌",
    "褒": "褒",
    "郎": "郎",
    "沪": "沪",
    "硏": "研",
    "愼": "慎",
    "晄": "晃",
    "槪": "概",
    "甁": "瓶",
    "飜": "翻",
    "萠": "萌",
    "襃": "褒",
    "郞": "郎",
    "竝": "并",
    "倂": "并",
    "緖": "绪",
    "衞": "卫",
    "餠": "饼",
    "颕": "颖",
    "頴": "颖",
    "穎": "颖",
}

# 常用字/不合并字护栏：必须保持原样。
PRESERVED_SAMPLES = [
    "坏",
    "沈",
    "么",
    "像",
    "俱",
    "覆",
    "瞭",
    "藉",
    "祇",
    "万",
    "与",
    "研",
    "慎",
    "晃",
    "概",
    "瓶",
    "翻",
    "萌",
    "褒",
    "郎",
    "沪",
    "辨",
    "瓣",
    "豫",
]

# 真实场景/真实表样例（2026-12-15 复审）。
SCENARIO_SAMPLES = {
    "长濑彻": "长濑彻",
    "長瀬彻": "长濑彻",
    "長瀬 徹": "长濑 彻",
    "長瀬": "长濑",
    "nagase tooru": "nagase tooru",
    "雨音連鎖予報": "雨音连锁预报",
    "快晴予報": "快晴预报",
    "渋沢隼人": "涩泽隼人",
    "澁澤鋭樹": "涩泽锐树",
    "苦渋しくろ": "苦涩しくろ",
    "格闘王国": "格斗王国",
    "戦闘的越中": "战斗的越中",
    "ミサキ闘": "ミサキ斗",
    "南郷じんげる": "南乡じんげる",
    "研究": "研究",
    "慎重": "慎重",
    "二飜三十符": "二翻三十符",
}

# 每行写入多少个 rune（from/to 两份并行字符串同步分块，保证运行时可按 rune 对齐）。
CHUNK_RUNES = 64
# 生成文件头「真实表影响」统计口径的基线说明。
TAGS_BASELINE = "2026-12-15 assets/tags.json（34,537 条值）"


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _download(url: str, fallback_url: str, dest: Path) -> None:
    for url in (url, fallback_url):
        try:
            print(f"[gen_cjk] 下载 {url}")
            with urllib.request.urlopen(url, timeout=30) as response:
                data = response.read()
            dest.write_bytes(data)
            return
        except Exception as error:  # noqa: BLE001 - 仅用于下载回退提示
            print(f"[gen_cjk] 下载失败：{url} -> {error}", file=sys.stderr)
    raise RuntimeError(f"无法下载 OpenCC 字典：{url}（备用 {fallback_url} 也失败）")


def _ensure_source(path: Path, sha256: str, url: str, fallback_url: str) -> None:
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        _download(url, fallback_url, path)
    actual = _sha256(path)
    if actual != sha256:
        raise RuntimeError(
            f"{path} 的 SHA-256 与脚本锚点不一致：\n"
            f"  期望 {sha256}\n  实际 {actual}\n"
            "OpenCC master 可能已更新；请核对数据变化后同步更新脚本锚点与说明，"
            "不要直接使用未核对的数据。"
        )


def _parse(path: Path) -> dict[str, list[str]]:
    """解析 OpenCC 字符字典：key<TAB>候选1 候选2 ...；忽略注释与空行。"""
    result: dict[str, list[str]] = {}
    with io.open(path, encoding="utf-8") as handle:
        for line_no, raw in enumerate(handle, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) != 2:
                raise ValueError(f"{path}:{line_no} 不是 key<TAB>value 格式：{line!r}")
            key, values = parts
            candidates = values.split(" ")
            if len(key) != 1:
                raise ValueError(f"{path}:{line_no} key 不是单字：{key!r}")
            if any(len(c) != 1 for c in candidates):
                raise ValueError(f"{path}:{line_no} 候选不是单字：{candidates!r}")
            result[key] = candidates
    return result


def _first_other(key: str, candidates: list[str]) -> str | None:
    for candidate in candidates:
        if candidate != key:
            return candidate
    return None


class _Simplifier:
    """按「TS 首候选规则 + 手工异体表」把单字化简到常用简体/规范形。"""

    def __init__(self, ts_map: dict[str, str], extra: dict[str, str]) -> None:
        self.ts_map = ts_map
        self.extra = extra

    def simplify(self, char: str) -> str:
        mapped = self.ts_map.get(char)
        if mapped is not None:
            return mapped
        return self.extra.get(char, char)


def _build_ts_map(ts: dict[str, list[str]]) -> dict[str, str]:
    ts_map: dict[str, str] = {}
    for key, candidates in ts.items():
        # 规则 1：首候选是 OpenCC 的默认转换结果；首候选等于自身时不映射。
        first = candidates[0]
        if first == key:
            continue
        ts_map[key] = first
    return ts_map


def _choose_jp_target(
    key: str,
    candidates: list[str],
    simplifier: _Simplifier,
) -> str | None:
    if key in JP_PROTECT:
        return None
    others = [candidate for candidate in candidates if candidate != key]
    if not others:
        return None
    # 规则 2a：优先取可化简为不同字的候选（多个时取首个）。
    for candidate in others:
        simplified = simplifier.simplify(candidate)
        if simplified != candidate:
            return simplified
    # 规则 2b：都不能化简时，回落首个非自身候选。
    return simplifier.simplify(others[0])


def build_fold_map(
    ts: dict[str, list[str]],
    jp: dict[str, list[str]],
) -> tuple[dict[str, str], dict[str, object]]:
    """按模块文档的规则构建最终单字折叠表（key → 简体/规范形）。"""
    ts_map = _build_ts_map(ts)

    overlap_with_extra = sorted(set(ts_map) & set(EXTRA_VARIANTS))
    if overlap_with_extra:
        raise RuntimeError(
            f"EXTRA_VARIANTS 与 TS 映射冲突：{overlap_with_extra}；"
            "请逐条裁决后更新 EXTRA_VARIANTS"
        )
    overlap_extra_self = sorted(
        key for key, value in EXTRA_VARIANTS.items() if key == value
    )
    if overlap_extra_self:
        raise RuntimeError(f"EXTRA_VARIANTS 含自映射：{overlap_extra_self}")
    if set(EXTRA_VARIANTS) & set(EXTRA_VARIANTS.values()):
        raise RuntimeError(
            "EXTRA_VARIANTS 的 key 与 value 有交集，可能形成链："
            f"{sorted(set(EXTRA_VARIANTS) & set(EXTRA_VARIANTS.values()))}"
        )

    simplifier = _Simplifier(ts_map, EXTRA_VARIANTS)

    jp_map: dict[str, str] = {}
    for key, candidates in jp.items():
        if key in JP_OVERRIDES:
            target = JP_OVERRIDES[key]
        else:
            target = _choose_jp_target(key, candidates, simplifier)
        if target is None or target == key:
            continue
        jp_map[key] = target

    # 规则 4：TS 结果优先；其余按 手工异体 > JP。记录 TS 与 JP 的冲突（TS 胜）。
    # 所有集合遍历按码点排序，保证表头/输出在任意 PYTHONHASHSEED 下完全可复现。
    conflicts: list[tuple[str, str, str]] = []
    merged: dict[str, str] = {}
    for key in sorted(set(ts_map) | set(EXTRA_VARIANTS) | set(jp_map)):
        if key in ts_map:
            merged[key] = ts_map[key]
            jp_value = jp_map.get(key)
            if jp_value is not None and jp_value != ts_map[key]:
                conflicts.append((key, ts_map[key], jp_value))
        elif key in EXTRA_VARIANTS:
            merged[key] = EXTRA_VARIANTS[key]
        else:
            merged[key] = jp_map[key]
    conflicts.sort()

    # 规则 5：链式映射迭代到不动点（等价类收敛），无环。
    folded: dict[str, str] = {}
    chain_fixed: list[tuple[str, str]] = []
    for key in sorted(merged):
        current = key
        seen: list[str] = []
        while current in merged and merged[current] != current:
            if current in seen:
                raise RuntimeError(f"折叠表出现环：{seen + [current]}")
            seen.append(current)
            current = merged[current]
        if current != key:
            folded[key] = current
            if current != merged[key]:
                chain_fixed.append((key, current))
    chain_fixed.sort()

    # 自证：不动点不再命中任何映射。
    for key, value in folded.items():
        if key == value:
            raise RuntimeError(f"折叠表含自映射：{key}")
        if value in folded and folded[value] != value:
            raise RuntimeError(f"折叠表未收敛：{key} → {value} → {folded[value]}")

    stats: dict[str, object] = {
        "ts_rows": len(ts),
        "jp_rows": len(jp),
        "ts_mapped": len(ts_map),
        "jp_mapped": len(jp_map),
        "extra_count": len(EXTRA_VARIANTS),
        "conflicts": conflicts,
        "chain_fixed": chain_fixed,
        "total": len(folded),
    }

    # 规则 6 自证：保护字必须保持自身，且其旧异体已归并回来。
    for key in COMMON_SIMPLIFIED_PROTECTED:
        if key in folded:
            raise RuntimeError(f"常见简体保护失败：{key} 被折成 {folded[key]}")
    for key, old in PROTECTED_AUDIT_PAIRS:
        if key == "沪":
            # 沪 的旧落点「滤」本身是合法简体，不能反向归并；只要求 沪 保持自身。
            continue
        if folded.get(old) != key:
            raise RuntimeError(
                f"旧异体归并失败：{old!r} 应折到 {key!r}，实际 {folded.get(old, old)!r}"
            )
    # 明确不合并的字。
    for key in ("辨", "瓣", "豫"):
        if key in folded:
            raise RuntimeError(f"禁止映射的字被映射：{key} → {folded[key]}")

    return folded, stats


def _verify(folded: dict[str, str]) -> None:
    def fold_text(text: str) -> str:
        return "".join(folded.get(ch, ch) for ch in text)

    problems: list[str] = []
    for char, expected in REQUIRED_SAMPLES.items():
        actual = fold_text(char)
        if actual != expected:
            problems.append(f"V1 {char!r}: 期望 {expected!r}，实际 {actual!r}")
    for char in PRESERVED_SAMPLES:
        actual = fold_text(char)
        if actual != char:
            problems.append(f"保留字 {char!r} 被改成 {actual!r}")
    for text, expected in SCENARIO_SAMPLES.items():
        actual = fold_text(text)
        if actual != expected:
            problems.append(f"场景 {text!r}: 期望 {expected!r}，实际 {actual!r}")
    if folded.get("沪", "沪") == folded.get("滤", "滤"):
        problems.append("沪 与 滤 被过度合并")
    if problems:
        raise SystemExit("生成前校验失败：\n  " + "\n  ".join(problems))


def _load_cn_values(tags_path: Path) -> list[tuple[str, str, str]] | None:
    """读取 assets/tags.json 的 (category, key, value) 列表；缺失时返回 None。"""
    if not tags_path.exists():
        return None
    with io.open(tags_path, encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        return None
    rows: list[tuple[str, str, str]] = []
    for category, table in data.items():
        if not isinstance(table, dict):
            continue
        for key, value in table.items():
            if isinstance(value, str):
                rows.append((str(category), str(key), value))
    return rows


def _impact(
    rows: list[tuple[str, str, str]] | None,
    char: str,
    *,
    examples: int = 0,
) -> tuple[int, int, list[str]] | None:
    """统计 CN 表 value 含 [char] 的条数（总数、artist 数、示例值）。"""
    if rows is None:
        return None
    total = 0
    artist = 0
    samples: list[str] = []
    for category, _key, value in rows:
        if char not in value:
            continue
        total += 1
        if category == "artist":
            artist += 1
        if len(samples) < examples and value not in samples:
            samples.append(value)
    return total, artist, samples


def _impact_text(
    rows: list[tuple[str, str, str]] | None,
    char: str,
    *,
    examples: int = 0,
) -> str:
    result = _impact(rows, char, examples=examples)
    if result is None:
        return "真实表未统计"
    total, artist, samples = result
    text = f"CN {total} 条值（artist {artist}）"
    if samples:
        text += "，例：" + "、".join(samples)
    return text


def _merge_impact_text(
    rows: list[tuple[str, str, str]] | None,
    key: str,
    target: str,
    *,
    examples: int = 2,
) -> str:
    """过量合并的真实表影响：源侧 + 目标侧条数（单看源侧会低估误召回面）。"""
    if rows is None:
        return "真实表未统计"
    source = _impact(rows, key, examples=examples)
    destination = _impact(rows, target)
    assert source is not None and destination is not None
    text = (
        f"源侧 {key} CN {source[0]}（artist {source[1]}）/ "
        f"目标侧 {target} CN {destination[0]}（artist {destination[1]}）"
    )
    if source[2]:
        text += "；例：" + "、".join(source[2])
    return text


def _dart_literal_chunks(chars: list[str]) -> str:
    """把字符序列按 rune 分块，输出 Dart 相邻字符串字面量（每行一块）。"""
    lines: list[str] = []
    for start in range(0, len(chars), CHUNK_RUNES):
        chunk = "".join(chars[start : start + CHUNK_RUNES])
        escaped = (
            chunk.replace("\\", "\\\\").replace("'", "\\'").replace("$", "\\$")
        )
        lines.append(f"    '{escaped}'")
    return "\n".join(lines)


def _render_header(
    stats: dict[str, object],
    ts_sha: str,
    jp_sha: str,
    rows: list[tuple[str, str, str]] | None,
) -> str:
    conflicts = stats["conflicts"]
    assert isinstance(conflicts, list)
    conflict_text = "、".join(
        f"{key}（TS→{ts_value} / JP→{jp_value}，取{ts_value}）"
        for key, ts_value, jp_value in conflicts
    )
    chain_fixed = stats["chain_fixed"]
    assert isinstance(chain_fixed, list)
    chain_text = "、".join(f"{key}→{value}" for key, value in chain_fixed)

    over_merge_lines = "\n".join(
        f"//   - {key}→{target}：{_merge_impact_text(rows, key, target, examples=2)}"
        + ("（经 蕓→芸→艺）" if key == "芸" else "")
        + ("（TS 映射）" if key == "乾" else "")
        for key, target in OVER_MERGE_PAIRS
    )
    protected_lines = "\n".join(
        f"//   - {key}：源侧 {_impact_text(rows, key)}；若不保护会折成 {old}"
        for key, old in PROTECTED_AUDIT_PAIRS
    )
    extra_groups = (
        "敍→叙、澁→涩、鄕→乡、鬭→斗、擧→举、姊→姐、鑛→矿；"
        "硏→研、愼→慎、晄→晃、槪→概、甁→瓶、飜→翻、萠→萌、襃→褒、郞→郎；"
        "倂→并、竝→并、緖→绪、衞→卫、餠→饼、颕→颖"
    )
    return f"""// GENERATED FILE - DO NOT EDIT BY HAND.
//
// 生成命令：python tools/gen_cjk_variant_fold.py
// 生成脚本：tools/gen_cjk_variant_fold.py（含完整规则、校验、真实表审计与下载回退）
//
// 数据来源（OpenCC master，许可证 Apache-2.0，https://github.com/BYVoid/OpenCC）：
//   - TSCharacters.txt          {SOURCE_TS_URL}
//     SHA-256: {ts_sha}
//   - JPShinjitaiCharacters.txt {SOURCE_JP_URL}
//     SHA-256: {jp_sha}
//
// 折叠规则（2026-12-15 复审修订；折叠目标 = TS 可化简到的简体/通用规范形）：
//   1. TS：取首候选；首候选等于自身时不映射（尊重 OpenCC 的「默认保持原样」：
//      含 @tofu-risk 罕见推导形，也避免 坏→坯 / 沈→沉 / 么→幺 / 像→象 等常用
//      简体字被改掉）。
//   2. JP：优先取「可经 TS/手工异体表化简为不同字」的候选（渋→澀→涩、
//      郷→鄉→乡、闘→鬥→斗、挙→舉→举、弁→辯→辩、叙→敘→叙），多个时取首个
//      （奨→奖、湿→湿、鶏→鸡）；都不能化简时回落首个非自身（値→值、兎→兔、
//      欠→缺、缶→罐）；结果等于原字不映射（内、猫、才）。显式覆盖：予→预；
//      沪 保持自身（不采用 JP 沪→濾）。
//   3. 手工异体表（{stats['extra_count']} 条，TS 未覆盖时生效）：{extra_groups}。
//      不映射：辨、瓣（不并入 辩）；豫（不并入 预）。
//   4. 合并：TS 优先于 JP/手工异体。冲突 {len(conflicts)} 字：{conflict_text}。
//   5. 链式映射迭代到不动点（无环）：{chain_text}。
//   6. 常见简体保护（避免过量合并，本表按 2026-12-15 真实表审计）：
{protected_lines}
//   7. 已知过量合并（标准简体字被折到另一个字；只多召回、不漏命中；
//      统计口径：{TAGS_BASELINE}中 value 含该字的条数，括号内为 artist；
//      「源侧」= 源字条数、「目标侧」= 目标字条数；合并后两侧值互相可命中，
//      误召回面约等于两侧并集）：
{over_merge_lines}
//      说明：多对一正常简化（如 發/髮→发、並/併→并、臺/檯→台）不逐条列，
//      这里只列「标准简体字被折成另一个字」的已知过量合并；若真机出现误召回，
//      可在脚本里加保护/例外后重生成。
//   8. 未覆盖字符原样保留；表按码点升序排列。折叠只用于比较，不用于展示/写回。
//
// 规模：TS {stats['ts_rows']} 行（映射 {stats['ts_mapped']}） + JP {stats['jp_rows']} 行
//      （映射 {stats['jp_mapped']}） + 手工异体 {stats['extra_count']}；冲突 {len(conflicts)}、
//      链式收敛 {len(chain_fixed)}；最终映射 {stats['total']} 对。
// 校验：生成前核对 V1 原 18 字 + 复审新增映射、常见简体保护、旧异体回并、冲突字、
//      真机/真实表场景串（见生成脚本 REQUIRED_SAMPLES / PRESERVED_SAMPLES / SCENARIO_SAMPLES）。
// ignore_for_file: lines_longer_than_80_chars
"""


def render_dart(
    folded: dict[str, str],
    stats: dict[str, object],
    ts_sha: str,
    jp_sha: str,
    rows: list[tuple[str, str, str]] | None,
) -> str:
    ordered = sorted(folded.items(), key=lambda item: ord(item[0]))
    from_chars = [key for key, _ in ordered]
    to_chars = [value for _, value in ordered]
    if len(from_chars) != len(to_chars):
        raise RuntimeError("from/to 长度不一致")
    header = _render_header(stats, ts_sha, jp_sha, rows)
    from_block = _dart_literal_chunks(from_chars)
    to_block = _dart_literal_chunks(to_chars)
    return f"""{header}
/// 并行存储的折叠表：`_variantFrom[i]` → `_variantTo[i]`（按 rune 对齐）。
///
/// 用两个并行字符串而非 `Map` 字面量：随代码编译、不新增 asset/依赖，体积约
/// 2 × {stats['total']} 个字符；首次使用时才解析成 `Map<int, int>`。
const String _variantFrom =
{from_block};

const String _variantTo =
{to_block};

Map<int, int>? _variantMap;

/// 惰性解析折叠表；按 rune 而非 UTF-16 code unit 对齐，代理对安全。
Map<int, int> get _variantMapOrBuild {{
  final cached = _variantMap;
  if (cached != null) return cached;
  final fromRunes = _variantFrom.runes.toList(growable: false);
  final toRunes = _variantTo.runes.toList(growable: false);
  if (fromRunes.length != toRunes.length) {{
    throw StateError(
      'CJK 变体折叠表损坏：from=${{fromRunes.length}} / to=${{toRunes.length}}',
    );
  }}
  final map = <int, int>{{}};
  for (var i = 0; i < fromRunes.length; i++) {{
    map[fromRunes[i]] = toRunes[i];
  }}
  return _variantMap = map;
}}

/// 把字符串里的繁体/日新字/异体字逐 rune 折叠成简体/通用规范形；未映射字符原样保留。
///
/// 这是纯比较用的归一化：不改变数据、不用于展示。对同一输入是确定且幂等的
/// （生成阶段已把链式映射收敛到不动点，单次折叠即到达最终形）。
/// 常见简体（研、慎、晃、概、瓶、翻、萌、褒、郎、沪）保持自身；部分标准简体字
/// 存在已知过量合并（见文件头），只多召回、不漏命中。
String foldCjkVariants(String input) {{
  if (input.isEmpty) return input;
  final map = _variantMapOrBuild;
  List<int>? output;
  var index = 0;
  for (final rune in input.runes) {{
    final mapped = map[rune];
    if (mapped == null) {{
      output?.add(rune);
    }} else {{
      output ??= <int>[];
      if (output.isEmpty) {{
        // 第一次命中映射时才补回前面未映射的 rune（避免纯 ASCII 也分配列表）。
        output.addAll(input.runes.take(index));
      }}
      output.add(mapped);
    }}
    index++;
  }}
  return output == null ? input : String.fromCharCodes(output);
}}

final RegExp _cjkWhitespacePattern = RegExp(
  r'[\\s\\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000\\uFEFF]+',
);

/// 删除全部空白字符（含半角/全角空格与换行），只用于比较：
/// 让 `長瀬 徹` 与 `長瀬徹` 之类的空格变体等价。
String compactCjkWhitespace(String input) {{
  if (input.isEmpty) return input;
  return input.replaceAll(_cjkWhitespacePattern, '');
}}

/// 比较用归一：折叠字型 + 去空白。只用于比较，不用于显示。
String foldCjkForMatch(String input) =>
    compactCjkWhitespace(foldCjkVariants(input));

/// `word` 是否作为子串出现在 `term` 中：**原样 contains** 或 **折叠+去空白 contains**。
///
/// 保留原样比较是为了不改变既有纯 ASCII/已简体输入的命中行为；折叠+去空白是
/// 超集（`长濑彻` ≡ `長瀬彻` ≡ `長瀬 徹`）。热路径请先自行预算折叠结果再复用，
/// 避免重复归一化。
bool cjkMatchContains(String term, String word) {{
  if (term.contains(word)) return true;
  return foldCjkForMatch(term).contains(foldCjkForMatch(word));
}}

/// 两个词是否等价：**原样相等** 或 **折叠+去空白后相等**（用于别名 key/value 比对）。
bool cjkMatchEquals(String a, String b) {{
  if (a == b) return true;
  return foldCjkForMatch(a) == foldCjkForMatch(b);
}}
"""


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    temp_dir = Path(tempfile.gettempdir()) / "opencc"
    repo_root = Path(__file__).resolve().parent.parent
    parser.add_argument(
        "--ts", type=Path, default=temp_dir / "TSCharacters.txt", help="TSCharacters.txt 路径"
    )
    parser.add_argument(
        "--jp",
        type=Path,
        default=temp_dir / "JPShinjitaiCharacters.txt",
        help="JPShinjitaiCharacters.txt 路径",
    )
    parser.add_argument(
        "--tags",
        type=Path,
        default=repo_root / "assets" / "tags.json",
        help="用于审计真实表影响条数的 assets/tags.json（缺失时标注未统计）",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=repo_root / "lib" / "foundation" / "cjk_variant_fold.dart",
        help="输出 Dart 文件",
    )
    args = parser.parse_args()

    _ensure_source(args.ts, SOURCE_TS_SHA256, SOURCE_TS_URL, SOURCE_TS_URL_CDN)
    _ensure_source(args.jp, SOURCE_JP_SHA256, SOURCE_JP_URL, SOURCE_JP_URL_CDN)

    ts = _parse(args.ts)
    jp = _parse(args.jp)
    folded, stats = build_fold_map(ts, jp)
    _verify(folded)

    rows = _load_cn_values(args.tags)
    content = render_dart(
        folded,
        stats,
        _sha256(args.ts),
        _sha256(args.jp),
        rows,
    )
    args.out.write_text(content, encoding="utf-8", newline="\n")
    print(
        f"[gen_cjk] 已写入 {args.out}\n"
        f"[gen_cjk] TS {stats['ts_rows']} 行 → 映射 {stats['ts_mapped']}；"
        f"JP {stats['jp_rows']} 行 → 映射 {stats['jp_mapped']}；"
        f"手工异体 {stats['extra_count']}；冲突 {len(stats['conflicts'])}；"
        f"链式收敛 {len(stats['chain_fixed'])}；最终 {stats['total']} 对"
    )


if __name__ == "__main__":
    main()
