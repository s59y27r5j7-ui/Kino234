# Kino（MediaPlayer）存档说明

私人 iOS 影片 App：115 网盘导入 + JavDB 刮削。仓库名/工程名仍为 MediaPlayer，桌面显示名 **Kino**。

## 当前版本（存档点）

- **Kino v2.3.3（build 233）**，2026-12-22 打包交付，待真机验收。
- Bundle ID：`com.av115.app`（**永不变**）。覆盖安装保留全部数据（媒体库、登录、进度、本地归类）。
- 部署目标 iOS 16.0，Swift 5.0，XcodeGen（`project.yml`），源码在 `AV115/`。
- 运行方式：未签名 IPA → 用户用 AltStore 续签、在 **LiveContainer**（3.8.0+）里运行。状态栏/旋转/安全区异常先排查 LiveContainer 宿主，不要先改 App（横屏时间位置异常曾是 LiveContainer 旧版问题，3.8.0 已修）。
- v2.3.2–2.3.3 内容：有字幕判定同一套数据驱动三处同步（类型分类置顶「有字幕」胶囊带计数、海报左上角「字幕」角标、详情类型区「有字幕」标签）；详情「网盘文件」区原视频名下显示原字幕名（无外挂有内嵌显示「内嵌字幕」，已扫描确认无显示「无字幕」，旧缓存未重扫不显示字幕行）。
- v2.3.1 内容：字幕去黑框沉浸描边；导入前整批选 JavDB 刮削/截高清帧；重复扫描按最近一次同步清理；导入文件夹一并导入同名字幕自动挂载；未归类可建子文件夹；改名 Kino + 蓝绿渐变图标。

## 打包方式（GitHub Actions 未签名 IPA）

- Workflow：`.github/workflows/build-ipa.yml`（Build unsigned IPA），push 到 `main` 或手动触发；macos-15，装 XcodeGen、`pod install`，未签名构建，产出 artifact `MediaPlayer-unsigned-ipa`（内含 `MediaPlayer-unsigned.ipa`），失败时上传 `build-log`。无 Release 步骤。
- 注意：workflow 文件无法经 GitHub connector 推送（403）；二进制文件也推不上（图标 PNG 由 `scripts/generate_icon.py` 构建时生成，已 gitignore）。
- VLCKit：SPM `https://github.com/videolan/vlckit` branch master 未锁定（体积大，构建约 5–7 分钟；runner 容量失败可空推 retrigger）。
- 交付前验包：解 artifact，查 `Payload/*.app/Info.plist` 的版本/build/bundle id/显示名，IPA 文件名带版本号（如 `Kino-2.3.3-unsigned.ipa`）。
- 编译诊断技巧：临时在 `Podfile` 的 `post_install` 加 Ruby 块跑 `xcodebuild ... CODE_SIGNING_ALLOWED=NO`，把 `error:` 行打成 `::error::` 注解，成功后移除再推一次。Actions 原始日志不可靠，以注解为准。

## 版本号同步规则（每次升版必做）

四处同步，缺一不可：

1. `project.yml` 两处 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`
2. `AV115/Info.plist` 版本字段引用 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`（勿写死，曾因此显示 1.0）
3. 设置页版本文案（`ContentView.swift`）
4. 交付 IPA 文件名带版本号

## 硬规则（用户明确要求，勿违）

- **JavDB 刮削不动**：`JavDBAPIClient.swift`、`JavDBScraper.swift`、`FallbackScrapers.swift`、`CodeExtractor.swift` 零改动；不新增自动刮削/自动匹配，识别不到的由用户手动匹配。
- **封面手动触发**：115 封面读取、截高清帧封面（含未归类批量截帧）只由用户手动按钮触发，不自动跑；115 生成封面仅约 128×72，封面以截高清帧为准。例外：导入时用户整批选「截取高清帧」模式后按所选跑。女优大头照只在用户手动刮削时顺带同步。
- **未归类文件夹是 App 内本地归类**（含子文件夹）：移动影片只是打标记，绝不动 115 网盘文件位置。
- **导入模式**：导入前整批选一次「JavDB 刮削」或「截取高清帧」，确认后按所选跑，两选项都须真实生效。
- **字幕**：导入文件夹一并导入字幕文件，同名匹配（去扩展名/语言后缀）对应视频，播放自动挂载；有字幕判定三处同步（分类胶囊/海报角标/详情标签+字幕名），同步要准；之前没字幕、后来字幕下到 115 同目录的，重新导入/扫描即同步出现。字幕沉浸描边显示，不要黑框。
- **重复扫描同步清理**：按最近一次扫描数据为准，扫不到的已导入记录一并消失；但目录失败/登录失效时整次不清理，防误删。
- **界面**：全 App 隐藏状态栏沉浸；不要长按二倍速（倍速在播放页菜单手动开、即时生效）；播放页不要横竖屏切换按键；底部五标签全显示（媒体库/未归类/女优/网盘/设置），搜索在媒体库右上角；点当前标签只回上一级；全局左滑返回上一级（海报行先滚海报）；触控整块响应；设置页简洁、功能不丢，清除/退出等危险操作二次确认并带功能详情说明。
- 改工程以现有工程为基础、保留全部功能，不重新设计播放器 UI；无真机时明说，勿编造真机测试结果。合并中间版只交付最终版时要提前说清并主动报进度。

## 关键文件地图

| 文件 | 作用 |
|---|---|
| `project.yml` | XcodeGen 工程定义：版本、bundle id、显示名、VLCKit、图标生成脚本 |
| `AV115/Info.plist` | 版本引用、显示名 Kino、状态栏沉浸（VC-based=true） |
| `AV115/Models/Models.swift` | 数据模型（条目/文件/字幕/文件夹，新字段 Optional 兼容旧缓存） |
| `AV115/Services/LibraryStore.swift` | 媒体库状态、导入/同步清理、字幕匹配、分类与标签 |
| `AV115/Services/Pan115Client.swift` | 115 网盘接口（列表/封面/扫描返回字幕） |
| `AV115/Services/VideoFrameCapture.swift` | 截高清帧封面 |
| `AV115/Services/JavDB*.swift`、`FallbackScrapers.swift`、`CodeExtractor.swift` | JavDB 刮削（**勿动**） |
| `AV115/Views/LibraryView.swift` | 媒体库/未归类/子文件夹/海报角标 |
| `AV115/Views/DetailView.swift` | 详情页（类型标签、网盘文件区原视频名+原字幕名） |
| `AV115/Views/PlayerView.swift` | 播放页（字幕描边/菜单/倍速/退出） |
| `AV115/Views/BrowserView.swift` | 网盘浏览与导入（导入模式弹窗、字幕勾选） |
| `AV115/Views/ContentView.swift` | 根视图/设置页/版本号文案 |
| `scripts/generate_icon.py` | 构建时生成桌面图标与开屏图（同源） |
| `Podfile` | CocoaPods（诊断块为临时添加，勿常驻） |

## 下次改版流程

1. 复述用户编号要求确认范围；合并交付先说清计划。
2. 本地改代码，升版本号（四处同步），刮削四文件保持零 diff。
3. `Podfile` 临时加诊断块 → 推送（需用户批准卡）→ 等 Actions → 成功下载 artifact、验 Info.plist → 以带版本号文件名交付 IPA → 移除诊断块再推一次。
4. 给对得上编号的简短总结；未真机验证的明说待验收。
5. 更新本文件「当前版本」一节与存档点。
