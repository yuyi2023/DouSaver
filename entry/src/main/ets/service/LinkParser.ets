import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { MediaKind, ParsedMedia } from '../model/TaskModels';

// ============================================================
// 一、链接提取正则（与 tools/verify-parse.mjs 保持完全一致）
// ============================================================
const RE_SHORT: RegExp = /https?:\/\/v\.douyin\.com\/[A-Za-z0-9_-]+\/?/;
const RE_VIDEO: RegExp = /https?:\/\/(?:www\.)?douyin\.com\/video\/(\d{19})/;
const RE_NOTE: RegExp = /https?:\/\/(?:www\.)?douyin\.com\/note\/(\d{19})/;
const RE_IES_VIDEO: RegExp = /https?:\/\/(?:www\.)?iesdouyin\.com\/share\/video\/(\d{19})/;
const RE_IES_NOTE: RegExp = /https?:\/\/(?:www\.)?iesdouyin\.com\/share\/note\/(\d{19})/;
const RE_MP4: RegExp = /https?:\/\/[^\s"'<>]+\.mp4[^\s"'<>]*/i;
// 分享页 _ROUTER_DATA 内嵌 JSON
const RE_ROUTER_DATA: RegExp = /_ROUTER_DATA\s*=\s*(\{[\s\S]*?\})\s*;?\s*<\/script>/;
// 从 302 Location / HTML 里取 19 位 item_id
const RE_ID_FROM_PATH: RegExp = /(?:share\/video|share\/note|\/video|\/note)\/(\d{19})/;
// 分享页内嵌数据里的 aweme_id
const RE_AWEME_ID_JSON: RegExp = /"aweme_id"\s*:\s*"(\d{19})"/;
// ISO8601 时长：PT0H0M14S
const RE_ISO_DURATION: RegExp = /^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?$/;
/** 单段文本最多解析的作品数，防止异常长文本触发大量请求 */
const MAX_TARGETS: number = 20;

// ============================================================
// 二、请求常量（UA 是硬门槛，不可随意替换）
// ============================================================
const UA_IPHONE: string =
  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) ' +
    'Version/17.0 Mobile/15E148 Safari/604.1';
const UA_GOOGLEBOT: string = 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)';
const REFERER: string = 'https://www.douyin.com/';
const TIMEOUT_MS: number = 10000;
const TTWID_TTL_MS: number = 10 * 60 * 1000;
const TTWID_URL: string = 'https://ttwid.bytedance.com/ttwid/union/register/';
const TTWID_BODY: string =
  '{"region":"cn","aid":1768,"needFid":false,"service":"www.ixigua.com",' +
    '"migrate_info":{"ticket":"","source":"node"},"cbUrlProtocol":"https","union":true}';

const ERR_NO_NETWORK: string = 'NO_NETWORK';
const ERR_TIMEOUT: string = 'TIMEOUT';
const ERR_LINK_INVALID: string = 'LINK_INVALID';
const ERR_SHORT_LINK_INVALID: string = 'SHORT_LINK_INVALID';
const ERR_NOT_FOUND: string = 'NOT_FOUND';
const ERR_NO_VIDEO_URL: string = 'NO_VIDEO_URL';
const ERR_PARSE_FAILED: string = 'PARSE_FAILED';

// ============================================================
// 三、对外类型
// ============================================================
export interface ExtractResult {
  url: string;
  kind: 'short' | 'item' | 'direct';
  awemeId: string;
  mediaKind: MediaKind;
}

export class ParserError extends Error {
  code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
    this.name = 'ParserError';
  }
}

interface LinkHit {
  index: number;
  url: string;
  kind: 'short' | 'item' | 'direct';
  awemeId: string;
  mediaKind: MediaKind;
}

interface HttpResult {
  status: number;
  body: string;
  cookies: string;
  /** 设备侧 http 可能不自动跟随 302，这里兜底记录跳转地址 */
  location: string;
}

interface ExpandResult {
  awemeId: string;
  media: ParsedMedia | null;
}

interface ParseTrace {
  lastStatus: number;
  notFound: boolean;
}

interface LdResult {
  kind: MediaKind;
  title: string;
  author: string;
  coverUrl: string;
  durationMs: number;
  imageUrls: string[];
}

// ============================================================
// 四、JSON 安全取值（ArkTS 禁止 any，统一 Record<string, Object> + as）
// ============================================================
function field(obj: Object | null | undefined, key: string): Object | undefined {
  // JSON 里的 null 与 undefined 都要挡掉，否则 ArkTS 会在属性访问时抛 TypeError
  if (obj === undefined || obj === null) {
    return undefined;
  }
  const rec: Record<string, Object> = obj as Record<string, Object>;
  return rec[key];
}

function asString(v: Object | null | undefined): string {
  if (v === undefined || v === null) {
    return '';
  }
  if (typeof v === 'string') {
    return v as string;
  }
  if (typeof v === 'number' || typeof v === 'boolean') {
    return String(v);
  }
  return '';
}

function asNumber(v: Object | undefined, def: number): number {
  if (typeof v === 'number') {
    const n: number = v as number;
    return Number.isNaN(n) ? def : n;
  }
  if (typeof v === 'string') {
    const n: number = Number(v as string);
    return Number.isNaN(n) ? def : n;
  }
  return def;
}

function asArray(v: Object | null | undefined): Object[] {
  if (v === undefined || v === null) {
    return [];
  }
  if (Array.isArray(v)) {
    return v as Object[];
  }
  return [];
}

/** 只有 { url_list: [...] } 结构的对象才有首地址 */
function firstUrl(holder: Object | null | undefined): string {
  const list: Object[] = asArray(field(holder, 'url_list'));
  if (list.length === 0) {
    return '';
  }
  return decodeHtmlEntities(asString(list[0]));
}

function decodeHtmlEntities(s: string): string {
  let out: string = s;
  out = out.replace(/&amp;/g, '&');
  out = out.replace(/&quot;/g, '"');
  out = out.replace(/&#39;/g, '\'');
  out = out.replace(/&lt;/g, '<');
  out = out.replace(/&gt;/g, '>');
  return out;
}

// ============================================================
// 五、链接提取
// ============================================================
/** 用全局副本逐个扫描，收集同一类链接的全部出现位置；不影响原非全局正则的状态 */
function collect(list: LinkHit[], text: string, pattern: RegExp, kind: 'short' | 'item' | 'direct',
  mediaKind: MediaKind): void {
  const re: RegExp = new RegExp(pattern.source, pattern.ignoreCase ? 'gi' : 'g');
  let m: RegExpExecArray | null = re.exec(text);
  while (m !== null) {
    let index: number = 0;
    if (typeof m.index === 'number') {
      index = m.index;
    }
    const hit: LinkHit = {
      index: index,
      url: m[0],
      kind: kind,
      awemeId: m.length > 1 ? m[1] : '',
      mediaKind: mediaKind
    };
    list.push(hit);
    if (re.lastIndex <= index) {
      re.lastIndex = index + 1;
    }
    m = re.exec(text);
  }
}

/** 收集文本里所有可解析目标，按出现位置升序 */
function collectTargets(text: string): LinkHit[] {
  const hits: LinkHit[] = [];
  if (typeof text !== 'string' || text.length === 0) {
    return hits;
  }
  collect(hits, text, RE_SHORT, 'short', MediaKind.VIDEO);
  collect(hits, text, RE_VIDEO, 'item', MediaKind.VIDEO);
  collect(hits, text, RE_NOTE, 'item', MediaKind.IMAGES);
  collect(hits, text, RE_IES_VIDEO, 'item', MediaKind.VIDEO);
  collect(hits, text, RE_IES_NOTE, 'item', MediaKind.IMAGES);
  collect(hits, text, RE_MP4, 'direct', MediaKind.VIDEO);
  hits.sort((a: LinkHit, b: LinkHit): number => a.index - b.index);
  return hits;
}

function toExtractResult(hit: LinkHit): ExtractResult {
  const result: ExtractResult = {
    url: hit.url,
    kind: hit.kind,
    awemeId: hit.awemeId,
    mediaKind: hit.mediaKind
  };
  return result;
}

/** 从任意文本里找最靠前的抖音作品链接；.mp4 直链跳过解析 */
export function extractTarget(text: string): ExtractResult | null {
  const hits: LinkHit[] = collectTargets(text);
  if (hits.length === 0) {
    return null;
  }
  return toExtractResult(hits[0]);
}

/**
 * 从任意文本里提取全部作品目标，按出现顺序去重（同 awemeId 只保留一个，直链按 url 去重），
 * 最多返回 MAX_TARGETS 个。分享文本里同时含多个链接时使用。
 */
export function extractTargets(text: string): ExtractResult[] {
  const hits: LinkHit[] = collectTargets(text);
  const out: ExtractResult[] = [];
  const seen: string[] = [];
  for (let i = 0; i < hits.length; i++) {
    const hit: LinkHit = hits[i];
    const key: string = hit.awemeId !== '' ? hit.awemeId : hit.url;
    if (seen.indexOf(key) >= 0) {
      continue;
    }
    seen.push(key);
    out.push(toExtractResult(hit));
    if (out.length >= MAX_TARGETS) {
      break;
    }
  }
  return out;
}

// ============================================================
// 六、页面解析：分享页 _ROUTER_DATA
// ============================================================
/** 遍历 loaderData 的所有键，找到含 videoInfoRes 的那一项的 item_list[0] */
function findRouterItem(html: string): Object | undefined {
  const m: RegExpMatchArray | null = html.match(RE_ROUTER_DATA);
  if (m === null) {
    return undefined;
  }
  let root: Object | undefined = undefined;
  try {
    root = JSON.parse(m[1]) as Object;
  } catch (e) {
    return undefined;
  }
  const loaderData: Object | undefined = field(root, 'loaderData');
  if (loaderData === undefined) {
    return undefined;
  }
  const rec: Record<string, Object> = loaderData as Record<string, Object>;
  const keys: string[] = Object.keys(rec);
  for (let i = 0; i < keys.length; i++) {
    const page: Object | undefined = field(loaderData, keys[i]);
    if (page === undefined) {
      continue;
    }
    const info: Object | undefined = field(page, 'videoInfoRes');
    if (info === undefined) {
      continue;
    }
    const items: Object[] = asArray(field(info, 'item_list'));
    if (items.length === 0) {
      continue;
    }
    return items[0];
  }
  return undefined;
}

function parseShareHtml(html: string, expectedId: string, sourceUrl: string): ParsedMedia | null {
  const item: Object | undefined = findRouterItem(html);
  if (item === undefined) {
    return null;
  }
  const video: Object | undefined = field(item, 'video');
  const author: Object | undefined = field(item, 'author');

  const storedId: string = asString(field(item, 'aweme_id'));
  const awemeId: string = storedId !== '' ? storedId : expectedId;

  let imageUrls: string[] = [];
  const images: Object[] = asArray(field(item, 'images'));
  for (let i = 0; i < images.length; i++) {
    const url: string = firstUrl(images[i]);
    if (url !== '') {
      imageUrls.push(url);
    }
  }

  const awemeType: number = asNumber(field(item, 'aweme_type'), 0);
  const kind: MediaKind = (awemeType === 2 || imageUrls.length > 0) ? MediaKind.IMAGES : MediaKind.VIDEO;

  let videoUrl: string = '';
  if (kind === MediaKind.VIDEO) {
    const rawPlay: string = firstUrl(field(video, 'play_addr'));
    // playwm 为带水印地址，替换成 play 即无水印源；保留原地址作为下载期回退依据
    videoUrl = rawPlay.replace(/\/playwm\//g, '/play/');
    if (videoUrl === '') {
      // 拿不到播放地址，交给降级链处理（例如换成 ld+json 元信息后报 NO_VIDEO_URL）
      return null;
    }
  } else if (imageUrls.length === 0) {
    return null;
  }

  let coverUrl: string = firstUrl(field(video, 'cover'));
  if (coverUrl === '') {
    coverUrl = firstUrl(field(video, 'origin_cover'));
  }
  if (coverUrl === '') {
    coverUrl = imageUrls.length > 0 ? imageUrls[0] : '';
  }

  const title: string = asString(field(item, 'desc'));
  const parsed: ParsedMedia = {
    kind: kind,
    awemeId: awemeId,
    title: title !== '' ? title : `抖音作品 ${awemeId}`,
    author: asString(field(author, 'nickname')),
    coverUrl: coverUrl,
    durationMs: asNumber(field(video, 'duration'), 0),
    videoUrl: videoUrl,
    imageUrls: imageUrls,
    hasWatermark: videoUrl.indexOf('/playwm/') >= 0,
    sourceUrl: sourceUrl,
    parsedAt: Date.now()
  };
  return parsed;
}

// ============================================================
// 七、降级：SEO 页 ld+json
// ============================================================
function isoDurationToMs(iso: string): number {
  const m: RegExpMatchArray | null = iso.match(RE_ISO_DURATION);
  if (m === null) {
    return 0;
  }
  const h: number = m[1] === undefined ? 0 : Number(m[1]);
  const mi: number = m[2] === undefined ? 0 : Number(m[2]);
  const s: number = m[3] === undefined ? 0 : Number(m[3]);
  return Math.round((h * 3600 + mi * 60 + s) * 1000);
}

function ldStringArray(v: Object | undefined): string[] {
  const out: string[] = [];
  const arr: Object[] = asArray(v);
  if (arr.length > 0) {
    for (let i = 0; i < arr.length; i++) {
      const s: string = decodeHtmlEntities(asString(arr[i]));
      if (s !== '') {
        out.push(s);
      }
    }
    return out;
  }
  const single: string = decodeHtmlEntities(asString(v));
  if (single !== '') {
    out.push(single);
  }
  return out;
}

/** 逐个扫描 <script type="application/ld+json">，避免全局正则 lastIndex 状态污染 */
function parseLdJson(html: string): LdResult | null {
  const marker: string = 'application/ld+json';
  let cursor: number = 0;
  while (cursor < html.length) {
    const start: number = html.indexOf(marker, cursor);
    if (start < 0) {
      return null;
    }
    const gt: number = html.indexOf('>', start);
    if (gt < 0) {
      return null;
    }
    const end: number = html.indexOf('</script>', gt);
    if (end < 0) {
      return null;
    }
    cursor = end + 9;
    const json: string = html.substring(gt + 1, end);
    let obj: Object | undefined = undefined;
    try {
      obj = JSON.parse(json) as Object;
    } catch (e) {
      continue;
    }
    const type: string = asString(field(obj, '@type')).toLowerCase();
    if (type === 'videoobject') {
      const creator: Object | undefined = field(obj, 'creator');
      const thumbs: string[] = ldStringArray(field(obj, 'thumbnailUrl'));
      const ld: LdResult = {
        kind: MediaKind.VIDEO,
        title: asString(field(obj, 'name')),
        author: asString(field(creator, 'name')),
        coverUrl: thumbs.length > 0 ? thumbs[0] : '',
        durationMs: isoDurationToMs(asString(field(obj, 'duration'))),
        imageUrls: []
      };
      return ld;
    }
    if (type === 'article') {
      const ldAuthor: Object | undefined = field(obj, 'author');
      const images: string[] = ldStringArray(field(obj, 'image'));
      const ld: LdResult = {
        kind: MediaKind.IMAGES,
        title: asString(field(obj, 'headline')),
        author: asString(field(ldAuthor, 'name')),
        coverUrl: images.length > 0 ? images[0] : '',
        durationMs: 0,
        imageUrls: images
      };
      return ld;
    }
  }
  return null;
}

// ============================================================
// 八、LinkParser
// ============================================================
export class LinkParser {
  private static ttwidValue: string = '';
  private static ttwidTime: number = 0;

  /**
   * 解析入口：分享文本 / 链接 → ParsedMedia。
   * 失败一律抛 ParserError（带中文文案），不向调用方冒泡底层异常。
   */
  static async parse(text: string): Promise<ParsedMedia> {
    const targets: ExtractResult[] = extractTargets(text);
    if (targets.length === 0) {
      throw new ParserError(ERR_LINK_INVALID, '没有找到抖音作品链接，请粘贴完整的分享文本或链接');
    }
    return LinkParser.parseTarget(targets[0]);
  }

  /** 解析单个已提取的目标（parse 与批量解析共用） */
  static async parseTarget(target: ExtractResult): Promise<ParsedMedia> {
    if (target.kind === 'direct') {
      return LinkParser.buildDirectMedia(target.url);
    }

    let awemeId: string = target.awemeId;
    let hint: MediaKind = target.mediaKind;

    if (target.kind === 'short') {
      const expanded: ExpandResult = await LinkParser.expandShortLink(target.url);
      // 短链最终页里若已带作品数据，直接复用，避免二次请求
      if (expanded.media !== null) {
        return expanded.media;
      }
      awemeId = expanded.awemeId;
      if (awemeId === '') {
        throw new ParserError(ERR_SHORT_LINK_INVALID, '短链已失效或无法解析，请重新复制分享链接');
      }
    }

    const trace: ParseTrace = { lastStatus: 0, notFound: false };

    const ssr: ParsedMedia | null = await LinkParser.tryShareSsr(awemeId, hint, target.url, trace);
    if (ssr !== null) {
      return ssr;
    }
    const fallback: ParsedMedia | null = await LinkParser.tryLdJson(awemeId, hint, target.url, trace);
    if (fallback !== null) {
      return fallback;
    }
    if (trace.notFound) {
      throw new ParserError(ERR_NOT_FOUND, '作品不存在或已被删除');
    }
    throw new ParserError(ERR_PARSE_FAILED, '抖音页面结构可能已变化，解析失败，请稍后重试');
  }

  /** 直链 mp4：不经抖音解析，直接构造可下载任务 */
  private static buildDirectMedia(url: string): ParsedMedia {
    const noQuery: string = url.split('?')[0];
    const parts: string[] = noQuery.split('/');
    const name: string = parts.length > 0 ? parts[parts.length - 1] : '';
    const media: ParsedMedia = {
      kind: MediaKind.VIDEO,
      awemeId: '',
      title: name !== '' ? name : '直链视频',
      author: '',
      coverUrl: '',
      durationMs: 0,
      videoUrl: url,
      imageUrls: [],
      hasWatermark: false,
      sourceUrl: url,
      parsedAt: Date.now()
    };
    return media;
  }

  // ---------------- ttwid ----------------
  private static async getTtwid(forceRefresh: boolean): Promise<string> {
    const now: number = Date.now();
    if (!forceRefresh && LinkParser.ttwidValue !== '' && now - LinkParser.ttwidTime < TTWID_TTL_MS) {
      return LinkParser.ttwidValue;
    }
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    const resp: HttpResult = await LinkParser.request(TTWID_URL, headers, TTWID_BODY);
    if (resp.status !== 200) {
      LinkParser.ttwidValue = '';
      LinkParser.ttwidTime = 0;
      return '';
    }
    const ttwidValue: string = LinkParser.extractCookieValue(resp.cookies, 'ttwid');
    if (ttwidValue === '') {
      LinkParser.ttwidValue = '';
      LinkParser.ttwidTime = 0;
      return '';
    }
    LinkParser.ttwidValue = ttwidValue;
    LinkParser.ttwidTime = now;
    return ttwidValue;
  }

  private static async requireTtwid(forceRefresh: boolean): Promise<string> {
    const ttwid: string = await LinkParser.getTtwid(forceRefresh);
    if (ttwid === '') {
      throw new ParserError(ERR_NO_NETWORK, '网络请求失败，暂时无法获取抖音访问凭证，请稍后重试');
    }
    return ttwid;
  }

  // ---------------- 短链展开 ----------------
  /**
   * 短链一跳跟随重定向（HttpRequestOptions 在 API 12 无 redirect 开关，默认最多 30 跳），
   * 最终落地页就是 iesdouyin 分享页，HTML 内已带作品数据，可直接解析。
   */
  private static async expandShortLink(url: string): Promise<ExpandResult> {
    const ttwid: string = await LinkParser.requireTtwid(false);
    const resp: HttpResult = await LinkParser.request(url, LinkParser.shareHeaders(ttwid), '');
    if (resp.status === 404) {
      throw new ParserError(ERR_NOT_FOUND, '作品不存在或已被删除');
    }
    let media: ParsedMedia | null = null;
    let awemeId: string = '';
    if (resp.status === 200) {
      media = parseShareHtml(resp.body, '', url);
      awemeId = media !== null ? media.awemeId : LinkParser.pickAwemeId(resp.body);
    }
    if (awemeId === '') {
      // 设备侧 http 未必自动跟随 302：location 头里通常就是分享页地址
      awemeId = LinkParser.pickAwemeId(resp.location);
    }
    const result: ExpandResult = {
      awemeId: awemeId,
      media: media
    };
    return result;
  }

  private static pickAwemeId(text: string): string {
    if (text === '') {
      return '';
    }
    const m: RegExpMatchArray | null = text.match(RE_ID_FROM_PATH);
    if (m !== null) {
      return m[1];
    }
    const m2: RegExpMatchArray | null = text.match(RE_AWEME_ID_JSON);
    if (m2 !== null) {
      return m2[1];
    }
    return '';
  }

  // ---------------- 主链路：分享页 SSR ----------------
  private static async tryShareSsr(awemeId: string, hint: MediaKind, sourceUrl: string,
    trace: ParseTrace): Promise<ParsedMedia | null> {
    const segments: string[] = hint === MediaKind.IMAGES ? ['note', 'video'] : ['video', 'note'];
    // 第二轮强制刷新 ttwid，覆盖凭证过期导致的空壳页
    for (let round = 0; round < 2; round++) {
      const ttwid: string = await LinkParser.requireTtwid(round === 1);
      for (let i = 0; i < segments.length; i++) {
        const url: string = `https://www.iesdouyin.com/share/${segments[i]}/${awemeId}/?region=CN&mid=0&u_code=0`;
        const resp: HttpResult = await LinkParser.request(url, LinkParser.shareHeaders(ttwid), '');
        trace.lastStatus = resp.status;
        if (resp.status === 404) {
          trace.notFound = true;
          continue;
        }
        if (resp.status !== 200) {
          continue;
        }
        const media: ParsedMedia | null = parseShareHtml(resp.body, awemeId, sourceUrl);
        if (media !== null) {
          return media;
        }
      }
    }
    return null;
  }

  // ---------------- 降级：Googlebot SEO 页 ld+json ----------------
  private static async tryLdJson(awemeId: string, hint: MediaKind, sourceUrl: string,
    trace: ParseTrace): Promise<ParsedMedia | null> {
    const segments: string[] = hint === MediaKind.IMAGES ? ['note', 'video'] : ['video', 'note'];
    for (let i = 0; i < segments.length; i++) {
      const url: string = `https://www.douyin.com/${segments[i]}/${awemeId}`;
      const resp: HttpResult = await LinkParser.request(url, LinkParser.googlebotHeaders(), '');
      trace.lastStatus = resp.status;
      if (resp.status === 404) {
        trace.notFound = true;
        continue;
      }
      if (resp.status !== 200) {
        continue;
      }
      const ld: LdResult | null = parseLdJson(resp.body);
      if (ld === null) {
        continue;
      }
      if (ld.kind === MediaKind.VIDEO) {
        // 该降级只有元信息，拿不到 mp4
        throw new ParserError(ERR_NO_VIDEO_URL, '暂时拿不到视频下载地址，请稍后重试');
      }
      if (ld.imageUrls.length === 0) {
        continue;
      }
      const media: ParsedMedia = {
        kind: MediaKind.IMAGES,
        awemeId: awemeId,
        title: ld.title !== '' ? ld.title : `抖音作品 ${awemeId}`,
        author: ld.author,
        coverUrl: ld.coverUrl,
        durationMs: ld.durationMs,
        videoUrl: '',
        imageUrls: ld.imageUrls,
        hasWatermark: false,
        sourceUrl: sourceUrl,
        parsedAt: Date.now()
      };
      return media;
    }
    return null;
  }

  // ---------------- 请求封装 ----------------
  private static shareHeaders(ttwid: string): Record<string, string> {
    const headers: Record<string, string> = {
      'User-Agent': UA_IPHONE,
      'Accept-Language': 'zh-CN',
      'Referer': REFERER,
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
    };
    if (ttwid !== '') {
      headers['Cookie'] = `ttwid=${ttwid}`;
    }
    return headers;
  }

  private static googlebotHeaders(): Record<string, string> {
    const headers: Record<string, string> = {
      'User-Agent': UA_GOOGLEBOT,
      'Accept-Language': 'zh-CN',
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
    };
    return headers;
  }

  private static async request(url: string, headers: Record<string, string>,
    body: string): Promise<HttpResult> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: headers,
        connectTimeout: TIMEOUT_MS,
        readTimeout: TIMEOUT_MS,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false
      };
      if (body !== '') {
        options.method = http.RequestMethod.POST;
        options.extraData = body;
      }
      const resp: http.HttpResponse = await request.request(url, options);
      const result: string = typeof resp.result === 'string' ? resp.result as string : '';
      const location: string = LinkParser.readHeader(resp.header, 'location');
      const out: HttpResult = {
        status: resp.responseCode,
        body: result,
        cookies: LinkParser.readCookies(resp),
        location: location
      };
      return out;
    } catch (e) {
      throw LinkParser.mapError(e);
    } finally {
      request.destroy();
    }
  }

  private static readHeader(header: Object | undefined, name: string): string {
    if (header === undefined) {
      return '';
    }
    const rec: Record<string, Object> = header as Record<string, Object>;
    const lower: string = name.toLowerCase();
    const capitalized: string = lower.charAt(0).toUpperCase() + lower.substring(1);
    const candidates: string[] = [lower, capitalized, name];
    for (let i = 0; i < candidates.length; i++) {
      const v: Object | undefined = rec[candidates[i]];
      if (typeof v === 'string') {
        return v as string;
      }
      // 设备侧 set-cookie 等重复头可能以字符串数组下发
      if (Array.isArray(v)) {
        const arr: Object[] = v as Object[];
        const parts: string[] = [];
        for (let j = 0; j < arr.length; j++) {
          const item: Object = arr[j];
          if (typeof item === 'string') {
            parts.push(item as string);
          }
        }
        if (parts.length > 0) {
          return parts.join('; ');
        }
      }
    }
    return '';
  }

  /**
   * 设备侧 response.cookies 形如 Netscape cookie-jar 行：
   * `#HttpOnly_.bytedance.com\tTRUE\t/\tTRUE\t1828556981\tttwid\t<值>`
   * 部分场景又是标准 `ttwid=<值>; Path=/`，这里两种都兼容。
   */
  private static extractCookieValue(raw: string, name: string): string {
    if (raw === '') {
      return '';
    }
    const pattern: RegExp = new RegExp(name + '[\\t=\\s]+([^;\\s,"\\]]+)');
    const m: RegExpMatchArray | null = raw.match(pattern);
    if (m === null) {
      return '';
    }
    return m[1];
  }


  private static readCookies(resp: http.HttpResponse): string {
    const cookies: string = typeof resp.cookies === 'string' ? resp.cookies as string : '';
    if (cookies !== '') {
      return cookies;
    }
    return LinkParser.readHeader(resp.header, 'set-cookie');
  }

  private static mapError(e: Object): ParserError {
    let code: number = -1;
    const be: BusinessError = e as BusinessError;
    if (typeof be.code === 'number') {
      code = be.code as number;
    }
    if (code === 2300028) {
      return new ParserError(ERR_TIMEOUT, '网络请求超时，请检查网络后重试');
    }
    return new ParserError(ERR_NO_NETWORK, `网络不可用或请求失败（${code}），请检查网络后重试`);
  }
}
