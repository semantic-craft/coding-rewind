# 自托管 Memos 云端同步部署

本目录提供 Coding Rewind 的可选云端后端栈，通过 [docker-compose.yml](docker-compose.yml) 运行原版 `neosmemo/memos:26.11.0` 与纯标准库增强器 [enricher.py](enricher/enricher.py)（服务名 `rewind-enricher`）。

## 本地使用与云端同步区别

- **零配置本机模式**，不填写 Memos 服务时，桌面端仍支持划选或 `⌃⌥⇧⌘S` 暂存片段到本地队列与缓存、按 `⌃⌥R` 查看近 72 小时卡片，并勾选卡片在 Antigravity 或 DSH 开始对话。
- **自托管 Memos 云端同步**，部署本目录服务栈后可解锁跨设备片段同步、Chrome 网页剪藏持久化，以及由 `rewind-enricher` 自动生成的中文或英文标题、会话主题、脉络摘要与关键词引用头（选中原文一字不改）。

## 快速部署步骤

1. 进入 `deploy/vps` 目录，复制 [.env.example](.env.example) 为 `.env`。

```bash
cp .env.example .env
```

2. 编辑 `.env`，填写兼容 OpenAI 接口的摘要模型参数与密钥。

- `AI_API_KEY`，必填，模型调用密钥，未填写时 `rewind-enricher` 无法启动。
- `AI_BASE_URL` 与 `AI_MODEL`，模型接口地址与模型名：
  - 默认直连 DeepSeek 官方接口 `https://api.deepseek.com` 与 `deepseek-flash`（对应 `DeepSeek-V4.1-Flash` 非思考 JSON 模式）。
  - 亦原生支持阿里云百炼（DashScope）`qwen3.8-flash`：将 `AI_BASE_URL=https://dashscope.aliyuncs.com/compatible-mode/v1` 与 `AI_MODEL=qwen3.8-flash` 写入 `.env`，增强器会自动附带 `enable_thinking: false` 与 `response_format: {"type": "json_object"}`。
  - 兼容其他标准 OpenAI `chat/completions` 端点（非官方域名不会附加厂商专有思考开关字段）。
- `REWIND_SUMMARY_LANGUAGE`，摘要语种模式，可选 `auto`（按剪藏正文自动判定中文或英文）、`zh-Hans` 或 `en`。
- `PLACE_CACHE_SECONDS`，位置词表（`#rewind/place`）缓存有效期，默认 `300` 秒；仅在有待整理片段且命中缓存缺失/过期或收到位置变更 Webhook 时按标签过滤查询，不再在每次轮询扫描全表。
- `MEMOS_IMAGE`、`MEMOS_DATA_DIR`、`MEMOS_BIND_ADDR`、`MEMOS_PORT`、`MEMOS_INTERNAL_URL`（`rewind-enricher` 访问 Memos 的内部地址，默认 `http://memos:5230`）、`ENRICHER_BIND_ADDR` 与 `ENRICHER_PORT`，镜像版本、数据卷目录、内部通信地址及监听端口，默认仅绑定 `127.0.0.1`。

3. 首次尚未申请令牌时，因为 [docker-compose.yml](docker-compose.yml) 在解析阶段会校验 `MEMOS_ACCESS_TOKEN` 与 `AI_API_KEY` 非空，请先临时传入非空占位值单独启动 `memos`（两项均已在 `.env` 填妥时直接运行 `docker compose up -d` 即可）。

```bash
MEMOS_ACCESS_TOKEN=pending AI_API_KEY=pending docker compose up -d memos
```

4. 首次访问 Memos 网页界面（本机默认 `http://127.0.0.1:5230`，公网访问需搭配 HTTPS 反向代理），创建管理员账号。
5. 登录后进入 Memos 的设置页面（Settings），创建一个具备读写权限的个人访问令牌。
6. 将该令牌填入 `.env` 的 `MEMOS_ACCESS_TOKEN`，然后启动完整服务栈。

```bash
docker compose up -d
```

7. 打开 Coding Rewind 桌面端“设置 → 云端同步”或 Chrome 扩展“云端同步”设置页，填入服务地址（也可点击地址旁的“打开后台拿令牌 ↗”直达网页）与访问令牌并保存，客户端会在保存时自动检测连通性。

## 资源限额、日志轮转与轮询机制

- **容器限额与日志轮转**：[docker-compose.yml](docker-compose.yml) 已为 `memos` 配置 `mem_limit: 256m`、`cpus: "0.5"`，为 `rewind-enricher` 配置 `mem_limit: 128m`、`cpus: "0.5"`；两项服务统一启用 `json-file` 日志轮转（单文件上限 `10m`，最多保留 `3` 份）。
- **过滤查询与持久连接**：`rewind-enricher` 轮询时使用 Memos 26.11 标签过滤查询（`filter=tag in ["rewind/pending"]`）定位待整理记录，若服务端返回 `HTTP 400` 则自动降级为有界最近记录扫描（默认最多 4 页），避免无界全表扫描；与 `memos:5230` 及上游模型接口均复用 HTTP/1.1 Keep-Alive 连接并严格拦截 `3xx` 重定向防止令牌泄漏。

## 反向代理与 Webhook

- 默认端口 `5230` 与 `8090` 均仅监听 `127.0.0.1`。若需公网访问或暴露原生 `/mcp` 流式接口，请参考 [Caddyfile.example](Caddyfile.example) 配置 TLS 反向代理。
- `REWIND_WEBHOOK_SECRET` 为可选配置。设置后 `rewind-enricher` 会校验 `/hooks/rewind` 的 Standard Webhooks 签名并即时唤醒处理；当 `POLL_INTERVAL_SECONDS` 留空时，配置 Webhook 后自动切至 `60` 秒兜底轮询，未配置 Webhook 时默认 `5` 秒轮询（且留空密钥时 Webhook 端点默认故障关闭返回 `HTTP 401`）。

## Subdirectories & Boundaries
- `enricher`: [`./enricher/README.md`](./enricher/README.md) — Zero-dependency Python 3.12 companion service (`rewind-enricher`) polling `#rewind/pending` memos, verifying Standard Webhooks, invoking OpenAI-compatible chat completions, and patching metadata headers without mutating clipped bodies.
