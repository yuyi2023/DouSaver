import { common, errorManager } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { process } from '@kit.ArkTS';

const LOG_DIR_NAME: string = 'crash';
const LOG_FILE_NAME: string = 'crash.log';
const MAX_LOG_BYTES: number = 64 * 1024;

class CrashObserver {
  onUnhandledException(errMsg: string): void {
    CrashLogger.record(`[uncaught] ${errMsg}`);
    // 注册观察者后系统不再自动退出，这里主动结束进程，保持闪退表现
    CrashLogger.exitAfterCrash();
  }

  onException(err: Error): void {
    const name: string = typeof err.name === 'string' ? err.name : 'Error';
    const message: string = typeof err.message === 'string' ? err.message : '';
    const stack: string = typeof err.stack === 'string' ? err.stack : '';
    CrashLogger.record(`[exception] ${name}: ${message}\n${stack}`);
  }
}

/**
 * 闪退日志：把 JS 未捕获异常写入 filesDir/crash/crash.log。
 * 真机排查时可通过 hdc 拉取该文件：
 * hdc file recv /data/app/el2/100/base/com.cengceng.dousaver/haps/entry/files/crash/crash.log ./
 */
export class CrashLogger {
  private static dir: string = '';
  private static registered: boolean = false;

  static init(context: common.UIAbilityContext): void {
    if (CrashLogger.registered) {
      return;
    }
    CrashLogger.dir = `${context.filesDir}/${LOG_DIR_NAME}`;
    CrashLogger.registered = true;
    try {
      const observer: errorManager.ErrorObserver = new CrashObserver() as errorManager.ErrorObserver;
      errorManager.on('error', observer);
    } catch (e) {
      // 注册失败不影响应用运行
    }
  }

  static record(detail: string): void {
    if (CrashLogger.dir === '') {
      return;
    }
    try {
      if (!fs.accessSync(CrashLogger.dir)) {
        fs.mkdirSync(CrashLogger.dir, true);
      }
      const path: string = `${CrashLogger.dir}/${LOG_FILE_NAME}`;
      CrashLogger.rotate(path);
      const line: string = `[${new Date().toISOString()}] ${detail}\n`;
      const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
      try {
        fs.writeSync(file.fd, line);
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      // 日志写入失败时忽略，避免二次崩溃
    }
  }

  static exitAfterCrash(): void {
    try {
      process.exit(0);
    } catch (e) {
      // 退出失败时交给系统处理
    }
  }

  /** 日志超过上限时先清空，避免无限增长 */
  private static rotate(path: string): void {
    try {
      if (!fs.accessSync(path)) {
        return;
      }
      const stat: fs.Stat = fs.statSync(path);
      if (stat.size > MAX_LOG_BYTES) {
        fs.unlinkSync(path);
      }
    } catch (e) {
      // 忽略
    }
  }
}
