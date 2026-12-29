import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';

const DEFAULT_TITLE: string = 'douyin';
/** 媒体库对 displayName 的长度与字符都有限制，这里取保守值（实测超长/特殊符号会报 401） */
const MAX_TITLE_LENGTH: number = 24;

/**
 * 批量保存项：视频与图片混合时逐条带上类型与标题
 */
export interface SaveItem {
  path: string;
  isVideo: boolean;
  title: string;
}

/**
 * 系统相册写入。
 * 必须在 SaveButton 的点击调用栈内调用，否则会被媒体库拒绝（临时授权只对当次点击生效）。
 *
 * 两个已知坑：
 * 1. displayName 必须只含「中英文数字 + 空格 _ -」，否则 createAssetRequest 抛 401 Failed to check displayName；
 * 2. 抖音图集下载到的是 WebP，扩展名却是 .jpg，媒体库按内容解码会失败 → 保存前统一转成真正的 JPEG。
 */
export class AlbumSaver {
  /** 保存单个视频到相册 */
  static async saveVideo(context: common.UIAbilityContext, filePath: string, displayName: string): Promise<void> {
    if (filePath === '') {
      throw new Error('没有可保存的视频文件');
    }
    const uri: string = fileUri.getUriFromPath(filePath);
    await AlbumSaver.writeAsset(context, photoAccessHelper.PhotoType.VIDEO, 'mp4',
      AlbumSaver.buildDisplayName(displayName), uri);
  }

  /** 保存一组图片到相册，返回成功的原始文件路径（单张失败不中断其余） */
  static async saveImages(context: common.UIAbilityContext, filePaths: string[], displayNamePrefix: string): Promise<string[]> {
    const saved: string[] = [];
    if (filePaths.length === 0) {
      return saved;
    }
    const multi: boolean = filePaths.length > 1;
    for (let i = 0; i < filePaths.length; i++) {
      try {
        await AlbumSaver.saveOneImage(context, filePaths[i], displayNamePrefix, multi ? i + 1 : 0);
        saved.push(filePaths[i]);
      } catch (e) {
        // 单张失败继续处理后续图片
      }
    }
    return saved;
  }

  /**
   * 混合批量写入：视频走 VIDEO 类型、图片走 IMAGE 类型，返回成功的原始文件路径。
   * 必须在同一次 SaveButton 授权窗口内调用；单条失败不中断其余。
   */
  static async saveMixed(context: common.UIAbilityContext, items: SaveItem[]): Promise<string[]> {
    const saved: string[] = [];
    if (items.length === 0) {
      return saved;
    }
    for (let i = 0; i < items.length; i++) {
      const item: SaveItem = items[i];
      if (item.path === '') {
        continue;
      }
      try {
        if (item.isVideo) {
          await AlbumSaver.saveVideo(context, item.path, item.title);
        } else {
          await AlbumSaver.saveOneImage(context, item.path, item.title, 0);
        }
        saved.push(item.path);
      } catch (e) {
        // 单条失败继续处理后续条目
      }
    }
    return saved;
  }

  private static async saveOneImage(context: common.UIAbilityContext, path: string, displayNamePrefix: string,
    index: number): Promise<void> {
    if (path === '') {
      throw new Error('没有可保存的图片文件');
    }
    const suffix: string = index > 0 ? `_${index}` : '';
    const jpegPath: string = await AlbumSaver.ensureJpegPath(context, path, index);
    try {
      const uri: string = fileUri.getUriFromPath(jpegPath);
      await AlbumSaver.writeAsset(context, photoAccessHelper.PhotoType.IMAGE, 'jpg',
        AlbumSaver.buildDisplayName(`${displayNamePrefix}${suffix}`), uri);
    } finally {
      if (jpegPath !== path) {
        AlbumSaver.deleteQuietly(jpegPath);
      }
    }
  }

  /** 创建资产并 applyChanges；标题不合法时用安全标题重试一次 */
  private static async writeAsset(context: common.UIAbilityContext, photoType: photoAccessHelper.PhotoType,
    extension: string, title: string, uri: string): Promise<void> {
    try {
      await AlbumSaver.applyAsset(context, photoType, extension, title, uri);
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      const msg: string = typeof be.message === 'string' ? be.message as string : '';
      if (msg.indexOf('displayName') < 0) {
        throw AlbumSaver.toError(e, '保存到相册失败');
      }
      // 标题被媒体库拒绝：退化为纯数字/字母标题再试一次
      const fallback: string = `${DEFAULT_TITLE}_${AlbumSaver.timestamp(new Date())}_${AlbumSaver.rand()}`;
      await AlbumSaver.applyAsset(context, photoType, extension, fallback, uri);
    }
  }

  private static async applyAsset(context: common.UIAbilityContext, photoType: photoAccessHelper.PhotoType,
    extension: string, title: string, uri: string): Promise<void> {
    const helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(context);
    const options: photoAccessHelper.CreateOptions = { title: title };
    const changeRequest: photoAccessHelper.MediaAssetChangeRequest =
      photoAccessHelper.MediaAssetChangeRequest.createAssetRequest(context, photoType, extension, options);
    const resourceType: photoAccessHelper.ResourceType =
      photoType === photoAccessHelper.PhotoType.VIDEO ?
        photoAccessHelper.ResourceType.VIDEO_RESOURCE : photoAccessHelper.ResourceType.IMAGE_RESOURCE;
    changeRequest.addResource(resourceType, uri);
    await helper.applyChanges(changeRequest);
  }

  /**
   * 确保拿到一个真正的 JPEG：抖音图集下发的多为 WebP 内容（扩展名却是 .jpg），
   * 媒体库按内容解码会失败，这里解码后重新编码成 JPEG 落到 cacheDir。
   */
  private static async ensureJpegPath(context: common.UIAbilityContext, path: string, index: number): Promise<string> {
    if (await AlbumSaver.isJpeg(path)) {
      return path;
    }
    let src: image.ImageSource | null = null;
    let pixelMap: image.PixelMap | null = null;
    let packer: image.ImagePacker | null = null;
    try {
      src = image.createImageSource(path);
      pixelMap = await src.createPixelMap();
      packer = image.createImagePacker();
      const option: image.PackingOption = { format: 'image/jpeg', quality: 95 };
      const buffer: ArrayBuffer = await packer.packing(pixelMap, option);
      const out: string = `${context.cacheDir}/album_${Date.now()}_${index}_${AlbumSaver.rand()}.jpg`;
      const file: fs.File = fs.openSync(out, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
      try {
        fs.writeSync(file.fd, buffer);
      } finally {
        fs.closeSync(file);
      }
      return out;
    } finally {
      if (packer !== null) {
        packer.release().catch(() => {
        });
      }
      if (pixelMap !== null) {
        pixelMap.release().catch(() => {
        });
      }
      if (src !== null) {
        src.release().catch(() => {
        });
      }
    }
  }

  /** 读前 4 字节判断是否 JPEG（FF D8 FF） */
  private static async isJpeg(path: string): Promise<boolean> {
    let file: fs.File | null = null;
    try {
      file = await fs.open(path, fs.OpenMode.READ_ONLY);
      const head: ArrayBuffer = new ArrayBuffer(4);
      await fs.read(file.fd, head);
      const bytes: Uint8Array = new Uint8Array(head);
      return bytes[0] === 0xFF && bytes[1] === 0xD8 && bytes[2] === 0xFF;
    } catch (e) {
      return false;
    } finally {
      if (file !== null) {
        try {
          await fs.close(file);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  private static deleteQuietly(path: string): void {
    try {
      fs.unlinkSync(path);
    } catch (e) {
      // 文件已被清理，忽略
    }
  }

  private static rand(): number {
    return Math.floor(Math.random() * 100000);
  }

  /** 统一异常文案，避免把底层错误码直接抛给 UI */
  private static toError(e: Object, fallback: string): Error {
    const be: BusinessError = e as BusinessError;
    const msg: string = typeof be.message === 'string' ? be.message as string : '';
    if (msg !== '') {
      return new Error(msg);
    }
    if (typeof be.code === 'number') {
      return new Error(`${fallback}（${be.code as number}）`);
    }
    return new Error(fallback);
  }

  /** {安全标题}_{yyyyMMddHHmmss} */
  private static buildDisplayName(title: string): string {
    return `${AlbumSaver.sanitizeTitle(title)}_${AlbumSaver.timestamp(new Date())}`;
  }

  /**
   * 只保留「中英文数字 + 空格 + _ -」：媒体库对其它字符（全角标点、#、emoji、括号等）会直接拒绝，
   * 同时把长度压到 24 字以内，避免部分机型对长文件名的额外限制。
   */
  private static sanitizeTitle(title: string): string {
    let out: string = title.replace(/[^0-9A-Za-z\u4e00-\u9fa5 _\-]/g, ' ');
    out = out.replace(/\s+/g, ' ').trim();
    if (out.length > MAX_TITLE_LENGTH) {
      out = out.substring(0, MAX_TITLE_LENGTH).trim();
    }
    if (out === '') {
      return DEFAULT_TITLE;
    }
    return out;
  }

  private static timestamp(date: Date): string {
    const y: string = date.getFullYear().toString();
    const mo: string = AlbumSaver.pad2(date.getMonth() + 1);
    const d: string = AlbumSaver.pad2(date.getDate());
    const h: string = AlbumSaver.pad2(date.getHours());
    const mi: string = AlbumSaver.pad2(date.getMinutes());
    const s: string = AlbumSaver.pad2(date.getSeconds());
    return `${y}${mo}${d}${h}${mi}${s}`;
  }

  private static pad2(n: number): string {
    return n < 10 ? `0${n}` : `${n}`;
  }
}
