# orchestration · 本地双层 CI 设计实现与并行开发隔离配置

> **适用范围**：多子项目 / 多语言仓库（Java / Python / TypeScript 等任意组合），采用「本地双层 CI + 多 worktree 并行开发」工程模式。
> **入库记录**：2026-12-08 维护者收录（内置路径），来源 img-create 项目 `.pre-commit-config.yaml`、`scripts/ci.sh`、`scripts/lib/ci_change.sh` 及各栈配置实跑沉淀（已剥离项目专属细节）。
> **可直接裁剪落地的完整示例文件**：
> - 快层配置：[examples/pre-commit-config.yaml](examples/pre-commit-config.yaml)
> - 改动栈识别库：[examples/ci_change.sh](examples/ci_change.sh)
> - 慢层/合干层编排脚本：[examples/ci.sh](examples/ci.sh)

---

## 一、工具链选型矩阵（用什么 → 解决什么问题 → 落哪一层）

| 域 | 工具 | 解决什么问题 | 落点层 | 关键配置要点 |
| --- | --- | --- | --- | --- |
| 跨栈卫生 | `pre-commit-hooks` | 尾随空白、末尾换行、CRLF 混用、YAML/JSON 语法错、私钥泄露、主干分支直推 | 快层（commit） | `mixed-line-ending --fix=lf` 豁免 `*.bat`/`mvnw.cmd`；`check-yaml` 豁免 `pnpm-lock.yaml`；`check-json` 豁免 `tsconfig*.json`（JSONC） |
| Java | Spotless + Checkstyle + PMD + SpotBugs + JaCoCo | 格式统一 / 命名与导入 / 复杂度与死代码 / 字节码缺陷 / 行覆盖率 ≥80% | Spotless 暂存进快层；Checkstyle/PMD/SpotBugs 进慢层；JaCoCo 进合干层 | 快层用 `cygpath -m` + `/` 替 `.` 点通配防 Windows `spotlessFiles` 失效；慢层 `-Djacoco.skip=true`、合干层 `clean verify` |
| Python | `ruff` + `pyright` + `pylint` + `pytest-cov` | 格式+基础 lint+死代码 / 静态类型 / 高信号代码异味 / 覆盖率 ≥80% | `ruff` 暂存进快层；`pyright`/`pylint`/单测进慢层；`pytest --cov`+集成进合干层 | `ruff` 选 `E/W/F/I/UP/B/SIM`；`pylint` 关格式/导入/类型规则避免与 ruff/pyright 重复告警；`pytest` 退出码 5（无用例）视为失败 |
| TypeScript | `prettier` + `eslint` + `stylelint` + `tsc` + `vitest` | 格式化 / TS 规则 / CSS 规则 / 类型检查 / 单元与组件测试 | `prettier` + 非类型感知 `eslint.fast.config.js` + `stylelint` 进快层；全量 `eslint`+`tsc`+`vitest`+`build` 进慢层 | `pnpm install --frozen-lockfile` 防锁文件漂移；`--max-warnings 0` 零容忍；vitest workers 动态算 |
| 契约防漂移 | OpenAPI 导出 + `gen:api` + `git diff --exit-code` | 后端改接口忘更新 spec、或前端忘重新生成类型副本 | 慢层（按改动触发）/ 合干层（全量） | 再导出后 `git diff --exit-code`，漂移时产物留工作区作证据 |

---

## 二、快层配置实现（`.pre-commit-config.yaml` 骨架）

```yaml
default_install_hook_types: [pre-commit, pre-push]
exclude: ^(.superpowers/|scripts/logs/|docs/archive/)

repos:
  - repo: https://github.com/pre-commit/pre-commit-hooks
    rev: v6.0.0
    hooks:
      - id: trailing-whitespace
        exclude: (^|/)(mvnw\.cmd|.*\.bat)$
      - id: end-of-file-fixer
        exclude: (^|/)(mvnw\.cmd|.*\.bat)$
      - id: check-yaml
        exclude: pnpm-lock\.yaml$
      - id: check-json
        exclude: tsconfig.*\.json$
      - id: mixed-line-ending
        args: [--fix=lf]
        exclude: (^|/)(mvnw\.cmd|.*\.bat)$
      - id: detect-private-key
      - id: no-commit-to-branch
        args: [--branch, main]

  - repo: local
    hooks:
      # 注意：所有 bash -c '...' 钩子末尾必须补裸 `bash` 作 $0 占位，
      # 否则首个暂存文件名会被 $0 吞掉（单文件退化全量、多文件静默漏检首文件）。
      # 各栈暂存文件钩子见 data/ci/{java,python,typescript}.md。

      - id: ci-gate
        name: push 前慢层门禁（scripts/ci.sh gate）
        entry: bash scripts/ci.sh gate
        language: system
        stages: [pre-push]
        always_run: true
        pass_filenames: false
```

---

## 三、慢层与合干层实现（`scripts/ci.sh` + `scripts/lib/ci_change.sh`）

### 3.1 改动栈识别（解决「全量跑太慢」与「改脚本零检查假绿」）

```bash
# 收集 base..HEAD + 工作区 + 未跟踪文件，按路径前缀路由：
# - <子项目>/* → 仅追加对应栈（含迁移/spec 变更标志位）
# - docs/* | *.md | .gitignore | .gitattributes → 纯文档不触发代码栈
# - scripts/* | deploy/* | .pre-commit-config.yaml | 其他未知路径 → 兜底全栈（防假绿）
```

### 3.2 动态资源感知调度（解决「静态高并发压卡机器 / 低并发太慢」）

```bash
# 1. 后台采样器：每 5s 采样 CPU% 与可用内存 MB，tmp+mv 原子写入状态文件（无子进程风暴）
# 2. 滞回带闭环调档（防抖）：
ci_adjust_permits() {
  ci_read_res
  local p
  if (( CI_AVAIL < 2048 || CI_LOAD >= 90 )); then
    p=1                                                      # 内存 <2GB 红线或 CPU ≥90%：保 UI 流畅
  elif (( CI_LOAD >= 75 )); then
    p=$(( CI_PERMITS > 1 ? CI_PERMITS - 1 : 1 ))             # 高负载降 1 槽
  elif (( CI_LOAD <= 45 && CI_AVAIL >= 6144 )); then
    p=$(( CI_PERMITS < CI_MAX_JOBS ? CI_PERMITS + 1 : CI_MAX_JOBS ))  # 空闲升 1 槽
  else
    p="${CI_PERMITS}"                                        # 中间带保持
  fi
  CI_PERMITS="${p}"
}
# 3. vitest workers 发射时点决策：clamp(1, 4, 空闲核 - 在跑栈数 - 1)
# 4. 逃生开关：CI_DYNAMIC=0 或显式设置 CI_JOBS / CI_VITEST_WORKERS 回退静态
```

### 3.3 多 worktree 执行区 CI 资源隔离（解决「多区并行跑 CI 互删库/占端口」）

```bash
# 1. 四变量全设/全不设断言（grep 必须裹 || true 防 set -euo pipefail 静默杀脚本）
EXEC_AREA="$( (grep -E '^EXEC_AREA=' deploy/.env 2>/dev/null || true) | head -1 | cut -d= -f2- | tr -d '\r')"
# 同法读取 CI_SMOKE_PORT / CI_TEST_DB_A / CI_TEST_DB_B；若已设数量 != 0 且 != 4 → 立即 fail-fast 报错
# 全不设＝主仓默认全局名；全设＝按区派生：QUALITY_DB="<db>_quality_${EXEC_AREA}"

# 2. 质量库 URL 末段替换 + 防静默失配断言（防替换失败直连开发库 TRUNCATE）
replaced="$(printf '%s' "${url}" | sed -E "s#/[^/?]+([?].*)?\$#/${db}\\1#")"
[[ "${replaced}" == "${url}" ]] && fail "质量库 URL 派生失败"

# 3. 质量库自动创建 + 并发首跑竞态容忍（psql 默认不输出 SQLSTATE 42P04，按文案匹配）
# create_out 含 "already exists" 视为已就绪

# 4. 脚本直连 Redis 强制带 -n <db>；发射冒烟前按端口树杀残留进程 + 轮询等待租约过期
```

### 3.4 阶段退出码显式收集（解决「单栈子 shell 不继承 set -e，前阶段 lint 红被后阶段测试计数掩盖」）

```bash
# 单栈检查在子 shell 中执行时 pylint 等前阶段失败不会中断脚本，收尾 pytest 计数行照常打印 →「有输出＝全绿」假象
# 1. 每阶段调用后立即 stage_rc=$? 收集，失败阶段累计进清单（禁只靠收尾计数行判断成败）
# 2. 脚本收口输出逐阶段结果行（阶段名 | 结果行 | 退出码），任一非 0 → 整体退出码非 0
# 3. agent / 子代理收尾自查必须逐阶段核对结果行与退出码（含 lint），禁只看汇总计数
```

---

## 四、并行开发服务端口申领与注册协议

多会话 / 多 worktree 并行开发时，严禁口头约定或临时换端口，统一走 **Redis DB 15 全局注册表**：

1. **worktree 目录归属**：一律建在编程工具的项目级管理目录下（如 `.zcode/worktrees/<区名>`、`.claude/worktrees/<区名>`），禁散落仓库平级目录。
2. **成套固定端口**：每个执行区分配一套固定独立端口（各后端 + 各前端 + mock + CI 冒烟端口），与区名绑定；重启先关旧进程再起，**禁以换端口规避占用**。
3. **注册表操作（先查后注、清理同步注销）**：
   - 使用独立逻辑库 `REDIS_DB=15`（业务库与 CI 测试库取号避开 DB 15）；
   - 键结构：`area:<区名>`（存该区成套端口清单）+ `port:<端口号>` = `<区名>`（反查防撞车）；
   - 建区前先查 `port:<P>` 无占用再写入注册；分支合入清理 worktree 时同步 `DEL` 对应 `area:*` 与 `port:*`。
4. **Windows WinNAT 动态保留段根治**：端口 `bind EACCES` 且 `netstat` 无监听时，执行管理型持久排除（重启仍在），禁换端口绕过：
   ```powershell
   netsh int ipv4 add excludedportrange protocol=tcp startport=<起始端口> numberofports=<数量> store=persistent
   ```
5. **共享流防抢占**：多 worktree 共享基础设施时，非隔离流的后台 worker 禁经一键全栈脚本盲目拉起，恢复栈优先分服务启动。
6. **区级环境号由主控自配**：machineId 等区级环境号由主控直接写入本区 `.env`（脚本只输出号码、不打印值），注册表查得占用即换号，禁列为「需要用户动手」事项。
