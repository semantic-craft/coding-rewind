# Privacy Policy — Coding Rewind Web Clipper

*Last updated: 2026-12-25*

Coding Rewind Web Clipper is an open-source (MIT) browser extension that lets you save explicitly selected text, page links, or readable page excerpts from your browser directly to **your own self-hosted Memos server**.

---

## Summary (English)

1. **Zero developer servers & zero telemetry**: Coding Rewind Web Clipper does not operate any developer-hosted backend, analytics endpoint, telemetry pipeline, crash reporter, or advertising SDK. The developer never receives, views, stores, or sells your data.
2. **User-initiated capture only**: The extension never records browsing history, passive page views, form passwords (`input[type="password"]` is strictly blocked), or clipboard history. Content is read only when you explicitly click the Stash pill, trigger the keyboard shortcut (`Ctrl+Alt+Shift+Cmd+S` / `Alt+Shift+S`), or click a Coding Rewind context menu item.
3. **Where your data goes**:
   - **Your own Memos instance**: When you configure a self-hosted Memos URL and personal access token in Extension Options and grant single-origin permission (`optional_host_permissions`), saved clips (selected text, source URL/title, and optional recent conversation or page-lead context) are sent directly over HTTPS (`http://` is restricted to `localhost` / `127.0.0.1`) to your own Memos server with `PRIVATE` visibility.
   - **Local browser storage (`chrome.storage.local`)**: Stores only your configured Memos server URL, personal access token, UI/capture preferences (language, pill scope, excluded domains, default tags, context/AI toggles), and a bounded local offline retry queue (up to 50 pending items + dead-letter queue) used when your server is unreachable or not yet configured.
4. **Control & deletion**:
   - You can disable automatic context capture or automatic AI enrichment independently in Extension Options at any time.
   - Removing the extension or clearing extension storage deletes all locally stored settings and queued clips immediately.
   - Deleting clips inside your own Memos server removes them from your private storage permanently.
5. **Limited Use compliance**: Coding Rewind Web Clipper's use of information received from Chrome APIs strictly adheres to the [Chrome Web Store User Data Policy](https://developer.chrome.com/docs/webstore/program-policies/), including the Limited Use requirements.
6. **Open source & contact**: Full source code is publicly auditable at [github.com/semantic-craft/coding-rewind](https://github.com/semantic-craft/coding-rewind). For privacy or security questions, open an issue or security advisory in the repository.

---

## 隐私政策摘要（简体中文）

1. **零开发者服务器、零埋点**：Coding Rewind Web Clipper 不运行任何开发者托管的服务器、统计分析、遥测或广告脚本；开发者无法获取、查看、存储或出售你的任何数据。
2. **仅在用户主动触发时采集**：扩展不会在后台记录浏览历史、网页访问轨迹、密码框内容（严格拦截 `input[type="password"]`）或剪贴板历史；仅当你主动点击「暂存」胶囊、按下剪藏快捷键或点击右键菜单时，才读取当前选区或当前页内容。
3. **数据存储与传输去向**：
   - **发往你自己的自托管 Memos 实例**：你在扩展设置页填写自托管 Memos 地址与个人访问令牌、并批准 Chrome 单域名访问权限（`optional_host_permissions`）后，剪藏内容（选中正文、来源链接/标题及可选的前文脉络）仅直接通过 HTTPS（仅本机 `localhost` / `127.0.0.1` 允许 HTTP）发送至你自己的 Memos 服务，默认可见度为 `PRIVATE`。
   - **浏览器本地存储（`chrome.storage.local`）**：仅存放你填写的 Memos 服务地址、访问令牌、界面与采集偏好（语言、胶囊范围、排除域名、默认标签、上下文与 AI 整理开关）以及最多 50 条断网待同步队列。
4. **自主控制与删除**：
   - 可随时在扩展设置页单独关闭“随片段保存上下文”或“AI 自动整理”。
   - 卸载扩展或清理扩展本地存储会立即清除所有本地配置与未同步队列；已同步的记录可在你自己的 Memos 实例中随时导出或永久删除。
5. **开源与反馈**：完整源码公开于 [github.com/semantic-craft/coding-rewind](https://github.com/semantic-craft/coding-rewind)，隐私或安全问题请通过仓库 Issue 或 Security Advisory 联系。
