import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { DownloadTask, MediaKind, TaskStatus } from '../model/TaskModels';

const STORE_NAME: string = 'dousaver_store';
const KEY_TASKS: string = 'tasks';
const SCHEMA_VERSION: number = 1;
const SAVE_DEBOUNCE_MS: number = 300;

/** 落盘格式：只声明可能缺失的字段，损坏数据也能安全降级 */
interface RawTask {
  id?: string;
  kind?: string;
  awemeId?: string;
  title?: string;
  author?: string;
  coverUrl?: string;
  durationMs?: number;
  quality?: string;
  qualityProbed?: boolean;
  status?: string;
  progress?: number;
  receivedBytes?: number;
  totalBytes?: number;
  mediaCount?: number;
  filePaths?: string[];
  savedToAlbum?: boolean;
  errorMsg?: string;
  sourceUrl?: string;
  createdAt?: number;
  updatedAt?: number;
}

interface StorePayload {
  schemaVersion?: number;
  tasks?: RawTask[];
}

function readString(v: string | undefined): string {
  return typeof v === 'string' ? v : '';
}

function readNumber(v: number | undefined, def: number): number {
  if (typeof v !== 'number') {
    return def;
  }
  return Number.isNaN(v) ? def : v;
}

function readBoolean(v: boolean | undefined): boolean {
  return v === true;
}

function normalizeKind(v: string): MediaKind {
  return v === MediaKind.IMAGES ? MediaKind.IMAGES : MediaKind.VIDEO;
}

function normalizeStatus(v: string): TaskStatus {
  switch (v) {
    case TaskStatus.PARSING:
      return TaskStatus.PARSING;
    case TaskStatus.QUEUED:
      return TaskStatus.QUEUED;
    case TaskStatus.DOWNLOADING:
      return TaskStatus.DOWNLOADING;
    case TaskStatus.DONE:
      return TaskStatus.DONE;
    case TaskStatus.FAILED:
      return TaskStatus.FAILED;
    case TaskStatus.PAUSED:
      return TaskStatus.PAUSED;
    case TaskStatus.INTERRUPTED:
      return TaskStatus.INTERRUPTED;
    default:
      return TaskStatus.PENDING;
  }
}

/** 冷启动后无法继续的任务统一标记为已中断 */
function isUnfinished(status: TaskStatus): boolean {
  return status === TaskStatus.QUEUED || status === TaskStatus.PARSING || status === TaskStatus.DOWNLOADING;
}

function toTask(raw: RawTask): DownloadTask | null {
  const id: string = readString(raw.id);
  if (id === '') {
    return null;
  }
  let status: TaskStatus = normalizeStatus(readString(raw.status));
  if (isUnfinished(status)) {
    status = TaskStatus.INTERRUPTED;
  }
  const paths: string[] = Array.isArray(raw.filePaths) ? raw.filePaths : [];
  const kind: MediaKind = normalizeKind(readString(raw.kind));
  // 老版本没有 mediaCount 字段，用已下载文件数补正，避免图集显示成 1 张
  let mediaCount: number = readNumber(raw.mediaCount, 1);
  if (kind === MediaKind.IMAGES && paths.length > mediaCount) {
    mediaCount = paths.length;
  }
  // 老版本没有 quality 字段：抖音视频按当时的固定 720P 处理；直链与图集留空
  let quality: string = readString(raw.quality);
  if (quality === '最高') {
    // 「最高」不是真实画质，留空等本地探测出实际分辨率
    quality = '';
  }
  if (quality === '' && kind === MediaKind.VIDEO && readString(raw.awemeId) !== '') {
    quality = '720P';
  }
  const task: DownloadTask = {
    id: id,
    kind: kind,
    awemeId: readString(raw.awemeId),
    title: readString(raw.title),
    author: readString(raw.author),
    coverUrl: readString(raw.coverUrl),
    durationMs: readNumber(raw.durationMs, 0),
    quality: quality,
    qualityProbed: raw.qualityProbed === true,
    status: status,
    progress: readNumber(raw.progress, 0),
    receivedBytes: readNumber(raw.receivedBytes, 0),
    totalBytes: readNumber(raw.totalBytes, 0),
    mediaCount: mediaCount,
    filePaths: paths,
    savedToAlbum: readBoolean(raw.savedToAlbum),
    errorMsg: readString(raw.errorMsg),
    sourceUrl: readString(raw.sourceUrl),
    createdAt: readNumber(raw.createdAt, 0),
    updatedAt: readNumber(raw.updatedAt, 0)
  };
  return task;
}

function parseStored(raw: string): DownloadTask[] {
  if (raw === '') {
    return [];
  }
  let payload: StorePayload | undefined = undefined;
  try {
    payload = JSON.parse(raw) as StorePayload;
  } catch (e) {
    // 数据损坏：整体降级为空列表，不崩溃
    return [];
  }
  if (payload === undefined) {
    return [];
  }
  const list: RawTask[] | undefined = payload.tasks;
  if (list === undefined || !Array.isArray(list)) {
    return [];
  }
  const out: DownloadTask[] = [];
  for (let i = 0; i < list.length; i++) {
    const item = toTask(list[i]);
    if (item !== null) {
      out.push(item);
    }
  }
  return out;
}

/**
 * 任务本地持久化（单例）。
 * 内存为唯一数据源，写入走 300ms 防抖；删除类操作立即 flush。
 */
export class TaskStore {
  private static instance: TaskStore | null = null;
  private prefs: preferences.Preferences | null = null;
  private cache: DownloadTask[] = [];
  private saveTimer: number = -1;

  static getInstance(): TaskStore {
    if (TaskStore.instance === null) {
      TaskStore.instance = new TaskStore();
    }
    return TaskStore.instance;
  }

  async init(context: common.Context): Promise<void> {
    if (this.prefs !== null) {
      return;
    }
    const options: preferences.Options = { name: STORE_NAME };
    let p: preferences.Preferences | null = null;
    try {
      p = await preferences.getPreferences(context, options);
    } catch (e) {
      // 存储不可用时退化为纯内存模式，不阻断主流程
      p = null;
    }
    if (p === null) {
      return;
    }
    this.prefs = p;
    let raw: string = '';
    try {
      const stored: preferences.ValueType = await p.get(KEY_TASKS, '');
      raw = typeof stored === 'string' ? stored as string : '';
    } catch (e) {
      raw = '';
    }
    this.cache = parseStored(raw);
    // 中断恢复可能改写了状态，立刻落盘保持前后端一致
    if (this.cache.length > 0) {
      await this.persistNow();
    }
  }

  list(): DownloadTask[] {
    return this.cache.slice();
  }

  async upsert(task: DownloadTask): Promise<void> {
    let replaced: boolean = false;
    for (let i = 0; i < this.cache.length; i++) {
      if (this.cache[i].id === task.id) {
        this.cache[i] = task;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      this.cache.push(task);
    }
    this.scheduleSave();
  }

  async remove(id: string): Promise<void> {
    const next: DownloadTask[] = [];
    for (let i = 0; i < this.cache.length; i++) {
      if (this.cache[i].id !== id) {
        next.push(this.cache[i]);
      }
    }
    this.cache = next;
    await this.saveNow();
  }

  async clearDone(): Promise<void> {
    const next: DownloadTask[] = [];
    for (let i = 0; i < this.cache.length; i++) {
      if (this.cache[i].status !== TaskStatus.DONE) {
        next.push(this.cache[i]);
      }
    }
    this.cache = next;
    await this.saveNow();
  }

  async saveNow(): Promise<void> {
    this.cancelTimer();
    await this.persistNow();
  }

  private scheduleSave(): void {
    this.cancelTimer();
    this.saveTimer = setTimeout(() => {
      this.saveTimer = -1;
      this.persistNow().catch(() => {
        // 持久化失败不影响内存态，下次写入会重试
      });
    }, SAVE_DEBOUNCE_MS);
  }

  private cancelTimer(): void {
    if (this.saveTimer !== -1) {
      clearTimeout(this.saveTimer);
      this.saveTimer = -1;
    }
  }

  private async persistNow(): Promise<void> {
    const p: preferences.Preferences | null = this.prefs;
    if (p === null) {
      return;
    }
    const payload: StorePayload = {
      schemaVersion: SCHEMA_VERSION,
      tasks: this.cache
    };
    try {
      await p.put(KEY_TASKS, JSON.stringify(payload));
      await p.flush();
    } catch (e) {
      // 落盘异常不向上抛，避免打断下载/解析主流程
    }
  }
}
