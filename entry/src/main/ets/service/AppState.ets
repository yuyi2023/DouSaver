/**
 * 应用前后台状态。
 * EntryAbility 在 onForeground / onBackground 时更新，下载服务据此决定是否发送系统通知。
 */
export class AppState {
  static isForeground: boolean = true;
}
