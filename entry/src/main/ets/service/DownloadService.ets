import { common } from '@kit.AbilityKit';
import { request, BusinessError } from '@kit.BasicServicesKit';
import { preferences } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { DownloadTask, MediaKind, ParsedMedia, TaskStatus, VideoQuality } from '../model/TaskModels';
import { LinkParser } from './LinkParser';
import { NotifyService } from './NotifyService';
import { TaskStore } from './TaskStore';
import { VideoProbe } from './VideoProbe';

// ============================================================
// 一、常量（UA / Referer 是抖音 CDN 的硬门槛，与解析保持一致）
// ============================================================
const UA_IPHONE: string =
  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) ' +
    'Version/17.0 Mobile/15E148 Safari/604.1';
const REFERER: string = 'https://www.douyin.com/';

const MEDIA_DIR_NAME: string = 'medias';
const MIN_CONCURRENCY: number = 1;
const MAX_CONCURRENCY: number = 4;
const DEFAULT_CONCURRENCY: number = 2;
const PROGRESS_THROTTLE_MS: number = 300;
/** 下载进度写盘间隔，避免每 300ms 都做一次整表序列化 */
const PROGRESS_PERSIST_MS: number = 2000;
const MAX_PROGRESS: number = 99;
const SETTINGS_NAME: string = 'dousaver_settings';
const KEY_CONCURRENCY: string = 'concurrency';
const KEY_NOTIFY: string = 'notifyEnabled';
const KEY_QUALITY: string = 'videoQuality';
const DEFAULT_QUALITY: VideoQuality = VideoQuality.HIGHEST;

const MSG_NETWORK: string = '网络异常或下载超时，请检查网络后重试';
const MSG_REFUSED: string = '服务器拒绝了下载请求，请稍后重试';
const MSG_DISK: string = '磁盘写入失败，请清理存储空间后重试';
const MSG_SERVICE: string = '下载服务异常，请稍后重试';
const MSG_PATH: string = '文件路径不可用，请重新下载';
const MSG_PARAM: string = '下载参数异常，请重新解析后再试';
const MSG_NO_URL: string = '缺少下载地址，请重新解析链接后重试';
const MSG_NO_CONTEXT: string = '下载服务尚未初始化，请重启应用后重试';
const MSG_EMPTY_FILE: string = '下载内容为空，可能被服务器拒绝，请稍后重试';

/** 任务状态变化回调（UI 订阅用） */
export type TaskListener = (task: DownloadTask) => void;

/**
 * 单个任务的运行态（不落盘）。
 * 图集场景下 urls/dests 按顺序逐张推进，done 表示已完成张数。
 */
class TaskRuntime {
  urls: string[] = [];
  dests: string[] = [];
  /** 视频画质候选地址（按优先级）；图集为空 */
  candidates: string[] = [];
  /** 当前使用的候选下标 */
  candidate: number = 0;
  index: number = 0;
  done: number = 0;
  total: number = 1;
  paths: string[] = [];
  handle: request.DownloadTask | null = null;
  lastReceived: number = 0;
  lastTotal: number = 0;
  recvBase: number = 0;
  totalBase: number = 0;
  lastEmit: number = 0;
  lastPersistAt: number = 0;
  paused: boolean = false;
  starting: boolean = false;
  cancelled: boolean = false;
}

/**
 * 下载队列（单例）。
 * 内存任务表为唯一数据源，状态变更同步 upsert 到 TaskStore（内部防抖落盘）。
 */
export class DownloadService {
  private static instance: DownloadService | null = null;

  private context: common.UIAbilityContext | null = null;
  private store: TaskStore = TaskStore.getInstance();
  private tasks: DownloadTask[] = [];
  private listeners: TaskListener[] = [];
  private runtimes: Map<string, TaskRuntime> = new Map<string, TaskRuntime>();
  private starting: Set<string> = new Set<string>();
  private mediaByAweme: Map<string, ParsedMedia> = new Map<string, ParsedMedia>();
  private mediaBySource: Map<string, ParsedMedia> = new Map<string, ParsedMedia>();
  private prefs: preferences.Preferences | null = null;
  private concurrency: number = DEFAULT_CONCURRENCY;
  private notifyEnabled: boolean = true;
  private quality: VideoQuality = DEFAULT_QUALITY;
  private mediaDir: string = '';
  private inited: boolean = false;
  /** 已完成视频的实际画质探测队列（串行，避免同时创建大量解码器） */
  private probeQueue: DownloadTask[] = [];
  private probing: boolean = false;

  static getInstance(): DownloadService {
    if (DownloadService.instance === null) {
      DownloadService.instance = new DownloadService();
    }
    return DownloadService.instance;
  }

  // ---------------- 初始化 ----------------

  async init(context: common.UIAbilityContext): Promise<void> {
    if (this.inited) {
      return;
    }
    this.context = context;
    this.mediaDir = `${context.filesDir}/${MEDIA_DIR_NAME}`;
    this.ensureDir(this.mediaDir);
    try {
      // TaskStore.init 内部幂等，已初始化会直接返回
      await this.store.init(context);
    } catch (e) {
      // 存储不可用时退化为纯内存，不阻断下载
    }
    await this.loadSettings(context);
    // 合并而非覆盖：冷启动时分享唤起可能先于 init 完成就已入队，直接覆盖会丢任务
    const stored: DownloadTask[] = this.store.list();
    const pending: DownloadTask[] = [];
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      let found: boolean = false;
      for (let j = 0; j < stored.length; j++) {
        if (stored[j].id === t.id) {
          found = true;
          break;
        }
      }
      if (!found) {
        pending.push(t);
      }
    }
    this.tasks = stored.concat(pending);
    // 冷启动自动续传：上次未完成（进程退出被中断）的任务转回队列；用户主动暂停/失败的不自动恢复
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status !== TaskStatus.INTERRUPTED) {
        continue;
      }
      t.status = TaskStatus.QUEUED;
      t.progress = 0;
      t.receivedBytes = 0;
      t.totalBytes = 0;
      t.filePaths = [];
      t.errorMsg = '';
      t.updatedAt = Date.now();
      this.persist(t);
    }
    // 已完成但未探测过实际分辨率的视频，启动后补探（老数据迁移）
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.kind === MediaKind.VIDEO && t.status === TaskStatus.DONE && !t.qualityProbed) {
        this.enqueueProbe(t);
      }
    }
    this.inited = true;
    this.pump();
  }

  getTasks(): DownloadTask[] {
    // 内部 tasks 始终按创建顺序（pump 依赖 FIFO），对外倒序：最新任务显示在最上方
    return this.tasks.slice().reverse();
  }

  getMediaDir(): string {
    return this.mediaDir;
  }

  // ---------------- 并发设置 ----------------

  setConcurrency(n: number): void {
    const next: number = DownloadService.clampConcurrency(n);
    if (next === this.concurrency) {
      this.pump();
      return;
    }
    this.concurrency = next;
    this.saveConcurrency(next);
    this.pump();
  }

  getConcurrency(): number {
    return this.concurrency;
  }

  getNotifyEnabled(): boolean {
    return this.notifyEnabled;
  }

  setNotifyEnabled(enabled: boolean): void {
    if (this.notifyEnabled === enabled) {
      return;
    }
    this.notifyEnabled = enabled;
    this.persistNotify(enabled).catch(() => {
      // 设置项落盘失败不影响本次生效
    });
  }

  getQuality(): VideoQuality {
    return this.quality;
  }

  setQuality(quality: VideoQuality): void {
    if (this.quality === quality) {
      return;
    }
    this.quality = quality;
    this.persistQuality(quality).catch(() => {
      // 设置项落盘失败不影响本次生效
    });
  }

  /**
   * 已存在（排队/下载中/暂停/中断/已完成未保存）的同作品任务。
   * 已完成且已保存到相册的不算重复，允许用户重新下载。
   */
  findActiveDuplicate(media: ParsedMedia): DownloadTask | null {
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      const sameMedia: boolean = media.awemeId !== '' ?
        t.awemeId === media.awemeId :
        (media.sourceUrl !== '' && t.sourceUrl === media.sourceUrl);
      if (!sameMedia) {
        continue;
      }
      if (t.status === TaskStatus.QUEUED || t.status === TaskStatus.DOWNLOADING ||
        t.status === TaskStatus.PAUSED || t.status === TaskStatus.INTERRUPTED) {
        return t;
      }
      if (t.status === TaskStatus.DONE && !t.savedToAlbum) {
        return t;
      }
    }
    return null;
  }

  // ---------------- 队列操作 ----------------

  /**
   * 入队并立即调度。
   * mediaList 可选：把解析结果一并登记，避免下载期再解析一次。
   */
  enqueue(tasks: DownloadTask[], mediaList?: ParsedMedia[]): void {
    if (mediaList !== undefined) {
      for (let i = 0; i < mediaList.length; i++) {
        this.bindMedia(mediaList[i]);
      }
    }
    for (let i = 0; i < tasks.length; i++) {
      const task: DownloadTask = tasks[i];
      if (this.indexOfTask(task.id) >= 0) {
        // 同 id 重复入队视为幂等
        continue;
      }
      task.status = TaskStatus.QUEUED;
      task.progress = 0;
      task.receivedBytes = 0;
      task.totalBytes = 0;
      task.filePaths = [];
      task.errorMsg = '';
      task.updatedAt = Date.now();
      this.tasks.push(task);
      this.persist(task);
      this.emit(task);
    }
    this.pump();
  }

  /** 登记解析结果（按 awemeId / 原始链接匹配后续任务） */
  bindMedia(media: ParsedMedia): void {
    if (media.awemeId !== '') {
      this.mediaByAweme.set(media.awemeId, media);
    }
    if (media.sourceUrl !== '') {
      this.mediaBySource.set(media.sourceUrl, media);
    }
  }

  async pauseTask(id: string): Promise<void> {
    const task: DownloadTask | null = this.findTask(id);
    if (task === null) {
      return;
    }
    if (task.status !== TaskStatus.DOWNLOADING && task.status !== TaskStatus.QUEUED) {
      return;
    }
    const rt: TaskRuntime | undefined = this.runtimes.get(id);
    if (rt !== undefined) {
      rt.paused = true;
      const handle: request.DownloadTask | null = rt.handle;
      if (handle !== null) {
        try {
          // suspend 是 pause 的非废弃等价接口（API 9+）
          await handle.suspend();
        } catch (e) {
          try {
            handle.off('progress');
            handle.off('complete');
            handle.off('fail');
            await handle.delete();
          } catch (inner) {
            // 句柄已失效，忽略
          }
          rt.handle = null;
        }
      }
    }
    task.status = TaskStatus.PAUSED;
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    this.pump();
  }

  async resumeTask(id: string): Promise<void> {
    const task: DownloadTask | null = this.findTask(id);
    if (task === null) {
      return;
    }
    if (task.status !== TaskStatus.PAUSED && task.status !== TaskStatus.INTERRUPTED &&
      task.status !== TaskStatus.FAILED) {
      return;
    }
    const rt: TaskRuntime | undefined = this.runtimes.get(id);
    if (rt !== undefined && rt.handle !== null) {
      try {
        // restore 是 resume 的非废弃等价接口（API 9+）
        await rt.handle.restore();
        rt.paused = false;
        task.status = TaskStatus.DOWNLOADING;
        task.errorMsg = '';
        task.updatedAt = Date.now();
        this.persist(task);
        this.emit(task);
        return;
      } catch (e) {
        // 恢复失败（系统任务已回收）：走重建流程
        this.discardRuntime(id);
      }
    }
    this.runtimes.delete(id);
    this.cleanupFiles(task.filePaths);
    task.status = TaskStatus.QUEUED;
    task.progress = 0;
    task.receivedBytes = 0;
    task.totalBytes = 0;
    task.filePaths = [];
    task.errorMsg = '';
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    this.pump();
  }

  retryTask(id: string): void {
    const task: DownloadTask | null = this.findTask(id);
    if (task === null || task.status !== TaskStatus.FAILED) {
      return;
    }
    this.discardRuntime(id);
    this.cleanupFiles(task.filePaths);
    task.status = TaskStatus.QUEUED;
    task.progress = 0;
    task.receivedBytes = 0;
    task.totalBytes = 0;
    task.filePaths = [];
    task.errorMsg = '';
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    this.pump();
  }

  async removeTask(id: string): Promise<void> {
    const task: DownloadTask | null = this.findTask(id);
    if (task === null) {
      return;
    }
    await this.cancelRuntime(id);
    this.cleanupFiles(task.filePaths);
    this.removeFromList(id);
    try {
      await this.store.remove(id);
    } catch (e) {
      // 落盘失败不影响内存态
    }
    try {
      await this.store.saveNow();
    } catch (e) {
      // 同上
    }
  }

  async clearFinished(): Promise<void> {
    const kept: DownloadTask[] = [];
    const removed: string[] = [];
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status === TaskStatus.DONE || t.status === TaskStatus.FAILED) {
        this.cleanupFiles(t.filePaths);
        removed.push(t.id);
      } else {
        kept.push(t);
      }
    }
    if (removed.length === 0) {
      return;
    }
    this.tasks = kept;
    for (let i = 0; i < removed.length; i++) {
      try {
        await this.store.remove(removed[i]);
      } catch (e) {
        // 单条失败不阻断
      }
    }
    try {
      await this.store.saveNow();
    } catch (e) {
      // 同上
    }
  }

  /** 标记任务已写入相册并落盘（由保存成功回调触发） */
  async markSavedToAlbum(id: string): Promise<void> {
    const task: DownloadTask | null = this.findTask(id);
    if (task === null) {
      return;
    }
    task.savedToAlbum = true;
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    try {
      await this.store.saveNow();
    } catch (e) {
      // 落盘失败不影响内存态
    }
  }

  subscribe(listener: TaskListener): void {
    if (this.listeners.indexOf(listener) >= 0) {
      return;
    }
    this.listeners.push(listener);
  }

  unsubscribe(listener: TaskListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  // ---------------- 调度 ----------------

  /** FIFO 调度：QUEUED 任务按并发上限启动，完成/失败后自动补位 */
  private pump(): void {
    if (!this.inited) {
      return;
    }
    let active: number = 0;
    for (let i = 0; i < this.tasks.length; i++) {
      if (this.tasks[i].status === TaskStatus.DOWNLOADING) {
        active++;
      }
    }
    for (let i = 0; i < this.tasks.length; i++) {
      if (active >= this.concurrency) {
        break;
      }
      const task: DownloadTask = this.tasks[i];
      if (task.status !== TaskStatus.QUEUED) {
        continue;
      }
      if (this.starting.has(task.id) || this.runtimes.has(task.id)) {
        continue;
      }
      this.startRun(task);
      active++;
    }
  }

  private startRun(task: DownloadTask): void {
    this.starting.add(task.id);
    task.status = TaskStatus.DOWNLOADING;
    task.progress = 0;
    task.receivedBytes = 0;
    task.totalBytes = 0;
    task.filePaths = [];
    task.errorMsg = '';
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    this.prepare(task).catch((e: Object) => {
      const be: BusinessError = e as BusinessError;
      console.error(`DouSaver prepare failed, code=${be.code}, msg=${be.message}`);
      this.starting.delete(task.id);
      this.failTask(task, MSG_SERVICE);
    });
  }

  /** 解析下载地址 → 建立运行态 → 启动首项下载 */
  private async prepare(task: DownloadTask): Promise<void> {
    try {
      const media: ParsedMedia | null = await this.resolveMedia(task);
      if (this.indexOfTask(task.id) < 0) {
        // 期间任务被移除
        return;
      }
      if (task.status !== TaskStatus.DOWNLOADING) {
        // 期间被暂停 / 失败
        return;
      }
      if (media === null) {
        this.failTask(task, MSG_NO_URL);
        return;
      }
      // 以解析结果类型为准，避免任务标签与真实媒体不一致
      if (media.kind === MediaKind.IMAGES && media.imageUrls.length === 0) {
        this.failTask(task, MSG_NO_URL);
        return;
      }
      if (media.kind === MediaKind.VIDEO && media.videoUrl === '') {
        this.failTask(task, MSG_NO_URL);
        return;
      }
      const rt: TaskRuntime = this.buildRuntime(task, media);
      this.runtimes.set(task.id, rt);
      // 画质标签在建立运行态时确定，立即刷给 UI
      this.persist(task);
      this.emit(task);
      this.ensureDir(this.mediaDir);
      await this.startItem(rt, task);
    } finally {
      this.starting.delete(task.id);
    }
  }

  private buildRuntime(task: DownloadTask, media: ParsedMedia): TaskRuntime {
    const rt: TaskRuntime = new TaskRuntime();
    const seed: string = task.awemeId !== '' ? task.awemeId : 'douyin';
    const stamp: number = task.createdAt > 0 ? task.createdAt : Date.now();
    if (media.kind === MediaKind.IMAGES) {
      task.quality = '';
      for (let i = 0; i < media.imageUrls.length; i++) {
        rt.urls.push(media.imageUrls[i]);
        rt.dests.push(`${this.mediaDir}/${seed}_${stamp}_${i}.jpg`);
      }
      rt.total = media.imageUrls.length > 0 ? media.imageUrls.length : 1;
    } else {
      rt.candidates = DownloadService.buildVideoCandidates(media.videoUrl, this.quality);
      rt.candidate = 0;
      const primaryUrl: string = rt.candidates.length > 0 ? rt.candidates[0] : media.videoUrl;
      task.quality = DownloadService.qualityLabelFromUrl(primaryUrl);
      rt.urls.push(primaryUrl);
      rt.dests.push(`${this.mediaDir}/${seed}_${stamp}.mp4`);
      rt.total = 1;
    }
    return rt;
  }

  private async resolveMedia(task: DownloadTask): Promise<ParsedMedia | null> {
    if (task.awemeId !== '') {
      const byAweme: ParsedMedia | undefined = this.mediaByAweme.get(task.awemeId);
      if (byAweme !== undefined) {
        return byAweme;
      }
    }
    if (task.sourceUrl !== '') {
      const bySource: ParsedMedia | undefined = this.mediaBySource.get(task.sourceUrl);
      if (bySource !== undefined) {
        return bySource;
      }
      if (task.kind === MediaKind.VIDEO && task.sourceUrl.toLowerCase().indexOf('.mp4') >= 0) {
        return DownloadService.buildDirectMedia(task.sourceUrl);
      }
      try {
        // 兜底：重新解析原始分享链接拿下载地址
        const parsed: ParsedMedia = await LinkParser.parse(task.sourceUrl);
        this.bindMedia(parsed);
        return parsed;
      } catch (e) {
        return null;
      }
    }
    return null;
  }

  private async startItem(rt: TaskRuntime, task: DownloadTask): Promise<void> {
    if (rt.cancelled || rt.paused || rt.starting) {
      return;
    }
    if (rt.index >= rt.total || rt.index >= rt.urls.length) {
      return;
    }
    const ctx: common.UIAbilityContext | null = this.context;
    if (ctx === null) {
      this.failTask(task, MSG_NO_CONTEXT);
      return;
    }
    rt.starting = true;
    const url: string = rt.candidates.length > 0 ? rt.candidates[rt.candidate] : rt.urls[rt.index];
    const dest: string = rt.dests[rt.index];
    // 同一路径重复下载前先清掉残留文件，避免写入失败
    this.deleteFile(dest);
    const header: Record<string, string> = {
      'User-Agent': UA_IPHONE,
      'Referer': REFERER
    };
    const config: request.DownloadConfig = {
      url: url,
      header: header,
      filePath: dest,
      enableMetered: true,
      enableRoaming: true,
      background: true,
      title: task.title !== '' ? task.title : 'douyin'
    };
    let handle: request.DownloadTask | null = null;
    try {
      handle = await request.downloadFile(ctx, config);
    } catch (e) {
      rt.starting = false;
      const be: BusinessError = e as BusinessError;
      console.error(`DouSaver downloadFile failed, code=${be.code}, msg=${be.message}`);
      if (this.tryNextCandidate(rt, task)) {
        return;
      }
      this.failTask(task, DownloadService.mapCreateError(e));
      return;
    }
    rt.starting = false;
    if (rt.cancelled) {
      try {
        await handle.delete();
      } catch (e) {
        // 已失效，忽略
      }
      return;
    }
    rt.handle = handle;
    this.bindHandle(rt, task, handle);
    if (rt.paused) {
      // 建任务期间被暂停，立即挂起
      try {
        await handle.suspend();
      } catch (e) {
        // 忽略
      }
    }
  }

  private bindHandle(rt: TaskRuntime, task: DownloadTask, handle: request.DownloadTask): void {
    handle.on('progress', (receivedSize: number, totalSize: number) => {
      if (rt.cancelled || rt.paused) {
        return;
      }
      rt.lastReceived = receivedSize > 0 ? receivedSize : 0;
      rt.lastTotal = totalSize > 0 ? totalSize : 0;
      const now: number = Date.now();
      if (now - rt.lastEmit < PROGRESS_THROTTLE_MS) {
        return;
      }
      rt.lastEmit = now;
      this.publishProgress(rt, task, rt.lastReceived, rt.lastTotal);
    });
    handle.on('complete', () => {
      if (rt.cancelled || rt.paused) {
        return;
      }
      this.onItemComplete(rt, task);
    });
    handle.on('fail', (err: number) => {
      if (rt.cancelled) {
        return;
      }
      console.error(`DouSaver download fail event, code=${err}`);
      if (this.tryNextCandidate(rt, task)) {
        return;
      }
      this.failTask(task, DownloadService.mapDownloadCode(err));
    });
  }

  private publishProgress(rt: TaskRuntime, task: DownloadTask, received: number, total: number): void {
    if (task.status !== TaskStatus.DOWNLOADING) {
      return;
    }
    let itemRatio: number = 0;
    if (total > 0) {
      itemRatio = received / total;
    }
    const overall: number = (rt.done + itemRatio) / rt.total;
    let percent: number = Math.floor(overall * 100);
    if (percent < 0) {
      percent = 0;
    }
    if (percent > MAX_PROGRESS) {
      percent = MAX_PROGRESS;
    }
    task.progress = percent;
    task.receivedBytes = rt.recvBase + received;
    if (total > 0) {
      task.totalBytes = rt.totalBase + total;
    }
    task.updatedAt = Date.now();
    // 进度写盘降频：UI 仍按 300ms 刷新，落盘最多每 2s 一次
    const now: number = Date.now();
    if (now - rt.lastPersistAt >= PROGRESS_PERSIST_MS) {
      rt.lastPersistAt = now;
      this.persist(task);
    }
    this.emit(task);
  }

  private onItemComplete(rt: TaskRuntime, task: DownloadTask): void {
    if (rt.cancelled) {
      return;
    }
    const currentPath: string = rt.dests[rt.index];
    if (this.fileSize(currentPath) === 0) {
      // CDN 302 空响应等异常：落盘文件为 0 字节，先尝试下一个画质
      this.deleteFile(currentPath);
      if (this.tryNextCandidate(rt, task)) {
        return;
      }
      this.failTask(task, MSG_EMPTY_FILE);
      return;
    }
    rt.paths.push(currentPath);
    rt.done += 1;
    rt.recvBase += rt.lastTotal > 0 ? rt.lastTotal : rt.lastReceived;
    rt.totalBase += rt.lastTotal;
    rt.lastReceived = 0;
    rt.lastTotal = 0;
    rt.handle = null;
    rt.index += 1;
    if (rt.index >= rt.total) {
      this.finishTask(rt, task);
      return;
    }
    task.filePaths = rt.paths.slice();
    let percent: number = Math.floor((rt.done / rt.total) * 100);
    if (percent > MAX_PROGRESS) {
      percent = MAX_PROGRESS;
    }
    task.progress = percent;
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    this.startItem(rt, task).catch(() => {
      this.failTask(task, MSG_SERVICE);
    });
  }

  private finishTask(rt: TaskRuntime, task: DownloadTask): void {
    rt.cancelled = true;
    this.runtimes.delete(task.id);
    task.filePaths = rt.paths.slice();
    task.progress = 100;
    task.receivedBytes = rt.recvBase;
    task.totalBytes = rt.totalBase;
    task.status = TaskStatus.DONE;
    task.errorMsg = '';
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    // 下载完成后读取文件实际分辨率，替换掉预估标签
    this.enqueueProbe(task);
    if (this.notifyEnabled) {
      NotifyService.notifyCompleted(task).catch(() => {
        // 通知失败不影响下载结果
      });
    }
    this.pump();
  }

  private failTask(task: DownloadTask, msg: string): void {
    const rt: TaskRuntime | undefined = this.runtimes.get(task.id);
    if (rt !== undefined) {
      rt.cancelled = true;
      this.runtimes.delete(task.id);
      const handle: request.DownloadTask | null = rt.handle;
      rt.handle = null;
      if (handle !== null) {
        try {
          handle.off('progress');
          handle.off('complete');
          handle.off('fail');
        } catch (e) {
          // 忽略
        }
        handle.delete().catch(() => {
          // 忽略
        });
      }
      // 当前项是半成品，清掉避免占空间；已完成项保留路径
      if (rt.index < rt.dests.length) {
        this.deleteFile(rt.dests[rt.index]);
      }
      task.filePaths = rt.paths.slice();
    }
    task.status = TaskStatus.FAILED;
    task.errorMsg = msg;
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    if (this.notifyEnabled) {
      NotifyService.notifyFailed(task).catch(() => {
        // 通知失败不影响下载结果
      });
    }
    this.pump();
  }

  /**
   * 当前下载失败时切换到下一个画质候选并重试当前项。
   * 返回 true 表示已切换（调用方不要再判失败），false 表示候选已用尽。
   */
  private tryNextCandidate(rt: TaskRuntime, task: DownloadTask): boolean {
    if (rt.candidates.length === 0 || rt.candidate + 1 >= rt.candidates.length) {
      return false;
    }
    rt.candidate++;
    rt.urls[rt.index] = rt.candidates[rt.candidate];
    task.quality = DownloadService.qualityLabelFromUrl(rt.candidates[rt.candidate]);
    this.releaseHandle(rt);
    this.deleteFile(rt.dests[rt.index]);
    rt.lastReceived = 0;
    rt.lastTotal = 0;
    rt.starting = false;
    task.progress = 0;
    task.receivedBytes = rt.recvBase;
    task.totalBytes = rt.totalBase;
    task.updatedAt = Date.now();
    this.persist(task);
    this.emit(task);
    this.startItem(rt, task).catch(() => {
      this.failTask(task, MSG_NETWORK);
    });
    return true;
  }

  /** 释放当前下载句柄（取消监听并删除系统任务），异常忽略 */
  private releaseHandle(rt: TaskRuntime): void {
    const handle: request.DownloadTask | null = rt.handle;
    rt.handle = null;
    if (handle === null) {
      return;
    }
    try {
      handle.off('progress');
      handle.off('complete');
      handle.off('fail');
    } catch (e) {
      // 监听器已失效，忽略
    }
    handle.delete().catch(() => {
      // 任务已结束，忽略
    });
  }

  /** 把已完成视频加入实际画质探测队列（去重、跳过已探测） */
  private enqueueProbe(task: DownloadTask): void {
    if (task.kind !== MediaKind.VIDEO || task.qualityProbed || task.filePaths.length === 0) {
      return;
    }
    if (this.probeQueue.indexOf(task) >= 0) {
      return;
    }
    this.probeQueue.push(task);
    if (!this.probing) {
      this.runProbeQueue();
    }
  }

  /** 串行探测：读取本地文件分辨率，成功后更新画质标签并落盘 */
  private async runProbeQueue(): Promise<void> {
    this.probing = true;
    while (this.probeQueue.length > 0) {
      const task: DownloadTask | undefined = this.probeQueue.shift();
      if (task === undefined) {
        break;
      }
      if (task.qualityProbed || task.filePaths.length === 0) {
        continue;
      }
      const label: string = await VideoProbe.qualityLabel(task.filePaths[0]);
      if (label === '') {
        // 探测失败不标脏，下次启动再试
        continue;
      }
      task.quality = label;
      task.qualityProbed = true;
      task.updatedAt = Date.now();
      this.persist(task);
      this.emit(task);
    }
    this.probing = false;
  }

  // ---------------- 运行态与文件 ----------------

  private discardRuntime(id: string): void {
    const rt: TaskRuntime | undefined = this.runtimes.get(id);
    this.runtimes.delete(id);
    if (rt === undefined) {
      return;
    }
    rt.cancelled = true;
    const handle: request.DownloadTask | null = rt.handle;
    rt.handle = null;
    if (handle !== null) {
      try {
        handle.off('progress');
        handle.off('complete');
        handle.off('fail');
      } catch (e) {
        // 忽略
      }
      handle.delete().catch(() => {
        // 忽略
      });
    }
  }

  private async cancelRuntime(id: string): Promise<void> {
    const rt: TaskRuntime | undefined = this.runtimes.get(id);
    this.runtimes.delete(id);
    this.starting.delete(id);
    if (rt === undefined) {
      return;
    }
    rt.cancelled = true;
    rt.paused = true;
    const handle: request.DownloadTask | null = rt.handle;
    rt.handle = null;
    if (handle !== null) {
      try {
        handle.off('progress');
        handle.off('complete');
        handle.off('fail');
      } catch (e) {
        // 忽略
      }
      try {
        await handle.delete();
      } catch (e) {
        // 忽略
      }
    }
  }

  private ensureDir(path: string): void {
    if (path === '') {
      return;
    }
    try {
      if (fs.accessSync(path)) {
        return;
      }
    } catch (e) {
      // 目录不存在，继续创建
    }
    try {
      fs.mkdirSync(path, true);
    } catch (e) {
      // 创建失败时后续写入会给出磁盘错误文案
    }
  }

  private deleteFile(path: string): void {
    if (path === '') {
      return;
    }
    try {
      if (!fs.accessSync(path)) {
        return;
      }
      fs.unlinkSync(path);
    } catch (e) {
      // 文件不存在或已被删除，忽略
    }
  }

  /** 文件字节数；路径不可用时返回 -1（视为未知，不做内容校验） */
  private fileSize(path: string): number {
    try {
      if (!fs.accessSync(path)) {
        return -1;
      }
      const stat: fs.Stat = fs.statSync(path);
      return stat.size;
    } catch (e) {
      return -1;
    }
  }

  private cleanupFiles(paths: string[]): void {
    for (let i = 0; i < paths.length; i++) {
      this.deleteFile(paths[i]);
    }
  }

  // ---------------- 内部工具 ----------------

  private findTask(id: string): DownloadTask | null {
    const idx: number = this.indexOfTask(id);
    if (idx < 0) {
      return null;
    }
    return this.tasks[idx];
  }

  private indexOfTask(id: string): number {
    for (let i = 0; i < this.tasks.length; i++) {
      if (this.tasks[i].id === id) {
        return i;
      }
    }
    return -1;
  }

  private removeFromList(id: string): void {
    const next: DownloadTask[] = [];
    for (let i = 0; i < this.tasks.length; i++) {
      if (this.tasks[i].id !== id) {
        next.push(this.tasks[i]);
      }
    }
    this.tasks = next;
  }

  private persist(task: DownloadTask): void {
    this.store.upsert(task).catch(() => {
      // 落盘失败由下次写入重试
    });
  }

  private emit(task: DownloadTask): void {
    const list: TaskListener[] = this.listeners.slice();
    for (let i = 0; i < list.length; i++) {
      try {
        list[i](task);
      } catch (e) {
        // 单个订阅者异常不影响其他订阅者
      }
    }
  }

  private async ensurePrefs(): Promise<void> {
    if (this.prefs !== null) {
      return;
    }
    const ctx: common.UIAbilityContext | null = this.context;
    if (ctx === null) {
      return;
    }
    try {
      const options: preferences.Options = { name: SETTINGS_NAME };
      this.prefs = await preferences.getPreferences(ctx, options);
    } catch (e) {
      this.prefs = null;
    }
  }

  private async loadSettings(context: common.UIAbilityContext): Promise<void> {
    try {
      const options: preferences.Options = { name: SETTINGS_NAME };
      this.prefs = await preferences.getPreferences(context, options);
      const raw: preferences.ValueType = await this.prefs.get(KEY_CONCURRENCY, DEFAULT_CONCURRENCY);
      if (typeof raw === 'number') {
        this.concurrency = DownloadService.clampConcurrency(raw as number);
      }
      const rawNotify: preferences.ValueType = await this.prefs.get(KEY_NOTIFY, true);
      if (typeof rawNotify === 'boolean') {
        this.notifyEnabled = rawNotify as boolean;
      }
      const rawQuality: preferences.ValueType = await this.prefs.get(KEY_QUALITY, DEFAULT_QUALITY);
      if (typeof rawQuality === 'string') {
        this.quality = DownloadService.normalizeQuality(rawQuality as string);
      }
    } catch (e) {
      this.prefs = null;
      this.concurrency = DEFAULT_CONCURRENCY;
      this.notifyEnabled = true;
      this.quality = DEFAULT_QUALITY;
    }
  }

  private saveConcurrency(n: number): void {
    this.persistConcurrency(n).catch(() => {
      // 设置项落盘失败不影响本次生效
    });
  }

  private async persistConcurrency(n: number): Promise<void> {
    await this.ensurePrefs();
    const p: preferences.Preferences | null = this.prefs;
    if (p === null) {
      return;
    }
    try {
      await p.put(KEY_CONCURRENCY, n);
      await p.flush();
    } catch (e) {
      // 设置项落盘失败不影响本次生效
    }
  }

  private async persistNotify(enabled: boolean): Promise<void> {
    await this.ensurePrefs();
    const p: preferences.Preferences | null = this.prefs;
    if (p === null) {
      return;
    }
    try {
      await p.put(KEY_NOTIFY, enabled);
      await p.flush();
    } catch (e) {
      // 设置项落盘失败不影响本次生效
    }
  }

  private async persistQuality(quality: VideoQuality): Promise<void> {
    await this.ensurePrefs();
    const p: preferences.Preferences | null = this.prefs;
    if (p === null) {
      return;
    }
    try {
      await p.put(KEY_QUALITY, quality);
      await p.flush();
    } catch (e) {
      // 设置项落盘失败不影响本次生效
    }
  }

  private static clampConcurrency(n: number): number {
    if (Number.isNaN(n)) {
      return DEFAULT_CONCURRENCY;
    }
    let v: number = Math.floor(n);
    if (v < MIN_CONCURRENCY) {
      v = MIN_CONCURRENCY;
    }
    if (v > MAX_CONCURRENCY) {
      v = MAX_CONCURRENCY;
    }
    return v;
  }

  /** 只改写抖音播放接口的 ratio 参数；直链 mp4 等其他地址原样返回 */
  private static withRatio(url: string, ratio: string): string {
    const re: RegExp = /([?&])ratio=[^&]*/;
    if (re.test(url)) {
      return url.replace(re, `$1ratio=${ratio}`);
    }
    const sep: string = url.indexOf('?') >= 0 ? '&' : '?';
    return `${url}${sep}ratio=${ratio}`;
  }

  /** 从播放地址的 ratio 参数推导下载期展示标签；最高画质无法预知实际分辨率，返回空串 */
  private static qualityLabelFromUrl(url: string): string {
    if (url.indexOf('ratio=1080p') >= 0) {
      return '1080P';
    }
    if (url.indexOf('ratio=720p') >= 0) {
      return '720P';
    }
    return '';
  }

  /**
   * 按画质设置生成候选地址：
   * 最高 → 2160p/1080p/720p；1080P → 1080p/720p；720P 只请求 720p（不向上回退）。
   * 服务端对超高请求会自动返回该视频的最高可用版本。
   */
  private static buildVideoCandidates(baseUrl: string, quality: VideoQuality): string[] {
    const out: string[] = [];
    if (baseUrl === '') {
      return out;
    }
    if (baseUrl.indexOf('/aweme/v1/play') < 0) {
      out.push(baseUrl);
      return out;
    }
    let ratios: string[] = [];
    switch (quality) {
      case VideoQuality.P720:
        ratios = ['720p'];
        break;
      case VideoQuality.P1080:
        ratios = ['1080p', '720p'];
        break;
      default:
        ratios = ['2160p', '1080p', '720p'];
        break;
    }
    for (let i = 0; i < ratios.length; i++) {
      const u: string = DownloadService.withRatio(baseUrl, ratios[i]);
      if (out.indexOf(u) < 0) {
        out.push(u);
      }
    }
    return out;
  }

  private static normalizeQuality(v: string): VideoQuality {
    if (v === VideoQuality.P1080) {
      return VideoQuality.P1080;
    }
    if (v === VideoQuality.P720) {
      return VideoQuality.P720;
    }
    return VideoQuality.HIGHEST;
  }

  private static buildDirectMedia(url: string): ParsedMedia {
    const media: ParsedMedia = {
      kind: MediaKind.VIDEO,
      awemeId: '',
      title: '直链视频',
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

  /** request 下载任务的失败错误码（ERROR_* 常量）→ 可读中文 */
  private static mapDownloadCode(code: number): string {
    switch (code) {
      case 0:
        return '断点续传失败，请重新下载';
      case 1:
        return '存储设备不可用，请检查存储后重试';
      case 2:
        return '文件已存在，请删除后重试';
      case 3:
        return MSG_DISK;
      case 4:
        return MSG_NETWORK;
      case 5:
        return '存储空间不足，请清理后重试';
      case 6:
        return '下载跳转次数过多，请稍后重试';
      case 7:
        return MSG_REFUSED;
      case 8:
        return '视频源暂时不可用，请稍后重试';
      case 9:
        return '网络未连接，请检查网络后重试';
      case 10:
        return '当前网络类型不支持下载，请切换网络后重试';
      default:
        return MSG_NETWORK;
    }
  }

  /** downloadFile 建任务阶段的 BusinessError → 可读中文 */
  private static mapCreateError(e: Object): string {
    let code: number = -1;
    const be: BusinessError = e as BusinessError;
    if (typeof be.code === 'number') {
      code = be.code as number;
    }
    switch (code) {
      case 13400001:
        return MSG_DISK;
      case 13400002:
        return MSG_PATH;
      case 13400003:
        return MSG_SERVICE;
      case 401:
        return MSG_PARAM;
      default:
        return MSG_NETWORK;
    }
  }
}
