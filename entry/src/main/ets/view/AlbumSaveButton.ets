import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AlbumSaver, SaveItem } from '../service/AlbumSaver';

const MSG_AUTH: string = '需要点击系统保存按钮完成授权';
const MSG_NO_CONTEXT: string = '保存失败：页面上下文缺失';
const MSG_EMPTY: string = '没有可保存的文件';
const MSG_FAILED: string = '保存到相册失败，请稍后重试';
const MSG_IMAGE_FAILED: string = '图片保存失败，请稍后重试';

/**
 * 保存到相册按钮（安全控件）。
 * 保存动作必须由 SaveButton 的同一次点击触发，否则媒体库会拒绝写入。
 */
@Component
export struct AlbumSaveButton {
  /** 能力上下文（父组件传入；缺失时回退为「保存失败」提示，不崩溃） */
  ctx: common.UIAbilityContext | null = null;
  /** 沙箱内待保存文件路径列表 */
  @Prop filePaths: string[] = [];
  /** true：视频（取第一个路径）；false：图集（全部路径） */
  @Prop isVideo: boolean = true;
  /** 作品标题，用于相册文件名 */
  @Prop title: string = '';
  /** 已保存到相册后展示灰态且不再响应 */
  @Prop alreadySaved: boolean = false;
  /** 非空时走混合批量保存（视频/图片逐条按类型写入），优先级高于 filePaths */
  @Prop mixedItems: SaveItem[] = [];
  onSaved: (savedPaths: string[]) => void = () => {
  };
  onFailed: (msg: string) => void = () => {
  };
  /** 保存中：图集逐张写入较慢，给出明确反馈并防重复点击 */
  @State saving: boolean = false;

  private handleClick(result: SaveButtonOnClickResult): void {
    try {
      // 保存前收起软键盘，避免遮挡系统授权弹窗
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) {
      // 键盘未弹出时忽略
    }
    if (this.saving) {
      return;
    }
    if (result !== SaveButtonOnClickResult.SUCCESS) {
      this.onFailed(MSG_AUTH);
      return;
    }
    this.doSave().catch(() => {
      this.onFailed(MSG_FAILED);
    });
  }

  private async doSave(): Promise<void> {
    this.saving = true;
    try {
      const ctx: common.UIAbilityContext | null = this.ctx;
      if (ctx === null) {
        this.onFailed(MSG_NO_CONTEXT);
        return;
      }
      if (this.mixedItems.length > 0) {
        const savedPaths: string[] = await AlbumSaver.saveMixed(ctx, this.mixedItems);
        if (savedPaths.length === 0) {
          this.onFailed(MSG_FAILED);
          return;
        }
        this.onSaved(savedPaths);
        return;
      }
      if (this.filePaths.length === 0) {
        this.onFailed(MSG_EMPTY);
        return;
      }
      if (this.isVideo) {
        await AlbumSaver.saveVideo(ctx, this.filePaths[0], this.title);
        this.onSaved([this.filePaths[0]]);
        return;
      }
      const saved: string[] = await AlbumSaver.saveImages(ctx, this.filePaths, this.title);
      if (saved.length === 0) {
        this.onFailed(MSG_IMAGE_FAILED);
        return;
      }
      this.onSaved(saved);
    } catch (e) {
      this.onFailed(AlbumSaveButton.errorText(e));
    } finally {
      this.saving = false;
    }
  }

  private static errorText(e: Object): string {
    const be: BusinessError = e as BusinessError;
    const msg: string = typeof be.message === 'string' ? be.message as string : '';
    if (msg !== '') {
      return `保存失败：${msg}`;
    }
    return MSG_FAILED;
  }

  build() {
    Row() {
      if (this.saving) {
        Row() {
          LoadingProgress()
            .width(16)
            .height(16)
            .color('#25F4EE')
          Text('保存中…')
            .fontSize(12)
            .fontColor('#8A8A99')
            .margin({ left: 6 })
        }
        .alignItems(VerticalAlign.Center)
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      } else if (this.alreadySaved) {
        Text('已保存')
          .fontSize(12)
          .fontColor('#8A8A99')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor('#20202A')
          .borderRadius(14)
      } else if (this.filePaths.length === 0 && this.mixedItems.length === 0) {
        Text('暂无可保存文件')
          .fontSize(12)
          .fontColor('#8A8A99')
      } else {
        SaveButton({
          icon: SaveIconStyle.FULL_FILLED,
          text: SaveDescription.SAVE_TO_GALLERY,
          buttonType: ButtonType.Capsule
        })
          .onClick((event: ClickEvent, result: SaveButtonOnClickResult) => {
            this.handleClick(result);
          })
      }
    }
    .alignItems(VerticalAlign.Center)
  }
}
