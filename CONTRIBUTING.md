# Contributing to claude-mem-gateway-sync

感谢参与！这个项目很小但很锋利——它修复的是**静默失败**，所以这里的代码标准是：
宁可大声失败，绝不静默跳过。任何新代码都必须遵守这一点。

## 开发环境

- macOS 或 Linux；`zsh`（macOS 自带）与 `bash`
- `shellcheck`（本地检查）：`brew install shellcheck` 或 `apt install shellcheck`
- `bats-core`（跑测试）：`brew install bats-core` 或参考 [bats-core 安装文档]
- python3（hooks 运行时依赖，也是开发依赖）

```bash
git clone https://github.com/articultur/claude-mem-gateway-sync.git
cd claude-mem-gateway-sync
# .sh 文件是 zsh——shellcheck 不支持 zsh，用 bash 方言近似检查（与 CI 一致）
shellcheck -s bash hooks/*.sh tools/*.sh          # 必须零告警（.shellcheckrc 已配置豁免）
shellcheck hooks/*.bash                           # bash 版原生检查
bats tests/                                       # 必须全绿
```

## 硬性规则

### 1. 双版同步（最重要）

`hooks/claude-mem-sync-env.sh`（zsh）与 `hooks/claude-mem-sync-env.bash`（bash）必须
**语义一致**。改了一版，必须同步另一版，并在两版上分别跑语法检查：

```bash
zsh -n hooks/claude-mem-sync-env.sh
bash -n hooks/claude-mem-sync-env.bash
```

已知的历史语义分歧（chroma 清理段的嵌套层级在两版不同）记录在 issue 里；
如果你触碰了那段代码，请顺手把两版对齐，而不是扩大分歧。

### 2. Shell 陷阱自查清单

这个项目踩过（并修过）的坑，PR 前自查：

- `set -e` 下 `[ ... ] && cmd` 短路返回非零 → 整个脚本被杀。函数封装时加 `|| true`
- zsh 的 `$status` 是只读特殊参数，不能 `local status=`
- `set -u` 下两参调用三参函数 → `${3:-}` 兜底
- `.env` 值可能带引号（手写文件），比较前先剥
- macOS 无 `flock`，锁用 `mkdir`；`stat` 格式 `-f%m` vs `-c%Y` 要走 OS 分支

### 3. 安全不变量（不可妥协）

- Token 只允许来自进程环境变量或 settings.json env 块，**绝不**从日志文件读
- 日志里 token 永远显示为 `<set>` / `<EMPTY>`
- `.env` 及其备份权限 600，写入走 `tmp + mv` 原子路径
- 不可信来源的 BASE_URL 必须过 localhost 白名单；豁免仅限 Source 0
  （settings.json 是用户自己的凭证目的地）

任何削弱以上四条的 PR 会被直接拒绝。

### 4. 测试

改动 hook 逻辑必须附带 BATS 测试（`tests/`）。测试在临时 HOME 沙箱里跑，
**绝不触碰真实的 `~/.claude-mem/`**。参考现有测试的结构。

## Commit 风格

看 `git log`：一行式，`类型: 摘要` 或 `vX.Y.Z — 主题`。

```
fix: spurious .env rewrites from quoted values
feat: Source 0 — settings.json env block trust source
docs: architecture diagram adds Source 0
```

版本号遵循 semver：行为变化 minor，破坏性变化 major，修复 patch。
发版时更新 `.version` + `CHANGELOG.md`（新条目放最上）。

## PR 检查清单

- [ ] `shellcheck` 零告警
- [ ] `zsh -n` + `bash -n` 通过
- [ ] `bats tests/` 全绿
- [ ] 双版 hook 已同步（若适用）
- [ ] CHANGELOG 有条目
- [ ] 安全不变量未被削弱（见上）

## 报告 bug

开 issue 时附上：

1. `zsh tools/diagnose.sh` 的输出（**先确认里面没有 token 明文**再贴）
2. `tail -30 ~/.claude-mem/logs/claude-mem-env-sync.log`
3. 网关类型（CC Switch GUI / CLI / codefuse / LiteLLM / 自定义）
4. claude-mem 版本与 Claude Code 版本
5. `.env` 的 BASE_URL（token 不要贴）

[bats-core 安装文档]: https://bats-core.readthedocs.io/en/stable/installation.html
