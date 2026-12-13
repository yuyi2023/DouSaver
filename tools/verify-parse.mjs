#!/usr/bin/env node
/**
 * 抖音解析链路验证脚本（仅 Mac 本地验证，不参与 HAP 打包）。
 *
 * 用原生 fetch 复刻 entry/src/main/ets/service/LinkParser.ets 中完全相同的正则与
 * JSON 取值逻辑，用来确认「链接提取 → ttwid → 分享页 SSR → 作品字段」这条链路可用。
 *
 * 用法：
 *   /Applications/DevEco-Studio.app/Contents/tools/node/bin/node tools/verify-parse.mjs "<分享文本或链接>"
 */

// ============================================================
// 一、与 ArkTS 完全一致的正则
// ============================================================
const RE_SHORT = /https?:\/\/v\.douyin\.com\/[A-Za-z0-9_-]+\/?/;
const RE_VIDEO = /https?:\/\/(?:www\.)?douyin\.com\/video\/(\d{19})/;
const RE_NOTE = /https?:\/\/(?:www\.)?douyin\.com\/note\/(\d{19})/;
const RE_IES_VIDEO = /https?:\/\/(?:www\.)?iesdouyin\.com\/share\/video\/(\d{19})/;
const RE_IES_NOTE = /https?:\/\/(?:www\.)?iesdouyin\.com\/share\/note\/(\d{19})/;
const RE_MP4 = /https?:\/\/[^\s"'<>]+\.mp4[^\s"'<>]*/i;
const RE_ROUTER_DATA = /_ROUTER_DATA\s*=\s*(\{[\s\S]*?\})\s*;?\s*<\/script>/;
const RE_ID_FROM_PATH = /(?:share\/video|share\/note|\/video|\/note)\/(\d{19})/;
const RE_AWEME_ID_JSON = /"aweme_id"\s*:\s*"(\d{19})"/;
const RE_ISO_DURATION = /^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?$/;

const UA_IPHONE =
  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) ' +
  'Version/17.0 Mobile/15E148 Safari/604.1';
const UA_GOOGLEBOT = 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';
const REFERER = 'https://www.douyin.com/';
const TTWID_URL = 'https://ttwid.bytedance.com/ttwid/union/register/';
const TTWID_BODY = JSON.stringify({
  region: 'cn', aid: 1768, needFid: false, service: 'www.ixigua.com',
  migrate_info: { ticket: '', source: 'node' }, cbUrlProtocol: 'https', union: true,
});

// ============================================================
// 二、与 ArkTS 完全一致的 JSON 安全取值
// ============================================================
function field(obj, key) {
  if (obj === undefined || obj === null) return undefined;
  return obj[key];
}
function asString(v) {
  if (v === undefined || v === null) return '';
  if (typeof v === 'string') return v;
  if (typeof v === 'number' || typeof v === 'boolean') return String(v);
  return '';
}
function asNumber(v, def) {
  if (typeof v === 'number') return Number.isNaN(v) ? def : v;
  if (typeof v === 'string') {
    const n = Number(v);
    return Number.isNaN(n) ? def : n;
  }
  return def;
}
function asArray(v) {
  if (v === undefined || v === null) return [];
  return Array.isArray(v) ? v : [];
}
function decodeHtmlEntities(s) {
  return String(s || '')
    .replace(/&amp;/g, '&').replace(/&quot;/g, '"').replace(/&#39;/g, "'")
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>');
}
function firstUrl(holder) {
  const list = asArray(field(holder, 'url_list'));
  return list.length === 0 ? '' : decodeHtmlEntities(asString(list[0]));
}

// ============================================================
// 三、链接提取
// ============================================================
function collect(list, m, kind, mediaKind) {
  if (!m) return;
  list.push({ index: typeof m.index === 'number' ? m.index : 0, url: m[0], kind, awemeId: m[1] || '', mediaKind });
}
function extractTarget(text) {
  if (typeof text !== 'string' || text.length === 0) return null;
  const hits = [];
  collect(hits, text.match(RE_SHORT), 'short', 'video');
  collect(hits, text.match(RE_VIDEO), 'item', 'video');
  collect(hits, text.match(RE_NOTE), 'item', 'images');
  collect(hits, text.match(RE_IES_VIDEO), 'item', 'video');
  collect(hits, text.match(RE_IES_NOTE), 'item', 'images');
  collect(hits, text.match(RE_MP4), 'direct', 'video');
  if (hits.length === 0) return null;
  let best = hits[0];
  for (let i = 1; i < hits.length; i++) if (hits[i].index < best.index) best = hits[i];
  return { url: best.url, kind: best.kind, awemeId: best.awemeId, mediaKind: best.mediaKind };
}

// ============================================================
// 四、页面解析
// ============================================================
function findRouterItem(html) {
  const m = html.match(RE_ROUTER_DATA);
  if (!m) return undefined;
  let root;
  try { root = JSON.parse(m[1]); } catch (e) { return undefined; }
  const loaderData = field(root, 'loaderData');
  if (!loaderData) return undefined;
  const keys = Object.keys(loaderData);
  for (const key of keys) {
    const page = field(loaderData, key);
    if (!page) continue;
    const info = field(page, 'videoInfoRes');
    if (!info) continue;
    const items = asArray(field(info, 'item_list'));
    if (items.length === 0) continue;
    return items[0];
  }
  return undefined;
}

function parseShareHtml(html, expectedId, sourceUrl) {
  const item = findRouterItem(html);
  if (!item) return null;
  const video = field(item, 'video');
  const author = field(item, 'author');
  const storedId = asString(field(item, 'aweme_id'));
  const awemeId = storedId !== '' ? storedId : expectedId;

  const imageUrls = [];
  for (const im of asArray(field(item, 'images'))) {
    const u = firstUrl(im);
    if (u !== '') imageUrls.push(u);
  }
  const awemeType = asNumber(field(item, 'aweme_type'), 0);
  const kind = (awemeType === 2 || imageUrls.length > 0) ? 'images' : 'video';

  let videoUrl = '';
  if (kind === 'video') {
    const rawPlay = firstUrl(field(video, 'play_addr'));
    videoUrl = rawPlay.replace(/\/playwm\//g, '/play/');
    if (videoUrl === '') return null;
  } else if (imageUrls.length === 0) {
    return null;
  }

  let coverUrl = firstUrl(field(video, 'cover'));
  if (coverUrl === '') coverUrl = firstUrl(field(video, 'origin_cover'));
  if (coverUrl === '' && imageUrls.length > 0) coverUrl = imageUrls[0];

  const title = asString(field(item, 'desc'));
  return {
    kind, awemeId,
    title: title !== '' ? title : `抖音作品 ${awemeId}`,
    author: asString(field(author, 'nickname')),
    coverUrl,
    durationMs: asNumber(field(video, 'duration'), 0),
    videoUrl,
    imageUrls,
    hasWatermark: videoUrl.includes('/playwm/'),
    awemeType,
    sourceUrl,
  };
}

function isoDurationToMs(iso) {
  const m = String(iso || '').match(RE_ISO_DURATION);
  if (!m) return 0;
  const h = m[1] ? Number(m[1]) : 0;
  const mi = m[2] ? Number(m[2]) : 0;
  const s = m[3] ? Number(m[3]) : 0;
  return Math.round((h * 3600 + mi * 60 + s) * 1000);
}

function ldStringArray(v) {
  const out = [];
  const arr = asArray(v);
  if (arr.length > 0) {
    for (const x of arr) {
      const s = decodeHtmlEntities(asString(x));
      if (s !== '') out.push(s);
    }
    return out;
  }
  const single = decodeHtmlEntities(asString(v));
  if (single !== '') out.push(single);
  return out;
}

function parseLdJson(html) {
  const marker = 'application/ld+json';
  let cursor = 0;
  while (cursor < html.length) {
    const start = html.indexOf(marker, cursor);
    if (start < 0) return null;
    const gt = html.indexOf('>', start);
    if (gt < 0) return null;
    const end = html.indexOf('</script>', gt);
    if (end < 0) return null;
    cursor = end + 9;
    let obj;
    try { obj = JSON.parse(html.substring(gt + 1, end)); } catch (e) { continue; }
    const type = asString(field(obj, '@type')).toLowerCase();
    if (type === 'videoobject') {
      const thumbs = ldStringArray(field(obj, 'thumbnailUrl'));
      return {
        kind: 'video',
        title: asString(field(obj, 'name')),
        author: asString(field(field(obj, 'creator'), 'name')),
        coverUrl: thumbs[0] || '',
        durationMs: isoDurationToMs(asString(field(obj, 'duration'))),
        imageUrls: [],
      };
    }
    if (type === 'article') {
      const images = ldStringArray(field(obj, 'image'));
      return {
        kind: 'images',
        title: asString(field(obj, 'headline')),
        author: asString(field(field(obj, 'author'), 'name')),
        coverUrl: images[0] || '',
        durationMs: 0,
        imageUrls: images,
      };
    }
  }
  return null;
}

// ============================================================
// 五、网络
// ============================================================
function shareHeaders(ttwid) {
  const headers = {
    'User-Agent': UA_IPHONE,
    'Accept-Language': 'zh-CN',
    Referer: REFERER,
    Accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
  };
  if (ttwid) headers.Cookie = `ttwid=${ttwid}`;
  return headers;
}

async function getTtwid() {
  const res = await fetch(TTWID_URL, {
    method: 'POST',
    headers: { 'User-Agent': UA_IPHONE, 'Content-Type': 'application/json' },
    body: TTWID_BODY,
  });
  const raw = res.headers.getSetCookie ? res.headers.getSetCookie().join(';') : (res.headers.get('set-cookie') || '');
  const m = raw.match(/ttwid=([^;,\s]+)/);
  return { ttwid: m ? m[1] : '', status: res.status };
}

async function getText(url, headers) {
  const res = await fetch(url, { headers, redirect: 'follow' });
  const body = await res.text();
  return { status: res.status, body };
}

function pickAwemeId(text) {
  if (!text) return '';
  const m = text.match(RE_ID_FROM_PATH) || text.match(RE_AWEME_ID_JSON);
  return m ? m[1] : '';
}

// ============================================================
// 六、主流程
// ============================================================
async function main() {
  const input = process.argv.slice(2).join(' ') || 'https://www.douyin.com/video/7125603608598564103';
  console.log('=== 输入 ===');
  console.log(input);
  console.log();

  console.log('=== 1. 链接提取 ===');
  const target = extractTarget(input);
  if (!target) {
    console.log('[FAIL] 未识别到抖音链接');
    process.exitCode = 1;
    return;
  }
  console.log('[OK]', JSON.stringify(target));
  console.log();

  if (target.kind === 'direct') {
    console.log('[OK] .mp4 直链，跳过解析：', target.url);
    return;
  }

  console.log('=== 2. 取 ttwid ===');
  const t = await getTtwid();
  console.log(t.ttwid ? `[OK] HTTP:${t.status} ttwid 长度=${t.ttwid.length}` : `[FAIL] HTTP:${t.status} 未拿到 ttwid`);
  if (!t.ttwid) {
    process.exitCode = 1;
    return;
  }
  console.log();

  let awemeId = target.awemeId;
  let hint = target.mediaKind;

  if (target.kind === 'short') {
    console.log('=== 2b. 短链展开（跟随 302）===');
    const r = await getText(target.url, shareHeaders(t.ttwid));
    const media = r.status === 200 ? parseShareHtml(r.body, '', target.url) : null;
    console.log(`[${r.status === 200 ? 'OK' : 'FAIL'}] HTTP:${r.status} size=${r.body.length}`);
    if (media) {
      report(media, 'short-expanded-ssr');
      return;
    }
    awemeId = pickAwemeId(r.body);
    hint = 'video';
    if (!awemeId) {
      console.log('[FAIL] 短链未解析出 19 位 item_id');
      process.exitCode = 1;
      return;
    }
    console.log(`[OK] item_id=${awemeId}`);
    console.log();
  }

  console.log(`=== 3. 分享页 SSR（iPhone UA + ttwid）item_id=${awemeId} ===`);
  const segments = hint === 'images' ? ['note', 'video'] : ['video', 'note'];
  let lastStatus = 0;
  for (const seg of segments) {
    const url = `https://www.iesdouyin.com/share/${seg}/${awemeId}/?region=CN&mid=0&u_code=0`;
    const r = await getText(url, shareHeaders(t.ttwid));
    lastStatus = r.status;
    const media = r.status === 200 ? parseShareHtml(r.body, awemeId, target.url) : null;
    console.log(`[${media ? 'OK' : 'FAIL'}] /share/${seg}/ HTTP:${r.status} size=${r.body.length}`);
    if (media) {
      report(media, `share/${seg}`);
      return;
    }
  }
  console.log();

  console.log('=== 4. 降级：Googlebot SEO 页 ld+json ===');
  for (const seg of segments) {
    const url = `https://www.douyin.com/${seg}/${awemeId}`;
    const r = await getText(url, { 'User-Agent': UA_GOOGLEBOT, 'Accept-Language': 'zh-CN' });
    lastStatus = r.status;
    const ld = r.status === 200 ? parseLdJson(r.body) : null;
    console.log(`[${ld ? 'OK' : 'FAIL'}] /${seg}/ HTTP:${r.status} size=${r.body.length}`);
    if (!ld) continue;
    if (ld.kind === 'video') {
      console.log('[FAIL] 仅有 VideoObject 元信息，无 mp4 → NO_VIDEO_URL：暂时拿不到视频下载地址，请稍后重试');
      process.exitCode = 1;
      return;
    }
    report(ld, `ld+json article (${seg})`);
    return;
  }

  console.log(`[FAIL] 全部降级失败（最后 HTTP:${lastStatus}）→ ${lastStatus === 404 ? 'NOT_FOUND' : 'PARSE_FAILED'}`);
  process.exitCode = 1;
}

function report(media, via) {
  console.log();
  console.log('=== 解析结果 ===');
  console.log(`  来源路径   : ${via}`);
  console.log(`  类型       : ${media.kind}${media.awemeType !== undefined ? `（aweme_type=${media.awemeType}）` : ''}`);
  console.log(`  标题       : ${media.title}`);
  console.log(`  作者       : ${media.author}`);
  console.log(`  时长       : ${media.durationMs} ms`);
  console.log(`  封面       : ${String(media.coverUrl).slice(0, 90)}...`);
  if (media.kind === 'video') {
    console.log(`  视频直链   : ${String(media.videoUrl).slice(0, 110)}...`);
    console.log(`  带水印标记 : ${media.hasWatermark}`);
  } else {
    console.log(`  图片数量   : ${media.imageUrls.length}`);
    media.imageUrls.slice(0, 2).forEach((u, i) => console.log(`    [${i}] ${u.slice(0, 100)}...`));
  }
}

main().catch((e) => {
  console.log('[FATAL]', e && e.message ? e.message : String(e));
  process.exitCode = 1;
});
