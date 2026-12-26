# Coding Rewind

静态边界、Memos 三端线级契约、`swift test`、真实 Memos E2E 与签名图标门禁均由 `./scripts/check` 强制执行。实施前先读 [lessons.md](lessons.md)，架构与标签/评论契约见 [docs/architecture.md](docs/architecture.md)，验收与进度见 [docs/code-quality.md](docs/code-quality.md) 与 `progress/progress.json`，本文只留非机械操作与真机边界：

- **单一事实源**：原版 `neosmemo/memos`（`/api/memos`）为唯一持久化事实源，不在客户端另建业务库；网页扩展后台直连 API，严禁借自定义 URL Scheme 唤醒桌面端。
- **原文零篡改**：任何增强、元数据编辑与知识图谱操作只允许改写首行标签与顶部引用块抬头，下方选中正文必须 100% 逐字节原样保留。
- **AI 读写门控与宿主接聊**：MCP 绝不暴露 `delete`；`CODING_REWIND_AI_ACCESS=read_only`（或非法值故障关闭降级）须同步拦截全部 MCP 写工具与 CLI 写删命令；接聊调用前落盘 `dispatching`，未知结果不重发，DSH 插件零凭据注入。
- **凭据与 QA 真机隔离**：开发与实机验收须设 `CODING_REWIND_QA=1`（强制切换独立钥匙串 `com.codingrewind.memos.qa` 并忽略 `DeveloperCredentials.plist`，绝不回退个人钥匙串）；严禁将任何访问令牌写入 JSON 配置文件，非回环地址强制 `https://`。
- **固定安装位置与目录禁区**：安装或升级时须将 `coding-rewind`、`coding-rewind-sidecar` 与零依赖 `coding-rewind-dsh` 同步刷新至 `~/Library/Application Support/CodingRewind/` 固定目录；宿主配置、构建输出、更新暂存（`<dataDir>/updates/`）与 QA 目录严禁使用 `.build/`、`/tmp` 或 `/private/tmp`。
- **动态回滚开关前缀**：非平凡优化与可降级管线统一使用动态读取的 `CODING_REWIND_NO_*` 环境变量（`=1` 零重编回退；禁止静态 `let` 冻结）。

## 验证与构建入口

- 统一门禁：`./scripts/check`
- 应用与公开打包：`./scripts/build-app-bundle.sh`、`./scripts/package-release.sh`
- 公证正式发版：`./scripts/package-release.sh --notarize`（经 `macos-notary-profile` 公证、staple 与 Gatekeeper 校验）
