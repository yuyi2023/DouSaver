# 抖存 DouSaver

一个鸿蒙（HarmonyOS / ArkTS）抖音视频、图集下载器：粘贴分享链接即可解析、选择画质、队列下载、保存到系统相册，并支持内置播放。

> 仅供个人离线观看与学习使用，请勿用于商业传播或侵犯他人权益。视频与图片版权归原作者所有。

## 功能

- **链接解析**：支持抖音分享链接、整段分享口令、`v.douyin.com` 短链、图文（note）与 `.mp4` 直链；一次可解析多个链接
- **画质选择**：设置中可选「最高 / 1080P / 720P」，下载失败或遇到不可用清晰度时自动回退
- **下载队列**：并发数可调（1-4）、暂停 / 继续 / 重试、后台下载、杀进程重启后自动续传
- **完成通知**：应用在后台时，下载完成或失败发送系统通知，可在设置中关闭
- **保存相册**：视频与图集一键保存，WebP 图片自动转换为 JPEG；使用系统 `SaveButton` 安全控件授权
- **实际画质**：下载完成后读取本地视频分辨率，任务卡展示真实画质（4K / 2K / 1080P / 720P / 540P / 标清）
- **内置播放**：已下载视频可直接播放，支持进度拖动
- **分享唤起**：在抖音分享面板选择「抖存」即可直接解析入队
- **体验细节**：任务倒序展示、粘贴自动识别剪贴板链接、软键盘自动收起、闪退日志本地留存

## 环境要求

- DevEco Studio（HarmonyOS）
- SDK：`compileSdkVersion 26.0.1`、`targetSdkVersion 26.0.0`、`compatibleSdkVersion 5.0.0(12)`
- 真机或模拟器（HarmonyOS）

## 构建

1. 用 DevEco Studio 打开项目根目录
2. 打开 `File > Project Structure > Signing Configs`，勾选 `Automatically generate signature` 完成本地签名
3. 运行 `entry` 模块，或使用命令行构建：

```bash
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk

/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw assembleHap \
  --mode module -p product=default -p module=entry@default -p buildMode=debug --no-daemon
```

> 仓库中不包含任何签名证书与密码，需要你用自己的开发者账号生成签名。

## 下载与版本

- GitHub Releases 只提供**未签名 HAP**，需要自行使用 DevEco Studio 或签名工具签名后安装
- 本地维护版本库 `releases/<版本>/`：同时保存签名包与未签名包（不入库）
- 每个版本目录包含 `release.json`（版本号、构建时间、大小、SHA256）

## 发布（维护者）

```bash
tools/release.sh            # 本地构建并归档：签名包 + 未签名包
tools/release.sh --github   # 额外创建/更新 GitHub Release，只上传未签名包
```

发布脚本约定：签名包只保存在本地 `releases/`，GitHub 永远只上传 `*-unsigned.hap`。

## 使用

1. 在抖音复制作品分享链接或整段口令
2. 打开抖存，链接会自动回填（或手动粘贴），点击「解析并下载」
3. 在设置中选择视频画质（默认「最高」）
4. 下载完成后，点击任务卡上的「保存到图库」，确认系统授权即可写入相册
5. 视频任务可直接点「播放」在应用内观看

## 项目结构

```
entry/src/main/ets/
├── entryability/EntryAbility.ets   # Ability 入口、沉浸式窗口、分享唤起、崩溃日志初始化
├── model/TaskModels.ets            # 解析结果、下载任务、画质枚举
├── pages/Index.ets                 # 首页：解析、任务列表、设置面板
├── pages/Player.ets                # 内置播放页
├── service/LinkParser.ets          # 抖音链接解析（ttwid + 分享页 SSR + ld+json 降级）
├── service/DownloadService.ets     # 下载队列、并发调度、画质候选与回退、断点续传
├── service/TaskStore.ets           # 任务持久化（preferences）
├── service/AlbumSaver.ets          # 相册写入、WebP→JPEG 转码
├── service/NotifyService.ets       # 后台完成/失败通知
├── service/VideoProbe.ets          # 本地视频实际分辨率探测
├── service/CrashLogger.ets         # JS 闪退日志
└── view/AlbumSaveButton.ets        # 系统 SaveButton 封装
tools/
├── verify-parse.mjs                # 解析链路本地验证脚本（Node）
├── gen-icon.mjs                    # 分层应用图标生成脚本
└── release.sh                      # 本地版本库归档 + GitHub Release（只传未签名包）
```

## 已知限制

- 仅支持公开可访问的作品；已下架或受限视频的播放地址可能返回 403
- 画质以抖音服务端实际可提供的最高版本为准，任务卡显示的是下载完成后的真实分辨率
- 不支持登录态、私密作品、主页批量抓取
- 抖音页面结构或接口变更可能导致解析失效，需要更新解析逻辑

## 闪退日志

应用会把 JS 未捕获异常写入沙箱 `files/crash/crash.log`，便于排查问题。真机可通过以下命令拉取：

```bash
hdc file recv /data/app/el2/100/base/com.cengceng.dousaver/haps/entry/files/crash/crash.log ./
```

## 免责声明

本项目仅用于个人学习与离线观看。请遵守相关法律法规与平台协议，不得将下载内容用于商业用途或二次传播。因使用本项目产生的任何风险与责任由使用者自行承担。

## 许可证

[MIT](LICENSE)
