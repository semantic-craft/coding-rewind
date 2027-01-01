# Chrome Web Store Submission Kit

Use this document when filling out the Chrome Web Store Developer Dashboard for **Coding Rewind Web Clipper** (`CodingRewind-WebClipper-v<version>.zip`).

- **Upload package**: Run `./scripts/package-release.sh --skip-notarize` (or download from GitHub Releases) and upload `.build/release-artifacts/CodingRewind-WebClipper-v<version>.zip`.
- **Privacy Policy URL**: `https://github.com/semantic-craft/coding-rewind/blob/main/docs/chrome-web-store-privacy.md`
- **Homepage / Support URL**: `https://github.com/semantic-craft/coding-rewind`
- **Category**: `Productivity`
- **Visual assets** (24-bit RGB PNG, no alpha): located in `docs/chrome-web-store/assets/`

---

## 1. Store Listing — English (Default `en`)

### Extension Name
`Coding Rewind Web Clipper`

### Short Description (<= 132 chars)
`Clip selections, AI chats, and web excerpts verbatim to your own self-hosted Memos with context and W3C text-fragment links.`

### Detailed Description
```text
Coding Rewind Web Clipper saves the exact passages you highlight on any web page or in ChatGPT, Claude, and Gemini directly to your own self-hosted Memos server — with zero developer cloud, zero tracking, and 100% verbatim text preservation.

Key Features
• Clean Selection Stash Pill: Highlight text on any page to show a compact, non-intrusive Shadow DOM stash pill, or trigger capture anytime via Alt+Shift+S, Ctrl+Alt+Shift+Cmd+S, or the right-click context menu.
• Rich Markdown & Code Preservation: Keeps headings, lists, links, inline code, and fenced code blocks (stripping highlighter line-number gutters) without altering your selected text.
• Context & Exact Backlinks: Automatically attaches optional surrounding context (recent turns in ChatGPT / Claude / Gemini, or page lead on articles) and generates W3C #:~:text= links so you can jump back to the exact sentence later.
• Offline-First Reliability: Clips queue safely in local browser storage when offline or before cloud setup and replay idempotently once your Memos server is reachable.
• Self-Hosted & Private by Design: Connects directly to your own Memos (v26.11+) over HTTPS (or localhost/127.0.0.1 for local Docker). Includes a 3-minute AI Agent self-host guide in Extension Options so Claude Code, Codex, or Antigravity can help you deploy your own Memos + optional AI enricher and wire macOS CodingRewind.app + MCP.

Privacy
• Zero developer servers, zero analytics, zero telemetry.
• Host access to your Memos URL is requested on-demand per origin via optional_host_permissions.
• Password fields are strictly excluded across all capture paths.
```

---

## 2. Store Listing — Simplified Chinese (`zh_CN`)

### 扩展名称
`Coding Rewind 网页剪藏`

### 简短说明（<= 132 字符）
`在任意网页与 ChatGPT、Claude、Gemini 划词暂存原文、上下文与精确定位链接，直连你自己的自托管 Memos 私有云。`

### 详细说明
```text
Coding Rewind 网页剪藏让你在阅读网页文章或使用 ChatGPT、Claude、Gemini 网页版时，一键将高亮选段、网页链接或正文直存到你自己的自托管 Memos 实例——无开发者托管云、无埋点追踪、选中原文逐字零篡改。

核心特性
• 轻量划词暂存胶囊：在网页选中文本即可在选区旁弹出闭合 Shadow DOM 暂存胶囊，也随时支持 Alt+Shift+S、Ctrl+Alt+Shift+Cmd+S 与右键菜单剪藏，支持按域名排除或限定仅在 AI 聊天站显示。
• Markdown 与代码块保真：自动保留标题、列表、链接、行内代码与代码块语言（自动去除行号栏），不改写你选中的原文。
• 上下文脉络与精确回链：AI 聊天页自动附带会话出处与近期对话脉络，普通网页自动提取导语并生成 W3C #:~:text= 原句高亮链接，日后随时回到原语境。
• 断网离线队列：未配置云端或断网时安全暂存于浏览器本地，恢复连接后幂等重放不丢稿。
• 私有自托管与 AI Agent 一键引导：后台直连你自己的 Memos（26.11+）服务（远程强制 HTTPS，本机 Docker 支持 localhost/127.0.0.1）。扩展设置页内置「AI Agent 3 分钟自部署」提示词，丢给 Claude Code、Codex 或 Antigravity 即可快速搭好私有云并接通 macOS 桌面端与 MCP。

隐私承诺
• 零开发者服务器、零统计埋点、零广告追踪。
• 通过 optional_host_permissions 仅在你填写并保存自己的 Memos 地址时按需请求该单域名访问权限。
• 密码输入框在全部剪藏路径下均严格屏蔽。
```

---

## 3. Privacy Practices Tab (English — Ready to Paste)

### Single Purpose Statement
```text
Capture user-selected web text, links, or readable page excerpts (along with optional surrounding context and source links) and save them directly to the user's own self-hosted Memos server.
```

### Permission Justifications

| Field in CWS Dashboard | Justification to Paste |
| --- | --- |
| `storage` | Stores user configuration locally (`chrome.storage.local`): self-hosted Memos server URL, personal access token, UI language, pill visibility scope, excluded domains, capture preferences, and a bounded offline outbox queue (up to 50 items) for reliable delivery when offline. |
| `contextMenus` | Provides right-click context menu items ("Save selection to Coding Rewind", "Save page link to Coding Rewind", and "Save page text to Coding Rewind") so users can clip without enabling the automatic selection pill. |
| `activeTab` | Allows the background service worker to extract the current selection or readable page text on demand when the user explicitly triggers the keyboard shortcut or context menu on an already-open tab. |
| `scripting` | Injects the local bundled content scripts (`i18n.js`, `clipper_policy.js`, `content.js`) into the active tab as a fallback when a user invokes the shortcut or context menu on a tab that was open prior to extension installation or reload. All scripts are strictly packaged inside the extension (no remote code). |
| `alarms` | Schedules a lightweight periodic alarm (`rewind-outbox-flush`, every 5 minutes) to retry sending any clips that were queued locally while the user's Memos server was offline. |
| `optional_host_permissions` (`https://*/*`, `http://*/*`) | Because users self-host Memos on arbitrary private domains (or local `http://127.0.0.1` / `localhost` Docker instances), the extension requests host permission on demand for ONLY the single origin the user enters in Extension Options (`chrome.permissions.request({ origins: [userMemosOrigin] })`) so the background service worker can POST clips to `/api/memos`. |
| `content_scripts` (`https://*/*`, `http://*/*`) | Renders the user-controlled floating "Stash" pill inside a closed Shadow DOM when the user highlights text on web pages (excluding user-configured domains and password inputs) and extracts rich Markdown and source context only when the user explicitly triggers a save. Users can restrict the pill to AI chat sites only or disable it entirely in Options. |
| Are you using remote code? | **No, I am not using remote code.** All JavaScript, CSS, and HTML files are bundled inside the extension package, and CSP enforces `script-src 'self'; object-src 'none';`. |

### Data Usage Disclosures
- **Does your extension collect or transmit user data?** Check **Website content** (only user-selected text / explicitly clipped page excerpts & URLs transmitted exclusively to the user's own configured Memos server). Leave all other categories (PII, health, financial, authentication credentials to third parties, location, browsing history, user activity) **unchecked**.
- **Certifications (all 3 checked)**:
  - [x] I do not sell or transfer user data to third parties, outside of the approved use cases.
  - [x] I do not use or transfer user data for purposes that are unrelated to the item's single purpose.
  - [x] I do not use or transfer user data to determine creditworthiness or for lending purposes.

---

## 4. Reviewer Test Instructions (Paste in "Testing Instructions" / Notes to Reviewer)

```text
No developer account or hosted backend is required to test Coding Rewind Web Clipper.

1. Local / Offline Clip Test (no server needed):
   - Open any regular web page (e.g., https://example.com).
   - Highlight a sentence on the page -> verify the compact "Stash" pill appears near the selection.
   - Click "Stash" (or right-click -> "Save selection to Coding Rewind").
   - Verify a toast confirms the clip was saved locally, and open Extension Options (click the toolbar icon) to verify "Pending clips: 1".

2. Optional Host Permission Verification:
   - In Extension Options -> Cloud Sync, enter any HTTPS URL (e.g., https://memos.example.com) and click "Test Connection".
   - Verify Chrome displays a single-origin host permission prompt for ONLY that entered domain (requested via chrome.permissions.request).
   - Expand "Self-host in 3 min with your AI Agent" and click "Copy Prompt for AI Agent" to verify the self-hosting guide copy flow.

3. Scope & Exclusion Controls:
   - Toggle "Stash Pill" between "All websites", "Only in ChatGPT, Claude, and Gemini", and "Off", or add a domain to "Excluded Domains" to verify the floating pill respects user controls while keeping context menu capture functional.
```
