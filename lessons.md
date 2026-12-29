# 项目教训

实现、评审或验收前阅读相关条目；用户纠正、返工或漏验暴露可复用教训后补记。
已有教训如下；后续沿用文末模板补记。

### 浏览器剪藏不得借自定义 URL 协议中转

**浏览器扩展保存片段时必须由后台 Service Worker 直连服务端 HTTP 接口，不使用自定义 URL Scheme 唤醒桌面应用。**

- 标签：#浏览器扩展 #协议边界 #焦点管理
- 起因与后果：v0.1 提交 `194cdc0` 预设 `coding-rewind://stash` 协议接收口并在 `Info.plist` 注册 `CFBundleURLTypes`，浏览器触发自定义协议会弹出系统打开确认框并抢夺前台窗口焦点，违背零打断顺手暂存的核心目标。
- 修复与证据：v0.2 删除 `StashURLCommand.swift` 及 `Info.plist` 中的自定义协议声明，新增 [extensions/web-clipper](extensions/web-clipper) 由 Manifest V3 后台直连 `usememos/memos` 的 `/api/memos` 接口，页面内仅渲染 2.2 秒 Shadow DOM 轻提示且完全不切走输入焦点。
- 正确做法 `Done right`：网页端采集统一通过扩展后台 `fetch` 直连 `Memos` 实例并维护 `chrome.storage.local` 离线重放队列，桌面端不注册输入型 URL Scheme。
- 验证点：检查 `Sources/` 与 [build-app-bundle.sh](scripts/build-app-bundle.sh) 不存在 `coding-rewind://` 或 `CFBundleURLSchemes`，运行 `./scripts/check` 通过浏览器扩展测试。
- 复发记录：`Seen 1x (2026-11-11)`，v0.1 提交 `194cdc0` 架构走查检出。

### 宿主插件与钩子不得指向临时构建目录

**写入外部宿主配置的二进制与脚本路径必须落在固定安装目录，严禁引用 `.build/` 或临时构建目录。**

- 标签：#安装路径 #宿主集成 #门禁
- 起因与后果：v0.1 提交 `194cdc0` 在安装 Antigravity 插件与钩子时允许直接传入 `.build/` 下的构建产物路径，一旦清理构建缓存或移除临时工作区，宿主每轮对话结束触发钩子都会因可执行文件丢失而报错。
- 修复与证据：v0.2 参照 MIT 项目 `wxtsky/CodeIsland` 改为在安装或修复插件时将 `coding-rewind-hook` 与 [memos-mcp-bridge.sh](scripts/memos-mcp-bridge.sh) 拷入 `~/Library/Application Support/CodingRewind/bin/` 并赋予 `0755` 权限，同时在 [scripts/check](scripts/check) 加入静态门禁拦截非构建脚本引用 `.build/CodingRewind.app`。
- 正确做法 `Done right`：所有供宿主长期调用的辅助二进制与桥接脚本先拷入 `Application Support` 固定目录再写入宿主配置，并由 [scripts/check](scripts/check) 静态阻断 `.build/` 与 `/tmp/` 路径泄漏。
- 验证点：运行 `./scripts/check` 确认静态路径门禁与 `swift test` 全部通过，核对插件安装测试断言生成的命令路径位于固定 `bin/` 目录。
- 复发记录：`Seen 1x (2026-11-11)`，v0.1 提交 `194cdc0` 宿主接线审查检出。

### 选区回退必须投递复制按键并完整还原剪贴板

**辅助功能未读到选中文本时，必须先完整备份剪贴板全部条目并投递模拟复制事件，确认计数递增后再读取且在退出时无条件还原。**

- 标签：#macOS原生 #剪贴板 #选区捕获
- 起因与后果：v0.1 提交 `194cdc0` 在 `kAXSelectedTextAttribute` 未取到文本时没有模拟 `⌘C`，而是直接读取 `NSPasteboard.general` 现有字符串，导致用户在未选中文本或 Electron 特殊视图中按下热键时静默把旧剪贴板内容当成新片段入库。
- 修复与证据：v0.2 在 [MacOSSelection.swift](Sources/CodingRewindApp/Selection/MacOSSelection.swift) 参照 MIT 项目 `tisfeng/SelectedTextKit` 与 `p0deje/Maccy` 重写回退逻辑，先快照全部 `NSPasteboardItem` 原始类型字节与 `changeCount`，投递 `CGEvent` 模拟 `⌘C` 后在有界窗口内检查 `changeCount` 增长，并在 `defer` 块无条件恢复备份条目。
- 正确做法 `Done right`：优先读取辅助功能选区属性，回退剪贴板时严格以 `changeCount` 递增作为复制成功证据，未递增一律视作无选区并给出提示，绝不误存旧剪贴板且绝不污染用户原有剪贴板。
- 验证点：查看 [MacOSSelection.swift](Sources/CodingRewindApp/Selection/MacOSSelection.swift) 确认包含 `changeCount` 对比与 `defer` 快照还原，运行 `./scripts/check` 通过单元测试。
- 复发记录：`Seen 1x (2026-11-11)`，v0.1 提交 `194cdc0` 代码走查检出。

### Antigravity 插件清单与钩子结构必须严格对齐官方规范

当前状态：最新 Hook 快照不能证明选区归属，该上下文管线已退役，改用 [AntigravityCaptureContext.swift](Sources/CodingRewindCore/Hosts/AntigravityCaptureContext.swift) 读取已确认会话记录。以下保留早期故障成因，现行安装只清理本插件生成的旧处理器。

**生成 Antigravity 2.x 的 `plugin.json` 与 `hooks.json` 时必须使用官方规定的纯字符串提示词数组与扁平处理器数组，并直接读取标准输入载荷。**

- 标签：#宿主契约 #Antigravity #钩子
- 起因与后果：v0.1 提交 `194cdc0` 在 [AntigravityIntegration.swift](Sources/CodingRewindCore/Hosts/AntigravityIntegration.swift) 中将 `PostInvocation` 与 `Stop` 误写成嵌套 `hooks` 对象结构，并将 `plugin.json` 的 `suggestedPrompts` 误写成带 `title` 与 `prompt` 的对象数组，钩子还舍弃 `stdin` 现成的 `lastUserInput` 转而逆向猜日志，导致宿主无法正常加载提示词与钩子。
- 修复与证据：v0.2 对照 Antigravity 2.x 官方文档将插件内 `hooks.json` 的 `PostInvocation` 与 `Stop` 改为扁平命令处理器数组，将 `suggestedPrompts` 改为 3 条纯字符串数组，并在当时的 `AntigravityHookRunner.swift` 直接提取 `stdin` 的 `lastUserInput`、`conversationId` 及 `transcriptPath` 最近 4 轮对话写入 `active_turn.json`。
- 正确做法 `Done right`：宿主扩展配置只写官方文档明确支持的字段与层级，优先读取宿主标准输入提供的结构化字段，并用测试固定 JSON Schema。
- 验证点：运行 `./scripts/check` 执行 `swift test`，确认 `plugin.json` 的 `suggestedPrompts` 为 `[String]` 且 `hooks.json` 为扁平处理器数组。
- 复发记录：`Seen 1x (2026-11-11)`，v0.1 提交 `194cdc0` 宿主规范核查检出。

### 单一事实源优先于双库同步与手写胶水服务

**上游开源后端已原生具备存储、事件与 MCP 接口时，直接以其为唯一事实源，不自建重复本地业务数据库与协议胶水层。**

- 标签：#架构收敛 #单一事实源 #凭据隔离
- 起因与后果：v0.1 提交 `194cdc0` 在本机维护了 `StashStore` SQLite FTS5、`WritingStudioViews` 草稿舱及手写 `RewindMCPServer` 约两千行代码，再叠加上云需求就会退化成双库双向同步与脆弱胶水层，同时在 MCP 配置中极易暴露明文访问令牌。
- 修复与证据：v0.2 移除本地业务 SQLite、自建编辑器与手写 `rewind-mcp`，统一以阿里云轻量服务器上的原版 `usememos/memos` 为唯一事实源，由约百行标准库 Python 编写的 [enricher.py](deploy/vps/enricher/enricher.py) 幂等补齐语境抬头，本机仅保留 `hot_cache.json` 与 `outbox.jsonl` 离线缓冲，并通过 macOS Keychain 与 [memos-mcp-bridge.sh](scripts/memos-mcp-bridge.sh) 向原生 `/mcp` 注入令牌。
- 正确做法 `Done right`：客户端只保留轻量选区捕获、72 小时毛玻璃速览浮窗与 `agentapi new-conversation` 拉起动作，持久化与 MCP 工具统一复用 `usememos/memos`；开发与验收开启 `CODING_REWIND_QA=1` 隔离至 `com.codingrewind.memos.qa`，禁止在任何 JSON 配置文件写入明文令牌。
- 验证点：运行 `./scripts/check` 确认无本地业务 SQLite 目标与明文凭据残留，且后端、前端与扩展三端契约测试全部通过。
- 复发记录：`Seen 1x (2026-11-11)`，v0.1 提交 `194cdc0` 架构收敛评审检出。

### Memos 26.10+ 移除 `/api/v1` 前缀导致模拟测试未覆盖真实版本路由变更

**对接固定版本的外部开源后端时，必须以目标真实容器实例核对 HTTP 路由契约，不能仅凭自建模拟桩认定接口路径有效。**

- 标签：#验收 #契约
- 起因与后果：选用原生内置 `/mcp` 的 `neosmemo/memos:26.11.0` 时，`Memos` 自 `26.10+` 起已移除 REST 路由中的 `/v1` 前缀，请求 `/api/v1/memos` 直接返回 `HTTP 410 Gone`；由于桌面端、网页扩展与增强器的单元测试均针对手写模拟桩断言 `/api/v1/memos`，单测全绿却掩盖了真实容器路由变更。
- 修复与证据：上线前针对真实 `neosmemo/memos:26.11.0` 容器联调检出 `410 Gone`，同步将 [MemosClient.swift](Sources/CodingRewindCore/MemosClient.swift)、[enricher.py](deploy/vps/enricher/enricher.py)、[memos_payload.mjs](extensions/web-clipper/memos_payload.mjs) 与 [options.js](extensions/web-clipper/options.js) 三端请求路径统一切换至 `/api/memos`，兼容剥离用户误贴的 `/api/memos` 或 `/api/v1/memos` 地址后缀，并在 [scripts/check](scripts/check) 增加静态门禁阻断 `/api/v1/memos` 回归。
- 正确做法 `Done right`：升级或锁定外部后端镜像标签时先对真实容器跑通端到端契约探测，再将已移除的旧路由写入 [scripts/check](scripts/check) 静态门禁防止回退。
- 验证点：运行 `./scripts/check` 确认静态路由门禁与三端单元测试全部通过，且在 `Sources/`、`deploy/` 与 `extensions/` 非地址清洗行写入 `/api/v1/memos` 会被立即阻断。
- 复发记录：`Seen 1x (2026-11-11)`，上线前针对真实 `neosmemo/memos:26.11.0` 实例联调检出。

### `LSUIElement` 菜单栏应用必须响应打开重入并挂载主菜单与规格化图标

**启用 `LSUIElement` 的 macOS 状态栏应用必须在首次启动与 `applicationShouldHandleReopen` 时显式呈递主界面，同时挂载 `NSApp.mainMenu` 与独立 `NSStatusItem` 模板图标。**

- 标签：#macOS原生 #菜单栏 #图标规格 #验收
- 起因与后果：v0.2 提交 `36cc88b` 在启用 `LSUIElement` 隐藏 Dock 图标的同时，将启动展示限定于 `--show-hud` 参数且未实现 `applicationShouldHandleReopen(_:hasVisibleWindows:)`，导致用户从 Finder 或 Spotlight 打开 `CodingRewind.app` 时窗口数为 `0`；叠加 SwiftUI `MenuBarExtra` 缺少 `NSApp.mainMenu` 导致输入框 `⌘V`/`⌘C` 失效、`Info.plist` 缺失 `CFBundleIconFile` 及默认系统图标在刘海屏右区缺乏辨识度，造成用户点击无响应。
- 修复与证据：移除 `MenuBarExtra`，在 [CodingRewindAppMain.swift](Sources/CodingRewindApp/CodingRewindAppMain.swift) 与 [AppMenusAndStatusBar.swift](Sources/CodingRewindApp/AppMenusAndStatusBar.swift) 改用纯 AppKit 生命周期、`NSStatusItem` + `NSMenu` 状态菜单与完整四栏 `NSApp.mainMenu`，默认启动与重入均唤出浮窗（仅 `--background` 静默驻留），新增 [QuickPeekHUDViews.swift](Sources/CodingRewindApp/HUD/QuickPeekHUDViews.swift) 基于 `auxiliaryTopRightArea` 的刘海安全锚定及独立设置窗口，并通过 [verify-app-icon.swift](scripts/verify-app-icon.swift) 接入 [scripts/check](scripts/check) 校验 `824/1024` 圆角矩形与 `MenuBarIcon` 模板像素边界。
- 正确做法 `Done right`：`LSUIElement` 应用统一使用 AppKit `NSApplicationDelegate` 管理启动/重入窗口反馈、显式注册编辑与操作主菜单以打通响应链快捷键，并将 `AppIcon.icns`（与系统 `Mail.app` 误差 `<= 1 px`）和 `@1x/@2x` 菜单栏模板校验纳入 `./scripts/check`。
- 验证点：运行 `./scripts/check` 通过全部 6 项门禁；通过 `open ~/Applications/CodingRewind.app` 实机验证首次启动与关闭浮窗后二次打开均呈递窗口，且 AX 树包含主菜单与 `Coding Rewind` 状态栏项。
- 复发记录：`Seen 1x (2026-11-11)`，用户实机启动反馈无响应后复现定位。

### 状态标签只属于首行，网络等待不能覆盖新队列

**只解析和更新首行状态标签；离线发送完成后重读队列，仅移除已成功发送且内容未变的条目。**

- 标签：#原文保真 #离线队列 #并发
- 起因与后果：2026-11-12 对 `1d36ca0` 的本机审查发现，全文替换状态标签会改写选区中的同名文字，全文查找归档标签会隐藏正常卡片；网络请求等待期间的新入队条目可能被旧快照覆盖。
- 修复与证据：首行标签处理与队列提交分别收敛到 [DomainModels.swift](Sources/CodingRewindCore/DomainModels.swift) 和 [MemosClient.swift](Sources/CodingRewindCore/MemosClient.swift)，回归在 [CodingRewindCoreTests.swift](Tests/CodingRewindCoreTests/CodingRewindCoreTests.swift)。
- 正确做法 `Done right`：原文保持独立于元数据的字节序列；队列同步读改写以文件事务保护，网络等待不持锁，提交时核对最新条目与发送快照。`AppCoordinator` 的远端刷新也必须检查请求与本地卡片版本，不能用 MainActor 代替跨 await 的提交校验。
- 验证点：运行 `./scripts/check`，覆盖正文内同名标签、UTF-8 原文、并发入队、同 ID 更新及交错刷新。
- 复发记录：`Seen 2x`。2026-11-12 检出旧快照覆盖队列；2026-11-13 架构审查又复现旧刷新覆盖期间捕获成功或失败的新卡与热缓存，队列本身未丢。协调器回归在同一测试入口固定该交错。

### 跨应用快捷键占用须用独立进程验证

**Carbon 同进程重复注册和跨进程占用语义不同，冲突验收必须包含真实独立进程，并区分共享与独占注册。**

- 标签：#macOS原生 #快捷键 #验收
- 起因与后果：2026-11-12 Hyper 快捷键实现中，同进程占用测试能得到 `-9878`，但 GUI 验收发现上游 `RegisterEventHotKey` 的零选项允许不同应用共享组合，不能据此声称跨应用冲突检测有效。
- 修复与证据：库内唯一注册调用改用 `kEventHotKeyExclusive`，初次注册及恢复均报告实际 OSStatus；[AppShortcutsTests.swift](Tests/CodingRewindAppTests/AppShortcutsTests.swift) 使用独立 [ShortcutConflictFixture](Tests/Support/ShortcutConflictFixture/main.swift) 验证共享占用可被独占注册优先处理，独占占用返回 `-9878`，释放后重试恢复。
- 正确做法 `Done right`：依据系统 API 真实能力描述冲突范围，不从已存配置推断生效，也不承诺枚举其他应用所有绑定；跨进程行为不能只用同进程夹具证明。
- 验证点：运行 `./scripts/check`，确认跨进程共享/独占两种情况、初次失败、恢复失败及重试全部通过。
- 复发记录：`Seen 1x (2026-11-12)`，隔离 GUI 验收检出。

### CLI 文件存在不等于宿主环境可用

**验证宿主 CLI 时必须从实际桌面启动环境执行操作，不能只检查可执行文件存在。**

- 标签：#宿主契约 #Antigravity #验收
- 起因与后果：2026-11-12 实测 Antigravity 2.31.2 的 `agentapi` 虽存在，普通外部进程调用仍报 `ANTIGRAVITY_LS_ADDRESS is not set`，不能据此承诺直接创建会话。
- 修复与证据：[AppCoordinator.swift](Sources/CodingRewindCore/Coordination/AppCoordinator.swift) 的回退提示改为复制上下文并打开应用，明确需要新建会话后粘贴发送；运行环境边界见 [README.md](README.md#在-antigravity-接聊)。实机已验证浮窗勾选卡片、完整复制上下文并在 Antigravity 新会话发送。
- 正确做法 `Done right`：先验证宿主提供的运行环境和真实操作结果。本次后续实现使用官方 `coding-rewind/launcher` sidecar，从已安装 HUD 触发并核对宿主新会话；普通桌面进程不直调 CLI，不把入口发现当作集成完成。
- 验证点：运行 `./scripts/check`，由 [ConversationHandoffTests.swift](Tests/CodingRewindCoreTests/Hosts/ConversationHandoffTests.swift) 覆盖结构化回执、重复提交、崩溃恢复与过期清理；从已安装 HUD 核对新会话、原文、失败不归档、应用重启及 sidecar 原位升级。未知结果不自动重发，成功回执不能冒充前台已切换。
- 复发记录：`Seen 1x (2026-11-12)`，桌面接聊实机验收检出。

### 菜单栏许可与 Dock 激活策略分别验收

**菜单栏对象存在不代表系统允许显示；Dock 的目标策略已经生效时，重复设置返回 false 不能当成失败。**

- 标签：#macOS原生 #菜单栏 #验收
- 起因与后果：2026-11-13 实机中，CodingRewind 仍在运行，但系统“菜单栏”的 CodingRewindApp-native 开关关闭；同时应用固定使用 accessory 策略，用户找不到入口。修复后隔离重启又检出，同为 accessory 的重复 setActivationPolicy 返回 false，设置误报失败。
- 修复与证据：恢复系统开关并读回；[AppAppearancePreferences.swift](Sources/CodingRewindApp/Settings/AppAppearancePreferences.swift) 默认显示 Dock，以当前策略判定无需切换的成功情况；设置提供系统菜单栏恢复入口。[AppAppearancePreferencesTests.swift](Tests/CodingRewindAppTests/Workspace/AppAppearancePreferencesTests.swift) 的真实 AppKit 回归在修复前断言失败，修复后通过。
- 正确做法 `Done right`：先核对正在运行的实际可执行文件在系统菜单栏列表中的许可，再核对 Dock 激活策略。应用不循环覆盖系统选择。设置、启动和持久化共用一个偏好所有者。
- 验证点：运行 [scripts/check](scripts/check)，再按 [代码质量标准](docs/code-quality.md) 验证已安装包的图标、设置入口和重启；[verify-app-presence.swift](scripts/verify-app-presence.swift) 只证明激活策略，屏幕图标仍需单独核验。
- 复发记录：`Seen 1x (2026-11-13)`，用户反馈和隔离应用重启验收检出。

### 网页选区转换必须保留源页面的换行规则

**克隆选区会丢失祖先 CSS，不能把所有文本节点的换行都折叠为空格。**

- 标签：#原文保真 #Gemini #验收
- 起因与后果：2026-11-13 真实 Gemini 回答的 span 使用 pre-wrap；带加粗、代码的三行选区保存后变为一行，上下文评论也丢失换行。
- 修复与证据：[extractors.mjs](extensions/web-clipper/extractors.mjs) 将源文本节点的换行规则映射到克隆节点；[test_extractors.mjs](extensions/web-clipper/test_extractors.mjs) 先失败后通过，真实页面重验见 [PR #8](https://github.com/semantic-craft/coding-rewind/pull/8)。
- 正确做法 `Done right`：选区与上下文共用转换规则；同时验证 normal 空白折叠行为没有变化。代码围栏内不应用普通段落的空行压缩，必须覆盖“段落加完整代码块”的混合选区，而不只测 pre 内选区。
- 验证点：运行 `./scripts/check`，从真实页面保存并比较 pending、ready 和上下文中的原文。
- 复发记录：`Seen 2x (2026-11-13)`。先在真实 Gemini 页面检出 pre-wrap 丢换行，后在独立架构审查中复现混合选区的代码空行被全串压缩。两条行为回归均纳入统一检查。

### 页大小不能成为业务结果的隐含上限

**服务返回 nextPageToken 时，客户端须按业务承诺继续读取，不能把第一页当成完整集合。**

- 标签：#分页 #网络边界 #验收
- 起因与后果：2026-11-13 运行夹具证实，桌面前 100 条普通记录遮住第二页热卡；增强器第一页之外的 pending 也无法被轮询处理。
- 修复与证据：[MemosClient.swift](Sources/CodingRewindCore/MemosClient.swift) 与 [enricher.py](deploy/vps/enricher/enricher.py) 各自在网络边界消费游标；Swift 和 Python 回归断言第二页的实际结果。
- 正确做法 `Done right`：桌面后页失败不发布部分热卡；增强器先完成候选枚举再更新，避免自己的 PATCH 干扰翻页。
- 验证点：运行 `./scripts/check`，第二页热卡可见、第二页 pending 被增强，重复增强仍幂等。
- 复发记录：`Seen 1x (2026-11-13)`，同轮跨端架构审查检出。

### 入口和进程边界必须传递已确定的状态

**共享动作选项只有一个所有者，安装时确定的目录必须显式传给宿主进程。**

- 标签：#状态所有权 #宿主集成
- 起因与后果：2026-11-13 隔离 GUI 勾选归档后经菜单开聊，磁盘请求仍为 false；真实安装命令的子进程测试又发现 Hook 写入宿主目录而非应用指定目录。
- 修复与证据：归档意图移入 [AppCoordinator.swift](Sources/CodingRewindCore/Coordination/AppCoordinator.swift)；[AntigravityIntegration.swift](Sources/CodingRewindCore/Hosts/AntigravityIntegration.swift) 的安装与校验共用携带目录的命令生成器。对应 Core 和 CLI 行为回归纳入检查。
- 正确做法 `Done right`：UI 绑定共同动作状态，恢复已有请求沿用其已保存意图；宿主不靠猜测或继承桌面环境寻找数据。
- 验证点：从实际菜单读回 handoff 归档意图，并执行生成的 Hook 命令核对 active_turn.json 落点。
- 复发记录：`Seen 1x (2026-11-13)`，同轮架构审查检出。

### 保存成功提示必须来自已确认的写入

**异常处理不能把本地存储失败改称为已离线暂存。**

- 标签：#真实反馈 #离线队列
- 起因与后果：2026-11-13 在实际后台消息处理入口注入 storage.set 拒绝，原回执仍为 queued，用户会误以为数据已保存。
- 修复与证据：[background.js](extensions/web-clipper/background.js) 的公共保存边界返回 error；[test_extractors.mjs](extensions/web-clipper/test_extractors.mjs) 覆盖消息、菜单入口的失败反馈及真实入队正例。
- 正确做法 `Done right`：只有等待队列持久化成功后才返回 queued；未确认远端或本地写入时明确提示失败。
- 验证点：运行 `./scripts/check`，存储拒绝不再报告已暂存，离线且存储成功仍正常入队。
- 复发记录：`Seen 1x (2026-11-13)`，架构审查故障注入复现。

### 动态转换模块的资源声明必须覆盖实际页面协议

**内容脚本可注入不代表它动态导入的扩展资源对来源页面可见。**

- 起因与后果：2026-11-13 日常扩展升级实测，同一混合选区经 HTTP 保真，经 file 协议却退回右键纯文本并丢失代码格式。
- 修复与证据：[manifest.json](extensions/web-clipper/manifest.json) 为现有 extractors.mjs 追加 file:///* 资源匹配。真实 Chrome 重载前后从相同右键入口保存并读回，修复后代码与空行保持；见[PR #9](https://github.com/semantic-craft/coding-rewind/pull/9)。
- 正确做法 `Done right`：模块资源的来源匹配与支持的捕获入口一致；文件访问仍由用户现有开关控制，不扩大 host 权限。
- 验证点：运行统一检查，开启文件访问的实际扩展重载后保存混合段落及代码选区，比较服务端正文。
- 复发记录：`Seen 1x (2026-11-13)`，真实运行版本验收检出。

### 网页代码语义必须覆盖选区与上下文所有入口

**第三方页面使用语义属性表示代码时，转换、结构检测和祖先查找必须共用判定。**

- 起因与后果：ChatGPT 的 inline-code span 在混合选区和局部文字选区中丢失反引号；Gemini 的辅助朗读标题进入上下文形成重复提问。
- 修复与证据：`extractors.mjs` 共用 `isInlineCodeElement`，精确排除 Gemini 辅助标题；真实页面保存后服务端读回通过，见 [PR #11](https://github.com/semantic-craft/coding-rewind/pull/11)。
- 正确做法 `Done right`：按实际 DOM 语义识别代码，保持代码空白；区分用户正文与辅助标签，不用样式类替代代码语义或泛删标题。
- 验证点：扩展回归覆盖混合正文、文本节点、外层 span、上下文及普通标题保留；修改后重载真实扩展并读回。
- 复发记录：`Seen 1x (2026-11-13)`，实际聊天剪藏补验检出。

### 非激活浮窗的操作状态必须在实际窗口核对

**原生按钮设置 tint 不保证非激活窗口仍显示强调色；主操作的可用性与颜色要分别验收。**

- 起因与后果：2026-11-14 明亮配色调整后，HUD 在已勾选一张卡片时仍显示灰色开聊按钮；零勾选时按钮也未禁用。此前只检查空选截图，没有核对选择前后的可用状态。
- 修复与证据：HUD 开聊按钮沿用选中集合与接聊状态决定禁用，专用 ButtonStyle 从 isEnabled 绘制灰色或蓝色；设置页的原生主按钮不受影响。
- 正确做法：非激活面板中的关键操作，同时检查零选中、已选中、取消选择及非 Key Window 的可见颜色和 AX enabled 值，不能仅以 `.tint(.blue)` 或构建通过确认效果。
- 验证点：隔离运行签名应用，勾选与取消真实卡片，读回 `hud.launch` 的 enabled 状态并查看未激活窗口截图；运行 `./scripts/check`。
- 复发记录：`Seen 1x (2026-11-14)`，用户指出灰色开聊按钮后实际窗口复现。

## 记录模板

复制下列模板新增条目，已有同类条目则更新原条。未知的提交、原因或验收结果明确写待核实。

```markdown
### <教训标题>

**<一句话说明下次应遵守的规则。>**

- 标签：#验收 #凭据
- 起因与后果：<触发条件、原因、用户可感知的影响；关联 issue 或引入提交，未知则写待核实。>
- 修复与证据：<修复提交或 PR、回归检查与实际验收证据；区分已验证和未验证的部分。>
- 正确做法 `Done right`：<下次的具体做法；链接到防复发代码、检查或所属规范。>
- 验证点：<写明之后怎么核对这条已改到位，含文件、命令与预期结果。>
- 复发记录：`Seen 1x (YYYY-MM-DD)`，<每次独立发生的证据；修复提交数与重试次数不计入。>
```

### 原生聊天代码选区不能只信辅助功能字符串

- 起因与后果：ChatGPT 普通回复复制正常，但代码块的 `AXSelectedText` 丢失行分隔，`AXValue` 还把缩进移到上一行。仅以焦点识别代码编辑器，在打开会话链接后仍会再次误用错误文本。
- 修复与证据：原生聊天每次读取本次系统复制内容，`NativeChatAXCapture` 按真实 `cm-line` 文本节点恢复代码快照。Gemini 代码附件通过原生描述替换占位符。真实快捷键所得片段保留缩进和空行，Memos 从 pending 到 ready 的正文一致。
- 正确做法：以实际复制结果为选区正文；辅助功能树用于验证消息归属和格式。剪贴板事务只包围复制，不跨回链等待。
- 验证点：运行 `./scripts/check`，执行 `NativeChatCaptureTests` 中真实代码行与混合 HTML 夹具，并在两应用选中含空行的代码后用快捷键保存和回读。
- 复发记录：`Seen 1x (2026-11-14)`，本轮实机验收发现，修复重试不另计。

### 原生应用的凭据入口要保留签名身份

- 起因与后果：隔离原生包能读取会话链接，但日常包用 shell → op run → 独立原生二进制启动，AppleEvents 返回 -1743。包里已有用途说明，真正执行的二进制签名仍显示 `Info.plist=not bound`。
- 修复与证据：原生程序直接作为 `CFBundleExecutable`，后台通过 `op read` 私有管道读取开发凭据，只注入协调器内存配置。实际安装签名已显示 Mach-O 和绑定的 Info.plist；系统正式授权后，两应用日常快捷键的私有回链、原文及上下文均通过服务端回读。
- 正确做法：开发凭据不改变应用主入口；显式令牌优先，QA 跳过个人开发配置，读取失败不得回退个人钥匙串。
- 验证点：打包脚本检查 Mach-O；`DeveloperCredentialsBootstrapTests` 覆盖凭据优先级、QA 隔离和失败路径。安装后还须通过系统授权并实际剪藏读回，不能以隔离包代替。
- 复发记录：`Seen 1x (2026-11-14)`，本轮日常安装验收发现。

### 稳定签名与运行期健康治理

**构建应用包必须动态解析有效证书身份且内外逐层签名，状态栏图标渲染必须以结构化渲染键阻断 KVO 死循环，测试用例必须使用确定性偏好域并在门禁中核验物理文件零残留。**

- 标签：#macOS原生 #代码签名 #辅助功能 #性能治理 #门禁
- 起因与后果：应用以 ad-hoc 方式签名时，每次重新构建会导致代码 cdhash 变化，使系统辅助功能授权留在旧签名记录中，设置界面显示已开启但系统接口实际拒绝读取；同时 macOS 27 下状态栏按钮设置 image 会触发 effectiveAppearance 观察，进而调度 refreshIcon 形成 98% CPU 空转；此外测试中使用随机 UUID 偏好域，cfprefsd 在进程退出时异步写出 42 字节空字典 plist 文件导致偏好目录持续泄漏。
- 修复与证据：打包脚本通过 security 动态提取本机有效的 Developer ID 或 Apple Development 签名指纹实施内外双层签名，并在非系统安装路径构建结束时反注册 LaunchServices；设置界面增加一键重置失效辅助功能授权指令调用 tccutil 清理失效条目；状态栏控制器引入 IconRenderKey 结构体，仅在待发送状态或深浅外观实质改变时更新图标；测试统一收敛至固定 `dev.codingrewind.qa.*` 偏好域（清理时对 `UserDefaults(suiteName:)` 执行 `removePersistentDomain`、`CFPreferencesAppSynchronize` 并移除对应 plist，不得误调 `UserDefaults.standard.removePersistentDomain`），并在 [scripts/check](scripts/check) 同时拦截 `dev.codingrewind.qa.*.plist` 与 `dev.codingrewind.tests.*.plist` 残留及 `dist` 目录泄漏。
- 正确做法 `Done right`：开发机打包优先使用真实开发者身份避免临时 cdhash 失效；状态栏按钮属性变更必须做幂等防御阻断系统级反馈循环；测试套件禁止生成无界 UUID 或脱离门禁前缀的偏好域，清理由 `UserDefaults(suiteName:)` + `CFPreferencesAppSynchronize` 执行并由门禁统一断言物理文件与构建目录零泄漏。
- 验证点：运行 `./scripts/check` 确认全部 6 项门禁与测试通过；运行 `build-app-bundle.sh` 并通过 `codesign -dvvv -r-` 核验 anchor apple generic；检查 LaunchServices 未保留构建包路径；检查偏好设置目录无 `dev.codingrewind.qa.*.plist` 或 `dev.codingrewind.tests.*.plist` 残留。
- 复发记录：`Seen 2x`。2026-11-15 代码签名与性能走查检出 UUID 偏好域泄漏；2026-11-18 安全加固新增 `UpgradeAndBundleIntegrityTests` 误用 `dev.codingrewind.tests.*` 前缀与 `UserDefaults.standard.removePersistentDomain` 再次留下 42 字节 plist，复核定位后对齐固定 `qa` 域与双前缀门禁。

### Electron 宿主懒加载辅助功能树与原生选区浮层避让

**接入 Electron 桌面应用选区探测时，必须显式唤醒宿主辅助功能树、不将常驻启用的菜单剪切项误判为可编辑输入，并按宿主原生选区浮层方位错位锚定胶囊。**

- 标签：#macOS原生 #辅助功能 #Electron #选区捕获 #验收
- 起因与后果：2026-11-15 为 ChatGPT 桌面端（`com.openai.codex`）启用划词暂存胶囊时，实机与逆向核查暴露三处宿主差异：Chromium 默认懒初始化辅助功能树，首次查询前未读取 `AXEnhancedUserInterface` 时窗口下不存在 `app://-/index.html` 的 `AXWebArea`；Electron 主菜单 `Edit > Cut` 常驻 `AXEnabled = true`，若沿用原生 AppKit 宿主以 `cutEnabled` 排除输入框的规则会误拒全部对话选区；ChatGPT 自带的 `Add to chat | Side chat` 选区工具栏固定锚定在选区上方 `8pt`，与默认上置胶囊完全重叠。此外用 `ditto` 覆盖已有 `/Applications/CodingRewind.app` 会保留旧包内未重新封签的 `DeveloperCredentials.plist`，破坏严格签名校验。
- 修复与证据：[SelectionPopupController.swift](Sources/CodingRewindApp/Selection/SelectionPopupController.swift) 与 [MacOSSelection.swift](Sources/CodingRewindApp/Selection/MacOSSelection.swift) 在激活与探测 `com.openai.codex` 时读取 `AXEnhancedUserInterface` 并支持懒加载重试，改为按 `app://-/index.html` 壳层 `AXWebArea`、`Conversation` 地标、`MarkdownRoot-*` / `CodeSurface-*` 容器与只读 `cm-content` 代码块判定可捕获选区，同时为 `SelectionPopupHost.chatGPTApp` 设置 `.below` 下置 `8pt` 锚定；安装升级直接执行 `./scripts/build-app-bundle.sh /Applications` 先清空旧包再构建封签。WindowServer 实屏截图确认上下双栏零重叠。
- 正确做法 `Done right`：新接入桌面宿主先核查其辅助功能懒加载属性、菜单项真实启用语义与原生选区浮层几何方位，将方位建模进 `SelectionPopupHost.preferredVerticalPlacement`；升级 `/Applications` 应用包走 `build-app-bundle.sh /Applications` 或先移除旧目录再复制，禁止对签名包做增量目录合并。
- 验证点：运行 `./scripts/check` 通过 `SelectionPopupTests` 全部用例；运行 `codesign --verify --deep --strict /Applications/CodingRewind.app` 通过；在 `ChatGPT.app` 实机划选对话并经 WindowServer 截图确认顶部 `Add to chat | Side chat` 与底部 `暂存` 胶囊互不遮挡。
- 复发记录：`Seen 1x (2026-11-15)`，`ChatGPT.app` 实机接入与 WindowServer 截图验收检出。

### 合成 DOM 桩不能替代真实 NodeList 原型链与 Shadow DOM 物理点击捕获序列

**网页扩展单测使用轻量 DOM 桩时，类数组节点集合不得假定具备 `Array.prototype` 方法，且浮层点击夹具必须模拟 `document` 捕获阶段对 `closed` Shadow Root 的 `composedPath()` 重定向与配对 `mouseup`。**

- 标签：#浏览器扩展 #DOM桩 #选区捕获 #验收
- 起因与后果：2026-11-15 扩展全网页划词与代码块提取时，[test_dom_shim.mjs](extensions/web-clipper/test_dom_shim.mjs) 将 `childNodes` 实现为普通 JS 数组，掩盖了真实 Chromium `NodeList` 不具备 `.some()` 方法的差异，且 `mousedown` 同步隐藏胶囊后物理 `mouseup` 落回 `document` 将胶囊二次弹出；2026-11-18 将浮层宿主切换为 `attachShadow({ mode: "closed" })` 时，`test_extractors.mjs` 直接在胶囊节点派发 `mousedown` 而跳过 `document` 捕获监听与 WHATWG 闭合影子树路径隐藏（`document` 捕获阶段 `event.composedPath()` 不含 `pillEl`、仅暴露 `host`），导致真实浏览器引擎点击胶囊时先被 `document` 捕获处理器调用 `hidePill()` 吞掉点击。
- 修复与证据：[extractors.mjs](extensions/web-clipper/extractors.mjs) 统一通过 `Array.from(node.childNodes || [])` 迭代子节点；[content.js](extensions/web-clipper/content.js) 将宿主收缩为 `0×0` `pointer-events: none !important` 锚点并在胶囊可见时同时识别 `pillEl` 与 `shadowRootRef.host`，拦截非主键点击并吸收配对 `mouseup`；[test_extractors.mjs](extensions/web-clipper/test_extractors.mjs) 在影子树节点派发事件时先执行隐藏内部节点的 `document` 捕获阶段，并经 WebKit 真实引擎验证闭合影子树命中与外部穿透。
- 正确做法 `Done right`：遍历 DOM `childNodes`、`children` 或 `getClientRects()` 一律先用 `Array.from()` 归一化；使用 `closed` Shadow DOM 时外部 `document` 捕获监听不得假设 `event.composedPath()` 包含影子树内部节点，单测夹具须按真实捕获→目标→冒泡顺序裁剪闭合影子路径。
- 验证点：运行 `./scripts/check` 通过 `extensions/web-clipper/test_extractors.mjs` 全部用例，并在真实浏览器引擎验证闭合影子树胶囊点击与外部点击行为。
- 复发记录：`Seen 2x`。2026-11-15 真实 Chromium 解包扩展联调检出 `NodeList` 与 `mouseup` 二次弹出；2026-11-18 安全加固复核经真实 WebKit 引擎复现闭合 Shadow Root `composedPath()` 捕获阶段误隐藏胶囊。

### 宿主内部 Markdown 协议不得混同于系统级 LaunchServices URL Scheme

**宿主聊天面板私有的内部引用语法（如 `conversation://<uuid>`）必须通过显式领域枚举与系统可打开的 `http(s)` URL 严格隔离，且 `NSWorkspace.shared.open` 必须核验布尔返回值并暴露失败提示。**

- 标签：#宿主契约 #Antigravity #领域建模 #macOS原生
- 起因与后果：Antigravity 剪藏记录将回链存为聊天面板内专用的 Markdown 链接 `conversation://<uuid>`，但 `/Applications/Antigravity.app` 在 LaunchServices 中仅注册了 `antigravity://`；旧版 `RewindCard.reopenURL` 放行 `conversation` 协议并交由 `NSWorkspace.shared.open` 执行且丢弃 `false` 返回值，导致用户在桌面浮窗点击“查看来源”毫无反应，同时浮窗也缺少原地查看已存上下文评论的展开入口。
- 修复与证据：在 [DomainModels.swift](Sources/CodingRewindCore/DomainModels.swift) 移除裸 `reopenURL`，引入 `SourceLocator` 枚举严格区分 `.web(url:sessionID:)` 与 `.antigravitySession(sessionID:)`；`AppCoordinator` 校验 `onOpenURL -> Bool` 并在失败时展示错误横幅，Antigravity 卡片改为一键复制会话 ID 与唤醒宿主（接聊提示词仍保留 `conversation://<uuid>` 供宿主内点击），同时在 [QuickPeekHUDViews.swift](Sources/CodingRewindApp/HUD/QuickPeekHUDViews.swift) 增设停靠式脉络预览抽屉并在双端补齐 `Session ID`、`Session Opening`、`Page Lead` 与普通网页 W3C `#:~:text=` 精确锚点。
- 正确做法 `Done right`：写入外部打开按钮前先用 `NSWorkspace.shared.urlForApplication(toOpen:)` 与目标应用 `Info.plist` 实测系统协议可达性，用不可构造非法分支的和类型（sum type）区分外部浏览器跳转与宿主内定位标识，绝不丢弃系统打开调用的布尔结果。
- 验证点：运行 `./scripts/check` 通过 `ProvenanceLeadAndSourceLocatorTests`、`QuickPeekHUDInspectorTests`、网页扩展 71 项测试与 `enricher` 12 项测试；实机打开浮窗点击 Antigravity 卡片验证复制会话 ID 横幅与脉络抽屉展示。
- 复发记录：`Seen 1x (2026-11-16)`，用户实机点击“查看来源”无响应反馈后定位修复。

### 状态栏按钮不得挂载原生 toolTip，高频菜单避免常驻状态勾

**`NSStatusBarButton` 只保留 `accessibilityLabel`、禁止设置原生 `button.toolTip`，状态栏菜单不在健康态平铺插件与权限勾选项，仅在缺失辅助功能权限或当前活跃宿主插件异常时条件展示单条设置跳转项。**

- 标签：#macOS原生 #菜单栏 #悬浮提示 #领域建模
- 起因与后果：2026-11-20 在 macOS 27.2.1 上下双屏实机中，`StatusItemController` 为状态栏图标设置两行 `button.toolTip` 并通过 `performClick(nil)` 动态切换 `statusItem.menu`，后台状态栏窗口丢失 `mouseExited` 后触发原生 `NSToolTipWindow`（`win=101215`，`layer=103`，`ignoresMouseEvents=true`）滞留在主屏 Dock 顶边上方 `2pt` 处，点击穿透且按 `Esc` 无法关闭；同时状态栏菜单塞入 3 个对话入口与 3 个常驻状态勾，且副标题仅检查 Antigravity 插件而漏检 DSH。
- 修复与证据：移除 `StatusItemController` 的 `button.toolTip` 与冗余 `updateLanguage(_:)`；在 [AppCoordinator.swift](Sources/CodingRewindCore/Coordination/AppCoordinator.swift) 的 `MenuStatusSnapshot` 新增 `AttentionIssue` 枚举按辅助功能与当前活跃宿主计算条件告警，[AppMenusAndStatusBar.swift](Sources/CodingRewindApp/AppMenusAndStatusBar.swift) 精简状态栏菜单与主菜单并改为点击告警直达“设置 → 插件与权限”，[LifecycleAndUpdaterTests.swift](Tests/CodingRewindAppTests/Workspace/LifecycleAndUpdaterTests.swift) 补齐 `toolTip == nil`、健康/本机/异常三态菜单与主菜单回归。
- 正确做法 `Done right`：状态栏按钮的旁白识别交由 `setAccessibilityLabel`，不用原生 `toolTip` 承载操作说明；用值类型模型表达菜单告警态，菜单只展示真正需要用户处理的动作，健康态保持克制。
- 验证点：运行 `./scripts/check` 通过全部 7 项门禁；升级安装 `/Applications/CodingRewind.app` 后实机核对状态栏 AX 元素 `AXHelp` 为空、`AXDescription` 为 `Coding Rewind`，且进程无 `layer=103` 提示窗口残留。
- 复发记录：`Seen 1x (2026-11-20)`，用户实机反馈屏幕底部悬浮提示无法关闭并要求精简菜单栏后定位修复。

### 后台被遮挡的自身可见窗口不得拦截前台宿主的划词弹窗

**全局鼠标抬起判断指针是否落在自身窗口上时，必须先用 `NSWindow.windowNumber(at:belowWindowWithWindowNumber:0)` 核验顶层窗口归属，不能仅凭 `window.isVisible && window.frame.contains(location)` 静默丢弃前台宿主的选区探测。**

- 标签：#macOS原生 #窗口层级 #选区捕获 #验收
- 起因与后果：2026-12-23 用户刚在 macOS 27.3 完成「系统与 App 保护覆盖」授权后直接切回本地 `ChatGPT.app` 拖选多段文字，因 `Coding Rewind 设置`（`800×588`）或 `资料库`（`1280×800`）仍开在 `ChatGPT.app` 背后且 `window.isVisible == true`，`SelectionPopupController.handleGlobalLeftMouseUp` 仅检查 `NSApplication.shared.windows.contains { $0.isVisible && $0.frame.contains(location) }`，将前台 `ChatGPT.app` 正文区域的全部划词静默吞掉。
- 修复与证据：[SelectionPopupController.swift](Sources/CodingRewindApp/Selection/SelectionPopupController.swift) 引入可注入的 `topWindowNumberProvider`（默认 `NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0)`）与 `isPointerOverOwnVisibleTopmostWindow(at:)`，除已激活的胶囊与项目弹层外仅在自身普通窗口确实处于指针处最顶层时才抑制探测；[SelectionPopupTests.swift](Tests/CodingRewindAppTests/SelectionPopupTests.swift) 增加遮挡放行与顶层抑制双分支回归，并在 `Coding Rewind 资料库` 置于 `ChatGPT.app` 背后时用 `cua-driver` 实机验证三段拖选弹窗、项目切换弹层与 Memos 零闪屏落库。
- 正确做法 `Done right`：在 macOS 上 `NSWindow.isVisible` 为真不等于窗口未被前台应用遮挡；任何基于全局指针坐标的自身窗口命中判定（如划词抑制、穿透放行）必须叠加 WindowServer 顶层窗口号核验。
- 验证点：运行 `swift test --filter SelectionPopupTests` 通过 `selectionPopupDoesNotSuppressWhenOwnWindowIsOccludedBehindFrontmostHost`；保持 `Coding Rewind 资料库` 或 `设置` 在前台宿主背后打开，实机拖选确认胶囊正常弹出。
- 复发记录：`Seen 1x (2026-12-23)`，用户授权后直接切回本地 `ChatGPT.app` 划词无弹窗后经 `cua-driver` 实机复现定位。
