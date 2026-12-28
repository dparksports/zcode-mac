# 设置：项目与任务导出 / 导入

用户要求（2026-12-24 评审通过）：换一台 Mac 时，把本机 ZCode 项目及项目下的任务（含对话历史）带走，在新机器上继续使用。仓库目前没有跨机器路径：迁移备份（`packages/shared/src/sqlite-migrations`）只服务 schema 迁移，`restore` 没有用户入口；`copyDataDirectory` 只在同一台机器内搬迁数据目录，其排除清单（`paths.ts` 的 `isExcludedMigrationFile`）不排除凭据；Source Server 的 workspace-key 合并（`sourceServerWorkspaceAliasRepo.ts`）是同机行级合并。本规格定义可移植导出包与合并式导入。

第一版以独立 CLI 原型落地（`zcode-migrate export|import`，位于仓库之外的 `zcode-migrate` 目录，见「架构」）。规格描述产品规则；标注「原型未覆盖」的条目不计入第一版验收。英文版见原型仓库中的 `SPEC.md`。

## 行为

### 入口与数据事实

- 数据根为 `{dataBaseDir}/.zcode`（默认 `~/.zcode`，用户在设置中改过数据目录时需显式指定）。涉及两个库：
  - `v2/tasks-index.sqlite`：桌面索引。`projects`、`project_roots`、`hosts`、`tasks`、任务分组表、`automations`、`task_purge`。
  - `cli/db/db.sqlite`：Agent 会话库。`session`、`message`、`part`、`todo`、`session_entry`、`session_input`。
- 两者以同一 id 相接：`tasks.task_id = session.id`（`sess_…`）。子代理会话（`sess_subagent_…`，`parent_id` 指向父会话）没有任务行，属于父任务的对话。
- 已安装版本的 schema 可能领先于本检出（例如 0.18.4 已有 `pinned_revision`、`cli_title` 等列）。因此两侧都按列驱动，任何地方都不枚举整行。
- 导出可在 ZCode 运行时进行：两库经 SQLite 在线备份 API 取一致快照，全程只读打开。导入默认要求退出 ZCode（检测 Electron 单实例锁，失效的锁不算运行）。
- 导出结束时在终端列出每个项目、其目录与任务数，以及不属于任何项目的任务数，方便项目较多的用户核对。

### 导出范围

| 导出 | 规则 |
| --- | --- |
| 项目 | `projects` 中 `host_id='local'` 且未删除的行，及其 `project_roots`。每个 root 记录是否存在及 `git remote get-url origin`（读取失败记空），仅供导入时匹配。 |
| 任务 | `deleted=0`、本机 host、`cli_deleted` 不为 1、非远程身份（`workspace_identity` 不以 `remote:` 开头）、不在 `task_purge` 中的 `tasks` 行，含已归档任务。所属项目已被移除时导出为未归类（`project_id` 置空）并计数告警。 |
| 会话 | 每个任务的会话树（自身加全部后代）及 `message`、`part`、`todo`、`session_entry`、`session_input` 行。 |
| 分组 | `task_groups` 全部；`task_group_members`、`task_group_admissions`、`task_group_workspace_bootstraps`、`task_group_view_node_orders` 中属于已导出任务或分组的行。 |
| 快照文件 | `v2/sessions/{hash}/{taskId}[.deleted].json`（从 Claude Code 导入的任务备份）。`--metadata-only` 时不含。 |
| 自动化 | 仅显式 `--include-automations` 时导出定义列，不含运行态列。 |
| 不导出 | `credentials.json`、`provider_config.json`、`certs/`、`bot-*.json`、Electron 会话数据、日志、`rollout/*.jsonl` 调试日志、`off_peak_tasks`（携带服务端票据）、远程 host 与远程项目缓存、迁移账本表。 |
| 原型未覆盖 | `session_task_link` 与 `workflow_*`、`dwf_*` 运行日志（脚本/动态工作流的运行轨）、用量表（`model_usage`、`turn_usage`、`tool_usage`）、`input_history`、`permission`、会话文件目录（`cli/{artifacts,exec,agents,sessions}/<sid>`）。导出包列出因此遗留的计数。索引中没有任务行的 CLI 会话也不导出，并计数告警。 |

导出归一：`task_status='running'` 视为瞬态，导出为空，`meta_json.status` 同步移除；`completed`、`error` 原样保留。

### 导出包格式

```text
zcode-export-<日期>/
  manifest.json          format、formatVersion=1、createdAt、appVersion、platform、dataRoot、
                         两库迁移账本、各文件 sha256 与字节数、行数统计、告警
  projects.json          projects、project_roots 行、各 root 的存在性与 git remote、分组表行
  tasks.json             tasks 行（原始列名与值）
  sessions/<task_id>.json 会话树各表行：按会话分组，父会话在前；组内按 sequence
  snapshots/<hash>/…     v2/sessions 快照文件
  automations.json       可选
```

- 行以列名到值的对象表示；行里出现的列即源库当时的列。`message.data`、`part.data` 等保持原始字符串，不重新序列化。
- 导出是确定性的：同一份数据两次导出，除 `createdAt` 外各文件 sha256 相同。
- 导出包不含任何凭据，但含完整对话内容与旧机器的绝对路径，按敏感数据对待。
- 代码仓库不随导出包迁移；manifest 的 git remote 仅便于在新机器克隆。

### 导入流程

`zcode-migrate import --archive <dir>` 默认只输出计划；加 `--apply` 才写入。

1. **校验**：`format` 与 `formatVersion`，逐文件比对大小与 sha256；文件路径必须是包内相对路径；`task_id` 只接受 `[A-Za-z0-9_-]`。
2. **目标检查**：两库必须已存在（新机器至少启动过一次 ZCode）。必需表与列缺失即终止；可选表缺失时丢弃对应行并告警。目标按「列交集」写入：目标缺少的列丢弃，导出包没有的列取目标默认值。导出方 `appVersion` 高于目标时拒绝导入，提示先升级。
3. **路径映射**，按来源分三类，合并后按最长前缀、路径段边界匹配，单次应用：
   - 显式 `--map 旧=新`。
   - 隐式：旧数据根 → 新数据根（覆盖默认工作区 `workspace/default`）。
   - 自动：映射后仍不存在的项目 root，若新机器上恰有一个「已加入 ZCode 且目录存在」的项目 root 与其 git remote 相同，则映射过去；候选不唯一时不映射并告警。
   - 映射后仍不存在的项目 root、任务工作目录、会话目录均为「未解析」，默认阻止导入并在计划中逐条列出。`--allow-unresolved` 放行：有映射的按映射写入，没有映射的保持原值。
4. **备份**：有待写入内容时，`--apply` 先把两库快照到 `{dataRoot}/import-backups/<时间戳-id>/`，每个文件自包含（关闭前完成 checkpoint，不留 `-wal`/`-shm`），通过 `integrity_check`，并附 `backup.json`（文件 sha256 与恢复步骤）。没有待写入内容时不备份、不开事务。
5. **单事务写入**：连接索引库并 `ATTACH` 会话库，`BEGIN IMMEDIATE`，按下列顺序，任一失败整体 `ROLLBACK`。全部使用普通 `INSERT`：是否跳过由计划按幂等键判定，约束冲突一律使导入失败，不允许静默丢行。
   - **hosts**：缺 `local` 行时补上。
   - **projects**：按重映射后的 root 匹配新机器上未删除的本机项目。命中则复用并补齐缺失 root；未命中则新建，`position` 排到末尾，`project_id` 沿用导出值，已被占用时生成新 id。同名但目录不同的项目以「<名称> (imported)」导入，不改动现有项目（`idx_projects_host_name`）。
   - **sessions**：会话树先父后子。目标已有同 id、在 `session_purge` 中、或父会话在 `session_purge` 中的跳过。`directory`、`path`、`owner_project_path` 随映射改写；路径变化时 `project_id` 重算；本地会话 `workspace_id` 保持空。`message`、`part` 按源 `sequence` 顺序写入并显式带上 `sequence`，避免自增触发器按插入顺序重新编号。
   - **automations**：目标已有同 `automation_id` 的跳过，其余以暂停态写入。
   - **tasks**：按下表改写后写入。目标已有 `(host_id='local', task_id)` 的跳过；`task_purge` 中有同 `task_id` 的跳过，避免触发 `task_purge_insert_guard`。
   - **分组**：按主键判定，目标已有的行不动，其余写入；成员、admission、bootstrap 行改写 `workspace_key`，任务未导入的成员行丢弃。
6. **落盘**：事务提交后写 `v2/sessions/{新 hash}/` 快照文件（已存在的不覆盖），并在备份目录写 `import-report.json`。

### 导入时的列改写

| 列 | 规则 |
| --- | --- |
| `workspace_path`、`root_path` | 随映射改写。 |
| `workspace_key` | 由改写后的 `workspace_path` 与 `workspace_identity` 重算（`resolveWorkspaceKey`）。 |
| `execution_directories` | JSON 数组逐项改写。 |
| `worktree_root` | 置空。工作树任务降级为普通任务：`workspace_path`、`root_path` 及会话 `directory`/`path` 改指所属仓库（`session.owner_project_path`，缺省为项目主目录），`execution_directories` 置空。新机器上不存在该工作树，不能让 `root_path` 指向不存在的目录。 |
| `project_id`、`host_id` | 映射到新机器的项目 id（项目未导入则为空）；`host_id='local'`。 |
| `handoff_pending` | 只保留 OWNERSHIP_DECIDED：有项目时为 8，否则保留源值该位。DELETE、TITLE、ORPHAN 位丢弃，否则 reconcile 会对刚导入的会话重放删除或改名（`task-facts/index.ts`）。 |
| `cron_automation_id` | 自动化已导入或已存在时保留，否则置空。`off_peak_task_id` 置空。 |
| `meta_json` | `workspacePath` 与 `changeSummary.files[].path` 随映射改写；`status='running'` 移除；`pendingInteraction` 移除。解析失败时原样保留并告警。 |
| `pinned_revision`、`archived_revision` | 不写入。目标库触发器 `task_organization_revisions_insert` 在每次插入时生成新值，导入的值不会被采纳。 |
| `session.project_id` | 路径变化时按 `projectIdFromDirectory(owner_project_path ?? directory)` 重算。 |
| 快照目录名 | `sha256(workspaceKey)` 前 12 位，按新路径重算。 |
| 其他列 | 原样透传，包括本检出中不存在的列（如已安装版本 0.18.4 的 `cli_title`、`cli_created_at`、`cli_last_outcome`）；报告列出透传列与因目标缺列而丢弃的列。 |

不改写 `message`、`part` 内的绝对路径（工具入参、读取文件状态、子代理输出文件）。它们是历史记录；恢复会话时读不到的文件状态会被跳过，不会导致恢复失败。

### 幂等与失败

- 幂等键：项目 `(host_id, root_path)`；任务 `(host_id, task_id)`；会话 `session.id`；分组与自动化各自的表主键。中断后重跑导入只会补齐缺失部分；全部已存在时不产生任何写入。
- 单事务覆盖两库，失败不留「有任务无会话」或「有会话无任务」的中间态。后者尤其要避免：索引中没有行的 CLI 会话会在下一次快照被当前订阅的工作区收编，而不是它应在的项目。
- 导入不新增表、不写设置文件、不读取凭据。

## 时序与 owner

```text
导出
ZCode（可运行）── 在线备份 API ──▶ 临时快照（tasks-index.sqlite、db.sqlite）
临时快照 ── 只读查询 ──▶ 导出包：manifest / projects / tasks / sessions/<task_id> / snapshots
```

```text
导入 --apply
校验 manifest 与哈希 → 目标 schema / 版本检查 → 建立路径映射 → 生成计划
→ 没有待写入内容 ──────────────────────────────▶ 结束（不备份、不开事务）
→ 备份两库到 import-backups/<id>/ 并 integrity_check
→ 单事务（索引库 ATTACH 会话库）：hosts → projects → sessions → automations → tasks → 分组 → COMMIT
→ 写 v2/sessions 快照 → 写 import-report.json
任一步失败：ROLLBACK，两库回到导入前；备份目录保留
```

- Owner：导出包是唯一跨机器载体。两库的写入只发生在目标机的单个事务内，原型是唯一写者（因此要求退出 ZCode）。
- 导入后的任务行是任务列表的事实源；CLI 会话库是对话内容的事实源，二者在同一事务内保持一致。

## 架构

原型（独立目录，零依赖，Node 24 内置 `node:sqlite`；没有 `node` 时使用 ZCode 应用内置的 Node 运行时）：

| 模块 | 职责 |
| --- | --- |
| `bin/zcode-migrate.mjs` | 参数解析、计划与结果输出 |
| `lib/sqlite.mjs` | 只读打开（`readOnly` 加 `query_only`）、在线备份快照、表与列内省、普通 `INSERT` |
| `lib/paths.mjs` | `resolveWorkspaceKey`、`projectIdFromDirectory`、`getWorkspaceHash` 的等价实现与最长前缀映射器 |
| `lib/tables.mjs` | 两个方向共用的表与列清单、行序、会话先父后子、版本比较 |
| `lib/archive.mjs` | 导出包读写与 sha256 清单 |
| `lib/export.mjs` / `lib/import.mjs` | 选择与归一 / 计划与事务写入 |
| `test/e2e.mjs` | 端到端场景（见「测试」） |

接入本仓库时的落点（后续，未实现）：

- 命令：`apps/zcode-cli/packages/cli/src/run.ts` 增加 `export`、`import`，写法参照 `storage-migrate`。
- 会话写入：`SessionStore` 增加会话树批量提交方法，载荷形态参照 `ForkCommitBundle`（`session-store.port.ts`），替代原型里的通用行插入。
- 用 `@zcode/shared` 与 `packages/services` 的原生实现替换 `lib/paths.mjs` 中的等价函数。
- UI：设置「数据与统计」增加「导出…」；引导迁移向导增加「从另一台 Mac 导入」步骤（`docs/onboarding-external-agent-import-steps.md`）。
- 产品内导入需处理与运行中 Host 的并发：沿用 `sourceServerWorkspaceAliasRepo.ts` 的分阶段账本（备份 → 会话库 → 索引库 → 完成），替代原型的「要求退出应用 + 单事务」。

## 测试

原型以 `test/e2e.mjs` 在临时目录内验证：用 ZCode 0.18.4 的 schema（`test/fixtures/schema/`，只含表、索引与触发器定义，不含数据）建两台合成机器，旧机器导出后其目录即被移除，以模拟「另一台电脑」。不读取真实数据目录。下表的编号即场景 id；带 `b` 后缀的场景属于同一条。

导出：

- EXP01：导出后源库两文件 sha256 不变；同一数据两次导出，除 `createdAt` 外各文件 sha256 相同。
- EXP02：已删除、`task_purge` 中、远程 host、远程身份、`cli_deleted` 的任务与已移除、远程的项目不进入导出包。
- EXP03：子代理会话随父任务导出；`message`、`part` 行数与 `sequence` 与源一致，物理乱序写入的行按 `sequence` 排好。
- EXP04：`task_status='running'` 导出为空，`meta_json` 无 `status`，并计数告警。
- EXP05：manifest 记录每个文件的 sha256；任一文件被改或缺失后导入拒绝。
- EXP06：导出包只含规格列出的五类文件。
- EXP07：工作树任务原样导出，`worktree_root` 保留在导出包内。
- EXP08：自动化默认不导出；`--include-automations` 时只含定义列。`--metadata-only` 时没有会话文件和快照文件。
- EXP09：所属项目已移除的任务导出为未归类并计数告警。

导入：

- IMP01：默认只出计划，目标两库内容不变，不产生备份目录。
- IMP02：`--map`、数据根隐式映射、git remote 自动映射都进入计划；映射按最长前缀、段边界匹配，`/a/b` 不改写 `/a/bc`。
- IMP03：`workspace_key`、`session.project_id`、快照目录 hash 与新路径一致。
- IMP04：映射后不存在的路径默认阻止导入；`--allow-unresolved` 放行，显式映射的目标即使不存在也按映射写入。
- IMP05：目录相同的项目复用并补齐缺失 root；新项目排在末尾。
- IMP06：同名不同目录的项目以「<名称> (imported)」导入，现有项目不变。
- IMP07：首次导入的行与预期完全一致；同一导出包导入两次，第二次零写入、不产生备份，库内容不变。
- IMP08：目标 `task_purge` 中的任务跳过，其会话与消息也不导入。
- IMP09：`handoff_pending` 只含 OWNERSHIP_DECIDED 位；源值的 delete/rename/orphan 位被丢弃。
- IMP10：会话先父后子；`message`、`part` 的物理写入顺序与 `sequence` 一致，内容 sha256 与导出包一致。
- IMP11：工作树任务降级为普通任务，任务与会话的 cwd 改指所属仓库。
- IMP12：`meta_json.workspacePath` 与 `changeSummary` 路径随映射改写，`pendingInteraction` 与运行态 `status` 移除；非法 JSON 原样保留并告警。
- IMP13：自动化以暂停态导入并指向新目录；目标已有的自动化不动。缺少必填列的自动化使整个导入失败并回滚，不被静默丢弃。
- IMP14：任务写入后失败时两库整体回滚，随后正常导入成功；事务内的外键冲突同样整体回滚。
- IMP15：导出方 `appVersion` 高于目标时拒绝。
- IMP16：`--apply` 在 `import-backups/<id>/` 留下两库自包含快照与 `backup.json`，快照内容为导入前状态。
- IMP17：检测到 ZCode 运行中时拒绝；指向已退出进程的失效锁不算运行。
- IMP18：原型不认识的列原样透传并在报告中列出；`pinned_revision` 由目标触发器重新生成。
- IMP19：`--metadata-only` 导出包导入后只有任务行，没有会话。
- IMP20：分组随任务迁移；未导入任务的成员行、节点排序行被丢弃。

命令行：

- CLI01：`--help` 与无参数调用打印用法，退出码 0。
- CLI02：`export` 退出码 0，列出每个项目及其目录与任务数，写入的文件与库调用一致。
- CLI03：不带 `--apply` 的 `import` 退出码 0，不写入任何内容。
- CLI04：计划列出每个项目及其目录映射后的位置。
- CLI05：`import --apply` 报告导入结果；重复执行报告无可写入内容。
- CLI06：被阻止的计划、损坏的导出包、未知命令退出码 1。
