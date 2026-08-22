# claude-mem-gateway-sync

> 🔧 修复 claude-mem 在动态网关环境下的静默失效问题 —— 通用方案，不绑定任何特定代理

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Platform: macOS Linux](https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey)

[English](README_EN.md) | 中文

---

## 问题

**claude-mem 的 worker 只读静态 `~/.claude-mem/.env` 文件**，但各种网关代理（codefuse、ccSwitch、LiteLLM 等）在每次启动时动态分配端口，通过 `--settings env` 注入 `ANTHROPIC_BASE_URL`/`ANTHROPIC_AUTH_TOKEN`。

当下一次会话网关端口变了，`.env` 还指向旧端口 → worker 静默失效：
- ❌ 不再存储 observation
- ❌ 没有任何错误提示
- ❌ 数据库悄悄变旧

**这是设计层面的不匹配，不是偶发 bug —— 只要网关重启就必然复发。**

## 解决方案

一套**网关无关**的修复工具包，让 claude-mem 在任何动态网关环境下可靠运行：

```
┌─────────────────────────────────────────────────────┐
│  网关代理 (codefuse / ccSwitch / LiteLLM / 自定义)     │
│  动态端口 + ANTHROPIC_* 环境变量                         │
└─────────────────┬───────────────────────────────────┘
                  │
                  ▼
┌─────────────────────────────────────────────────────┐
│  SessionStart Hooks                                 │
│                                                     │
│  ① claude-mem-ensure-node-modules.sh ─ 依赖修复      │
│  ② claude-mem-sync-env.sh           ─ 凭证同步       │
│     ├─ Source 0:   settings.json env 块（可信真相源， │
│     │              CC Switch 等 GUI 切换器的落盘位置， │
│     │              远程 URL 亦信任）                  │
│     ├─ Source 1:   进程环境变量（回退）               │
│     ├─ Source 1.5: ps --settings 回退               │
│     ├─ Source 2:   Login shell 回退                 │
│     └─ Source 3:   网关日志文件动态端口探测             │
│                                                     │
│     安全: Token 不落日志 | 不可信来源仅 localhost，     │
│     settings.json 来源豁免 | 原子写入 | mkdir 锁 | 防抖 │
└─────────────────┬───────────────────────────────────┘
                  │
                  ▼
┌─────────────────────────────────────────────────────┐
│  ~/.claude-mem/                                     │
│  ├── .env           ← 同步后的端口+Token（原子写入）    │
│  ├── settings.json  ← 同步后的 MODEL                 │
│  └── claude-mem.db  ← 持续存储 observation            │
└─────────────────────────────────────────────────────┘
```

## 快速开始

```bash
# 1. 克隆项目
git clone https://github.com/articultur/claude-mem-gateway-sync.git
cd claude-mem-gateway-sync

# 2. 一键安装
zsh tools/install.sh

# 3. 验证安装
zsh tools/diagnose.sh

# 4. 启动新的 Claude Code 会话，hooks 自动生效
```

> 💡 安装后不需要改任何配置。hooks 在每次 SessionStart 自动运行，在后台保持 `.env` 与网关同步。

## 包含什么

| 文件 | 用途 |
|------|------|
| `hooks/claude-mem-sync-env.sh` | **核心**：多源凭证发现（Source 0–3）+ 安全约束 + 模型有效性探测 + worker 生命周期管理 |
| `hooks/claude-mem-sync-env.bash` | bash 移植版（Linux），与 zsh 版语义同步 |
| `hooks/claude-mem-ensure-node-modules.sh` | 修复引擎镜像缺少 `node_modules` 导致的 MODULE_NOT_FOUND |
| `tools/install.sh` | 一键安装脚本（`--dry-run` / `--force` / `--uninstall`），部署版本文件 |
| `tools/diagnose.sh` | 健康检查工具（7 大类检查，`--quick` / `--json` / `--repair`） |
| `tests/` | BATS 测试套件（沙箱 HOME 隔离 + 强制守卫 + mock 网关模型探测用例） |
| `docs/ROOT_CAUSE.md` | 根因分析：为什么所有动态网关都有这个问题 |
| `docs/ARCHITECTURE.md` | 架构文档：数据流、组件、安全模型 |
| `docs/BUG_TRACKING.md` | 已知上游 bug 追踪（10+ issue） |
| `CHANGELOG.md` | 版本历史：v1 → v2 → v3 |
| `CONTRIBUTING.md` | 贡献指南：双版同步规则、shell 陷阱清单、安全不变量 |
| `SECURITY.md` | 安全策略：token 生命周期、威胁模型、漏洞报告 |
| `.claude/skills/claude-mem-gateway-sync.md` | Claude Code skill 定义 |

## 支持的网关

✅ **CC Switch（GUI 模式）** — 直接把 `ANTHROPIC_*` 写进 `~/.claude/settings.json` env 块（远程 URL）。由 Source 0 直读该文件同步，切换供应商后下一个会话自动跟上；`CLAUDE_MEM_MODEL` 按 `[1M]` 等档位后缀规范化比较，避免覆盖手动配置  
✅ **codefuse** — 引擎启动时 `--settings env` 注入，端口动态分配  
✅ **ccSwitch（CLI 模式）** — CLI 启动时 `--settings env` 注入，端口动态分配  
✅ **LiteLLM Proxy** — 通过 shell profile 或 wrapper 脚本 `export` 方式  
✅ **自定义代理** — 只要通过环境变量、`--settings` 或 settings.json env 块提供 `ANTHROPIC_*` 即可  

项目不绑定任何特定代理实现。可通过配置 `GATEWAY_LOG_PATHS` 和 `ENGINE_CACHE_PATHS` 扩展。

## 设计原则

### 🔒 Token 安全
- Token **仅**从进程环境变量获取（内存），绝不从日志文件读取
- 日志中 Token 显示为 `<set>` / `<EMPTY>`，不落盘明文
- `.env` 文件权限强制 `600`

### 🛡️ MITM 防护
- **不可信来源**（进程 env、ps、日志）发现的 `BASE_URL` 必须匹配 localhost 白名单（`127.0.0.1` / `localhost` / `[::1]`）
- **Source 0 豁免**：`~/.claude/settings.json` env 块是用户自己的凭证配置目的地（CC Switch / 手动配置写入），从中读到的 URL 无论是否 localhost 均信任
- 非本地 URL 会被拒绝 —— 即使攻击者往日志文件追加恶意 URL 也无效

### 🔄 优雅降级
- triple（MODEL, BASE_URL, TOKEN）不完整时记录诊断信息后退出，不静默跳过
- 现有 `.env` URL 已失效时记录 WARN 日志

### 🧵 并发安全
- `mkdir` 原子锁（macOS 兼容，不依赖 `flock`）
- 崩溃进程的锁 >60s 自动盗取
- `.env` 通过 `tmp+mv` 原子写入

## 版本演进

| 版本 | 关键改进 |
|------|----------|
| v1 | 基础 env 同步 + login shell 回退 |
| v2 | 三源解析 + curl 自愈 |
| **v3** | **Token 隔离 + localhost 白名单 + 原子锁 + Chroma 清理 + 防抖** ← 当前稳定版 |

详见 [CHANGELOG.md](CHANGELOG.md)

## 维护者

使用 claude-mem 的开发者社区。欢迎贡献和反馈。

## 许可

MIT — 详见 [LICENSE](LICENSE)