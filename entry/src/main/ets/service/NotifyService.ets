import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { image } from '@kit.ImageKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { DownloadTask, MediaKind } from '../model/TaskModels';
import { AppState } from './AppState';

const BUNDLE_NAME: string = 'com.cengceng.dousaver';
const ABILITY_NAME: string = 'EntryAbility';
const SETTINGS_NAME: string = 'dousaver_settings';
const KEY_NOTIF_ASKED: string = 'notif_asked';
const MAX_TITLE_LENGTH: number = 30;

/**
 * 下载完成/失败的系统通知。
 * 只在应用退到后台时发送；前台由列表自行刷新，不打扰用户。
 */
export class NotifyService {
  private static context: common.UIAbilityContext | null = null;
  private static icon: image.PixelMap | null = null;

  /** 首次启动申请一次通知授权（用户拒绝过就不再重复弹窗） */
  static async ensureEnabled(context: common.UIAbilityContext): Promise<void> {
    NotifyService.context = context;
    try {
      const enabled: boolean = await notificationManager.isNotificationEnabled();
      if (enabled) {
        return;
      }
      if (await NotifyService.hasAsked(context)) {
        return;
      }
      await NotifyService.markAsked(context);
      await notificationManager.requestEnableNotification(context);
    } catch (e) {
      // 通知能力不可用时静默降级，不影响下载
    }
  }

  static async notifyCompleted(task: DownloadTask): Promise<void> {
    if (AppState.isForeground) {
      return;
    }
    const title: string = NotifyService.safeTitle(task.title);
    const text: string = task.kind === MediaKind.IMAGES ?
      `图集 ${task.mediaCount} 张已下载，可在应用内保存到相册` :
      `《${title}》已下载，可在应用内保存到相册`;
    await NotifyService.publish(NotifyService.notificationId(task.id), '下载完成', text);
  }

  static async notifyFailed(task: DownloadTask): Promise<void> {
    if (AppState.isForeground) {
      return;
    }
    const title: string = NotifyService.safeTitle(task.title);
    const reason: string = task.errorMsg !== '' ? task.errorMsg : '下载失败，请稍后重试';
    await NotifyService.publish(NotifyService.notificationId(task.id), '下载失败', `《${title}》：${reason}`);
  }

  private static async publish(id: number, title: string, text: string): Promise<void> {
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: BUNDLE_NAME,
            abilityName: ABILITY_NAME
          }
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      const normal: notificationManager.NotificationBasicContent = {
        title: title,
        text: text
      };
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: normal
      };
      const request: notificationManager.NotificationRequest = {
        id: id,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        content: content,
        wantAgent: agent
      };
      const icon: image.PixelMap | null = await NotifyService.ensureIcon();
      if (icon !== null) {
        request.smallIcon = icon;
      }
      await notificationManager.publish(request);
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      console.error(`DouSaver notify publish failed, code=${be.code}, msg=${be.message}`);
    }
  }

  /** 通知小图标（应用图标），懒加载并复用 */
  private static async ensureIcon(): Promise<image.PixelMap | null> {
    if (NotifyService.icon !== null) {
      return NotifyService.icon;
    }
    const ctx: common.UIAbilityContext | null = NotifyService.context;
    if (ctx === null) {
      return null;
    }
    try {
      const data: Uint8Array = await ctx.resourceManager.getMediaContent($r('app.media.app_icon').id);
      const source: image.ImageSource = image.createImageSource(data.buffer as ArrayBuffer);
      try {
        const pixelMap: image.PixelMap = await source.createPixelMap();
        NotifyService.icon = pixelMap;
        return pixelMap;
      } finally {
        source.release().catch(() => {
        });
      }
    } catch (e) {
      return null;
    }
  }

  private static async hasAsked(context: common.UIAbilityContext): Promise<boolean> {
    try {
      const options: preferences.Options = { name: SETTINGS_NAME };
      const p: preferences.Preferences = await preferences.getPreferences(context, options);
      const raw: preferences.ValueType = await p.get(KEY_NOTIF_ASKED, false);
      return raw === true;
    } catch (e) {
      return false;
    }
  }

  private static async markAsked(context: common.UIAbilityContext): Promise<void> {
    try {
      const options: preferences.Options = { name: SETTINGS_NAME };
      const p: preferences.Preferences = await preferences.getPreferences(context, options);
      await p.put(KEY_NOTIF_ASKED, true);
      await p.flush();
    } catch (e) {
      // 记录失败只会导致下次再询问一次
    }
  }

  /** 任务 id（时间戳-随机数）压缩成 31 位正整数作为通知 id */
  private static notificationId(taskId: string): number {
    let hash: number = 0;
    for (let i = 0; i < taskId.length; i++) {
      hash = (hash * 31 + taskId.charCodeAt(i)) & 0x7FFFFFFF;
    }
    return hash === 0 ? 1 : hash;
  }

  private static safeTitle(title: string): string {
    const t: string = title.trim();
    if (t === '') {
      return '抖音作品';
    }
    return t.length > MAX_TITLE_LENGTH ? t.substring(0, MAX_TITLE_LENGTH) : t;
  }
}
