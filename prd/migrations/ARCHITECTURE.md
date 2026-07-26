# 数据库迁移体系（migrations）— 架构设计

> 一句话：全仓所有 MySQL 库的 DDL 唯一真相源与执行入口——改表这件事只有一条路。
> 配套：操作手册 `webook/migrations/README.md`（那份是命令速查，本份是设计与决策）。本模块无 PRD——它没有用户故事与页面，对外契约就是 make 目标，真相源在 §4.2。

## 技术栈基线

| 维度 | 选型 | 为什么 |
|------|------|--------|
| 服务形态 | 无服务。构建期 / 运维期工具：SQL 文件 + make 目标 | 迁移不参与运行时。做成服务会让「改表」依赖一个必须先启动的东西，而改表恰恰常发生在服务起不来的时候 |
| 核心模型 | **库族（family）** = 一套版本化迁移序列 + 它适用的物理库集合 | 租户库是同一套 DDL 在 N 个物理库上重放，「库名」表达不了这件事，必须把序列与实例分开 |
| 存储 | MySQL 8，四个库族：`shared` / `platform` / `tenant` / `migrator`（见 §3.1） | 按「数据归谁」切，不按服务切 |
| 缓存 | 不涉及 | 迁移是一次性写操作，无读放大；何时会涉及见 §3.4 |
| 失败策略 | 快失败 + dirty 标记阻塞后续 up，**不自动回滚、不自动 force** | 半执行的 DDL 自动恢复比停下来更危险（§1.2 铁律 3） |
| 版本管理 | golang-migrate，版本表 `schema_migrations`，版本号 = 文件名 6 位序号 | 顺序即文件名：可读、可 diff、无外部状态；分库后一次改表要在 N 个实例执行，必须有版本与顺序保证 |
| 种子数据 | 不进迁移序列，按服务放 `<svc>/scripts/seed.sql`，顺序由 `SEED_ORDER` 声明 | 迁移在所有环境执行，种子只该进开发库（§1.2 铁律 4） |

---

## 1. 需求与定位

### 1.1 需求摘要

**解决什么**：改表这件事目前有两条路——迁移文件（`webook` 库）和 GORM `AutoMigrate`（7 个服务启动时跑，且 `webook_migrator` 9 张表**只有**这条路）。两条路并存且无检测手段，意味着「DDL 真相源」这句话现在是假的。

**给谁用**：改表的人（写迁移）、开租户的人（重放 tenant 族）、CI（校验）、以及将来的 provisioning 程序（运行时建租户库）。

**做完什么样算成**（可验证）：
- 四个库族全部纳管，每个库都有 `schema_migrations`，`make -f mk/db.mk check` 全绿
- `make -f mk/db.mk drift` 能报出活库与迁移重建结果的任何差异（当前应为零差异）
- 命名不再有歧义项：无 `content`、无 `SCOPE`、无带 `dev` 却全环境执行的迁移
- `<svc>/scripts/` 下不再同时存在停用归档与在用种子

### 1.2 定位与铁律

本体系是**唯一改表入口**。它不管数据内容（那是种子）、不管运行时（那是各服务的 DAO）、不管测试库（见铁律 5）。

| # | 铁律 | 为什么不能破 |
|---|------|-------------|
| 1 | **迁移文件一旦「出门」就不可修改**——出门 = 提交入 git 或在第二个环境执行过。**未出门的（本机 dev、未提交）应当直接改原文件**，不许另开补丁迁移 | 出门后改内容：版本表只记版本号、不记内容哈希，已执行过的环境不会重跑、未执行的环境跑新内容 → 同一版本号在不同环境对应不同 schema 且**无从发现**。未出门时补丁迁移则是另一种伤害：把 schema 真相拆成「基线 + 一串 ALTER」，读的人要在脑子里回放才知道最终形态。判定：`git ls-files --error-unmatch <文件>` 有输出即已出门 |
| 2 | **每个迁移必须有能真回滚的 `down`** | `down` 是唯一的 Plan B。留空壳等于宣称"可回滚"但实际不能——这比明确标注"不可回滚"更危险，因为回滚时才发现 |
| 3 | **dirty 状态必须人工确认库内实际状态后才 `force`** | dirty 意味着某个迁移执行到一半失败，库内是未知状态。自动 force 会把未知状态钉成"已完成"，后续所有迁移都在错误基线上执行 |
| 4 | **种子数据不进迁移序列** | 迁移在所有环境执行。混进去意味着 prod 会被灌测试账号与测试文章 |
| 5 | **`webook_test` 不纳入本体系** | 集成测试库需要随时推平重建，`AutoMigrate` 的「无版本、可重复、从 struct 直接建」正是这里要的特性。纳管它只会让每次加字段都要多写一个迁移 |

---

## 2. 架构总览

### 2.1 整体架构

```
                          ┌──────────────────────────────────┐
   改表的人 ──────────────▶│  webook/mk/db.mk （唯一入口）      │
   CI ───────────────────▶│  FAMILY=shared|platform|tenant   │
   provisioning（阶段二）─▶│         |migrator                │
                          └───────────────┬──────────────────┘
                                          │ 解析 family → 实例集合
                    ┌─────────────────────┼─────────────────────┐
                    ▼                     ▼                     ▼
        ┌───────────────────┐  ┌───────────────────┐  ┌───────────────────┐
        │ 版本化迁移         │  │ 非版本化：种子      │  │ 非版本化：工具      │
        │ migrations/<fam>/ │  │ <svc>/scripts/    │  │ migrations/tools/ │
        │ NNNNNN_x.up.sql   │  │   seed.sql        │  │   views.sql       │
        │ NNNNNN_x.down.sql │  │ 按 SEED_ORDER 序   │  │ CREATE OR REPLACE │
        └─────────┬─────────┘  └─────────┬─────────┘  └─────────┬─────────┘
                  │ 全环境执行             │ 仅开发库              │ 可选、按需
                  ▼                       ▼                       ▼
   ┌──────────────────────────────────────────────────────────────────────┐
   │  MySQL 8                                                              │
   │  ┌────────────┐ ┌───────────────┐ ┌──────────────────┐ ┌───────────┐ │
   │  │ webook     │ │webook_platform│ │webook_tenant_<n> │ │ webook_   │ │
   │  │ (shared)   │ │  (platform)   │ │   (tenant × N)   │ │ migrator  │ │
   │  │ 1 实例      │ │   1 实例       │ │  N 实例、同序列重放│ │  1 实例   │ │
   │  └────────────┘ └───────────────┘ └──────────────────┘ └───────────┘ │
   │        每个库各有自己的 schema_migrations（版本互相独立）                │
   │                                                                       │
   │  ┌────────────┐  ← 刻意不纳管：AutoMigrate 从 struct 直接建，随时推平    │
   │  │ webook_test│                                                       │
   │  └────────────┘                                                       │
   └──────────────────────────────────────────────────────────────────────┘
                  ▲
                  │ 双轨并存期的分歧检测
        ┌─────────┴──────────┐
        │ make drift          │  活库 dump  vs  临时库跑全序列 → 逐列/索引/引擎比对
        └────────────────────┘
```

**读这张图的 4 个要点**

1. **`tenant` 族是唯一「1 序列 : N 实例」的族**，其余三族都是 1:1。这正是「库族」而不是「库名」作为一级概念的原因——`up FAMILY=tenant` 要遍历 N 个物理库并保证它们版本一致，`up FAMILY=shared` 只动一个库，两者行为本质不同。
2. **三类目录的执行语义完全不同**，图上用三条分支表达：版本化迁移**全环境执行且只执行一次**；种子**仅开发库、可重复执行**；工具**可选、幂等**。混淆任意两类都会出事故（种子进 prod / 视图占用版本号）。
3. **`webook_test` 在图上但在体系外**，这是刻意的（铁律 5）。画出来是为了让人知道它被考虑过并被排除，而不是遗漏。
4. **`drift` 是双轨并存期的必需品**，不是可选工具。`AutoMigrate` 仍在 7 个服务启动路径跑（§10 说明为何本轮不摘），只要它还在，活库 schema 就可能与迁移序列分歧，而这种分歧不会报错——只会在某天某个环境建出不一样的表。

### 2.2 关键架构决策

| 决策 | 取舍 |
|------|------|
| 版本化迁移，而非声明式 schema diff | 换来改表**意图**在文件里显式可读（加列 / 改类型 / 回填数据是三件事，diff 工具看不出来）；代价是加一列要手写 up + down 两段 SQL，无法从 Go struct 自动推导 |
| **库族（family）**作为一级概念，而非库名 | 换来「1 序列 : N 实例」可表达、`up` 目标不必按库名一个个加；代价是多引入一个术语，读者要先理解 family ≠ database |
| 视图移出版本序列，进 `tools/` | 换来「视图可选执行、prod 可以不建、随时改不占版本号」；代价是要多一个迁移把已建的视图从序列里退出（§6 任务 3），且视图从此没有版本历史 |
| 种子留在 `<svc>/scripts/seed.sql`，不收进 `migrations/` | 保持「每个服务自带自己的脚本」这一既有组织方式不动；代价是执行顺序无法从目录结构看出，只能靠 `SEED_ORDER` 声明 + §3.3 文字说明 |
| `AutoMigrate` 本轮不摘除 | 摘除要改 7 个服务的 `ioc/db.go`，且集成测试依赖它建表；代价是双轨并存，用 `drift` 目标兜住分歧检测 |
| `migrator` 族纳管，`test` 库不纳管 | 前者有 9 张真实控制表却无版本管理，是真空洞；后者需要"随时推平"的能力，纳管反而是负担 |
| 不做成服务、不做成运行时组件 | 改表常发生在服务起不来时；做成服务会形成循环依赖。代价是没有「改表审批流」这类需要服务端状态的能力 |

### 2.3 服务边界

本模块无服务。此处列**库族边界**——每个族由谁负责、动谁的表。

| 库族 | 物理库 | 实例数 | 谁的表 | 现状 | 本轮处置 |
|------|--------|--------|--------|------|---------|
| `shared` | `webook` | 1 | 现有 9 服务共用（user / article / comment / interaction / relation / tag / chat 会话消息 / 埋点 / 热榜） | 已纳管，v1（单一 baseline，17 表） | 目录 `content` → `shared`；视图移出序列进 `tools/` |
| `platform` | `webook_platform` | 1 | permission 独占（org / plan / 权限点树 / 两张跨库索引表 / 平台审计） | **目录尚不存在** | 随 permission 实现落地 |
| `tenant` | `webook_tenant_<n>` | N | permission 独占（成员 / 部门 / 角色 / 矩阵 / 邀请 / 组织审计） | **目录尚不存在** | 同上；序列在 N 个实例重放 |
| `migrator` | `webook_migrator` | 1 | migrator 服务独占（9 表：任务 / 检查点 / 校验日志 / 审计 / 死信 等） | **无 `schema_migrations`，全靠 AutoMigrate** | **本轮纳管**，补 baseline |
| （排除）`test` | `webook_test` | 1 | 集成测试 | 25 表，AutoMigrate | 刻意不纳管（铁律 5） |

> `migrator` 族补 baseline 时**以活库为准 dump**，不照抄 `migrator/scripts/migrator.sql`——该脚本声明 5 张表，活库实际 9 张，差异需在写 baseline 时逐张核对并记录。

### 2.4 核心链路

**链路 1 · `make -f mk/db.mk up`（全族升级）**

```
读 db.mk 变量 → 对每个 family 解析实例集合
  shared    → [webook]
  platform  → [webook_platform]
  migrator  → [webook_migrator]
  tenant    → SHOW DATABASES LIKE 'webook_tenant_%' → [tenant_2, tenant_3, ...]
对每个实例：migrate -path migrations/<family> -database <dsn> up
  ├─ 目录不存在或无 .sql        → 跳过并打印 skip（不算失败）
  ├─ 实例不存在（库未建）        → 报错退出（tenant 族除外：无实例时打印提示）
  ├─ 某实例 dirty               → 报错退出，提示先 status 再 force（铁律 3）
  ├─ 某实例失败                 → 立即退出，不继续后续实例（避免版本参差扩大）
  └─ 全部成功                   → 打印各实例最终版本
```

**链路 2 · `make -f mk/db.mk new-tenant TENANT=n`（开租户库）**

```
CREATE DATABASE IF NOT EXISTS webook_tenant_<n> （utf8mb4_0900_ai_ci）
  → migrate -path migrations/tenant -database <该库 dsn> up
  ├─ 建库失败（权限/连接）  → 退出，库未建，可重试
  ├─ 迁移中途失败           → 库存在但 dirty，需人工确认后 force（整段可重试）
  └─ 成功                   → 打印版本，提示该租户库已可用
```

> 这条链路在 permission 的开租户 provisioning 里被复用（阶段二改为程序内调用，见 §11.2）。整段幂等：建库 `IF NOT EXISTS`、迁移靠版本表。

**链路 3 · `make -f mk/db.mk drift FAMILY=shared`（漂移检测）**

```
活库 mysqldump --no-data              →  A
建临时库 <db>_drift_check
  → 跑 migrations/<family> 全序列      →  B
逐项比对 A 与 B（information_schema）：
  列（类型/可空/默认/EXTRA/注释）· 索引（名/序/列/唯一性/类型）· 引擎/排序规则/表注释
  ├─ 有差异 → 打印差异行，非零退出
  └─ 无差异 → 打印 OK
清理临时库（无论成败）
```

---

## 3. 数据

### 3.1 存储拓扑

四个库族，按**数据归谁**切，不按服务切：

```
webook              shared   —— 所有租户共享的主库（C 端公共池 + 用户账号），无 tenant_id
webook_platform     platform —— 平台库，超管的地盘
webook_tenant_<n>   tenant   —— 每租户一库，表内无 org_id
webook_migrator     migrator —— migrator 服务的控制库（任务 / 检查点 / 死信）
```

**收益**：改表只有一条路；每个库的版本可查、可回滚、可校验一致性；开租户是"重放一个已验证的序列"而不是"跑一遍 AutoMigrate 看运气"。

**代价**（四项，全部有对策）：

| 代价 | 对策 |
|------|------|
| 一次改表要在 N 个租户库执行 | `up FAMILY=tenant` 遍历；`check` 校验版本一致性 |
| 加一列要手写 up + down 两段 | 接受。这是「意图显式」的价格 |
| 与 `AutoMigrate` 双轨并存期可能分歧 | `drift` 目标固化比对流程；摘除 AutoMigrate 落 §11 阶段三 |
| `migrations/` 不在任何 go module 内，程序内跑迁移无路可走 | 归属决策见 §8，落地在 §11 阶段二 |

### 3.2 目录布局与命名规范

**目标布局**

```
webook/migrations/
├── README.md                  操作手册（命令速查，指回本文件）
├── shared/                    库族 → webook（1 实例）
│   └── 000001_baseline.up.sql / .down.sql
├── platform/                  库族 → webook_platform（1 实例）
├── tenant/                    库族 → webook_tenant_<n>（N 实例，同序列重放）
├── migrator/                  库族 → webook_migrator（1 实例）
└── tools/                     非版本化、可选执行、幂等（**按族拆文件**）
    ├── views_shared.sql      17 个 v_*，覆盖 webook 全部业务表
    └── views_migrator.sql     5 个 v_*，覆盖 webook_migrator 全部业务表
```

**每族当前只有一个 `000001_baseline`，这不是"还没开始写迁移"，是本阶段的正确状态**：在 `migrations/` 出门（提交入 git 或在第二个环境执行）之前，按铁律 1 的第一分支，改表就改 baseline 本身，不堆补丁迁移。出门之后每次改表才开始出现 `000002`、`000003`……

视图**按族拆文件**而非一个大文件：不同族的表集合完全不同，混在一个文件里会让「在 A 库执行时 B 库的表不存在」变成必然报错。文件名与族名对应，`views` 目标据此路由。

**命名重构对照**（左列是现状，重构后不再出现）

| 现在 | 改为 | 为什么 |
|------|------|--------|
| 目录 `migrations/content/` | `migrations/shared/` | 该库装着 `user` 账号、点击埋点、热榜计算结果——不只是内容。它的真实身份是「所有租户共享的主库」；叫 `content` 会让人以为用户表不在里面 |
| 变量 `SCOPE=` | `FAMILY=` | `scope` 在权限模块已被 `data_scope` 与权限树的 `scope` 参数占用，跨模块阅读必然混淆。`FAMILY` 直指「哪一族库」，且与「1 序列 : N 实例」的概念对应 |
| `DB_CONTENT` / `DB_PLATFORM` / `DB_TENANT_PREFIX` | `SHARED_DB` / `PLATFORM_DB` / `MIGRATOR_DB` / `TENANT_DB_FMT` | 前两个是完整库名、第三个是前缀，同族变量语义不同构；`_FMT` 明示它是格式串（`webook_tenant_%d`），`_DB` 明示是库名 |
| 迁移 `000002_dev_views` | **删除**，视图真相源转 `tools/views_<族>.sql` | 名字带 `dev` 却在所有环境执行，名字骗人；且视图是排查工具不是业务 schema，占着版本号会让「prod 不建视图」永远做不到。处置方式是**直接删除**而非"再加一个迁移把视图退出"——它尚未出门（铁律 1 第一分支），删掉即干净；加补丁迁移则会在版本历史里留下「建了又退」两条互相抵消的记录，后人读到时得先回放才知道最终没有视图 |
| 目标 `up-content` / `up-platform` / `up-tenant` | `up FAMILY=<族>` | 族名焊进目标名，加一族就要加一个目标；参数化后 `up`（全族）与 `up FAMILY=x`（单族）是同一个目标 |
| 变量 `SEED_SVCS` | `SEED_ORDER` | 这个变量的值是**执行顺序**（`internal` 必须最先），叫 `SVCS` 只表达了「有哪些」，把最要紧的「按什么序」丢了 |
| 迁移 `000001_baseline` | 名字保留，**文件头补来源声明** | `baseline` 没说它是「从活库 dump 的现状快照」。不写来源，后人看不出它为什么不能改、也不知道漂移时该跟谁比 |

**文件命名规范**

| 项 | 规范 |
|----|------|
| 迁移文件 | `NNNNNN_<动词>_<对象>.up.sql` + 同名 `.down.sql`，序号由 `create` 目标自动递增 |
| 动词用词 | `create` / `add` / `alter` / `drop` / `backfill` / `retire`；**禁止** `update` / `fix` / `tmp`（看不出改了什么） |
| 禁止在文件名出现 | 环境名（`dev` / `prod`）——迁移在所有环境执行；日期（序号已表达顺序） |
| 种子文件 | `<svc>/scripts/seed.sql`（每服务一份，文件名固定） |
| 工具脚本 | `migrations/tools/<用途>.sql`，必须幂等（`CREATE OR REPLACE` / `IF NOT EXISTS`） |

### 3.3 语义要点

- **版本号的作用域是「实例」，不是「族」**：`webook_tenant_2` 与 `webook_tenant_3` 各有自己的 `schema_migrations`，可能一个 v5 一个 v3。族只保证它们**应该**一致，`check` 目标负责发现不一致。这是分库的固有性质，不是缺陷——但必须有检测手段，否则某个租户会长期跑在旧 schema 上。
- **`down` 的破坏性随版本递减**：退最后一个迁移通常只丢一列；退到 `000001_baseline` 那一步会 DROP 全部业务表连数据。所以 `down-one` 只退一步且必须打印目标库名；裸 `migrate down`（不带步数）会交互确认，非终端下静默不执行还退 0——要全退必须显式 `down -all`。
- **种子的执行顺序是架构信息**：`internal` 必须最先（它建 `user` / `article`，其余服务的 `uid` / `biz_id` 全指向它）。顺序声明在 `SEED_ORDER`，语义在这里：

  **种子落点跟依赖走，不跟表属主走** —— 一张表该由哪个服务的 `seed.sql` 灌，取决于「它的依赖最晚被谁满足」，而不是「这张表归谁」。例：`ai_click_events` 属 core，但它同时依赖 `article`（internal）与 `conversation`（chat），而 chat 排在最后，所以种子放 `chat/scripts/seed.sql`。放 internal 会让 `make seed SVC=internal` 单跑时产生指向不存在会话的悬空行，也让下表「internal 无依赖」这条不变量失效。

  | 序 | 服务 | 依赖谁 |
  |----|------|--------|
  | 1 | `internal` | 无（建 user / article / published_article / published_article_v1 / article_ranking） |
  | 2 | `comment` | internal 的 user + published_article |
  | 3 | `interaction` | 同上 |
  | 4 | `relation` | internal 的 user |
  | 5 | `tag` | internal 的 user + article |
  | 6 | `chat` | internal 的 user |

- **种子只占 id 1~99**（例外：`user` 还占 101/102，是历史数据沿用的 id）。**DELETE 的 id 段必须覆盖历史上用过的段**——只删当前在用的 id 会把旧版种子的行留成幽灵数据（本项目真实踩过：`user` 的 DELETE 从 `BETWEEN 1 AND 99` 改成 `IN (1,101,102)` 后，旧版 uid 2/3 残留成了没有任何文章的幽灵用户）。
- **禁用 `REPLACE INTO` 写种子**：`comment.pid` 有自关联 `ON DELETE CASCADE` 外键，REPLACE 的隐式 DELETE 会级联删掉子评论。用「按 id 段 DELETE + INSERT」。
- **种子的计数列必须与明细自洽**：`interaction.like_count` = `user_interaction` 中 `liked=1` 的行数；`relation_stats` 对齐 `status=1` 的边；`tag.ref_count` / `follow_count` 对齐 tagging / tag_follow。不自洽会让「已点赞但计数 0」这类 bug 分不清是种子问题还是代码问题。
- **迁移 / 视图 / 种子三者必须完整对齐**（`shared` 族已达成：17 张业务表 × 17 视图 × 17 张表的种子，分布在 6 份 `seed.sql`）：

  | 每张业务表都要有 | 落点 |
  |----------------|------|
  | 迁移 | `migrations/<族>/`（建表） |
  | 视图 | `migrations/tools/views_<族>.sql` 的 `v_<表名>`，**门禁 `make views-check`** |
  | 种子 | `<svc>/scripts/seed.sql`（仅 `shared` 族需要——其余族的表是运行时数据，灌种子没有意义） |

  **对齐范围是所有纳管库族，不只 `shared`**：`migrator` 族的 5 张表同样要有视图（现已补齐）。视图覆盖有门禁 `views-check`，种子与迁移的对齐靠 review。

  加表时三处都要补。缺视图 → 排查时那张表只能看毫秒数字；缺种子 → 联调时那条链路是空的，测不出来。覆盖有门禁：`make -f mk/db.mk views-check`（缺口即非 0 退出）。

  **两类刻意的"非常规"种子**要写明来由，否则后人会以为是错的：
  - `published_article_v1` 用 `INSERT ... SELECT` 从 `published_article` 复制——它是双写演练的 NEW 侧，语义就是"与线上库一致"，手抄必然漂移。
  - `article_ranking` 的排序完全按 `interaction.like_count` 降序生成。它正常由热榜任务算出，种子只是一份自洽快照供页面联调；**热榜任务真跑一轮会覆盖它，这是预期行为**。
  - `relation_block` 只放 `101 → 102` 一条边：拉黑会让**拉黑方自己**的关注流静默过滤对方内容，而 uid 1 是关注流的主验证路径（应恰好 9 篇）。让 1 去拉黑谁会让那条断言少几篇、且原因不在关注表里，极难排查。

### 3.4 缓存

**本期不涉及**：迁移是一次性写操作，一个版本只执行一次，没有重复读放大，加缓存只增加"缓存里的版本与库里不一致"这一类新故障面。

**什么时候会涉及**：租户库数量到三位数时，`up FAMILY=tenant` 每次都要 `SHOW DATABASES LIKE` 再逐库连接查版本，遍历本身变慢。届时可在平台库维护一张「租户库版本登记表」作为查询侧投影（写路径仍以各库 `schema_migrations` 为准，登记表只做加速与巡检）。落在 §11.2 阶段四。

### 3.5 配置形状

`webook/mk/db.mk` 顶部变量（全部可用 env 覆盖）：

```make
DB_HOST ?= 127.0.0.1
DB_PORT ?= 3306
DB_USER ?= root
DB_PASS ?= 13520

SHARED_DB     ?= webook
PLATFORM_DB   ?= webook_platform
MIGRATOR_DB   ?= webook_migrator
TENANT_DB_FMT ?= webook_tenant_%d

FAMILIES   ?= shared platform migrator tenant
SEED_ORDER ?= internal comment interaction relation tag chat
```

DSN 形状（URL 形式，golang-migrate 要求）：

```
mysql://<user>:<pass>@tcp(<host>:<port>)/<db>?multiStatements=true
```

| 约束 | 说明 |
|------|------|
| `multiStatements=true` **必加** | 一个迁移文件内多条语句（baseline 有 17 个 CREATE TABLE），缺它报 `Error 1064` |
| 密码含 `@ : / ? # &` | DSN 是 URL 形式，必须先 URL 编码再传 |
| 默认值对齐 `<svc>/config/local.yaml` | 本机开箱可用；其它环境用 env 覆盖，不改文件 |

**演进接缝**：`TENANT_DB_FMT` 是格式串，只能表达「同一实例内按序号命名」。租户库跨 MySQL 实例时要换成「族 → 实例集合」的规则表（`shard_range → dsn_fmt`），改动收在 db.mk 的解析函数与 Go 侧 Resolver 内部，迁移文件与表结构不动。落在 §11.2 阶段四。

---

## 4. 接口

本模块无 PRD，对外契约就是 make 目标，**本节即唯一真相源**。

### 4.1 内部契约

**本期不涉及**：因为现在 0 个 Go caller，唯一入口是 make——按「没有 ≥2 个 caller 就不抽接口」的原则，不预先造 API。

**什么时候会涉及**：permission 做自助创建组织时，provisioning 必须在程序内给新建的租户库跑迁移（不能 shell out 到 make），落在 §11.2 阶段二。届时的形状：

```go
package migrations

import "embed"

//go:embed shared/*.sql platform/*.sql tenant/*.sql migrator/*.sql
var FS embed.FS

// UpTenant 对指定租户库重放 tenant 族全序列，幂等。
func UpTenant(dsn string) error
```

前置条件是 Go 包归属决策（§8）——`migrations/` 目前不在任何 module 内。落在 §11.2 阶段二。

### 4.2 对外契约（make 目标）

在 `webook/` 下执行：`make -f mk/db.mk <目标>`

| 目标 | 参数 | 作用 | 退出码 |
|------|------|------|--------|
| `help` | — | 目标速查 | 0 |
| `install` | — | 安装 / 更新 migrate CLI（带 mysql build tag） | 非 0 = 安装失败 |
| `up` | `[FAMILY=x]` | 升到最新。不带 FAMILY 时按 `FAMILIES` 顺序全升 | 非 0 = 任一实例失败 |
| `status` | — | 打印各族各实例当前版本与 dirty 标记 | 0（查询类恒 0） |
| `check` | — | **校验**：无 dirty + 各实例版本 = 该族目录最大版本 + 同族多实例版本一致 | **非 0 = 校验不通过**（CI 用） |
| `drift` | `FAMILY=x` | 活库 vs 迁移重建的临时库逐列 / 索引 / 引擎比对 | **非 0 = 存在漂移** |
| `create` | `FAMILY=x NAME=y` | 生成 `NNNNNN_y.up.sql` + `.down.sql` 空壳 | 非 0 = 参数缺失 |
| `down-one` | `FAMILY=x [TENANT=n]` | **回滚一步**，先打印目标库名 | 非 0 = 失败 |
| `force` | `FAMILY=x VERSION=n [TENANT=n]` | 清 dirty、把版本钉到 n（**人工确认库内状态后才用**） | 非 0 = 失败 |
| `new-tenant` | `TENANT=n` | 建租户库 + 重放 tenant 族 | 非 0 = 失败（可重试） |
| `list-tenants` | — | 列出已存在的租户库 | 0 |
| `seed` | `[SVC=x]` | 灌开发种子，按 `SEED_ORDER` 序；库名含 `prod` 直接拒绝 | 非 0 = 任一服务失败 |
| `views` | `[FAMILY=x]` | 执行 `tools/views_<族>.sql`（幂等）。不带 FAMILY 时把有 views 文件的族全跑 | 非 0 = 失败 |
| `views-check` | — | **校验**：每张业务表都有 `v_<表名>`（所有纳管库族） | **非 0 = 覆盖有缺口**（CI 用） |
| `comments-check` | — | **校验**：每张表 + 每一列都有 COMMENT（数据表规范要求） | **非 0 = 有表或列缺注释**（CI 用） |

**退出码约定**：查询类（`status` / `list-tenants` / `help`）恒 0；**校验类（`check` / `drift`）失败必须非 0**——它们是给 CI 用的门禁，返 0 就失去意义。

**覆盖率门禁不许为空库背书**：`views-check` 与 `comments-check` 的工作方式都是「遍历库里现有的表，找出缺视图 / 缺注释的」。库里 0 张业务表时它们查不到任何违规，于是双双打印 ok——本项目真实踩过：`shared` 族被 `down` 到只剩 `schema_migrations` 后，这两道门禁仍报 PASS，只有 `check`（读版本表）与 `drift`（比对结构）抓到了。所以两者现在**先断言业务表数非 0**，空库直接 FAIL：一道门禁不能为空库背书，否则「全绿」只证明了没东西可查。

### 4.3 调用方消费

| 调用方 | 怎么用 | 注意 |
|--------|--------|------|
| 改表的人 | `create` 写两段 SQL → `up FAMILY=x` → `drift FAMILY=x` 确认无漂移 | 不改已提交的迁移（铁律 1） |
| 开租户的人 | `new-tenant TENANT=n` | 失败后整段可重试 |
| CI | `check` + `drift`（只读，不执行 `up`） | 落在 §11.2 阶段三；本轮 CI 不接（§10） |
| provisioning 程序 | 阶段二起改为 Go API（§4.1） | 现在只能靠人工 `new-tenant` |
| 集成测试 | **不用本体系**，走 `AutoMigrate`（铁律 5） | — |

---

## 5. 风险

| 维度 | 风险 | 应对 |
|------|------|------|
| 安全 | DSN 含明文密码，出现在 make 命令行与进程列表 | 默认值只对齐 local；非 local 用 env 传；`seed` 目标硬拒库名含 `prod`；不把密码写进任何提交文件 |
| 并发 | 两人同时对同一库 `up`，或 CI 与人工并发 | golang-migrate 靠版本表行锁串行化，第二个会失败退出而非交错执行；`check` 能发现残留 dirty |
| 性能 | `up FAMILY=tenant` 随租户数线性变慢；大表 `ALTER` 锁表 | 前者到三位数时引入版本登记表（§3.4）；后者要求大表变更单独一个迁移、并在文件头注明预估耗时与是否需要停机窗口 |
| 一致性 | 同族多实例版本参差；活库与迁移序列漂移 | `check`（版本一致性）+ `drift`（结构一致性）双目标；`up` 遇任一实例失败立即停止，不让参差扩大 |
| 回归 | 改名 `content` → `shared` 是否影响已记录的版本 | **不影响**：版本表只存版本号不存路径。但 `mk/db.mk` 与 `README.md` 里的路径引用必须同批改完，漏一处就是目标跑不起来 |

---

## 6. 任务拆分

**本期怎么写完**（与 §11 维度不同）。粒度 2–5min，每项可独立验证。

| # | 任务 | 依赖 | 验收 |
|---|------|------|------|
| 1 | `migrations/content/` → `migrations/shared/`（git mv 两对文件） | 无 | `ls migrations/shared` 见 4 个文件；`webook` 库版本仍为 2 |
| 2 | `000001_baseline.up.sql` 文件头补来源声明（从活库 dump、不可修改、漂移时跟谁比） | 1 | 头部注释含来源与铁律 1 指引 |
| 3 | 删除 `shared/000002_dev_views`（视图退出序列）——**未出门，按铁律 1 直接删原文件，不另开补丁迁移** | 1 | `migrations/shared/` 只剩 `000001_baseline`；推平重建后 `webook` 到 v1 且库内无视图 |
| 4 | 视图搬 `migrations/tools/views_<族>.sql`（`CREATE OR REPLACE`；shared 17 个 + migrator 5 个） | 3 | `views` 后 22 个视图齐；重复执行无报错 |
| 5 | `migrations/migrator/000001_baseline`：活库 dump 转幂等；活库 9 张里 4 张是改表名遗留的孤儿，**逐张核对后 DROP，baseline 只声明在用的 5 张** | 无 | 临时库跑完与活库表 / 列 / 索引 / 引擎零差异 |
| 6 | `mk/db.mk` 变量重命名（`SHARED_DB` / `PLATFORM_DB` / `MIGRATOR_DB` / `TENANT_DB_FMT` / `FAMILIES` / `SEED_ORDER`） | 无 | `help` 正常；`status` 四族齐 |
| 7 | `mk/db.mk` 目标参数化：`up [FAMILY=x]` 取代 `up-content` / `up-platform` / `up-tenant`；`down-one` / `force` / `create` 改收 `FAMILY` | 6 | `up` 全族、`up FAMILY=shared` 单族均通 |
| 8 | 新增 `check` 目标（无 dirty + 版本 = 目录最大版本 + 同族实例一致） | 7 | 人为 force 出一个错位版本 → `check` 非 0 退出 |
| 9 | 新增 `drift` 目标（dump vs 临时库重建，三层比对，清理临时库） | 7 | 当前四族全绿；人为改一列类型 → 报出该列 |
| 10 | 新增 `views` 目标（按族执行 `tools/views_<族>.sql`）+ `views-check` / `comments-check` 两道覆盖率门禁，含**空库必 FAIL** 的反空转断言 | 4 | 视图重建成功；对一个空库跑两道门禁均非 0 退出 |
| 11 | 清理 `<svc>/scripts/` 的停用归档（`comment.sql` / `interaction.sql` / `relation.sql` / `tag.sql` / `migrator.sql` / `webook/scripts/webook.sql`）——**已确认删除**；删前必须先把其中的列注释回收进 baseline（见任务 14） | 5 | 该目录下只剩 `seed.sql` |
| 12 | 重写 `migrations/README.md`：只留命令速查 + 指回本文件；补 dirty 恢复固定步骤 | 7-10 | 无与本文件重复的设计论述 |
| 13 | 同步 `webook/CLAUDE.md` 与 `.claude/rules/coding-rules.md` 的命名（`SCOPE` → `FAMILY`、`content` → `shared`） | 7 | `grep -rn "SCOPE=" ` 与 `grep -rn "migrations/content"` 全仓归零 |
| 14 | 列注释回收：从 git commit `942802e` 取回被删归档里的列注释，**并入两族 baseline**，归档未覆盖的表（如 chat 的 `conversation` / `message`，从来没有归档）逐条补写 | 11 | `comments-check` 缺注释列 0；覆盖 `webook` 140 列 + `webook_migrator` 56 列 |
| 15 | 新增 `comments-check` 门禁；并给它与 `views-check` 加空库断言（0 业务表 → FAIL） | 14 | 真库两道全绿；对空库两道均非 0 退出 |

---

## 7. 前瞻性设计

| 维度 | 问题 | 方案 |
|------|------|------|
| 扩展性 | 加第五个库族要改多少？ | **单实例族两处**：`db.mk` 的 `FAMILY_DB_MAP` 加一项（族名:库名）+ 建 `migrations/<族>/` 目录。`guard-family` 白名单、`DB_OF`、`status`/`check`/`views-check` 的遍历全部从该映射派生，无需逐处加分支；目标已参数化，也不必新增目标。多实例族（像 `tenant` 那样 1 序列 : N 实例）另需加进 `FAMILY_MULTI` 并给出实例解析方式 |
| 可用性 | 迁移工具挂了业务能跑吗？ | 能。迁移不在运行时路径，CLI 缺失只影响改表；`install` 目标可随时重装。反向也成立：库连不上时迁移失败但不影响已在跑的服务 |
| 容错性 | 重复执行 / 中途失败 / 极端输入安全吗？ | `up` 靠版本表天然幂等；`new-tenant` 建库 `IF NOT EXISTS` + 迁移幂等，整段可重试；中途失败留 dirty 阻塞后续（不自动恢复，铁律 3）；`seed` 按 id 段 DELETE + INSERT 可重复执行；`drift` 无论成败都清理临时库 |
| 可观测性 | 出问题 5 分钟能定位吗？ | `status` 一屏看全部族与实例的版本 + dirty；`check` 直接指出哪个实例版本错位；`drift` 打印具体差异的列名与索引名；失败时 migrate 原始错误全文透出（不吞） |

**为什么不引声明式 schema 管理工具**

声明式工具（写目标 schema、工具自动 diff 出变更）能省掉手写两段 SQL。不引的理由：

1. **意图丢失**。「把 `status` 从 tinyint 改成 varchar 并按映射表回填」在声明式里只体现为列类型变了，回填逻辑无处安放；而这类改表恰恰是最需要评审的。
2. **双真相源**。声明式的真相源是 schema 文件，但本仓已经有 GORM struct 这一份"事实上的 schema 声明"。再引一份 HCL/SQL schema，就有三份可能互相不一致的描述。
3. **本仓的实际改表频率不高**，省下的手写成本抵不上新增一层工具链的学习与调试成本。

**为什么不用 GORM `AutoMigrate` 作为唯一手段**（它已存在，是最省力的选项）

不能改列类型、不能删列、不能表达回填、无执行顺序、无回滚、无版本记录。分库后更致命：N 个租户库各自 AutoMigrate，没有任何机制能回答「它们 schema 一致吗」。所以它退为**集成测试与空库快速起步**专用（铁律 5 允许的唯一用途）。

---

## 8. 分层与依赖注入

**本期不涉及运行时分层**：本模块是 SQL 文件 + make 目标，没有 Go 代码、没有可注入的 Provider。

**但有一个必须先定的归属决策**（否则阶段二会临时拍脑袋）：

`webook/migrations/` **不在任何 go module 覆盖内**——`go.work` 的 `use` 列出 `api / chat / comment / feed / interaction / internal / migrator / pkg / relation / search / shared / tag / worker`，没有 `./migrations`。阶段二要 `go:embed` 迁移文件时，三个选项：

| 选项 | 判断 |
|------|------|
| (a) 新建 `webook/migrations` 独立 module，加进 `go.work` 的 `use` | **选它**。SQL 文件与 embed 声明同目录，真相源唯一；新增一个 module 的成本是一个 `go.mod` |
| (b) 把 SQL 复制进 permission 模块 | 否决。两份真相源，改一处漏一处 |
| (c) permission 用 `go:embed` 指相对路径向上引用 | 不可行。`go:embed` 不能跨 module 边界、不能用 `..` 向上 |

阶段二落地时按 (a) 执行，`migrations` module 只依赖标准库 + golang-migrate，不反向依赖任何业务模块。

---

## 9. 服务 / 模块拆分检查表

**不涉及部署形态变更**：本模块不产出镜像、不占端口、不进 compose、无监控指标——它是构建期工具。因此拆分检查表的多数维度为空。

仍有落点的两项：

| 维度 | 落点 |
|------|------|
| 配置 | `webook/mk/db.mk` 顶部变量（§3.5）；无 yaml、不进各服务 config |
| CI | **本轮不接**，落 §11.2 阶段三：PR 触发 `check` + `drift FAMILY=shared`（只读，不执行 `up`）。现在不接的原因是 `AutoMigrate` 未摘除，drift 可能因启动时自动建表而误报 |
| 监控 / 部署 / 端口 | 不涉及。迁移不在运行时，没有可采集的指标；执行是人工或 CI 触发的一次性动作 |
| 文档 | 本文件（设计） + `webook/migrations/README.md`（操作） + `webook/CLAUDE.md` 数据库与迁移节（规则指引） |

---

## 10. 本轮不做

| 不做的事 | 为什么本轮不做 | 落在阶段 |
|---------|--------------|---------|
| 摘除 7 个服务启动路径的 `AutoMigrate` | 要改 7 个 `ioc/db.go`，且集成测试依赖它建表；先用 `drift` 兜住分歧，等 CI 门禁就位再摘 | 阶段三 |
| Go 侧迁移 API（embed.FS + 独立 module） | 现在 0 个 caller。permission 的自助开通组织尚未实现 | 阶段二 |
| CI 接 `check` / `drift` 门禁 | AutoMigrate 未摘除时 drift 可能误报（服务启动会自动建表） | 阶段三 |
| `platform` / `tenant` 两族的实际迁移文件 | 表结构随 permission 实现落地，现在写会与后续 model 漂移 | 阶段二 |
| 租户库跨 MySQL 实例的分片解析 | 当前单实例多库，`TENANT_DB_FMT` 够用 | 阶段四 |
| 租户库版本登记表（查询侧投影） | 租户数个位数，`SHOW DATABASES` + 逐库查够快 | 阶段四 |
| 大表在线变更（`pt-osc` / `gh-ost`） | 现有表最大 422 行，`ALTER` 瞬间完成 | 阶段四 |
| 按租户备份 / 导出 | 运维话题，与迁移体系正交 | 不在本模块生命周期内——归运维专项 |

---

## 11. 渐进式演进路线

§6 答「本期怎么写完」，本节答「随规模怎么长」。四条强制语义贯穿全程：**能力不新增只加深**（四库族在阶段一全部纳管，后续是加深而非追加）· **契约与存储全程一致**（迁移文件格式、版本表、目录布局在阶段一定型，后续升级不迁移数据不改契约）· **每阶段可独立停留** · **按风险而非收益排序**。

### 11.1 阶段选型速查

| 阶段 | 什么时候进 | 能力深度 | 新增依赖 |
|------|-----------|---------|---------|
| **一 · 纳管与自检** | 现在（双轨并存、`migrator` 族无版本） | 四库族全部纳管；命名重构完成；`check` + `drift` 可用；种子顺序显式 | 无（golang-migrate CLI 已在） |
| **二 · 程序可调用** | permission 要做自助创建组织（运行时建租户库） | `migrations` 成为独立 module + `embed.FS` + `UpTenant` Go API；`platform` / `tenant` 两族迁移文件落地 | 无（新增 module，不新增第三方依赖） |
| **三 · 门禁与单轨** | 多人开始改表，或发生过一次 drift 事故 | CI 接 `check` + `drift` 门禁；摘除 7 个服务的 `AutoMigrate`，迁移成为唯一建表手段 | 无 |
| **四 · 规模化** | 租户库到三位数，或需跨 MySQL 实例，或出现需在线变更的大表 | 族 → 实例的规则表取代格式串；租户库版本登记表；大表在线变更工具 | 多 MySQL 实例 · 在线 DDL 工具 |

> **阶段三排在阶段四之前是按风险排序**：双轨并存是"正在流血的伤口"——AutoMigrate 与迁移随时可能让某个环境建出不一样的表，且不报错。而规模化是"将来会疼"。两者若同时具备触发条件，先做三。

### 11.2 各阶段内容与局限

**阶段一 · 纳管与自检**（= 本期，§6 的 15 项任务即此阶段）

目标：四个库族都有版本、命名无歧义、分歧可检测。

- 命名重构：`content` → `shared`、`SCOPE` → `FAMILY`、变量同构化、`SEED_SVCS` → `SEED_ORDER`
- `migrator` 族纳管（补 baseline，以活库为准）
- 视图移出版本序列进 `tools/`
- 新增 `check`（版本一致性）+ `drift`（结构一致性）+ `views` 三个目标
- 目标参数化：`up [FAMILY=x]` 取代三个 `up-*`
- 清理 `<svc>/scripts/` 的停用归档，并把其中的列注释（222 列）回收并入两族 baseline
- 新增 `comments-check` 门禁（每张表 + 每列必须有 COMMENT）；`views-check` / `comments-check` 加空库反空转断言

**局限**（明说，避免误判为完成态）：
- `AutoMigrate` 仍在 7 个服务启动路径跑，双轨并存——`drift` 只能**发现**分歧，不能阻止它产生
- `platform` / `tenant` 两族只有空目录，`up` 会跳过
- 程序内无法跑迁移，开租户只能人工 `new-tenant`
- CI 无门禁，改表漏跑 `check` 不会被拦住

**阶段二 · 程序可调用**

目标：provisioning 能在程序内给新建租户库跑迁移。

- `migrations` 成为独立 go module（§8 决策 (a)），加进 `go.work`
- `embed.FS` + `UpTenant(dsn) error`，供 permission 的开租户状态机调用
- `platform` / `tenant` 两族迁移文件随 permission 实现落地（含 4 个系统角色种子）

**局限**：CI 仍无门禁；AutoMigrate 仍在。

**阶段三 · 门禁与单轨**

目标：迁移成为唯一建表手段，且漏跑会被拦住。

- CI：PR 触发 `check` + `drift FAMILY=shared`（只读）
- 摘除 7 个服务 `ioc/db.go` 的 `dao.InitTable`；集成测试改为显式调用（测试库仍走 AutoMigrate，铁律 5 不变）
- 摘除后 `drift` 不再误报，可对全部四族开门禁

**局限**：单实例假设仍在；大表变更仍会锁表。

**阶段四 · 规模化**

目标：撑住租户数与表体量的增长。

- 族 → 实例解析从 `TENANT_DB_FMT` 格式串换成规则表（`shard_range → dsn_fmt`），改动收在解析层，迁移文件与表结构不动
- 租户库版本登记表（平台库内），作为查询侧投影加速遍历与巡检
- 大表在线变更接入（迁移文件头声明预估耗时与是否需停机窗口）

**局限**：本阶段是可选的——租户数停在两位数就不必进。

### 11.3 关键改进优先级与落点

| 改进项 | 优先级 | 落在阶段 |
|--------|--------|---------|
| `migrator` 族纳管 | 高（当前"唯一真相源"是假命题） | 一 |
| `drift` 检测 | 高（双轨并存无检测手段） | 一 |
| 命名重构 | 高（`SCOPE` 跨模块撞词、`content` 名不副实） | 一 |
| 清理停用归档 | 中（同目录同后缀，误执行风险） | 一 |
| Go API + 独立 module | 中→高（阶段二的硬前置） | 二 |
| CI 门禁 | 高（但受 AutoMigrate 阻塞） | 三 |
| 摘除 AutoMigrate | 高（风险最大的一项） | 三 |
| 族 → 实例规则表 | 规模驱动 | 四 |
| 版本登记表 | 规模驱动 | 四 |
| 大表在线变更 | 表体量驱动 | 四 |

### 11.4 阶段间关系

```
一 纳管与自检（四族全纳管 · 命名重构 · check + drift）
  │ permission 要自助开通组织 → 必须能在程序内跑迁移
二 程序可调用（独立 module + embed.FS + UpTenant · platform/tenant 族落地）
  │ 多人开始改表，或发生过一次 drift 事故 → 必须拦住漏跑与双轨
三 门禁与单轨（CI 接 check + drift · 摘除 AutoMigrate）   ← 风险优先，先于阶段四
  │ 租户库到三位数 / 跨实例 / 出现大表
四 规模化（族→实例规则表 · 版本登记表 · 在线 DDL）        ← 可选，停在二或三很常见
```

### 11.5 核心原则

- **改表只有一条路**。任何绕过 `migrations/` 的建表方式都是缺陷，`AutoMigrate` 的存续是过渡态而非并行方案（阶段三终结）。
- **迁移文件一经提交即不可变**。所有"修正"都是新增一个迁移（铁律 1）。
- **能发现比能自动修更重要**。`check` 与 `drift` 只报告不修复；dirty 只阻塞不恢复——自动修复会把未知状态变成看起来正常的错误状态。
- **契约与目录布局全程一致**。文件命名、版本表、族 → 实例的分层在阶段一定型；阶段四的分片是解析规则变更，不是数据迁移。
- **可停在任意阶段**。阶段一完成后体系已自洽可用，二/三/四各由明确的外部触发条件驱动，不为"架构完整"提前做。
