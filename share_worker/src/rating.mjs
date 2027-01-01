import rules from './rules.json' with { type: 'json' };
import { check, digest, text, utf8, validateObject } from './common.mjs';

export const ruleVersion = rules.version;
const denyCn = new RegExp(rules.cn.map(escapePattern).join('|'), 'u');
const denyEn = new RegExp(
  `(?:^|[^a-z0-9])(?:${rules.en.map(escapePattern).join('|')})(?:$|[0-9]+users入り|[^a-z0-9])`,
  'u',
);
const foldMap = rules.fold || {};

function escapePattern(token) {
  return token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function normalize(s) {
  let out = '';
  for (const ch of s.normalize('NFKC')) {
    if (ch === '\u00a0' || ch === '\u3000') out += ' ';
    else if (ch === '\uff64') out += '、';
    else if (ch === '﹙') out += '(';
    else if (ch === '﹚') out += ')';
    else out += foldMap[ch] ?? ch;
  }
  return out.toLowerCase().trim();
}

// 只读取来源元数据，清单文案、备注和自定义标签不参与判定。
export function classify(item) {
  if (item.sourceKey === 'komiic') return true;
  if (!['pixiv', 'ehentai', 'picacg'].includes(item.sourceKey)) return false;
  const tags = [...item.sourceTags, ...item.sourceCategories]
    .flatMap((value) => normalize(value).split(/[/|、()（）]/u))
    .map((v) => v.trim())
    .filter(Boolean);
  if (!tags.length || tags.some((t) => denyCn.test(t) || denyEn.test(t))) return false;
  switch (item.sourceKey) {
    case 'ehentai':
      return item.sourceCategories.some((t) => normalize(t) === 'non-h');
    case 'pixiv':
      return item.xRestrict === 0 && item.isMasked === false && item.sourceTags.length > 0;
    case 'picacg':
      return tags.some((t) => rules.pica.includes(t));
  }
}

function strings(values, maxCount, maxLength, unique = true) {
  values ??= [];
  check(Array.isArray(values) && values.length <= maxCount);
  const result = values.map((v) => text(v, maxLength, true));
  if (unique) check(new Set(result.map(normalize)).size === result.length);
  return result;
}

function entry(input, publishUserTags, seen) {
  validateObject(input);
  const sourceKey = text(input.sourceKey, 120, true);
  const sourceComicId = text(input.sourceComicId, 512, true);
  const identity = JSON.stringify([sourceKey, sourceComicId]);
  check(!seen.has(identity), 400, 'duplicate', '同一来源的作品重复');
  seen.add(identity);
  for (const value of [sourceKey, sourceComicId]) {
    check(
      !/^(?:local(?:_work|_download|_album)?(?::|$)|file:|declarative:|js:|content:|archive:|data:|[a-z]:[\\/]|[\\/])|(?:^|[\\/])\.\.(?:[\\/]|$)/i.test(
        value,
      ),
      400,
      'local_entry',
      '本地作品不能公开',
    );
  }
  check(!('localPath' in input || 'coverPath' in input || 'coverUrl' in input));
  check(input.xRestrict == null || Number.isSafeInteger(input.xRestrict));
  check(input.isMasked == null || typeof input.isMasked === 'boolean');
  const item = {
    sourceKey,
    sourceComicId,
    title: text(input.title, 512, true),
    author: text(input.author, 256),
    sourceName: text(input.sourceName, 100),
    sourceTags: strings(input.sourceTags, 512, 256, false),
    sourceCategories: strings(input.sourceCategories, 128, 256, false),
    xRestrict: input.xRestrict ?? null,
    isMasked: input.isMasked ?? null,
    userTags: publishUserTags ? strings(input.userTags, 3, 24) : [],
    userNote: publishUserTags ? text(input.userNote, 500, false, true) : '',
  };
  return { ...item, allAgeEligible: classify(item), ratingRuleVersion: ruleVersion };
}

export async function classifyList(input) {
  validateObject(input);
  const { publisherMode = 'all_age', permission = 'private', publishUserTags = false } = input;
  check(['all_age', 'r18'].includes(publisherMode));
  check(['private', 'semiPublic', 'public'].includes(permission));
  check(typeof publishUserTags === 'boolean');
  const themeTags = strings(input.themeTags, 5, 64);
  const descriptionTags = strings(input.descriptionTags, 12 - themeTags.length, 64);
  check(
    new Set([...themeTags, ...descriptionTags].map(normalize)).size ===
      themeTags.length + descriptionTags.length,
  );
  const comiket = input.comiket ?? null;
  check(comiket === null || (Number.isInteger(comiket) && comiket >= 1 && comiket <= 300));
  const meta = {
    title: text(input.title, 40, true),
    description: text(input.description, 120, false, true),
    publisherMode,
    permission,
    publishUserTags,
    themeTags,
    descriptionTags,
    comiket,
  };
  check(
    Array.isArray(input.items) && input.items.length >= 1 && input.items.length <= 100,
    400,
    'item_count',
    '清单需要 1 至 100 部作品',
  );
  const identities = new Set();
  const items = input.items.map((item) => entry(item, publishUserTags, identities));
  const body = JSON.stringify({ schemaVersion: 1, items });
  check(utf8.encode(body).byteLength <= 950_000, 413, 'too_large', '单份清单正文过大');
  const safe = items.filter((item) => item.allAgeEligible);
  const listType = publisherMode === 'r18' || !safe.length ? 3 : safe.length === items.length ? 1 : 2;
  function ref(item) {
    return item ? { sourceKey: item.sourceKey, sourceComicId: item.sourceComicId } : null;
  }
  return {
    meta,
    body,
    hash: await digest(JSON.stringify(meta) + body),
    summary: {
      ...meta,
      listType,
      allAgeCount: safe.length,
      totalCount: items.length,
      ratingRuleVersion: ruleVersion,
      coverRef: ref(items[0]),
      safeCover: ref(safe[0]),
    },
    // 画师分区只读经过当前档位过滤的信号。
    hasArtist: items.some((i) => i.author),
    safeArtist: safe.some((i) => i.author),
  };
}
