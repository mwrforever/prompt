# 本地宪法库（data/ 目录）

> constitution-generator 的内置技术宪法库，双目录布局：**技术栈宪法**存 `data/stack/{技术栈}.md`、**CI 构建配置段**存 `data/ci/{语言}.md`。生成宪法时**查库优先**——命中直接复用不派遣、部分命中只对缺失槽位派遣补齐、全未命中才整主题派遣调研；新调研片段经用户**明确表示达标**后回写补库（唯一入库路径）。查库与回写规范正文见 SKILL.md §五。

## 目录与命名

- `data/stack/{技术栈}.md` —— 技术栈宪法条目：小写 kebab-case，主语言 / 运行时在前、框架在后（如 `python-fastapi.md`、`typescript-nextjs.md`、`go.md`）；独立基础设施主题（缓存 / 消息队列等跨栈组件）单独成文件并映射其宪法槽位（如 `redis-stream.md` → A.5）。
- `data/ci/{语言}.md` —— CI 构建配置段条目：按语言唯一命名（如 `python.md`、`typescript.md`、`go.md`、`java.md`）；同语言多框架差异以条目内小节区分（如「构建（Next.js）」「构建（Vue）」），多 CI 平台分段（GitHub Actions / GitLab CI / Jenkins…）；跨语言编排、动态资源调度与多 worktree 并行隔离配置存 `data/ci/orchestration.md`。
- 库文件以本技能基准目录为根解析相对路径；查库时目录或文件不存在即按未命中处理。

## 条目格式

**stack 条目**（技术栈宪法）：

1. 文件头：适用范围（组件 + 版本下限，项目实测版本低于下限即视为未命中）+ 入库记录（日期与来源：用户达标确认回写，附调研报告路径）+ 槽位覆盖清单。
2. 槽位条款：按宪法框架槽位分节（A.1–A.6 / A.7 本栈习语 / C.3 目录职责骨架 / C.4 常用命令），原则级条款（禁令 / 必须 / 边界），零功能实现描述；不适用槽位写省略说明（与 template 省略规则一致）；UI 设计流程条款不入库条目与宪法体系。
3. 文末来源：关键官方文档 URL，真实可查。

**ci 条目**（CI 构建配置段）：

1. 文件头：适用语言与版本范围 + 工具链前提（包管理器 / lint / 测试框架）+ 入库记录。
2. 平台分段：每 CI 平台一节，含触发方式、硬门禁链（lint → format 校验 → 测试 → 构建）、缓存策略与关键 yaml 段（合成时按项目实际裁剪）。

## 条目索引

条目随技能使用增长：用户达标确认后回写新增（SKILL.md §六.9）、维护者可内置收录（本仓库行为），本表由入库动作同步维护。首批条目 2026-10-24 自 img-create 项目宪法收录（含 2026-10-18～20 多轮用户钉版条款，项目专属内容已剥离）；同日 TallyHo 项目用户达标回写补入 java-springboot 三组分节（Caffeine / Testcontainers / Compose 附录）、ci 两处增补，并新建 typescript-miniprogram 条目。

| 类型 | 文件 | 适用范围 | 覆盖槽位 |
|---|---|---|---|
| stack | [java-springboot.md](stack/java-springboot.md) | Java ≥21 · Spring Boot ≥4.1 · MyBatis-Plus ≥3.5.17 · PostgreSQL ≥15 · Maven ≥3.9（Boot 3.x 未覆盖）；Redis 场景（Redisson）+ 无 Redis 场景（Caffeine A.5.2）+ Testcontainers 测试基建 + Compose 部署附录 | A.1–A.5（A.5.1/A.5.2）/ A.7 / C.3 / C.4 / 测试基建 / 附录部署（A.6 无额外约束省略） |
| stack | [python-fastapi.md](stack/python-fastapi.md) | CPython ≥3.13 · FastAPI ≥0.140 · SQLAlchemy 2.x async + asyncpg · redis-py ≥8 · uv · ruff · pytest | A.1–A.5 / A.7 / C.3 / C.4 |
| stack | [typescript-react.md](stack/typescript-react.md) | Node ≥24 · pnpm ≥12 · React ≥19 · TS strict · Vite ≥8 · TanStack Router/Query · vitest（UI 分节：Tailwind 4 + shadcn / antd 6） | A.1–A.3 / A.5 / A.7 / C.4（A.4 无 DB 省略） |
| stack | [typescript-miniprogram.md](stack/typescript-miniprogram.md) | 微信原生小程序 · TypeScript strict · TDesign ≥2.12.0 线 · echarts-for-weixin（canvas 2d）· npm（pnpm 布局约束见条目）· 基础库按依赖综合取值（隐私 ≥2.32.3） | A.1 / A.2 / A.3 / A.5 / A.7 / C.3 / C.4 + 附加分节（隐私授权 / 广告 / 敏感词扫描）（A.4 无 DB 省略，A.6 无额外约束省略） |
| ci | [orchestration.md](ci/orchestration.md) | 多语言本地双层 CI 编排（pre-commit + gate/all）· 动态资源感知调度 · 多 worktree 执行区四变量隔离 · Redis DB 15 端口申领注册协议；附完整可裁剪示例（`ci/examples/{pre-commit-config.yaml,ci_change.sh,ci.sh}`） | 定位层 CI 总则 / 并行开发隔离 / 编排脚本与示例 |
| ci | [java.md](ci/java.md) | Maven/mvnw · Spotless（点通配暂存文件 + `$0` 占位）· Checkstyle/PMD/SpotBugs · JaCoCo 覆盖率分层 · springdoc spec 防漂移 · Flyway 号段校验 · 多区隔离与 Testcontainers | 快层 / 慢层 / 合干层（本地双层 CI） |
| ci | [python.md](ci/python.md) | uv · ruff（`$0` 占位）· pytest marker & 覆盖率分层 · AI 质量库从零重放与 Redis `-n` 隔离 · FastAPI spec 防漂移 | 同上 |
| ci | [typescript.md](ci/typescript.md) | pnpm · eslint（fast config + `$0` 占位）· stylelint · prettier · vitest 动态 workers · gen:api 防漂移；含「微信原生小程序（npm）」小节 | 同上 |

## 维护纪律

- 唯一入库路径 = 用户明确表示达标后的回写（SKILL.md §五 / §六.9）；回写内容为**通用条款**（栈级 / 语言级），须剥离项目专属细节（目录名、业务模型、端口、项目名），保持条目可跨项目复用。
- 技能包发版时可由维护者直接内置新条目或修订错漏（本仓库行为），修订须保持条款与来源一一对应。
- 插件缓存目录可写但会被插件更新覆盖：运行期回写落进缓存后，须把条目文件同步回技能源仓库再发版，否则更新即丢失。
