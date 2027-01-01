# 统一架构与线级数据契约

本项目采用单一开源事实源加极薄边缘感官架构，以自托管原版 `usememos/memos` 承接全部持久化存储与 Webhook 事件，客户端只保留毫秒级无感选区采集、近 72 小时毛玻璃热流速览、面向 **Google Antigravity App 2.x 与 DSH（DeepSeek Harness）** 接聊的极薄界面，以及供各 Coding Agent 跨宿主共用的单二进制 `coding-rewind`（14 个 CLI 子命令，内嵌的 `stdio` MCP 服务提供 12 个领域工具，受只读/读写权限门控）。

需求依据见 [requirements.md](requirements.md)，开源底座与许可核查见 [sources.md](sources.md)，凭据与数据保护规则见 [privacy.md](privacy.md)。

## 架构设计约束

以下约束直接承接用户一手需求与工程边界：

- **定位与时间窗口**，聚焦未来 1 至 3 天内确定要用到的高质量 AI 对话段落、提示词或思路，默认展示近 72 小时未归档热流卡片，不做全量聊天自动备份。
- **采集零打断**，在当前主线编码或阅读进行中一键暂存选中文本，不弹出协议确认窗，不抢夺原应用输入焦点，不向当前会话插入保存指令，也不强迫填写标题或标签。
- **双端统一汇聚**，同时覆盖 Antigravity、DSH、ChatGPT、Gemini 桌面应用与浏览器中的任意 `http(s)` 网页及 ChatGPT、Claude、Gemini，采集结果进入同一个 `Memos` 实例。
- **原文锁死与脉络定锚**，用户选中的原文必须逐字完整保留，不得被摘要替代；前序提问与周围对话轮次作为上下文交由后台增强器提炼结构化抬头，AI 补充信息与原文严格分区展示。
- **回归主力宿主成文与闭环回流**，长对话追问与对照写稿直接交给用户日常使用的 Antigravity App 2.x、DSH 等主力宿主完成，通过 `agentapi new-conversation`、零依赖 DSH Desktop 插件（`dsh-handoff/`）以及单二进制 `coding-rewind`（14 个 CLI 子命令，`coding-rewind mcp` 提供 12 个领域工具）贯通；宿主 AI 在读写权限下可将结论笔记挂回原卡片或暂存新提纲回流浮窗，不在菜单栏工具内重复维护富文本编辑器或本地双数据库同步逻辑。

## 端到端拓扑

```text
[桌面端 Antigravity App 2.x / macOS 应用]          [网页端 任意 http(s) 网页 / ChatGPT / Claude / Gemini]
  划选弹出非激活暂存胶囊或按 ⌃⌥⇧⌘S 捕获选区          Manifest V3 扩展弹出暂存胶囊或按快捷键提取选中 Markdown
  + 按选区会话编号读取对应 transcript         + 聊天页提取前序提问与最近 4 轮对话，普通网页仅存选段与出处
                  │                                                  │
                  └────────────────────────┬─────────────────────────┘
                                           ▼
                    POST /api/memos?memoId=<clientClipId>
                    POST /api/memos/<serverId>/comments
                                           │
                                           ▼
             [单一事实源后端  deploy/vps  阿里云容器栈]
              • neosmemo/memos:26.11.0 原版 /api/memos 存储与评论挂载
              • rewind-enricher 验签 Webhook + 5 秒容器内网自愈轮询
              • 等待上下文评论到达后调用兼容接口生成 Title / Session / Context
              • 保留 100% 选中原文并将标签翻转为 #rewind/ready
                                           │
                  ┌────────────────────────┴─────────────────────────┐
                  ▼                                                  ▼
[出口 1  CodingRewindApp 毛玻璃速览浮窗]           [出口与回写通道 2  单二进制 coding-rewind (CLI + MCP)]
 • ⌃⌥R 非激活 NSPanel 速览 72 小时热流卡片          • ~/Library/Application Support/CodingRewind/bin/coding-rewind
 • hot_cache / outbox / local_notes 保障离线可用    • 14 个 CLI 子命令，含 list / search / get / create / update / note / archive
 • 勾选卡片可归档、删除或带卡片 ID 按 ⌘Return 接聊    以及 delete / place / link / tensions / sleep / install-path / mcp
                                                    • MCP 提供 12 个领域工具（不含 delete），受 ai_access_mode 只读/读写门控
```

## 四大组成部分职责

### 1. 云端单一事实源与幂等增强器

位于 `deploy/vps/`，由 `docker-compose.yml` 编排两个轻量容器：

- **原版 `neosmemo/memos:26.11.0`**，零源码修改提供 `/api/memos` REST 接口与评论挂载，作为跨设备唯一事实源。
- **幂等增强器 `deploy/vps/enricher/enricher.py`**，使用 `python:3.12-slim` 纯标准库实现并固定非特权用户运行，零第三方 pip 依赖。由于 `Memos` 内置 Webhook 客户端对私网地址启用 SSRF 拦截，增强器同时提供两条触发通道：
  1. `POST /webhook` 接口按 Standard Webhooks 规范校验 `webhook-id`、`webhook-timestamp` 与 `webhook-signature` 的 HMAC-SHA256 签名，适用于经反代接入实时通知。
  2. 默认每 5 秒从 `http://memos:5230/api/memos?pageSize=50` 开始，沿 `nextPageToken` 枚举完整候选后再逐条增强。页大小不限制候选总数，漏通知或重启后仍为 pending 的记录会在后续扫描中恢复处理。

### 2. macOS 原生菜单栏与毛玻璃浮窗

`NativeChatAXCapture` 把当前 ChatGPT 或 Gemini 窗口转换为不可变消息快照，并按单遍有界节点与时间预算执行扫描（替代多遍深搜与主线程阻塞）。`NativeConversationContext` 只接受唯一选区归属或明确的消息锚点，遇到缺失消息停止回溯。`NativeSelectionMarkdown` 根据真实剪贴板 HTML 恢复格式，ChatGPT 代码编辑器的代码行提供缩进与空行校验。捕获完成后复核窗口句柄与末条消息轻量签名，发生会话变化时省略上下文。

`NativeChatBacklink` 对 ChatGPT 桌面端默认零闪屏（`capturesChatGPTWebBacklink` 默认关闭，仅被动读取 `AXDocument` 与会话 URL 缓存，不模拟点击菜单切页）；当用户在「设置 → 采集」显式开启可选开关后，才使用 ChatGPT 的 **Open on chatgpt.com**（Gemini 使用 **在浏览器中打开**）从本次新增页面读取私有会话 URL 并只关闭能够归属于本次操作的标签，不调用公开分享，无法确认链接时不猜会话 ID。


位于 `Sources/CodingRewindApp/` 与 `Sources/CodingRewindCore/`：

- **通用两阶段极速划词探测与分段暂存胶囊 `SelectionPopupController.swift`、`AccessibilitySupport.swift`**，参照 MIT 项目 `tisfeng/SelectedTextKit`、`ganeshmshetty/openclip` 与 `p0deje/Maccy`，将第一阶段弹窗探测移出 `@MainActor`，在独立后台串行队列中以 `0.15s` `AXUIElementSetMessagingTimeout` 预算执行通用三步判定（`hitTest` 校验归属 → 排除密码框与可编辑输入框、放行只读代码块 `cm-content` 与正文 → 直接读取 `AXSelectedText` / `AXSelectedTextRange` 并按 `AXBoundsForTextMarkerRange` / `AXBoundsForRange` / 光标坐标就近定位），不再依赖易碎的宿主私有 DOM 类名；对 Electron/Chromium 进程按 `pid` 一次性设置 `AXManualAccessibility = true` 与 `AXEnhancedUserInterface = true` 暖机，防抖收缩至 `20ms`。支持 `SelectionPopupScope`（默认 `.recommendedApps` 覆盖 ChatGPT、Antigravity、Gemini 及常见阅读/聊天 App，明确跳过自带插件胶囊的 DSH 与扩展负责的浏览器；可选 `.allApps` 全局生效并自动排除编辑器/终端/密码管理器），同时按宿主方位策略避让原生工具栏（ChatGPT 固定下置 8pt，其余默认上置并自动翻转）。非激活胶囊升级为紧凑双段形态：左段为「暂存」主按钮（80ms 内拿原文写本地队列乐观反馈并零闪屏收起，网络与上下文同步后台继续），右段为轻量项目角标（显示当前聚焦项目简称或 `自动 ▾`），点击展开非激活项目速选浮层 `SelectionPlacePopoverPanel`，支持模糊筛选、切回「自动（AI 归类）」以及原地 **`+ 新建项目`** 并共享同步至 `captureDefaults.defaultPlace`。
- **零污染选区捕获 `MacOSSelection.swift`**，参照 MIT 项目 `tisfeng/SelectedTextKit` 与 `p0deje/Maccy`，对目标 `appElement` 设置 `0.3s` AX 消息超时以防 Electron 挂起；触发捕获（默认 `⌃⌥⇧⌘S`，即 `Hyper+S`）时先读取焦点元素或聊天页面 `AXWebArea` 的 `kAXSelectedTextAttribute`；仅在为空或受限时先异步等待所有物理修饰键释放（上限 1 秒），再备份当前 `NSPasteboard.general.pasteboardItems` 的全部类型字节与 `changeCount`，投递 `CGEvent` 模拟 `⌘C` 并在 200 毫秒上限内异步检查 `changeCount` 增长，退出时于 `defer` 无条件还原原剪贴板；若 `changeCount` 未变则判定无选区，绝不误存旧剪贴板。当前台应用为 `com.google.antigravity` 时，从选区所属 `AXWebArea` 的本机会话 URL（`http://127.0.0.1:<port>/c/<uuid>` 或 `https://127.0.0.1/c/<uuid>`）确认编号，再由 Core 读取对应 transcript；不能定位消息时不附带猜测的上下文，当前台为 Safari、Chrome、Arc 或 Brave 时提取活动标签页标题与链接。
- **统一极速回溯面板（`⌘K` 双栏）、三栏资料库与行内编辑 `QuickPeekHUDViews.swift`、`HUDPlaceViews.swift`、`SnippetMetadataEditorView.swift`**，参照 `p0deje/Maccy` 与 Spotlight/Raycast 交互范式，将现有 `QuickPeekHUDPanel` 演进为居中紧凑双栏极速回溯面板（默认 `780×520`，不新增第四个窗口），通过全局热键（默认 `⌃⌥R`，可自定义）或应用内/菜单/资料库统一快捷键 **`⌘K`** 唤起，冷启直接读取 `<dataDir>/library_cache.json`（<15ms 直出全库数据并后台静默刷新）并自动聚焦搜索框：输入关键词或 `#项目` 即刻跨全库历史（含超 72h 与已归档）过滤；搜索栏下方提供 `全部历史`、`近 72h`、`未落位` 与常用项目快捷芯片（置顶聚焦项目与原地 `+ 新建项目` 入口）。左栏（~300pt）支持 `↑`/`↓` 高速导航与空格多选，右栏常驻直显当前高亮卡片的“当时在讨论什么”（`Session`、`Context`、`Prompt`、`Session Opening` / `Page Lead`）、100% 原始选段、AI 笔记与 `SnippetMetadataEditorView` 行内编辑（无需再按 `⌘I` 展开抽屉，懒加载沿用 `inFlightCaptureEntries -> OfflineOutbox -> LocalNotesStore + Memos /comments` 三层通道）；底部键盘动作条提供 `⏎` 复制带脉络片段、`⌘O` 打开原网页/回跳原会话、`⌘P` 落位或原地新建项目、`⌘⏎` 展开接聊草稿框、`⌘E` 归档、`⌘⌫` 删除（行内确认条）与分级 `Esc` 收起，中文输入法组合态（`hasMarkedText`）严格透传。外部跳转由显式 `SourceLocator` 建模：`http(s)` 网页核对 `NSWorkspace.shared.open` 返回值，Antigravity / DSH 会话优先经私有队列直达原会话，未就绪时诚实降级为复制会话 ID 与唤醒宿主。
- **全局快捷键 `AppShortcuts.swift`**，`ShortcutAction` 定义捕获（默认 `⌃⌥⇧⌘S`）与浮窗（默认 `⌃⌥R`）两个动作；启动时通过 `CodingRewind.captureSelectionShortcutSchemaVersion` 执行一次性 v2 迁移，仅将未自定义的旧版默认 `⌃⌥S` 平滑升级至 `⌃⌥⇧⌘S`，保留用户显式清空或自定义组合。`KeyboardShortcuts.Name` 是配置唯一来源，`AppShortcuts` 组织校验、真实注册状态与动作，主菜单、状态菜单、划词胶囊及 HUD 提示从同一配置派生。设置直接使用上游 Recorder，实时保存，清空保留禁用值，恢复默认仍走校验。系统快捷键、动作重键和当前主菜单冲突阻止保存；运行时注册失败保留配置，显示原始 OSStatus 并提供重试。仅实际生效的绑定显示菜单 keyEquivalent，录制期间暂停不显示失败。库内既有 Carbon 注册以独占选项申请，其他独占注册的冲突会返回失败；macOS 允许独占注册优先于其他应用的共享注册，无法枚举全部其他应用绑定。菜单跟踪按已接受的 keyDown 配对 keyUp，不受修饰键先释放影响。Carbon 注册与菜单跟踪负责事件，应用不另设监听器。`AppCoordinator` 在异步捕获期间拒绝重入，避免热键、菜单和按钮重复入队。
- **可编辑接聊草稿框与宿主对话闭环**，勾选卡片按下 `⌘Return`（或点击“开始对话”），先在浮窗内打开可编辑多行草稿视图 `HUDConversationDraftView`（`Esc` 返回卡片列表），由 `ConversationPrompt` 预填包含每张卡片标识（中文 `- 卡片 ID：\`<id>\``、英文 `- Clip ID: \`<id>\``）、脉络抬头、原始选段及出处链接的共享 Markdown 提示词；当 `aiAccessMode == .readWrite` 时，末尾附带闭环说明，提示宿主 AI 在归纳推演后可凭卡片 ID 调用 `append_snippet_note` 将结论挂回原卡片，或调用 `create_snippet` 将新生成的提纲草稿暂存回 Coding Rewind（`aiAccessMode == .readOnly` 时省略该回写说明）。选中 Antigravity 时主操作（`⌘Return`）为 `复制并唤醒 Antigravity`，次要操作为 `直接新建对话`（经官方 sidecar 调用 `agentapi new-conversation`）；选中 DSH 时主操作（`⌘Return`）为 `填入 DSH 新会话`（经轻量 DSH Desktop 插件复用空白会话并以 `whenDraftExists: 'append'` 预填草稿不自动发送，自动归档勾选文案切换为「填入后归档」），次要操作保留 `复制并唤醒 DSH`（宿主未就绪报错时完整保留草稿不丢失）。`AppCoordinator` 唯一持有草稿、目标与归档意图；目标偏好保存到 `conversation-host.json`，默认 Antigravity（旧版 `"codex"` 在启动时自动迁移为 `"dsh"`）。已有任一宿主待确认或待归档请求时始终优先恢复它，只有确认宿主实际收件或预填后才允许自动归档。
- **AI 接入与权限面板**，桌面端“设置 → AI 接入”展示本机 MCP 二进制状态、只读与读写切换开关（原子写入 `<dataDir>/config.json` 的 `ai_access_mode` 字段并保留 `memos_url`，默认 `"read_write"`；当环境变量 `CODING_REWIND_AI_ACCESS` 非空时覆盖磁盘配置、禁用界面开关并展示环境管理提示）以及一键复制标准零明文 `mcpServers` JSON 配置按钮（面向 Claude Desktop、Cursor、DSH、Antigravity 等宿主）。
- **开机自启动、校验自动更新与双语界面 `LoginItemController.swift`、`AppUpdater.swift`、`Localization.swift` 与 `AppStrings.swift`**，`applicationDidFinishLaunching` 首行同步采样 `NSAppleEventManager.shared().currentAppleEvent`（识别 `keyAELaunchedAsLogInItem`）与 `--restarted-after-update`/`--background` 参数，使系统登录启动与更新重启保持静默驻留，而常规打开与 Dock 重开正常聚焦浮窗。`AppUpdater` 在私有 `<dataDir>/updates/` 目录暂存 GitHub Releases 资产，依次执行 `SHA256SUMS.txt` 摘要比对、`ditto` 解压与 `lsregister -u` 注销、`SecStaticCodeCheckValidityWithErrors`（含 `kSecCSStrictValidate`）及 `BundleSignatureAuthority.canReplace`（阻止 `Developer ID` 被 ad-hoc 或不同 `TeamIdentifier` 覆盖以保护 TCC 辅助功能授权），就绪后同步刷新 `bin/coding-rewind-sidecar` 与 `bin/coding-rewind`，并通过等待原 PID 退出的原子交换脚本完成回滚安全升级。桌面端采用纯枚举 `switch` 双语词表以兼容独立无 bundle 的辅助进程，网页扩展采用 `_locales/` 与 `i18n.js` 实时重渲染，云端 `enricher.py` 支持 `REWIND_SUMMARY_LANGUAGE=auto|zh-Hans|en`，三端共享不变的 Memos 标签与引用头契约。
- **本地离线韧性**，未配置地址或网络异常时，采集与 `create_snippet` 请求追加写入 `<dataDir>/outbox.jsonl` 并镜像更新 `<dataDir>/hot_cache.json`，纯本机模式下的 `append_snippet_note` 原子写入 `<dataDir>/local_notes.json`；断网时从本地缓存显示热卡，网络恢复后凭 `?memoId=<clientClipId>` 幂等冲刷队列。

刷新请求在网络等待前记录请求编号和本地卡片版本，提交时核对仍为最新、卡片未变化且捕获已结束。过期成功或失败响应都不覆盖当前卡片、缓存或提示。有效提交重读当前 outbox，并把同一合并结果交给 UI 与热缓存。捕获不会等待刷新网络请求；交错时放弃旧刷新，后续刷新再读取远端更新。

### 3. 浏览器 Manifest V3 薄剪藏扩展

位于 `extensions/web-clipper/`，零外部 npm 依赖且空闲态零额外模块加载，覆盖任意 `http://*/*`、`https://*/*` 网页并对 `chatgpt.com`、`chat.openai.com`、`claude.ai` 与 `gemini.google.com` 提供对话脉络提取：

- **纯函数提取层 `extractors.mjs`**，仅在实际保存选区时按需懒加载。参照 MIT 项目 `revivalstack/ai-chat-exporter`、`pionxzh/chatgpt-exporter`、`obsidianmd/obsidian-clipper`、`kepano/defuddle` 与 `mixmark-io/turndown`，把 DOM `Selection` 清洗转换为保留围栏代码块语言标识、Shiki / Expressive Code 逐行换行、GitHub `table.highlight` 代码表格、图片相对链接、GFM 任务列表、`<mark>`、`<kbd>` 与 `<details>/<summary>` 的 Markdown，自动剥离语法高亮器行号列并清洗普通网页 `og:site_name` 标题后缀；在 AI 聊天站点通过声明式 `TURN_ADAPTERS` 提取会话 ID、整个会话第 1 轮用户消息（`Session Opening`，约 300 字）、紧邻前序提问与截至当前消息的最近 4 轮问答文本（总长截断在 4000 字符以内）；在普通 `#source/web` 网页提取 `h1`、最近小标题、页面导语及正文开头 3 至 5 行（`Page Lead`，约 300 字），并按 W3C URL Fragment Text Directives 规范在 `sourceUrl` 生成词边界对齐的 `#:~:text=[prefix-,]textStart[,textEnd][,-suffix]` 锚点（幂等替换已有 `:~:` 并保留原有 `#hash`）。
- **页面内单动作暂存胶囊、范围控制与后台直连投递 `content.js`、`background.js`、`memos_payload.mjs` 与 `options.js`**，参照 MIT 项目 `mem0ai/mem0-chrome-extension`、`obsidianmd/obsidian-clipper`、`crimx/ext-saladict`、`floating-ui/floating-ui` 与 `ChatGPTBox-dev/chatGPTBox`，通过 `GestureGate` 仅对主按键拖拽、双击、Shift 扩展选区及键盘选区展示 Shadow DOM 隔离的“暂存”胶囊，避让可编辑输入框与在线代码编辑器（放行 `readonly` 与 `aria-readonly="true"`），按 `Range.getClientRects()` 单行上方居中、多行正向尾行下方或反向首行上方就近锚定，并在脚本重注入时调用 `__CODING_REWIND_HOOK__.dispose()` 清理旧宿主与监听器。选项页支持切换胶囊生效范围（全部网页 / 仅 AI 聊天网站 / 关闭）与排除域名列表（默认排除 Google Docs/Sheets/Slides、Figma、Canva），右键菜单、`⌃⌥⇧⌘S`（`Hyper+S`）与 `Alt+Shift+S` 在任意页面始终可用。后台 Service Worker 直接携带 `Authorization: Bearer <token>` 写入 `Memos` REST 接口，断网或服务端 5xx 时在 `chrome.storage.local` 缓存最多 50 条待发记录并幂等重试；只有队列写入成功才反馈待同步，本地存储拒绝会显示保存失败。

### 4. Antigravity 2.x 官方插件与单二进制 CLI / MCP

位于 `Sources/ConversationSidecar/`、`antigravity-pane/`、`Sources/CodingRewindCLI/`、`Sources/CodingRewindCore/Hosts/AntigravityIntegration.swift`、`Sources/CodingRewindCore/Hosts/AntigravityActionHandoff.swift`、`Sources/CodingRewindCore/Repository/SnippetRepository.swift` 与 `Sources/CodingRewindCore/Storage/DeveloperCredentialsResolver.swift`：

- **按选区与 CLI 定位上下文 `AntigravityCaptureContext.swift`**，只读取已确认编号对应的 `~/.gemini/antigravity/brain/<conversationId>/.system_generated/logs/transcript.jsonl`，在完整记录中查找唯一匹配消息（或按 `--step-index` / `--role` 优先匹配）并提取 `MessageAnchor`（`stepIndex`、`turnIndex`、`role`）。上下文截止所选消息，最多含该用户轮及前三轮。桌面划选捕获与 `coding-rewind create --source antigravity --source-url conversation://<uuid>`（含画布收藏按钮调用）共用同一解析路径，匹配成功时自动附带 `<!-- rewind-context-v1 -->` 评论并在待整理状态写入 `#rewind/has-ctx`；重复或无法匹配时保留原文与已确认会话链接，省略提问和上下文，不读取其他会话。旧的全局最新 Hook 快照不再参与捕获。
- **固定二进制落点、插件安装/卸载与运行时诊断**，参照 MIT 项目 `wxtsky/CodeIsland`，应用启动、插件安装与自动更新将 `coding-rewind-sidecar` 与 `coding-rewind` 拷入固定路径 `~/Library/Application Support/CodingRewind/bin/`（同时清理历史遗留旧脚本），并将 `antigravity-pane/` 原子暂存至 `<dataDir>/antigravity-pane/`（`0700` 目录、`0644` 文件，拒绝写入 `.build/` 临时目录与符号链接路径），向 `~/.gemini/config/plugins/coding-rewind/` 写入 `plugin.json`、`coding-rewind/launcher` 与 `coding-rewind/pane` 两个 sidecar 配置以及说明全部 12 个领域 MCP 工具、条件全历史查询默认值、跨机工作区项目召回流程（`list_places` 按 `externalRef`/别名匹配当前工作区 → `list_snippets(place)`/`search_snippets` 全历史拉取 → `get_snippet(include_context: true)` 读取 `Prompt`/`Session Opening`/`Recent Turns` 与原样 `verbatimText`）、只读权限边界及按卡片 ID 回写结论的 `skills/rewind/SKILL.md`。升级只撤下本插件生成的旧 Hook 处理器，保留其他处理器与已有用户数据。`coding-rewind/pane` 要求 Node `>= 22.13`，`AntigravityIntegration.resolveNodeRuntime` 依次探测 `PATH`、`/opt/homebrew/bin/node`、`/usr/local/bin/node` 并在缺失时自动回退至 Antigravity 自带 `~/Library/Application Support/Antigravity/bin/agy-node`；桌面端“设置 → 插件与权限”提供 `AntigravityRuntimeDiagnostics`（展示 `Node` / `agy-node` 版本、DevTools 端口文件状态与可复制启动命令 `open -a Antigravity --args --remote-debugging-port=0`）以及 `AntigravityIntegration.uninstall`（移除插件目录、`coding-rewind/launcher` 与 `coding-rewind/pane` 注册、暂存的 `antigravity-pane/`、`handoff/` 与 `antigravity-actions/`，默认保留本地片段与配置）。
- **官方 Aux Pane Sidecar、三层运行模式与私有交互队列（`antigravity-pane/`）**：
  - `antigravity-pane/main.mjs` 以 `has_web_ui: true` 与 `SIDECAR_UI_ENTRYPOINT_AUX_PANE` 挂载于 Antigravity 侧边栏，所有读写均经 `lib/cli-bridge.mjs` 调用本机 `coding-rewind` CLI（含 `--color` / `--clear-color` / `--step-index` / `--turn-index` / `--role`），绝不直接读取 Memos 令牌；侧栏内置 `⌘K` 快捷键快速聚焦搜索框，并在按匹配工作区项目（`workspacePlaceBtn` / `placeFilter`）或关键词检索时自动切换全历史时间窗（`window=all`）确保跨机历史素材不漏检；按宿主环境自动分级为三层运行模式：
    1. **CDP 增强**（`lib/cdp-host.mjs` + `lib/inject-client.js`）：仅在 Antigravity 以 `--remote-debugging-port=0` 启动并生成有效 DevTools 端口文件时连接，解锁消息级滚动定位、Lexical 输入框直接插引与可选画布收藏按钮。
    2. **官方侧栏 Zero-CDP**（运行于 Antigravity 侧栏 iframe 且加载官方 `/preload.js`，未开调试端口）：通过 `window.sidecar.ui.toggleConversation` 切换原会话、`window.sidecar.ui.addArtifactComment` 发送片段引用、`window.sidecar.onWorkspaceChange` 按当前工作区 URI 匹配活跃位置（优先 `externalRef`，回退 slug/alias/title）提供一键范围筛选；在侧栏点击「新开对话」后轮询 `GET /api/handoff/<requestId>`（读取 `0600` launcher 回执），成功拿到 `conversationId` 即自动切入新会话。
    3. **独立页面仅浏览**（脱离宿主 iframe 打开且无调试端口，即 `window.parent === window`）：保持完整浏览、检索、5 色筛选、行内编辑与归档，隐藏会话跳转并将引用回退至剪贴板。
  - 私有 `0600` 配置文件 `<dataDir>/antigravity-pane-settings.json`（由 `lib/pane-settings.mjs` 执行目录属主、权限与非符号链接校验后原子写入）保存画布暂存按钮偏好，默认 `canvasButtonsEnabled: false`（`showOnUser: true`、`showOnAssistant: true`、`defaultColor: "amber"`）。仅在用户于面板设置中主动开启后才向聊天画布注入消息暂存按钮，创建时一并附带消息锚点、所选默认色标及由 `coding-rewind create` 自动解析的 transcript 上下文。
  - 私有动作队列 `<dataDir>/antigravity-actions/`（`AntigravityActionHandoff.swift` 与 `lib/action-queue.mjs`）采用短 TTL（默认 5 秒）的文件请求/回执契约承载桌面浮窗与资料库发起的 `jumpToSnippet`（携带 `sessionId`、`fingerprint` 及可选 `stepIndex`、`turnIndex`、`role`）与 `insertQuote`（携带 `text` 与可选 `sessionId`）。CDP 不可用时，队列经 `web-ui.mjs` 的 `/api/events` SSE 通道向具备能力的已连接官方侧栏 iframe 派发 `pane.action`，由侧栏执行 `window.sidecar.ui.toggleConversation` / `addArtifactComment` 并经 `POST /api/action-result` 回传 `sidecar:toggleConversation` / `sidecar:addArtifactComment` 策略结果；仅当 CDP 与侧栏均不可用时返回 `unavailable`。
- **单二进制 CLI 与内嵌领域 MCP**，`coding-rewind` 直接链接 `CodingRewindCore` 的 `SnippetRepository` 与 `DeveloperCredentialsResolver`，提供 14 个子命令（`list`、`search`、`get`、`create`、`update`、`note`、`archive`、`delete`、`place`、`link`、`tensions`、`sleep`、`install-path`、`mcp`）与 `coding-rewind mcp` 标准 `stdio` JSON-RPC 2.0 服务。MCP 服务提供 12 个领域工具（`list_snippets`、`search_snippets`、`get_snippet`、`archive_snippet`、`create_snippet`、`update_snippet_metadata`、`append_snippet_note`、`list_places`、`upsert_place`、`apply_knowledge_graph`、`list_knowledge_tensions`、`triage_duplicates`）。物理删除 `delete` 严格保留给终端 CLI 与桌面端人工操作，绝不向 Agent MCP 暴露。
  - 每次 MCP 工具调用实时读取 `AIAccessMode`。在 `read_only` 下，6 个读取工具保持可用，6 个写入工具和 CLI 写删命令均被拦截。MCP `triage_duplicates` 只预览重复分组。CLI `sleep`（别名 `triage-duplicates`）默认只预览，`--batches` 列出历史批次，`--apply` 归档和 `--undo` 撤销均需写权限。
  - CLI `parseListOrSearchOptions` 与 MCP `parseQuery` 共用 `SnippetFilterParser.defaultWindowHours(place:searchText:conversationID:)`：无过滤条件浏览默认列表保持近 72 小时活跃窗口，只要传入 `place`、`query` 或 `conversation_id` 且未显式指定 `window`/`window_hours`，默认自动放开全历史（`window: "all"`），避免跨机写作或按项目检索时漏掉 72 小时前的历史素材；同时仍支持显式传 `window` / `window_hours` 与 `status: "synthesized"` / `"all"`，并在未配置云端或断网时自动回退服务本机 `library_cache.json`、`hot_cache.json`、`outbox.jsonl` 与 `local_notes.json`（`localOnly` / `offlineFallback`；离线状态下仅允许删除尚在本地 `outbox.jsonl` 的未上传暂存，拒绝删除已同步卡片）。通过 `~/.config/agent-mcp/servers.json` 或设置页一键复制配置指定 `command: "${HOME}/Library/Application Support/CodingRewind/bin/coding-rewind"` 与 `args: ["mcp"]` 即可跨宿主接入，任何 JSON 配置文件均不落盘明文令牌。

### 接聊请求与回执

`ConversationHandoff.swift` 为 Antigravity 保留 `handoff/` v1 文件契约，为 DSH 使用独立 `dsh-handoff/`。旧 sidecar 不会消费 DSH 请求。两条通道均在调用前先落盘 `dispatching`，不明结果保持 `unknown` 并禁止重发。请求、回执和逐卡归档进度只有既有 store 一个所有者，没有额外业务数据库或分阶段检查点。

Antigravity 成功只认结构化回执中的会话编号。DSH 成功只认 DSH Desktop 插件前端确认空白会话已打开且 `requestDraftInitialization(..., { whenDraftExists: 'append' })` 返回 `'applied'` 后写回的会话编号。请求在 45 秒后过期，未发布完整的请求会在过期后收敛为 `expired`，不会补发。成功、拒绝、过期或未知结果都会清理请求正文。已完成回执保留七天，仍被当前请求引用的回执继续保留，避免重启后失去结果。归档进度按卡片编号单独保存，重试不会重复投递。

安装器保留宿主配置的其他字段和已有 `projectId`。sidecar 检测到稳定二进制被替换后退出，由宿主的 `always` 重启策略启动新版。两者均不读取 Memos 令牌。

### DSH（DeepSeek Harness）桌面端双向协同插件

位于 `dsh-plugin/coding-rewind-dsh/`（随应用包打入 `Contents/Resources/dsh-plugin/coding-rewind-dsh/`，零第三方运行依赖，MIT 许可），由 `DSHIntegration.swift` 暂存至 `<dataDir>/dsh-plugin/coding-rewind-dsh/`（写入显式 `dataDir` 的 `0600` `runtime-config.json`）并经 `dsh plugin --profile desktop add` 注册至 `~/.dsh/profiles/desktop`（`CODING_REWIND_DSH_BIN` 覆盖 CLI 路径，`CODING_REWIND_DSH_HOME` 隔离 QA 目录，子进程环境剔除 `CODING_REWIND_*` 与 Memos 凭据）：

1. **Host / Client 桥接**：Host 半侧通过 `ctx.webServer.register` 注册精确路由 `POST /coding-rewind/api`（强校验同源 / `dsh-app://app`、`application/json` 与 2 MiB 上限，拒绝跨站请求），Client 半侧以 classic `__ModuleLoader__.load` 注册并经长轮询接收指令，无活跃 Client 或中途断连分别诚实收敛为 `rejected` 或 `unknown`。
2. **空白会话预填（`dsh-handoff/`）**：Client 按「当前主视图会话所属工作区 → 最近活跃工作区 → 默认工作区」解析目标工作区，调用官方 `ctx.uiWorkspace.openWorkspace` 与 `ctx.conversation.input.requestDraftInitialization(binding, { prompt, whenDraftExists: 'append' })` 追加填入草稿而不自动发送，确认 `'applied'` 后回报 `sessionId` 写回回执并唤醒 `DeepSeek Harness.app`。
3. **选区下方暂存胶囊与上下文（`dsh-captures/` 与 `dsh-active-session.json`）**：Client 在 `[data-text-interaction-source]` 聊天正文选区下方 8px 渲染闭合 Shadow DOM「暂存」胶囊（避让 DSH 顶部原生引用栏），提取保真 Markdown 并由 Host 经 `ctx.sessionQuery` 补齐活跃会话消息轮次写入私有 `dsh-captures/requests/`；`CodingRewindApp` 经 `DSHCaptureBridgeWatcher` 消费入库（`#source/dsh`、`dsh-session://<sessionId>`）并写回 `saved` / `queued_offline` / `failed` 回执。全局热键 `⌃⌥⇧⌘S` 同时借助 `DSHCaptureContext.swift` 读取 `dsh-active-session.json` 经 `ConversationContextSlicer` 唯一匹配补齐上下文。
4. **原会话直达回跳（`dsh-actions/`）**：`SourceLocator.dshSession(sessionID:)` 绝不投递未注册协议给 LaunchServices，而是经 `DSHActionStore` 请求 DSH 插件执行 `ctx.uiWorkspace.openSession(sessionId)` 并激活窗口，未就绪或会话不存在时自动回退复制会话 ID 并提示。

## 通用灵感采集

「快速暂存」复用选区采集的私密片段与离线队列。单独输入 HTTP(S) 链接时保留回跳地址。终端可通过 `create --stdin --git-file` 保存内容和 Git 出处。CLI 在选定提交的 Git 对象中验证文件及可选行范围，生成固定到提交的 HTTPS 链接。Memos 只收到回跳链接与仓库相对位置。

桌面采集从本机偏好读取 `CapturePreferences`，覆盖选区、DSH 胶囊和快速暂存。浏览器扩展从 `chrome.storage.local` 读取独立的标签、上下文和 AI 设置。两端在创建离线队列条目前将采集选择固化到正文与评论。快速暂存可覆盖这一次的默认项目或主题、标签和 AI 设置。CLI 与 MCP 的显式创建继续按调用参数执行。

关闭 AI 整理时，片段以 `#rewind/ready` 直接入库，增强器跳过它。该状态表示片段已就绪。上下文由单独的开关决定，开启时仍可写入 `PRIVATE` 评论。`#rewind/has-ctx` 只用于待增强片段的上下文等待窗口。

Chrome 的书签动作只保存页面 URL 和标题。正文动作绑定用户触发时的顶层页面，提取可见阅读区并沿用现有 Markdown 转换和后台离线队列。普通网页的选区捕获继续保留 Page Lead 与文本锚点。正文动作对隐藏内容、表单、编辑区、隐身窗口与已知 AI 对话站点关闭。

桌面每次可显式添加一个不超过 8 MiB 的文件或剪贴板截图。原件进入权限为 `0600` 的既有队列，待同步原件合计上限为 64 MiB。OCR、PDF 文字层及 UTF-8 文件文本在本机提取，有限长度的提取结果写入片段正文，原件字节独立保存。首行 `#rewind/original` 在整理、落位和归档时保留。脉络面板从待同步队列或 Memos 读取原件，由用户选择导出位置。

原件先持久化再尝试联网。客户端用片段 ID 派生固定附件 ID，向已确认的私有 memo 添加附件。原件带固定版本前缀以避免 Memos 转换图像字节。重试先确认附件归属、文件名和原件内容。同步和删除使用单独的非阻塞操作租约，队列文件的事务锁仅用于本地读改写。已尝试远端写入的原件需要确认服务端删除，避免同步失败后的远端残留。

接口依据见 [Memos 26.11.0 AttachmentService](https://github.com/usememos/memos/blob/26.11.0/proto/api/attachment_service.proto) 与 [MemoService](https://github.com/usememos/memos/blob/26.11.0/proto/api/memo_service.proto)。

## Memos REST 共享线级契约

桌面端、浏览器扩展、云端增强器与单二进制 Agent 接口严格共用同一套 REST 契约：

### 1. 创建初始片段与 AI 直接暂存（`create_snippet`）

客户端或 Agent 生成满足 `^[a-zA-Z0-9]([a-zA-Z0-9-]{0,34}[a-zA-Z0-9])?$` 的幂等标识 `clientClipId`，调用 `POST /api/memos?memoId=<clientClipId>`，请求体 `visibility` 固定为 `PRIVATE`。来源平台标签集合为 `#source/<antigravity|dsh|chatgpt|claude|gemini|macos|web|agent>`，首行同时支持附加经清洗的自定义 `#<tag>` 标签，以及至多一个互斥的 5 色视觉色标 `#color/<amber|blue|green|purple|rose>`（单片段仅保留一种色标，与自定义标签、位置标签 `#project/*`/`#topic/*`/`#person/*` 及状态标签完全正交；写入新色标时自动替换已有 `#color/*`，`--clear-color` 清除全部 `#color/*`）。`> **Source:**` 行尾还支持可选的不可见消息锚点后缀 `<!-- rewind-anchor:step=<n>;turn=<n>;role=<user|assistant> -->`（`step`、`turn` 为非负整数，`role` 为 `user` 或 `assistant`，缺失字段省略且全空时不输出；在 Markdown 渲染视图下不可见，供客户端解析为 `MessageAnchor` 并在可选 CDP 桥接下精准定位原消息）。附带对话上下文时的初始 `content` 模板如下：

```markdown
#rewind/pending #rewind/has-ctx #source/<antigravity|dsh|chatgpt|claude|gemini|macos|web|agent> [#color/<amber|blue|green|purple|rose>]

> **Source:** [<title_or_app>](<url_or_conversation_deeplink>) · <ISO8601_UTC> [<!-- rewind-anchor:step=<n>;turn=<n>;role=<user|assistant> -->]

<verbatim_selected_markdown>
```

采用默认设置且桌面普通应用或普通网页划选不含上下文时，主记录仍保留 `> **Source:** [<title_or_app>](<url_or_conversation_deeplink>) · <ISO8601_UTC>`（按需携带可选锚点后缀），但省略 `#rewind/has-ctx` 标签，仅保留 `#rewind/pending` 与 `#source/<macos|web>`（及可选 `#color/*`），且不发送空白上下文评论，避免触发增强器等待窗口。

当通过 `create_snippet`（或 `coding-rewind create`）暂存提纲、草稿或总结时，默认来源标签为 `#source/agent`（默认出处标题为 `AI Synthesis`）：若调用时已提供任一结构化抬头（`Title`、`Session`、`Context` 或非空 `Keywords`），首行直接写入 `#rewind/ready #source/<platform>`（及可选 `#color/*`、`#<tag>`）并输出引用块抬头与 100% 原样正文；若未提供结构化抬头，则写入 `#rewind/pending #source/<platform>`（及可选 `#color/*`、`#<tag>`）与 `> **Source:** ...`，交由云端增强器异步补齐。`coding-rewind create` 同样支持 `--color` 及 `--step-index`、`--turn-index`、`--role` 写入对应首行色标与行尾隐藏锚点；当同时传入 `--source antigravity --source-url conversation://<uuid>` 时，CLI 自动调用 `AntigravityCaptureContext` 从本机同会话 `transcript.jsonl` 解析上下文，成功匹配后自动附带 `<!-- rewind-context-v1 -->` 评论并在待整理记录首行写入 `#rewind/has-ctx`。

### 2. 挂载会话与页面导语上下文评论及 AI 笔记评论（`append_snippet_note`）

若存在非空的会话 ID、消息锚点、会话首轮开场提问、普通网页导语、紧邻提问或近期对话轮次，客户端从创建响应 `name` 字段取出 `serverId`，调用 `POST /api/memos/<serverId>/comments?commentId=<clientClipId>-ctx` 写入 `PRIVATE` 评论（代码围栏感知解析，空字段与空小节省略，`Step Index:`、`Turn Index:`、`Message Role:` 为可选锚点头部，`### Session Opening` 与 `### Page Lead` 互斥）：

```markdown
<!-- rewind-context-v1 -->
Session Title: <sessionTitle>
Session ID: <sessionID>
Step Index: <n>
Turn Index: <n>
Message Role: <user|assistant>
Prompt: <prompt>

### Session Opening
<first user message of the session, ~300 chars>

### Recent Turns
<up to 4 preceding User/Assistant turns>
```

普通网页（`#source/web`）提取到非空 `Page Lead` 时同样打上 `#rewind/has-ctx` 并写入 `### Page Lead` 小节供浮窗预览与 `rewind-enricher` 摘要消费；完全不含任何上下文或导语时省略 `#rewind/has-ctx` 且不发送空白评论。

当通过 `append_snippet_note`（或 `coding-rewind note`）向已有片段追加推演结论或批注时，生成满足同一 `<= 36` ASCII 字节正则的 `noteCommentId`，调用 `POST /api/memos/<serverId>/comments?commentId=<noteCommentId>` 写入首行带 `<!-- rewind-note-v1 -->` 标记的 `PRIVATE` 评论：

```markdown
<!-- rewind-note-v1 -->
Created At: <ISO8601_UTC>
Author: <single_line_author>

<verbatim_note_markdown>
```

`<!-- rewind-note-v1 -->` 与 `<!-- rewind-context-v1 -->` 在解析层严格双向隔离，互不混读；在未配置 Memos 地址的 `localOnly` 模式下，笔记原子写入 `<dataDir>/local_notes.json`。调用 `get_snippet`（或 `coding-rewind get`）时，客户端合并云端 `<!-- rewind-note-v1 -->` 评论与本地笔记、按评论标识去重并按创建时间升序返回 `notes`。

### 3. 幂等增强、元数据更新（`update_snippet_metadata`）与原文保真回写

`rewind-enricher` 扫描到含 `#rewind/pending` 的记录后按以下状态机流转：

1. 若记录已含 `#rewind/ready` 或 `#rewind/synthesized`，直接跳过，保证重复投递零额外模型调用。
2. 若记录含 `#rewind/has-ctx`，拉取 `/api/memos/<serverId>/comments` 查找含 `<!-- rewind-context-v1 -->` 的评论；若尚未到达且距创建时间不足 15 秒则暂缓等待下一轮，满 15 秒后以现有信息继续处理。
3. 调用环境变量配置的 OpenAI 兼容 `chat/completions` 接口请求严格 JSON 结构 `title`、`session_topic`、`context_summary` 与 `keywords`。
4. 通过 `PATCH /api/memos/<serverId>?updateMask=content` 原子替换顶部标签与引用头，原样保留首行既有的 `#color/<amber|blue|green|purple|rose>`、`#role/<question|claim|evidence|decision>`、位置标签、自定义标签与 `#rewind/original`，以及引用块内全部合法 `> **Link:**` 有向边行与 `> **Source:**` 行尾的 `<!-- rewind-anchor:... -->` 后缀，100% 保持 `<verbatim_selected_markdown>` 原封不动：

```markdown
#rewind/ready #source/<platform> [#color/<amber|blue|green|purple|rose>] [#role/<question|claim|evidence|decision>]

> **Title:** <title>
> **Session:** <session_topic>
> **Context:** <context_summary>
> **Keywords:** <kw1>, <kw2>, <kw3>
> **Link:** <supports|contradicts|answers|supersedes|derives-from> `<targetId>` [· <single-line rationale>]
> **Source:** [<title_or_app>](<url_or_conversation_deeplink>) · <ISO8601_UTC> [<!-- rewind-anchor:step=<n>;turn=<n>;role=<user|assistant> -->]

<verbatim_selected_markdown>
```

Agent、终端、桌面 `SnippetMetadataEditorView`、`LibraryCompareBenchView` 或 Aux Pane 执行 `update_snippet_metadata` / `apply_knowledge_graph`（`coding-rewind update` / `coding-rewind link`）时遵循同一原文零篡改铁律：只允许重写首行标签（含状态标签归档/取消归档流转、互斥单色 `#color/*` 与互斥认识论角色 `#role/*` 替换/清除，以及自定义 `#<tag>` 增删）与顶部引用块元数据（`Title`、`Session`、`Context`、`Keywords`、`Link`），`> **Source:**` 及其行尾 `<!-- rewind-anchor:... -->` 后缀与正文区域的 `<verbatim_selected_markdown>`（包括代码围栏、缩进空行与正文内出现的 `#tag` 或同名 `> **Link:**` 文本）必须 100% 逐字节原样保留。`apply_knowledge_graph` 在执行任何写入前全量校验 `clip_id`、`source_id` 与 `target_id` 均存在于当前库且无自环，任一非法引用整批拒绝。确定性张力引擎 `KnowledgeTensionDetector` 零 LLM 成本本地计算 `contradiction`、`answered_open_question`、`open_question`、`unsupported_claim`（已被 `supersedes` 取代的旧主张不再重复告警）、`superseded_active` 与 `expiring_hot` 六类张力，供三栏资料库（`待消化张力`、`⌥3` 折叠串读、`⌥D` 瞬态并排对照台）与 `list_knowledge_tensions` 共同消费。

### 4. 热流读取与成文归档

客户端从 `GET /api/memos?pageSize=100` 开始，沿 `nextPageToken` 读完所有页后按记录编号合并并落盘 `<dataDir>/library_cache.json`；任一页失败都不发布部分结果。桌面极速回溯面板默认在无过滤浏览时展示近 72 小时活跃热流，输入关键词或切至项目芯片时跨全库历史即时检索；`coding-rewind` CLI 与 `coding-rewind mcp` 在无过滤浏览时保持 72 小时活跃默认值，传入 `place`、`query` 或 `conversation_id` 且未显式指定时间窗时默认放开全历史（`window: "all"`），并始终支持显式传 `window` / `window_hours` 与 `#rewind/synthesized` 归档片段；当片段已完成成文消费或需要调整状态时，可通过 `PATCH /api/memos/<serverId>?updateMask=content`（`archive_snippet`、`update_snippet_metadata`、`coding-rewind archive`/`update` 或 HUD 归档操作）将状态标签翻转为 `#rewind/synthesized` 退出热流池（或取消归档恢复至 `#rewind/ready` / `#rewind/pending`），全程保留 100% 原文不变；确认永久移除时，仅限用户在桌面浮窗（底部行内确认或按住 `Option` 跳过确认）或终端 `coding-rewind delete <id>` 触发 `DELETE /api/memos/<serverId>`（MCP 绝不暴露物理删除），同时清理本机 `hot_cache.json`、`outbox.jsonl` 与对应本地状态（已同步卡片在未连通 Memos 时拒绝离线删除）。

### 5. 位置（Places）记录与落位标签

位置是用户的项目、主题与人物，类型固定为 `project`、`topic`、`person`，短名 `slug` 须满足 `^[a-z0-9]+(-[a-z0-9]+)*$` 且不超过 28 个字符（桌面 UI 新建时由 `PlaceSlug.derive(from:)` 按英文 kebab-case 或中文拉丁转写自动派生确定性短名）。每个位置是一条 `PRIVATE` Memos 记录，`memoId` 由类型与短名确定性派生为 `pl-<p|t|u>-<slug>`（`p` 项目、`t` 主题、`u` 人物），`coding-rewind place add`、MCP `upsert_place` 与桌面端 `AppCoordinator.createPlace`（通过划词胶囊项目浮层与 `HUDPlacePickerView` 原地新建）重复执行即幂等更新，并保留引用头之后的自由正文：

```markdown
#rewind/place #project/<slug>

> **Title:** <title>
> **Aliases:** <alias1>, <alias2>
> **Ref:** <Linear 工单、~/Writing 路径或 Notion URL，可省略>
> **Status:** active | archived

<位置页自由正文>
```

位置记录不含 `#rewind/pending|ready|synthesized`，客户端与 `rewind-enricher` 均不会把它当作片段处理。片段落位即在首行追加 `#project/<slug>`、`#topic/<slug>` 或 `#person/<slug>` 标签，经 `update_snippet_metadata` 的自定义标签增删维护，原文零篡改铁律不变。「未落位」不另设标签，由「状态为 `ready` 或 `synthesized` 且无任何位置标签」推导。

`rewind-enricher` 在轮询扫描中顺带收集 `Status: active` 的位置作为词表（60 秒缓存）。只有首行尚无位置标签且词表非空时，提示词才要求输出 0 至 3 个 `places`。增强器只追加词表内的有效位置。已有位置的片段仍会生成摘要。客户端成功拉取位置列表后写入 `<dataDir>/places_cache.json` 供离线落位。新建或更新位置必须在线，不进入 `outbox.jsonl`。

## 凭据解析与环境隔离优先级

所有运行时配置均遵循环境变量高于本地配置、拒绝硬编码与拒绝暗中回退的原则：

| 配置项 | 解析顺序 | 安全边界 |
| --- | --- | --- |
| 数据目录 | `CODING_REWIND_DATA_DIR` > `~/Library/Application Support/CodingRewind` | 禁止指向 `/tmp` 或 `/private/tmp` |
| Memos 地址 | `CODING_REWIND_MEMOS_URL` > `<dataDir>/config.json` 中 `memos_url` | 与 `ai_access_mode` 共享原子保存且互不覆盖；`config.json` 严禁包含任何令牌字段 |
| AI 接入权限 | `CODING_REWIND_AI_ACCESS`（`read_only` / `read_write`） > `<dataDir>/config.json` 中 `ai_access_mode` > 默认 `read_write` | 非空非法环境变量值按故障关闭降级为 `read_only`；环境变量接管时设置页禁用开关并提示来源；`read_only` 下 `coding-rewind mcp` 拒绝全部 6 个写入工具 |
| Memos 令牌 | `CODING_REWIND_MEMOS_TOKEN` > 非 QA 下 `DeveloperCredentials.plist`（`op read`） > macOS Keychain `com.codingrewind.memos` | `CODING_REWIND_QA=1` 时忽略开发凭据并强制切换至 `com.codingrewind.memos.qa`；`DeveloperCredentials.plist` 存在但无效或 `op` 失败时严禁暗中回退个人钥匙串 |
| 宿主 CLI | Antigravity sidecar 提供的 `PATH` | 仅由 sidecar 调用 `agentapi`，返回会话编号后确认成功 |

快捷键偏好使用库的 UserDefaults 存储，应用不维护第二份快捷键 JSON。普通运行使用 `.standard`；`CODING_REWIND_QA=1` 时在创建任何 Name 前注入按 `CODING_REWIND_DATA_DIR` 派生的独立域，重启稳定。QA 可通过 `CODING_REWIND_SHORTCUTS_SUITE` 指定 `dev.codingrewind.qa.` 前缀的域；非 QA 忽略该变量。构建脚本在 QA 模式使用 `dev.codingrewind.app.qa` bundle ID，签名策略不变。

### Absolute read windows and mobile receipts

`coding-rewind list --since 2026-01-01T00:00:00Z --before 2026-01-02T00:00:00Z --fresh --json --limit 500`
reads remote records in a half-open creation interval. Keep the same arguments and add
`--cursor` with the preceding `nextCursor` until `hasMore` is false. The interval is
covered only after a continuous online chain ending in `coverage=complete`.
On a changed snapshot or offline result, retain the gap and restart at page one.
`sourceInstance` identifies the configured single-user Memos endpoint, never a token.
A new comment on an old clip does not change that clip's creation date.

Mobile ingest binds a request key to the original payload, pairing and Memos destination.
A conflict (409) needs review. Retrying the original returns its job. A queued or
running job can be reconciled at gateway startup. Once a comment was claimed,
recovery only reads it back by ID. Temporary read errors keep the job running
and trigger another read after 5 seconds, doubling up to 5 minutes. A completed
read with no matching comment requires manual review. The gateway validates
saved payloads before replay and checks pairing before each new Memos write.
Shares for the same post take turns merging places and appending distinct notes.
Set `CODING_REWIND_NO_GW_REPLAY=1` before starting the gateway to suspend recovery
without clearing the journal. Legacy jobs without a receipt cannot be replayed.
