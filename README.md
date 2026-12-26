# SyncClipboard TS (TrollStore Edition for iPad & iPhone)

专为 **TrollStore（巨魔）** 环境打造的 iOS / iPadOS 静默剪贴板与文件多端同步工具，协议与哈希校验严格兼容开源项目 [Jeric-X/SyncClipboard](https://github.com/Jeric-X/SyncClipboard) 的 **云端 WebDAV 轮询模式**。

---

## 核心特性

1. **全类型剪贴板与文件同步（`Text` / `Image` / `File` / `Group`）**：
   - **文本 (`Text`)**：采用无 BOM UTF-8 计算 64 位大写 SHA-256。默认开启「超长文本 (>10240字) 直接内联不拆分 `.txt`」，同时完整兼容接收电脑端拆分上传的长文本 `.txt` 附件并自动还原为纯文本粘贴。
   - **图片 (`Image`)**：严格按照 SyncClipboard 协议校验文件字节 `transferDataHash = SHA256(bytes)` 与组合语义哈希 `hash = SHA256("文件名|transferDataHash")`。
   - **单文件 (`File`)**：支持流式上传与流式下载（控制大文件内存峰值），自动完成 SHA-256 校验；基于 `UIPasteboard.itemProviders`（`NSItemProvider`）流式文件物化机制，支持从 iOS / iPadOS 系统「文件」App 复制压缩包、`.ipa`、`.txt` 等任意文件，以及从系统分享面板点击「拷贝」自动识别上传（准确区分 `.txt` 文件与普通纯文本，全程磁盘级流式拷贝不将大文件整块载入内存，并在上传结束后自动清理暂存副本）；亦支持在 App 内选择文件发送。
   - **多文件 / 文件夹 (`Group`)**：支持在「文件」App 多选文件复制或 App 内多选文件/文件夹自动打包 ZIP 归档上传，接收端落盘托管，并支持自定义**单次传输大小上限（1 ~ 200 MB，统一约束长文本附件、图片、单文件与文件组）、失败重试次数（0 ~ 5次）与网络超时时间（15 ~ 300 秒）**；受 iOS 底层 `FileProvider` 剪贴板机制限制，复制整个文件夹时建议使用 App 内「选择文件发送」。

2. **CopyLog 风格顶部全局文件弹窗 + 后台直出系统分享菜单**：
   - 收到远端文件或文件组时，可在任意应用或桌面正上方弹出磨砂玻璃交互卡片（原生适配 iPad 横竖屏旋转、支持上滑关闭及自定义自动收起时长）。
   - 点击弹窗右上角**「分享」**按钮，直接通过全局悬浮窗口在**当前屏幕**弹出系统原生分享菜单（无需跳回 SyncClipboard 主程序），支持「存储到文件」、隔空投送、发送至其他 App 等；菜单关闭后自动销毁透明窗口并清理临时暂存副本。
   - 点击弹窗右上角**「删除」**按钮，可同步物理清理本地文件与对应历史记录，并保持同步标识防下一轮轮询重复拉取。

3. **剪贴板与文件历史记录管理**：
   - 内置**「历史」**标签页，支持按全部 / 文本 / 图片 / 文件筛选以及关键词实时搜索。
   - 支持一键复制（文本/图片）、调起系统分享、重新上传至远端、单条物理删除及全部清空。
   - 历史记录页与后台轮询状态解耦，支持文本独立全文查看与自由选字、图片缩略图异步缓存，以及复制/重传实时状态反馈，防止高频同步打断按钮交互。
   - 支持开关历史记录并设置**最大历史数量（上限 100 条）**，超限自动淘汰最旧记录并物理清理对应本地文件与压缩包；内置孤儿缓存清扫与磁盘占用统计。

4. **实时拉取监控、低功耗轮询与远端旧附件自动清理**：
   - 主界面提供**「实时拉取显示」**看板（独立状态订阅，与其余设置卡片完全解耦），前台实时呈现自动轮询或手动拉取的状态（已同步 / 无变化 / 远端为空 / 已跳过 / 拉取报错）、内容摘要与错误详情，连续无变化轮询自动合并计数以减少视图重建；App 退入后台后静默暂停 UI 刷新，切回前台时立即同步最新状态。
   - WebDAV 轮询支持 **`ETag` / `If-None-Match`（`304 Not Modified`）条件请求**与**连续失败指数退避**，远端无变化时跳过全量下载与 JSON 解析，大幅降低后台 CPU 与网络开销；兼容不支持 `ETag` 的服务端自动回退。
   - 支持**推送前自动清理远端 `/file` 目录旧附件**，并提供「精细逐个删除」开关以兼容不允许直接删除目录的 WebDAV 网盘。

5. **后台静默剪贴板读写**：
   - 注入 `com.apple.Pasteboard.background-access` 与 `com.apple.Pasteboard.paste-unchecked` 权限。
   - 基于系统级 `com.apple.pasteboard.notify.changed` Darwin 广播实时捕获本机复制动作并自动上传 WebDAV（辅以 10 秒低频 `changeCount` 兜底检查）；定时轮询远端变更并静默写入本机剪贴板。

6. **桌面小组件「伪开机自启」+ 交互看板**：
   - 将 **SyncClipboard 守护看板** 小组件添加到 iPad / iPhone 主屏幕后，每次设备重启解锁加载主屏幕时，系统 `chronod` 刷新小组件会自动探测主进程心跳；若未运行，通过 `FrontBoardServices` 在后台**无感静默唤醒主程序**（不跳前台、不打断操作）。
   - 支持在小组件上一键触发同步操作：iPadOS 17+ 原地无感执行**拉取远端**、**上传本机**与**唤醒守护**；iPadOS 15/16 通过 URL Scheme 联动触发**拉取远端**与**上传本机**（点击即自动拉起并唤醒主程序）。
   - 内置小组件刷新节流防限流与网络恢复即时探测机制（`NWPathMonitor`），避免断网期间重复刷新触发系统 `chronod` 冷却，断网重连后状态秒级同步至主屏幕小组件。

7. **`ImmortalizerTS` 同源后台常驻保活**：
   - 启动入口动态调用 `FBSystemShellInitialize` 向 `runningboardd` 注册系统级不挂起断言，配合 `memorystatus_control` 抬高 Jetsam 内存水位，锁屏及切入后台持续存活；另提供可选的静音混音辅助保活双保险开关。

8. **屏幕左下角可调全局呼吸小绿点（原生适配 iPad 横竖屏）**：
   - 只要后台处于存活态，屏幕左下角即显示一颗缓慢呼吸的柔和翠绿圆点（基于 `UIRootSceneWindow` 动态穿透窗口 + GPU CoreAnimation 驱动，**0% CPU 开销，100% 触摸手势穿透，不抢占外接键盘焦点**）。
   - 支持在设置中实时开关、自定义 **X / Y 边距**、圆点直径、呼吸峰值透明度，并支持**跟随 iPad 横竖屏旋转自动定位在视觉左下角**及锁屏自动隐藏；当 WebDAV 连接异常时自动切换为琥珀橙色提示。

9. **全局通知验证码自动识别与上传（`BBObserver`）**：
   - 基于 `BulletinBoard.framework`（`com.apple.bulletinboard.observer`）在后台常驻监听系统全局通知（完整覆盖由 iPhone 短信转发至 iPad 的系统短信及第三方 App 通知）。
   - 内置**两阶段双向验证码提取引擎**：强语义关键词门控 + 正/反向多格式提取（4~8 位数字、带空格/短横线如 `123 456` / `123-456`、含数字字母混合码）+ 英文长句引导 / 机翻「代码：」 / 强语义多行独立成行邮件兜底 + 上下文排错（排除取件码、错误/状态/股票代码、金额、卡号尾号、日期时间）+ 清洗输出；同时支持自定义正则覆盖与内置规则实时测试器。
   - 命中后自动静默写入本机剪贴板（自带防回环，不触发二次上传）并立即上传至云端 WebDAV，同时在屏幕顶部弹出轻量提示横幅确认。

---

## 权限与兼容性说明

- 为确保在 TrollStore `platform-application` + `no-sandbox` 权限模式下系统分享面板（`ShareSheet` / `CoreImage` / `MobileIcons`）稳定渲染图标而不发生图形上下文崩溃，主程序已补齐 `AGXDeviceUserClient`、`AGXGLContext`、`IOAccel*`、`IOSurfaceRootUserClient` 等 GPU / CoreImage 所需的 **IOKit UserClient 权限白名单**。
- 已配置 `NSPhotoLibraryAddUsageDescription` 与 `UIViewServiceUsesNSXPCConnection`，支持在系统分享菜单中正常使用「存储图像」及跨进程文件分享扩展。
- 已配置 `com.apple.bulletinboard.observer`，支持只读旁路监听全局通知以识别验证码；**隐私提示**：短信验证码属于敏感隐私内容，请务必在受信任的 HTTPS 加密连接下使用，切勿在开启「忽略自签名 HTTPS 证书校验」的情况下启用此功能；此外，最近一次同步摘要（含识别到的验证码）会记录在同步日志并展示于主屏幕小组件中，请注意锁屏与屏幕隐私。
- WebDAV 密码优先存储在系统 Keychain 中（若特定越狱/巨魔环境无法访问 Keychain，则自动降级为 AES-GCM 本地加密存储并限制文件访问权限），不会以明文写入 `config.json`。

---

## 使用 GitHub Actions 云端编译

本地无需 macOS 或 Xcode 环境：

1. 将本仓库推送到你的 GitHub 仓库（`main` 或 `master` 分支）。
2. 进入 GitHub 仓库顶部的 **Actions** 标签页，选择 **Build TrollStore TIPA**（推送代码会自动触发，也可点击 **Run workflow** 手动触发）。
3. 等待约 2~3 分钟构建完成后，在构建详情页底部的 **Artifacts** 下载 `SyncClipboardTS-TrollStore.zip`，解压即可获得 **`SyncClipboardTS.tipa`**。
   - 若推送 `v1.0.0` 格式的 Git Tag，流水线会自动创建 GitHub Release 并附带 `.tipa` 与 `.ipa` 安装包。

---

## iPad / iPhone 安装与首次设置步骤

1. 将编译产出的 `SyncClipboardTS.tipa` 发送到设备，使用 **TrollStore** 打开并安装。
2. 打开一次 **SyncClipboard** 主程序：
   - 填入与你电脑端 `SyncClipboard` 完全一致的 **WebDAV 目录 URL**、**用户名** 和 **密码**，点击 **「保存并测试连接」**。
   - 根据喜好在「同步策略与自启保活」及绿点调校卡片中配置同步类型、文件弹窗时长与呼吸小绿点位置。
   - *（可选兜底）*：若你的系统版本在首次读取剪贴板时弹出过一次系统询问，前往 **系统设置 -> SyncClipboard -> 从其他 App 粘贴** 设为 **「允许」** 即可永久静默。
3. **开启伪开机自启**：
   - 若长按桌面添加小组件时暂未看到 `SyncClipboard`，请打开 TrollStore -> `Settings` -> 点击 **`Reload Icon Cache`**（刷新图标与插件缓存）。
   - 将 **SyncClipboard 守护看板** 小组件添加到主屏幕即可完成闭环。

---

## 鸣谢

本项目的实现离不开以下优秀的开源项目与工具链：

- **[Jeric-X/SyncClipboard](https://github.com/Jeric-X/SyncClipboard)**（MIT License）：本项目严格兼容其云端 WebDAV 同步协议、`ProfileDto` 数据格式与双 SHA-256 哈希校验规范。
- **[opa334/TrollStore](https://github.com/opa334/TrollStore)**（MIT License）：提供 iOS / iPadOS 免签持久化与系统级 Entitlements 运行环境。
- **[sergealagon/ImmortalizerTS](https://github.com/sergealagon/ImmortalizerTS)**（GPL-3.0 License）：启发了本项目基于 `FBSystemShellInitialize` 注册 `runningboardd` 断言的后台常驻保活实现思路。
- **[yonaskolb/XcodeGen](https://github.com/yonaskolb/XcodeGen)** 与 **[ProcursusTeam/ldid](https://github.com/ProcursusTeam/ldid)**：支持在 GitHub Actions 云端自动生成 Xcode 工程并注入 Mach-O 权限签名。

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
