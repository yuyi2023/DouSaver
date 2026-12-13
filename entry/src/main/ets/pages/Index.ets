import { bundleManager, common } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { createTaskFromMedia, DownloadTask, MediaKind, ParsedMedia, TaskStatus, VideoQuality } from '../model/TaskModels';
import { DownloadService, TaskListener } from '../service/DownloadService';
import { SaveItem } from '../service/AlbumSaver';
import { ExtractResult, extractTargets, LinkParser, ParserError } from '../service/LinkParser';
import { AlbumSaveButton } from '../view/AlbumSaveButton';

// ============================================================
// 一、视觉常量（深色主题）
// ============================================================
const COLOR_BG: string = '#0E0E12';
const COLOR_CARD: string = '#1A1A22';
const COLOR_INPUT: string = '#20202A';
const COLOR_CHIP: string = '#242430';
const COLOR_LINE: string = '#2A2A36';
const COLOR_PRIMARY: string = '#FE2C55';
const COLOR_ACCENT: string = '#25F4EE';
const COLOR_WARN: string = '#FF9F0A';
const COLOR_TEXT: string = '#FFFFFF';
const COLOR_SUB: string = '#8A8A99';
const COLOR_HINT: string = '#5C5C6E';

const ROW_GAP: number = 12;
const TOOL_ROW_GAP: number = 8;
/** UI 进度刷新节流窗口（ms）；DownloadService 内部已按 300ms 节流 */
const FLUSH_INTERVAL_MS: number = 250;
const CONCURRENCY_OPTIONS: number[] = [1, 2, 3, 4];

interface QualityOption {
  value: VideoQuality;
  label: string;
}

const QUALITY_OPTIONS: QualityOption[] = [
  { value: VideoQuality.HIGHEST, label: '最高' },
  { value: VideoQuality.P1080, label: '1080P' },
  { value: VideoQuality.P720, label: '720P' }
];

// ============================================================
// 二、纯函数工具
// ============================================================
function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

/** 毫秒 → mm:ss（超过 1 小时为 h:mm:ss） */
function formatDuration(ms: number): string {
  if (ms <= 0) {
    return '00:00';
  }
  const total: number = Math.floor(ms / 1000);
  const h: number = Math.floor(total / 3600);
  const m: number = Math.floor((total % 3600) / 60);
  const s: number = total % 60;
  if (h > 0) {
    return `${h}:${pad2(m)}:${pad2(s)}`;
  }
  return `${pad2(m)}:${pad2(s)}`;
}

function formatMB(bytes: number): string {
  if (bytes <= 0) {
    return '0 MB';
  }
  const mb: number = bytes / (1024 * 1024);
  if (mb >= 100) {
    return `${Math.round(mb)} MB`;
  }
  return `${mb.toFixed(1)} MB`;
}

function statusText(task: DownloadTask): string {
  const base: string = baseStatusText(task);
  if (task.kind === MediaKind.IMAGES && task.mediaCount > 0) {
    return `${base} · 图集 ${task.mediaCount} 张`;
  }
  return base;
}

function baseStatusText(task: DownloadTask): string {
  switch (task.status) {
    case TaskStatus.PENDING:
      return '等待中';
    case TaskStatus.PARSING:
      return '解析中';
    case TaskStatus.QUEUED:
      return '排队中';
    case TaskStatus.DOWNLOADING:
      return `下载中 ${task.progress}%（${formatMB(task.receivedBytes)}）`;
    case TaskStatus.DONE:
      return task.savedToAlbum ? '已保存到相册' : '已完成';
    case TaskStatus.PAUSED:
      return '已暂停';
    case TaskStatus.INTERRUPTED:
      return '已中断';
    case TaskStatus.FAILED:
      return task.errorMsg === '' ? '下载失败' : `失败：${task.errorMsg}`;
    default:
      return '';
  }
}

function statusColor(task: DownloadTask): string {
  switch (task.status) {
    case TaskStatus.FAILED:
      return COLOR_WARN;
    case TaskStatus.DONE:
      return task.savedToAlbum ? COLOR_ACCENT : COLOR_TEXT;
    case TaskStatus.DOWNLOADING:
      return COLOR_ACCENT;
    case TaskStatus.PAUSED:
    case TaskStatus.INTERRUPTED:
      return COLOR_SUB;
    default:
      return COLOR_SUB;
  }
}

/** 状态文案的底色（与状态色同色系的低透明度） */
function statusChipBg(task: DownloadTask): string {
  switch (task.status) {
    case TaskStatus.FAILED:
      return '#1FFF9F0A';
    case TaskStatus.DOWNLOADING:
    case TaskStatus.DONE:
      return '#1F25F4EE';
    default:
      return COLOR_CHIP;
  }
}

/** 已传输 / 总大小（总量未知时返回空串不展示） */
function sizeText(task: DownloadTask): string {
  if (task.totalBytes <= 0) {
    return '';
  }
  if (task.status === TaskStatus.DONE) {
    return formatMB(task.totalBytes);
  }
  if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.PAUSED ||
    task.status === TaskStatus.INTERRUPTED) {
    return `${formatMB(task.receivedBytes)} / ${formatMB(task.totalBytes)}`;
  }
  return '';
}

/** 附加信息行：画质 · 视频时长 · 文件大小 */
function metaText(task: DownloadTask): string {
  const parts: string[] = [];
  if (task.quality !== '') {
    parts.push(task.quality);
  } else if (task.kind === MediaKind.VIDEO && task.status === TaskStatus.DOWNLOADING) {
    parts.push('画质检测中');
  }
  if (task.kind === MediaKind.VIDEO && task.durationMs > 0) {
    parts.push(formatDuration(task.durationMs));
  }
  const size: string = sizeText(task);
  if (size !== '') {
    parts.push(size);
  }
  return parts.join(' · ');
}

function kindLabel(media: ParsedMedia): string {
  if (media.kind === MediaKind.IMAGES) {
    return `图集 ${media.imageUrls.length} 张`;
  }
  return '视频';
}

/** 解析异常 → 中文文案（ParserError 的 message 直接透出） */
function parserErrorText(e: Object): string {
  if (e instanceof ParserError) {
    const pe: ParserError = e as ParserError;
    if (pe.message !== '') {
      return pe.message;
    }
  }
  const be: BusinessError = e as BusinessError;
  if (typeof be.message === 'string') {
    const msg: string = be.message as string;
    if (msg !== '') {
      return msg;
    }
  }
  return '解析失败，请稍后重试';
}

/** 本批解析结果里是否已有同一作品（短链与展开后的分享页可能指向同一个 awemeId） */
function isBatchDuplicate(list: ParsedMedia[], media: ParsedMedia): boolean {
  for (let i = 0; i < list.length; i++) {
    const item: ParsedMedia = list[i];
    if (media.awemeId !== '') {
      if (item.awemeId === media.awemeId) {
        return true;
      }
    } else if (media.sourceUrl !== '' && item.sourceUrl === media.sourceUrl) {
      return true;
    }
  }
  return false;
}

// ============================================================
// 三、首页
// ============================================================
@Entry
@Component
struct Index {
  @State inputText: string = '';
  @State parsing: boolean = false;
  @State media: ParsedMedia | null = null;
  @State coverFailed: boolean = false;
  @State tasks: DownloadTask[] = [];
  @State showSettings: boolean = false;
  @State concurrency: number = 2;
  /** 视频画质偏好 */
  @State quality: VideoQuality = VideoQuality.HIGHEST;
  /** 本轮解析成功入队的数量（结果卡文案用） */
  @State lastAddedCount: number = 0;
  /** 从 bundle 信息动态读取，避免硬编码版本号 */
  @State versionName: string = '';
  @State notifyEnabled: boolean = true;
  /** 分享唤起入口：EntryAbility 写入，任何来源的变更都能触发（含热启动） */
  @StorageLink('sharedText') @Watch('onSharedTextChanged') sharedText: string = '';
  /** 沉浸式布局下自己补的安全区内边距（状态栏 / 底部导航条） */
  @State insetTop: number = 0;
  @State insetBottom: number = 0;

  private service: DownloadService = DownloadService.getInstance();
  private flushTimer: number = -1;
  private dirty: boolean = false;
  /** DownloadService 是否已初始化完成，未完成前不触发解析 */
  private ready: boolean = false;
  /** 初始化期间收到的分享文本，待 init 完成后解析 */
  private pendingShare: string = '';
  /** 剪贴板只在本次启动自动识别一次，避免反复触发系统隐私提示 */
  private autoPasteTried: boolean = false;
  /** 稳定引用：重复 subscribe / unsubscribe 幂等 */
  private listener: TaskListener = (task: DownloadTask) => {
    this.markDirty();
  };

  // ---------------- 生命周期 ----------------

  aboutToAppear(): void {
    this.start();
  }

  onPageShow(): void {
    // 从播放页返回时刷新（init/subscribe 均为幂等）
    this.start();
  }

  aboutToDisappear(): void {
    this.service.unsubscribe(this.listener);
    if (this.flushTimer !== -1) {
      clearTimeout(this.flushTimer);
      this.flushTimer = -1;
    }
  }

  private start(): void {
    this.bootstrap().catch(() => {
      this.toastMsg('初始化失败，请重启应用');
    });
  }

  private async bootstrap(): Promise<void> {
    const ctx: common.UIAbilityContext | null = this.abilityContext();
    if (ctx === null) {
      return;
    }
    await this.service.init(ctx);
    this.service.subscribe(this.listener);
    this.concurrency = this.service.getConcurrency();
    this.notifyEnabled = this.service.getNotifyEnabled();
    this.quality = this.service.getQuality();
    this.readVersion();
    this.tasks = this.service.getTasks();
    this.ready = true;
    this.applyInsets().catch(() => {
    });
    const pending: string = this.pendingShare;
    this.pendingShare = '';
    if (pending !== '') {
      this.inputText = pending;
      await this.doParse();
      return;
    }
    await this.consumeSharedText();
    this.tryAutoPaste();
  }

  /** 版本号从 bundle 信息读取，读取失败回退到当前版本 */
  private readVersion(): void {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.versionName = info.versionName;
    } catch (e) {
      this.versionName = '1.1.0';
    }
    if (this.versionName === '') {
      this.versionName = '1.1.0';
    }
  }

  /** 冷启动时若剪贴板里有抖音链接，自动回填输入框（只回填，不自动解析） */
  private tryAutoPaste(): void {
    if (this.autoPasteTried || this.inputText.trim() !== '') {
      return;
    }
    this.autoPasteTried = true;
    try {
      const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      board.getData().then((data: pasteboard.PasteData) => {
        const text: string = data.getPrimaryText();
        if (text === undefined || text === null || text.length === 0) {
          return;
        }
        if (this.inputText.trim() !== '') {
          return;
        }
        if (extractTargets(text).length === 0) {
          return;
        }
        this.inputText = text;
        this.toastMsg('已识别剪贴板中的抖音链接');
      }).catch(() => {
        // 读取剪贴板失败不打扰用户
      });
    } catch (e) {
      // 同上
    }
  }

  /** 分享唤起（Task 8 会写入 AppStorage.sharedText） */
  private async consumeSharedText(): Promise<void> {
    const shared: string | undefined = AppStorage.get<string>('sharedText');
    if (shared === undefined || shared.trim().length === 0) {
      return;
    }
    AppStorage.setOrCreate<string>('sharedText', '');
    this.inputText = shared;
    await this.doParse();
  }

  /** 热启动：应用已在前台时 onPageShow 不会回调，这里靠 @StorageLink 监听增量 */
  private onSharedTextChanged(): void {
    const shared: string = this.sharedText;
    if (shared === undefined || shared === null || shared.trim().length === 0) {
      return;
    }
    this.sharedText = '';
    if (!this.ready) {
      this.pendingShare = shared;
      return;
    }
    this.inputText = shared;
    this.doParse().catch(() => {
      this.toastMsg('解析失败，请稍后重试');
    });
  }

  private abilityContext(): common.UIAbilityContext | null {
    const ctx: common.Context | undefined = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return null;
    }
    return ctx as common.UIAbilityContext;
  }

  /** 沉浸式：内容铺到状态栏与底部导航条下面，自己按避让区留出安全边距 */
  private async applyInsets(): Promise<void> {
    try {
      const ctx: common.UIAbilityContext | null = this.abilityContext();
      if (ctx === null) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx);
      const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      this.insetTop = px2vp(sys.topRect.height);
      const nav: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      this.insetBottom = px2vp(nav.bottomRect.height);
    } catch (e) {
      // 拿不到避让区时退回默认内边距，不影响功能
      this.insetTop = 0;
      this.insetBottom = 0;
    }
  }

  private toastMsg(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1800 });
    } catch (e) {
      // 提示失败不阻断业务
    }
  }

  /** 收起软键盘（点击解析或任务操作时调用） */
  private hideKeyboard(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) {
      // 键盘未弹出或取焦失败时忽略
    }
  }

  // ---------------- 任务刷新（节流） ----------------

  private markDirty(): void {
    if (this.flushTimer !== -1) {
      this.dirty = true;
      return;
    }
    this.dirty = false;
    const next: DownloadTask[] = this.service.getTasks();
    if (next.length !== this.tasks.length) {
      // 只有增删任务时做插入/移除动效，进度刷新直接赋值避免卡顿
      this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
        this.tasks = next;
      });
    } else {
      this.tasks = next;
    }
    this.flushTimer = setTimeout(() => {
      this.flushTimer = -1;
      if (this.dirty) {
        this.markDirty();
      }
    }, FLUSH_INTERVAL_MS);
  }

  private syncTasks(): void {
    this.tasks = this.service.getTasks();
  }

  // ---------------- 解析 ----------------

  private async doParse(): Promise<void> {
    this.hideKeyboard();
    const text: string = this.inputText.trim();
    if (text.length === 0) {
      this.toastMsg('请先粘贴抖音分享链接');
      return;
    }
    if (this.parsing) {
      return;
    }
    this.parsing = true;
    try {
      const targets: ExtractResult[] = extractTargets(text);
      if (targets.length === 0) {
        this.toastMsg('没有找到抖音作品链接，请粘贴完整的分享文本或链接');
        return;
      }
      const newTasks: DownloadTask[] = [];
      const newMedia: ParsedMedia[] = [];
      let dupCount: number = 0;
      let failCount: number = 0;
      let firstMedia: ParsedMedia | null = null;
      let firstError: Object | null = null;
      // 串行解析，避免对抖音并发请求被限流
      for (let i = 0; i < targets.length; i++) {
        try {
          const media: ParsedMedia = await LinkParser.parseTarget(targets[i]);
          if (this.service.findActiveDuplicate(media) !== null || isBatchDuplicate(newMedia, media)) {
            dupCount++;
            continue;
          }
          newMedia.push(media);
          newTasks.push(createTaskFromMedia(media));
          if (firstMedia === null) {
            firstMedia = media;
          }
        } catch (e) {
          failCount++;
          if (firstError === null) {
            firstError = e;
          }
        }
      }
      if (newTasks.length > 0) {
        this.service.enqueue(newTasks, newMedia);
        this.syncTasks();
        this.lastAddedCount = newTasks.length;
      }
      if (firstMedia !== null) {
        this.media = firstMedia;
        this.coverFailed = false;
      }
      this.toastMsg(this.parseSummary(newTasks.length, dupCount, failCount, firstError));
    } finally {
      this.parsing = false;
    }
  }

  /** 批量解析结果汇总文案 */
  private parseSummary(added: number, dup: number, fail: number, firstError: Object | null): string {
    if (added > 0) {
      let msg: string = added > 1 ? `已加入 ${added} 个下载任务` : '已加入下载队列';
      if (dup > 0) {
        msg = `${msg}，${dup} 个已在队列`;
      }
      if (fail > 0) {
        msg = `${msg}，${fail} 个解析失败`;
      }
      return msg;
    }
    if (dup > 0) {
      return dup > 1 ? `这 ${dup} 个作品已在队列` : '该作品已在队列中';
    }
    if (firstError !== null) {
      return parserErrorText(firstError);
    }
    return '解析失败，请稍后重试';
  }

  private doPaste(): void {
    try {
      const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      board.getData().then((data: pasteboard.PasteData) => {
        const text: string = data.getPrimaryText();
        if (text !== undefined && text !== null && text.length > 0) {
          this.inputText = text;
          this.toastMsg('已粘贴');
        } else {
          this.toastMsg('剪贴板里没有文字');
        }
      }).catch(() => {
        this.toastMsg('读取剪贴板失败');
      });
    } catch (e) {
      this.toastMsg('读取剪贴板失败');
    }
  }

  private clearResult(): void {
    this.inputText = '';
    this.media = null;
    this.coverFailed = false;
    this.lastAddedCount = 0;
  }

  /** 头部副标题：有任务时展示任务数与待保存数 */
  private headerSubtitle(): string {
    if (this.tasks.length === 0) {
      return '粘贴链接，存到相册';
    }
    return `${this.tasks.length} 个任务 · ${this.pendingSaveCount()} 项待保存`;
  }

  private pendingSaveCount(): number {
    let count: number = 0;
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status === TaskStatus.DONE && !t.savedToAlbum) {
        count++;
      }
    }
    return count;
  }

  // ---------------- 任务操作 ----------------

  private pauseTask(id: string): void {
    this.hideKeyboard();
    this.service.pauseTask(id).then(() => {
      this.syncTasks();
      this.toastMsg('已暂停');
    }).catch(() => {
      this.toastMsg('暂停失败，请稍后重试');
    });
  }

  private resumeTask(id: string): void {
    this.hideKeyboard();
    this.service.resumeTask(id).then(() => {
      this.syncTasks();
      this.toastMsg('已继续下载');
    }).catch(() => {
      this.toastMsg('继续下载失败，请稍后重试');
    });
  }

  private retryTask(id: string): void {
    this.hideKeyboard();
    this.service.retryTask(id);
    this.syncTasks();
    this.toastMsg('已重新加入队列');
  }

  private removeTask(id: string): void {
    this.hideKeyboard();
    this.service.removeTask(id).then(() => {
      this.syncTasks();
      this.toastMsg('已删除');
    }).catch(() => {
      this.toastMsg('删除失败，请稍后重试');
    });
  }

  private markSaved(id: string): void {
    this.service.markSavedToAlbum(id).then(() => {
      this.toastMsg('已保存到相册');
    }).catch(() => {
      this.toastMsg('已保存到相册');
    });
  }

  private openPlayer(task: DownloadTask): void {
    this.hideKeyboard();
    if (task.filePaths.length === 0) {
      this.toastMsg('文件不存在，请重新下载');
      return;
    }
    const params: Record<string, Object> = {
      'filePath': task.filePaths[0],
      'title': task.title
    };
    this.getUIContext().getRouter().pushUrl({ url: 'pages/Player', params: params }).catch(() => {
      this.toastMsg('打开播放器失败');
    });
  }

  /** 批量保存项：已完成且未保存到相册的全部任务（视频 1 条，图集展开成多张） */
  private batchItems(): SaveItem[] {
    const items: SaveItem[] = [];
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status !== TaskStatus.DONE || t.savedToAlbum) {
        continue;
      }
      const isVideo: boolean = t.kind === MediaKind.VIDEO;
      const multi: boolean = !isVideo && t.filePaths.length > 1;
      for (let j = 0; j < t.filePaths.length; j++) {
        const title: string = multi ? `${t.title}_${j + 1}` : t.title;
        items.push({ path: t.filePaths[j], isVideo: isVideo, title: title });
      }
    }
    return items;
  }

  /** 只有「该任务的全部文件都成功写入」才标记已保存，避免部分失败被误标 */
  private onBatchSaved(savedPaths: string[]): void {
    const savedIds: string[] = [];
    let failedCount: number = 0;
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status !== TaskStatus.DONE || t.savedToAlbum || t.filePaths.length === 0) {
        continue;
      }
      let allSaved: boolean = true;
      for (let j = 0; j < t.filePaths.length; j++) {
        if (savedPaths.indexOf(t.filePaths[j]) < 0) {
          allSaved = false;
          break;
        }
      }
      if (allSaved) {
        savedIds.push(t.id);
      } else {
        failedCount++;
      }
    }
    for (let i = 0; i < savedIds.length; i++) {
      this.service.markSavedToAlbum(savedIds[i]).catch(() => {
        // 单条落盘失败不影响其余
      });
    }
    this.syncTasks();
    if (failedCount > 0) {
      this.toastMsg(`已保存 ${savedPaths.length} 项，${failedCount} 项失败，可重试`);
      return;
    }
    this.toastMsg(`已保存 ${savedPaths.length} 项`);
  }

  // ---------------- 设置 ----------------

  private setConcurrency(n: number): void {
    if (this.concurrency === n) {
      return;
    }
    this.service.setConcurrency(n);
    this.concurrency = this.service.getConcurrency();
    this.toastMsg(`并发下载已设为 ${this.concurrency}`);
  }

  private setQuality(q: VideoQuality): void {
    if (this.quality === q) {
      return;
    }
    this.service.setQuality(q);
    this.quality = this.service.getQuality();
    let label: string = '最高';
    if (q === VideoQuality.P1080) {
      label = '1080P';
    } else if (q === VideoQuality.P720) {
      label = '720P';
    }
    this.toastMsg(`视频画质已设为${label}`);
  }

  private confirmClearFinished(): void {
    this.hideKeyboard();
    this.getUIContext().showAlertDialog({
      title: '清理已完成任务',
      message: '将删除所有已完成与失败任务及其本地文件，已保存到相册的内容不受影响。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '清理',
        fontColor: COLOR_PRIMARY,
        action: () => {
          this.clearFinished();
        }
      }
    });
  }

  private clearFinished(): void {
    this.service.clearFinished().then(() => {
      this.syncTasks();
      this.toastMsg('已清理');
    }).catch(() => {
      this.toastMsg('清理失败，请稍后重试');
    });
  }

  // ============================================================
  // 四、视图
  // ============================================================

  @Builder
  HeaderBar() {
    Row() {
      Column() {
        Text('抖存')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor(COLOR_TEXT)
        Text(this.headerSubtitle())
          .fontSize(12)
          .fontColor(COLOR_SUB)
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Text('设置')
        .fontSize(13)
        .fontColor(COLOR_SUB)
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .borderRadius(16)
        .backgroundColor(COLOR_CARD)
        .onClick(() => {
          this.hideKeyboard();
          this.showSettings = true;
        })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 10, bottom: 10 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  InputCard() {
    Column() {
      TextArea({ text: this.inputText, placeholder: '粘贴抖音分享链接或整段口令…' })
        .width('100%')
        .height(140)
        .fontSize(14)
        .fontColor(COLOR_TEXT)
        .placeholderColor(COLOR_HINT)
        .caretColor(COLOR_PRIMARY)
        .backgroundColor(COLOR_INPUT)
        .borderRadius(12)
        .padding(12)
        .onChange((value: string) => {
          this.inputText = value;
        })

      Row() {
        Text('粘贴')
          .fontSize(13)
          .fontColor(COLOR_ACCENT)
          .padding({ left: 2, right: 16, top: 8, bottom: 8 })
          .onClick(() => {
            this.doPaste();
          })
        Text('清空')
          .fontSize(13)
          .fontColor(COLOR_SUB)
          .padding({ left: 2, right: 8, top: 8, bottom: 8 })
          .onClick(() => {
            this.inputText = '';
          })
        Blank()

        Row() {
          if (this.parsing) {
            LoadingProgress()
              .width(16)
              .height(16)
              .color(COLOR_TEXT)
            Text('解析中…')
              .fontSize(14)
              .fontColor(COLOR_TEXT)
              .margin({ left: 6 })
          } else {
            Text('解析并下载')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(COLOR_TEXT)
          }
        }
        .height(40)
        .padding({ left: 20, right: 20 })
        .borderRadius(20)
        .backgroundColor(this.parsing ? '#3A3A48' : COLOR_PRIMARY)
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.Center)
        .enabled(!this.parsing)
        .onClick(() => {
          this.doParse().catch(() => {
            this.toastMsg('解析失败，请稍后重试');
          });
        })
      }
      .width('100%')
      .margin({ top: 10 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(14)
    .backgroundColor(COLOR_CARD)
    .borderRadius(16)
  }

  @Builder
  Badge(label: string, color: string) {
    Text(label)
      .fontSize(10)
      .fontColor(color)
      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
      .borderRadius(6)
      .border({ width: 1, color: color })
  }

  @Builder
  ResultCard(m: ParsedMedia) {
    Column() {
      Row() {
        if (m.coverUrl === '' || this.coverFailed) {
          Column() {
            Text('封面')
              .fontSize(11)
              .fontColor(COLOR_HINT)
          }
          .width(96)
          .height(128)
          .borderRadius(12)
          .backgroundColor(COLOR_INPUT)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        } else {
          Image(m.coverUrl)
            .width(96)
            .height(128)
            .borderRadius(12)
            .objectFit(ImageFit.Cover)
            .onError(() => {
              this.coverFailed = true;
            })
        }

        Column() {
          Text(m.title === '' ? '抖音作品' : m.title)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(COLOR_TEXT)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Text(m.author === '' ? '未知作者' : `@${m.author}`)
            .fontSize(12)
            .fontColor(COLOR_SUB)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ top: 6 })

          if (m.durationMs > 0) {
            Text(formatDuration(m.durationMs))
              .fontSize(11)
              .fontColor(COLOR_SUB)
              .margin({ top: 6 })
          }

          Row({ space: 6 }) {
            this.Badge(kindLabel(m), COLOR_SUB)
            if (m.kind === MediaKind.VIDEO) {
              this.Badge(m.hasWatermark ? '带水印' : '无水印', m.hasWatermark ? COLOR_WARN : COLOR_ACCENT)
            }
          }
          .margin({ top: 8 })
        }
        .layoutWeight(1)
        .margin({ left: 12 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Row() {
        Text(this.lastAddedCount > 1 ? `已加入 ${this.lastAddedCount} 个下载任务` : '已加入队列')
          .fontSize(12)
          .fontColor(COLOR_ACCENT)
        Blank()
        Text('再下一条')
          .fontSize(12)
          .fontColor(COLOR_TEXT)
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(14)
          .backgroundColor(COLOR_CHIP)
          .onClick(() => {
            this.clearResult();
          })
      }
      .width('100%')
      .margin({ top: 12 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(14)
    .backgroundColor(COLOR_CARD)
    .borderRadius(16)
  }

  @Builder
  ToolRow() {
    Row() {
      AlbumSaveButton({
        ctx: this.abilityContext(),
        isVideo: false,
        title: '抖存',
        alreadySaved: false,
        mixedItems: this.batchItems(),
        onSaved: (savedPaths: string[]) => {
          this.onBatchSaved(savedPaths);
        },
        onFailed: (msg: string) => {
          this.toastMsg(msg);
        }
      })
      Blank()

      Text('清空已完成')
        .fontSize(12)
        .fontColor(COLOR_SUB)
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
        .borderRadius(12)
        .backgroundColor(COLOR_CARD)
        .onClick(() => {
          this.confirmClearFinished();
        })
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  TaskCard(task: DownloadTask) {
    Column() {
      Row() {
        if (task.coverUrl === '') {
          Column() {
            Text('封面')
              .fontSize(10)
              .fontColor(COLOR_HINT)
          }
          .width(56)
          .height(76)
          .borderRadius(10)
          .backgroundColor(COLOR_INPUT)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        } else {
          Image(task.coverUrl)
            .width(56)
            .height(76)
            .borderRadius(10)
            .objectFit(ImageFit.Cover)
            .backgroundColor(COLOR_INPUT)
        }

        Column() {
          Row() {
            Text(task.title === '' ? '抖音作品' : task.title)
              .fontSize(14)
              .fontColor(COLOR_TEXT)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            if (task.savedToAlbum) {
              Text('已存相册')
                .fontSize(9)
                .fontColor(COLOR_ACCENT)
                .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                .borderRadius(4)
                .border({ width: 1, color: COLOR_ACCENT })
                .margin({ left: 6 })
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Row() {
            Text(statusText(task))
              .fontSize(11)
              .fontColor(statusColor(task))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor(statusChipBg(task))
              .constraintSize({ maxWidth: '100%' })
          }
          .width('100%')
          .margin({ top: 4 })

          if (metaText(task) !== '') {
            Text(metaText(task))
              .fontSize(11)
              .fontColor(COLOR_HINT)
              .margin({ top: 3 })
          }

          if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
            Progress({ value: task.progress, total: 100, type: ProgressType.Linear })
              .width('100%')
              .height(4)
              .color(COLOR_PRIMARY)
              .backgroundColor(COLOR_LINE)
              .margin({ top: 6 })
          }
        }
        .layoutWeight(1)
        .margin({ left: 10 })
        .alignItems(HorizontalAlign.Start)

        Column({ space: 6 }) {
          if (task.status === TaskStatus.DOWNLOADING || task.status === TaskStatus.QUEUED) {
            Text('暂停')
              .fontSize(12)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(12)
              .backgroundColor(COLOR_CHIP)
              .onClick(() => {
                this.pauseTask(task.id);
              })
          } else if (task.status === TaskStatus.PAUSED || task.status === TaskStatus.INTERRUPTED) {
            Text('继续')
              .fontSize(12)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(12)
              .backgroundColor(COLOR_CHIP)
              .onClick(() => {
                this.resumeTask(task.id);
              })
          } else if (task.status === TaskStatus.FAILED) {
            Text('重试')
              .fontSize(12)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(12)
              .backgroundColor(COLOR_CHIP)
              .onClick(() => {
                this.retryTask(task.id);
              })
          } else if (task.status === TaskStatus.DONE && task.kind === MediaKind.VIDEO) {
            Text('播放')
              .fontSize(12)
              .fontColor(COLOR_ACCENT)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(12)
              .backgroundColor(COLOR_CHIP)
              .onClick(() => {
                this.openPlayer(task);
              })
          }

          Text('删除')
            .fontSize(12)
            .fontColor(COLOR_SUB)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .borderRadius(12)
            .backgroundColor(COLOR_CHIP)
            .onClick(() => {
              this.removeTask(task.id);
            })
        }
        .margin({ left: 8 })
        .alignItems(HorizontalAlign.End)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      if (task.status === TaskStatus.DONE && task.filePaths.length > 0) {
        Row() {
          Blank()
          AlbumSaveButton({
            ctx: this.abilityContext(),
            filePaths: task.filePaths,
            isVideo: task.kind === MediaKind.VIDEO,
            title: task.title,
            alreadySaved: task.savedToAlbum,
            onSaved: (savedPaths: string[]) => {
              this.markSaved(task.id);
            },
            onFailed: (msg: string) => {
              this.toastMsg(msg);
            }
          })
        }
        .width('100%')
        .margin({ top: 10 })
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor(COLOR_CARD)
    .borderRadius(16)
  }

  @Builder
  StepRow(index: string, text: string) {
    Row() {
      Text(index)
        .fontSize(12)
        .fontColor(COLOR_PRIMARY)
        .width(22)
      Text(text)
        .fontSize(12)
        .fontColor(COLOR_SUB)
        .layoutWeight(1)
    }
    .width('100%')
    .margin({ top: 12 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  EmptyState() {
    Column() {
      Text('还没有下载任务')
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(COLOR_TEXT)
      this.StepRow('①', '在抖音复制作品分享链接')
      this.StepRow('②', '粘贴到上方输入框')
      this.StepRow('③', '点「解析并下载」，完成后一键存相册')
      Text('支持视频与图集，下载后可一键保存到相册')
        .fontSize(11)
        .fontColor(COLOR_HINT)
        .margin({ top: 16 })
    }
    .width('100%')
    .height(280)
    .padding({ left: 28, right: 28 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(COLOR_CARD)
    .borderRadius(16)
  }

  @Builder
  SettingsSheet() {
    Scroll() {
      Column() {
        Row() {
          Text('设置')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(COLOR_TEXT)
          Blank()
          Text('完成')
            .fontSize(14)
            .fontColor(COLOR_PRIMARY)
            .padding({ left: 10, top: 4, bottom: 4 })
            .onClick(() => {
              this.showSettings = false;
            })
        }
        .width('100%')
        .margin({ top: 4, bottom: 20 })

        Text('视频画质')
          .fontSize(13)
          .fontColor(COLOR_SUB)

        Row({ space: TOOL_ROW_GAP }) {
          ForEach(QUALITY_OPTIONS, (opt: QualityOption) => {
            Text(opt.label)
              .fontSize(14)
              .fontWeight(this.quality === opt.value ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(this.quality === opt.value ? COLOR_TEXT : COLOR_SUB)
              .layoutWeight(1)
              .height(38)
              .textAlign(TextAlign.Center)
              .borderRadius(10)
              .backgroundColor(this.quality === opt.value ? COLOR_PRIMARY : COLOR_CHIP)
              .onClick(() => {
                this.setQuality(opt.value);
              })
          }, (opt: QualityOption) => opt.value)
        }
        .width('100%')
        .margin({ top: 10 })

        Text('仅影响视频；清晰度越高文件越大，平台无对应清晰度时自动回退')
          .fontSize(11)
          .fontColor(COLOR_HINT)
          .margin({ top: 8 })

        Text('并发下载')
          .fontSize(13)
          .fontColor(COLOR_SUB)
          .margin({ top: 20 })

      Row({ space: TOOL_ROW_GAP }) {
        ForEach(CONCURRENCY_OPTIONS, (n: number) => {
          Text(`${n}`)
            .fontSize(14)
            .fontWeight(this.concurrency === n ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.concurrency === n ? COLOR_TEXT : COLOR_SUB)
            .layoutWeight(1)
            .height(38)
            .textAlign(TextAlign.Center)
            .borderRadius(10)
            .backgroundColor(this.concurrency === n ? COLOR_PRIMARY : COLOR_CHIP)
            .onClick(() => {
              this.setConcurrency(n);
            })
        }, (n: number) => `${n}`)
      }
      .width('100%')
      .margin({ top: 10 })

      Text('同时进行的下载任务数量，数值越大越占带宽')
        .fontSize(11)
        .fontColor(COLOR_HINT)
        .margin({ top: 8 })

      Row() {
        Column() {
          Text('下载完成通知')
            .fontSize(14)
            .fontColor(COLOR_TEXT)
          Text('应用在后台时，下载完成或失败发送系统通知')
            .fontSize(11)
            .fontColor(COLOR_HINT)
            .margin({ top: 4 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.notifyEnabled })
          .selectedColor(COLOR_PRIMARY)
          .onChange((isOn: boolean) => {
            this.service.setNotifyEnabled(isOn);
            this.notifyEnabled = isOn;
          })
      }
      .width('100%')
      .margin({ top: 20 })
      .alignItems(VerticalAlign.Center)

      Divider()
        .color(COLOR_LINE)
        .margin({ top: 20, bottom: 16 })

      Row() {
        Column() {
          Text('清理已完成任务的文件')
            .fontSize(14)
            .fontColor(COLOR_TEXT)
          Text('删除已完成与失败任务的本地文件')
            .fontSize(11)
            .fontColor(COLOR_HINT)
            .margin({ top: 4 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text('清理')
          .fontSize(12)
          .fontColor(COLOR_PRIMARY)
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(14)
          .backgroundColor(COLOR_CHIP)
          .onClick(() => {
            this.confirmClearFinished();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Divider()
        .color(COLOR_LINE)
        .margin({ top: 16, bottom: 16 })

      Column() {
        Text('关于')
          .fontSize(13)
          .fontColor(COLOR_SUB)
        Text('抖存')
          .fontSize(14)
          .fontColor(COLOR_TEXT)
          .margin({ top: 10 })
        Text(`版本 ${this.versionName}`)
          .fontSize(12)
          .fontColor(COLOR_SUB)
          .margin({ top: 4 })
        Text('仅用于个人离线观看，请勿用于商业传播或侵犯他人权益。视频版权归原作者所有。')
          .fontSize(11)
          .fontColor(COLOR_HINT)
          .lineHeight(18)
          .margin({ top: 10 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 16, bottom: 20 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  build() {
    Column() {
      this.HeaderBar()

      List({ space: ROW_GAP }) {
        ListItem() {
          this.InputCard()
        }

        if (this.media !== null) {
          ListItem() {
            this.ResultCard(this.media as ParsedMedia)
          }
        }

        if (this.tasks.length > 0) {
          ListItem() {
            this.ToolRow()
          }
        }

        if (this.tasks.length === 0 && this.media === null) {
          ListItem() {
            this.EmptyState()
          }
        }

        ForEach(this.tasks, (task: DownloadTask) => {
          ListItem() {
            this.TaskCard(task)
          }
        }, (task: DownloadTask) =>
          `${task.id}_${task.status}_${task.progress}_${task.savedToAlbum}_${task.errorMsg}_${task.quality}`)
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 12 })
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.insetTop, bottom: this.insetBottom })
    .backgroundColor(COLOR_BG)
    .bindSheet($$this.showSettings, this.SettingsSheet(), {
      height: '70%',
      showClose: false,
      dragBar: true,
      backgroundColor: COLOR_CARD,
      preferType: SheetType.BOTTOM
    })
  }
}
