# Security Policy

这个项目的职责就是搬运 API 凭证，所以它的安全模型值得单独一页。

## 威胁模型与防护

### Token 的生命周期

```
网关/切换器 ──(env 注入或 settings.json 写入)──> Claude Code 进程
    │                                              │
    │ SessionStart hook                             │
    │ Source 0: settings.json env 块 (可信)         │
    │ Source 1: hook 进程 env        (需过白名单)    │
    ▼                                              ▼
~/.claude-mem/.env  (600, tmp+mv 原子写, 备份亦 600)
```

**不变量**（修改任何 hook 代码前重读一遍）：

1. Token 只从**进程环境变量**或 `~/.claude/settings.json` env 块获取。
   永远不从网关日志、ps 输出之外的落盘文件读取 token。
2. 日志中 token 一律显示 `<set>` / `<EMPTY>`。
3. `.env` 与 `.env.bak-*` 权限强制 `600`；写入走 `tmp + mv`。
4. BASE_URL 白名单：不可信来源（进程 env、ps、日志）仅允许
   `127.0.0.1` / `localhost` / `[::1]`。唯一豁免是 Source 0
   （settings.json env 块）——它是用户自己的凭证配置目的地。

### 为什么 Source 0 豁免 localhost 白名单是安全的

白名单防的是「攻击者篡改 world-readable 日志，诱使 hook 把真 token
发到攻击者的 http 端点」。`~/.claude/settings.json` 不在这个攻击面上：
它就是凭证的权威目的地本身（Claude Code 从这里读凭证），文件位于用户
主目录、正常权限下仅用户可写。信任它读到的 URL 等于信任用户自己的配置，
与信任 hook 进程环境变量是同一级别。

## 报告漏洞

请勿开公开 issue。通过 GitHub Security Advisories 私密报告：
仓库页 → Security → Report a vulnerability。

报告时请附（脱敏后）：

- `zsh tools/diagnose.sh` 输出
- `~/.claude-mem/logs/claude-mem-env-sync.log` 相关片段
- 复现步骤

## 已知风险接受项

- `ps --settings` 回退（Source 1.5）从进程列表读 `--settings` JSON。
  注意：macOS 的 `ps` 会向**所有本地用户**展示命令行参数（无 hidepid
  等价物）——上游 Claude Code 以 `--settings` 注入凭证时本身就是全机
  可见的。本项目只是读取该信息，不是暴露面的引入者。
- 探测请求的认证头通过 `curl -K -`（stdin）传递，token **不进入**
  curl 进程的 argv。`.env` 写入走内存重定向，同样不经过 argv。
- 网关以 `--settings` 注入凭证时，token 在 Claude Code 主进程 argv 中
  短暂可见——上游行为，不在本项目控制范围。
