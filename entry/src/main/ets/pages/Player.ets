import { BusinessError } from '@kit.BasicServicesKit';
import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

// ============================================================
// 一、视觉常量（与首页保持一致）
// ============================================================
const COLOR_BG: string = '#0E0E12';
const COLOR_TEXT: string = '#FFFFFF';
const COLOR_SUB: string = '#8A8A99';
const COLOR_PRIMARY: string = '#FE2C55';
const COLOR_ACCENT: string = '#25F4EE';
const COLOR_LINE: string = '#2A2A36';
const COLOR_CHIP: string = '#242430';
const SURFACE_ID: string = 'dousaver_player';
const DEFAULT_ASPECT: number = 16 / 9;

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

/** 毫秒 → mm:ss（超过 1 小时为 h:mm:ss） */
function formatTime(ms: number): string {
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

// ============================================================
// 二、播放页
// ============================================================
@Entry
@Component
struct Player {
  @State videoTitle: string = '视频';
  @State playing: boolean = false;
  @State currentMs: number = 0;
  @State totalMs: number = 0;
  @State ready: boolean = false;
  @State aspect: number = DEFAULT_ASPECT;
  @State failed: boolean = false;
  /** 沉浸式布局下的安全区内边距 */
  @State insetTop: number = 0;
  @State insetBottom: number = 0;

  private filePath: string = '';
  private outputFile: fs.File | null = null;
  private avPlayer: media.AVPlayer | null = null;
  private controller: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private started: boolean = false;
  private released: boolean = false;
  private dragging: boolean = false;

  // ---------------- 生命周期 ----------------

  aboutToAppear(): void {
    this.applyInsets().catch(() => {
    });
    this.readParams();
    if (this.filePath === '') {
      this.bailOut('文件已清理，请重新下载');
      return;
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(this.filePath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      this.bailOut('文件已清理，请重新下载');
    }
  }

  aboutToDisappear(): void {
    this.release();
  }

  /** 沉浸式：按避让区给顶部/底部留安全边距，背景仍然铺满整屏 */
  private async applyInsets(): Promise<void> {
    try {
      const ctx: common.Context | undefined = this.getUIContext().getHostContext();
      if (ctx === undefined) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx as common.UIAbilityContext);
      const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      this.insetTop = px2vp(sys.topRect.height);
      const nav: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      this.insetBottom = px2vp(nav.bottomRect.height);
    } catch (e) {
      this.insetTop = 0;
      this.insetBottom = 0;
    }
  }

  onBackPress(): boolean {
    this.release();
    return false;
  }

  private readParams(): void {
    const raw: Object | undefined = this.getUIContext().getRouter().getParams();
    if (raw === undefined || raw === null) {
      return;
    }
    const rec: Record<string, Object> = raw as Record<string, Object>;
    const path: Object | undefined = rec['filePath'];
    if (typeof path === 'string') {
      this.filePath = path as string;
    }
    const title: Object | undefined = rec['title'];
    if (typeof title === 'string') {
      const t: string = title as string;
      if (t !== '') {
        this.videoTitle = t;
      }
    }
  }

  private toastMsg(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 1800 });
    } catch (e) {
      // 提示失败不阻断播放
    }
  }

  private bailOut(msg: string): void {
    this.failed = true;
    this.toastMsg(msg);
    // 生命周期内直接回退可能被路由忽略，延后一帧更稳
    setTimeout(() => {
      this.back();
    }, 0);
  }

  private back(): void {
    this.release();
    this.getUIContext().getRouter().back();
  }

  // ---------------- 播放器 ----------------

  private onSurfaceReady(): void {
    const id: string = this.controller.getXComponentSurfaceId();
    if (id !== '') {
      this.surfaceId = id;
    }
    if (this.started || this.failed) {
      return;
    }
    this.started = true;
    this.createPlayer().catch(() => {
      this.handleFatal();
    });
  }

  private async createPlayer(): Promise<void> {
    const file: fs.File = await fs.open(this.filePath, fs.OpenMode.READ_ONLY);
    try {
      if (this.released) {
        return;
      }
      const stat: fs.Stat = await fs.stat(file.fd);
      if (this.released) {
        return;
      }
      const player: media.AVPlayer = await media.createAVPlayer();
      if (this.released) {
        await player.release();
        return;
      }
      this.outputFile = file;
      this.avPlayer = player;
      this.bindEvents(player);
      const src: media.AVFileDescriptor = {
        fd: file.fd,
        offset: 0,
        length: stat.size
      };
      player.fdSrc = src;
    } finally {
      // 初始化中途退出或失败时，文件尚未交给 release() 管理
      if (this.outputFile !== file) {
        await fs.close(file);
      }
    }
  }

  private bindEvents(player: media.AVPlayer): void {
    player.on('stateChange', (state: media.AVPlayerState, reason: media.StateChangeReason) => {
      this.onPlayerState(player, state);
    });
    player.on('timeUpdate', (time: number) => {
      if (!this.dragging) {
        this.currentMs = time;
      }
    });
    player.on('videoSizeChange', (width: number, height: number) => {
      if (width > 0 && height > 0) {
        let ratio: number = width / height;
        if (ratio < 0.45) {
          ratio = 0.45;
        }
        if (ratio > 2.4) {
          ratio = 2.4;
        }
        this.aspect = ratio;
      }
    });
    player.on('error', (err: BusinessError) => {
      this.handleFatal();
    });
  }

  private onPlayerState(player: media.AVPlayer, state: media.AVPlayerState): void {
    if (state === 'initialized') {
      if (this.surfaceId !== '') {
        player.surfaceId = this.surfaceId;
      }
      player.prepare().catch(() => {
        this.handleFatal();
      });
      return;
    }
    if (state === 'prepared') {
      const duration: number = player.duration;
      this.totalMs = duration > 0 ? duration : 0;
      this.currentMs = 0;
      this.ready = true;
      // 进入页面即从头自动播放
      try {
        player.seek(0, media.SeekMode.SEEK_PREV_SYNC);
      } catch (e) {
        // seek 失败不影响后续播放
      }
      player.play().catch(() => {
        this.handleFatal();
      });
      return;
    }
    if (state === 'playing') {
      this.playing = true;
      return;
    }
    if (state === 'paused') {
      this.playing = false;
      return;
    }
    if (state === 'completed') {
      this.playing = false;
      this.currentMs = this.totalMs;
      return;
    }
    if (state === 'error') {
      this.handleFatal();
    }
  }

  private handleFatal(): void {
    if (this.released) {
      return;
    }
    this.toastMsg('播放失败，请重新下载后再试');
    this.failed = true;
    this.release();
  }

  private release(): void {
    if (this.released) {
      return;
    }
    this.released = true;
    const player: media.AVPlayer | null = this.avPlayer;
    this.avPlayer = null;
    if (player !== null) {
      try {
        player.off('stateChange');
        player.off('timeUpdate');
        player.off('videoSizeChange');
        player.off('error');
      } catch (e) {
        // 监听器已失效，忽略
      }
      player.release().catch(() => {
        // 释放失败不影响退出
      });
    }
    const file: fs.File | null = this.outputFile;
    this.outputFile = null;
    if (file !== null) {
      try {
        fs.closeSync(file);
      } catch (e) {
        // 文件句柄已失效，忽略
      }
    }
  }

  private togglePlay(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) {
      return;
    }
    if (player.state === 'playing') {
      player.pause().catch(() => {
        // 状态切换过快时忽略
      });
      return;
    }
    if (player.state === 'completed') {
      try {
        player.seek(0, media.SeekMode.SEEK_PREV_SYNC);
      } catch (e) {
        // seek 失败时仍尝试播放
      }
    }
    player.play().catch(() => {
      // 状态切换过快时忽略
    });
  }

  private seekTo(ms: number): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) {
      return;
    }
    const target: number = ms < 0 ? 0 : ms;
    try {
      player.seek(target, media.SeekMode.SEEK_PREV_SYNC);
    } catch (e) {
      // 非法进度或状态不允许时忽略
    }
  }

  // ---------------- 视图 ----------------

  build() {
    Column() {
      Row() {
        Text('返回')
          .fontSize(13)
          .fontColor(COLOR_TEXT)
          .padding({ left: 14, right: 14, top: 8, bottom: 8 })
          .borderRadius(16)
          .backgroundColor(COLOR_CHIP)
          .onClick(() => {
            this.back();
          })

        Text(this.videoTitle)
          .fontSize(15)
          .fontColor(COLOR_TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 12 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })
      .alignItems(VerticalAlign.Center)

      Column() {
        Stack({ alignContent: Alignment.Center }) {
          XComponent({ id: SURFACE_ID, type: XComponentType.SURFACE, controller: this.controller })
            .width('100%')
            .aspectRatio(this.aspect > 0 ? this.aspect : DEFAULT_ASPECT)
            .onLoad(() => {
              this.onSurfaceReady();
            })

          if (this.failed) {
            Text('播放失败，请重新下载后再试')
              .fontSize(13)
              .fontColor(COLOR_SUB)
          } else if (!this.ready) {
            LoadingProgress()
              .width(36)
              .height(36)
              .color(COLOR_ACCENT)
          }
        }
        .width('100%')
        .alignContent(Alignment.Center)
      }
      .layoutWeight(1)
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor('#000000')
      .clip(true)

      Column() {
        Row() {
          Text(this.playing ? '暂停' : '播放')
            .fontSize(14)
            .fontColor(COLOR_TEXT)
            .fontWeight(FontWeight.Medium)
            .padding({ left: 22, right: 22, top: 10, bottom: 10 })
            .borderRadius(22)
            .backgroundColor(COLOR_PRIMARY)
            .onClick(() => {
              this.togglePlay();
            })

          Blank()

          Text(`${formatTime(this.currentMs)} / ${formatTime(this.totalMs)}`)
            .fontSize(12)
            .fontColor(COLOR_SUB)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Slider({
          value: this.currentMs,
          min: 0,
          max: this.totalMs > 0 ? this.totalMs : 1,
          step: 1,
          style: SliderStyle.OutSet
        })
          .width('100%')
          .blockColor(COLOR_TEXT)
          .selectedColor(COLOR_PRIMARY)
          .trackColor(COLOR_LINE)
          .margin({ top: 6 })
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.Begin) {
              this.dragging = true;
              this.currentMs = value;
              return;
            }
            if (mode === SliderChangeMode.Moving) {
              this.currentMs = value;
              return;
            }
            this.dragging = false;
            this.currentMs = value;
            this.seekTo(value);
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 14, bottom: 20 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.insetTop, bottom: this.insetBottom })
    .backgroundColor(COLOR_BG)
  }
}
