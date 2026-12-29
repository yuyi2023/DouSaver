import { media } from '@kit.MediaKit';
import { fileIo as fs } from '@kit.CoreFileKit';

/**
 * 本地视频画质探测：读取实际分辨率并映射成展示用标签。
 * 只用于已下载完成的文件，失败时返回空串（界面不展示画质）。
 */
export class VideoProbe {
  static async qualityLabel(path: string): Promise<string> {
    if (path === '') {
      return '';
    }
    let extractor: media.AVMetadataExtractor | null = null;
    let file: fs.File | null = null;
    try {
      file = await fs.open(path, fs.OpenMode.READ_ONLY);
      const stat: fs.Stat = await fs.stat(file.fd);
      if (stat.size <= 0) {
        return '';
      }
      extractor = await media.createAVMetadataExtractor();
      extractor.fdSrc = {
        fd: file.fd,
        offset: 0,
        length: stat.size
      };
      const meta: media.AVMetadata = await extractor.fetchMetadata();
      return VideoProbe.labelOf(meta);
    } catch (e) {
      // 格式不支持 / 文件损坏时静默降级
      return '';
    } finally {
      if (extractor !== null) {
        extractor.release().catch(() => {
        });
      }
      if (file !== null) {
        try {
          await fs.close(file);
        } catch (e) {
          // 文件句柄已失效，忽略
        }
      }
    }
  }

  /** 用短边判断清晰度：竖屏 1080×1920 与横屏 1920×1080 都显示 1080P */
  private static labelOf(meta: media.AVMetadata): string {
    const width: number = VideoProbe.toNumber(meta.videoWidth);
    const height: number = VideoProbe.toNumber(meta.videoHeight);
    let shortSide: number = width < height ? width : height;
    if (shortSide <= 0) {
      return '';
    }
    if (shortSide >= 2160) {
      return '4K';
    }
    if (shortSide >= 1440) {
      return '2K';
    }
    if (shortSide >= 1080) {
      return '1080P';
    }
    if (shortSide >= 720) {
      return '720P';
    }
    if (shortSide >= 540) {
      return '540P';
    }
    return '标清';
  }

  private static toNumber(v: string | undefined): number {
    if (v === undefined) {
      return 0;
    }
    const n: number = Number(v);
    return Number.isNaN(n) ? 0 : n;
  }
}
