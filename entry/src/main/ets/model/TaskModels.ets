/**
 * 抖存核心数据模型：媒体解析结果 + 下载任务。
 * 仅包含纯数据定义，不依赖任何 UI / 系统能力，便于后续任务复用。
 */

/** 作品类型 */
export enum MediaKind {
  VIDEO = 'video',
  IMAGES = 'images'
}

/** 视频下载画质偏好（通过改写播放地址的 ratio 参数实现） */
export enum VideoQuality {
  HIGHEST = 'highest',
  P1080 = '1080p',
  P720 = '720p'
}

/** 下载任务状态机 */
export enum TaskStatus {
  PENDING = 'pending',
  PARSING = 'parsing',
  QUEUED = 'queued',
  DOWNLOADING = 'downloading',
  DONE = 'done',
  FAILED = 'failed',
  PAUSED = 'paused',
  INTERRUPTED = 'interrupted'
}

/** 解析后的作品信息（解析器输出，尚未落盘） */
export interface ParsedMedia {
  kind: MediaKind;
  awemeId: string;
  title: string;
  author: string;
  coverUrl: string;
  durationMs: number;
  videoUrl: string;      // 图集为空串
  imageUrls: string[];   // 视频为空数组
  hasWatermark: boolean;
  sourceUrl: string;
  parsedAt: number;
}

/** 下载任务（可持久化的完整状态） */
export interface DownloadTask {
  id: string;
  kind: MediaKind;
  awemeId: string;
  title: string;
  author: string;
  coverUrl: string;
  durationMs: number;
  /** 实际下载画质标签（4K/2K/1080P/720P/540P/标清）；探测完成前可为空串 */
  quality: string;
  /** 是否已用本地文件探测过实际分辨率 */
  qualityProbed: boolean;
  status: TaskStatus;
  progress: number;        // 0-100
  receivedBytes: number;
  totalBytes: number;
  /** 作品内媒体数量：视频为 1，图集为图片张数（供列表直接展示「图集 N 张」） */
  mediaCount: number;
  filePaths: string[];     // 沙箱内本地文件路径，视频 1 个、图集 N 个
  savedToAlbum: boolean;
  errorMsg: string;
  sourceUrl: string;
  createdAt: number;
  updatedAt: number;
}

/**
 * 由解析结果创建下载任务。
 * id = 时间戳 + 随机数，避免同一毫秒内批量入队时冲突。
 */
export function createTaskFromMedia(media: ParsedMedia): DownloadTask {
  const now: number = Date.now();
  const rand: number = Math.floor(Math.random() * 1000000);
  const task: DownloadTask = {
    id: `${now}-${rand}`,
    kind: media.kind,
    awemeId: media.awemeId,
    title: media.title,
    author: media.author,
    coverUrl: media.coverUrl,
    durationMs: media.durationMs,
    quality: '',
    qualityProbed: false,
    status: TaskStatus.QUEUED,
    progress: 0,
    receivedBytes: 0,
    totalBytes: 0,
    mediaCount: media.kind === MediaKind.IMAGES ? media.imageUrls.length : 1,
    filePaths: [],
    savedToAlbum: false,
    errorMsg: '',
    sourceUrl: media.sourceUrl,
    createdAt: now,
    updatedAt: now
  };
  return task;
}
