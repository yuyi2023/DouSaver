import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { extractTarget } from '../service/LinkParser';
import { AppState } from '../service/AppState';
import { CrashLogger } from '../service/CrashLogger';
import { NotifyService } from '../service/NotifyService';

const DOMAIN = 0x0000;
/** 宽松 URL 正则：任意 http(s) 链接都先收下，能否解析交给页面里的 LinkParser 判断 */
const RE_URL: RegExp = /https?:\/\/[^\s"'<>]+/;
const SHARED_KEY: string = 'sharedText';

/**
 * 收集 want 里可能承载分享文本的候选串。
 * 顺序：a. want.uri → b. want.parameters 中所有 string 值（按 keys 顺序）
 */
function collectCandidates(want: Want): string[] {
  const out: string[] = [];
  const uri: string = typeof want.uri === 'string' ? want.uri as string : '';
  if (uri !== '') {
    out.push(uri);
  }
  const params: Record<string, Object> | undefined = want.parameters;
  if (params !== undefined) {
    const keys: string[] = Object.keys(params);
    for (let i = 0; i < keys.length; i++) {
      const v: Object | undefined = params[keys[i]];
      if (typeof v === 'string') {
        const s: string = v as string;
        if (s !== '') {
          out.push(s);
        }
      }
    }
  }
  return out;
}

/**
 * 提取分享文本：先找能直接识别出抖音作品链接的候选，
 * 再退化为「含任意 http(s) 链接」的候选；都不命中返回空串。
 */
function extractSharedText(want: Want): string {
  const candidates: string[] = collectCandidates(want);
  for (let i = 0; i < candidates.length; i++) {
    if (extractTarget(candidates[i]) !== null) {
      return candidates[i];
    }
  }
  for (let i = 0; i < candidates.length; i++) {
    if (RE_URL.test(candidates[i])) {
      return candidates[i];
    }
  }
  return '';
}

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onCreate');
    CrashLogger.init(this.context);
    this.applySharedText(want);
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onWindowStageCreate');

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'DouSaver', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'DouSaver', 'Succeeded in loading the content.');
      EntryAbility.applyImmersive(windowStage);
      // 首次启动申请一次通知授权（用户拒绝过则不再打扰）
      NotifyService.ensureEnabled(this.context).catch(() => {
      });
    });
  }

  /**
   * 沉浸式全屏：内容一直铺到状态栏与底部导航条，系统栏设为透明，
   * 这样整屏（含状态栏、导航条区域）都是应用自己的深色背景，颜色一致。
   */
  private static applyImmersive(windowStage: window.WindowStage): void {
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      win.setWindowLayoutFullScreen(true).catch(() => {
      });
      const props: window.SystemBarProperties = {
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: '#FFFFFF',
        navigationBarContentColor: '#FFFFFF'
      };
      win.setWindowSystemBarProperties(props).catch(() => {
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'DouSaver', 'applyImmersive failed: %{public}s', JSON.stringify(e));
    }
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    // Ability has brought to foreground
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onForeground');
    AppState.isForeground = true;
  }

  onBackground(): void {
    // Ability has back to background
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onBackground');
    AppState.isForeground = false;
  }

  /** 热启动（应用已在后台时被再次分享唤起）；页面已存在，由 Index 的 onPageShow 消费 */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'DouSaver', '%{public}s', 'Ability onNewWant');
    this.applySharedText(want);
  }

  /** 只有确实取到含链接的文本才写入，取不到保留原值不覆盖 */
  private applySharedText(want: Want): void {
    let text: string = '';
    try {
      text = extractSharedText(want);
    } catch (e) {
      text = '';
    }
    if (text === '') {
      return;
    }
    AppStorage.setOrCreate<string>(SHARED_KEY, text);
    hilog.info(DOMAIN, 'DouSaver', 'sharedText captured, length: %{public}d', text.length);
  }
}
