# 数据库迁移 — 操作手册

> 本文件只讲**怎么用**。设计、命名规范、铁律、演进路线见 `prd/migrations/ARCHITECTURE.md`。
> 全部命令在 `webook/` 下执行：`make -f mk/db.mk <目标>`（`help` 看速查）。

## 库族（FAMILY）

一套版本化迁移序列 + 它适用的物理库集合。`tenant` 是唯一「1 序列 : N 实例」的族。

| FAMILY | 物理库 | 实例数 | 装什么 |
|--------|--------|--------|--------|
| `shared` | `webook` | 1 | 所有租户共享的主库：user / article / comment / interaction / relation / tag / chat 会话消息 / 埋点 / 热榜 |
| `platform` | `webook_platform` | 1 | 平台库（permission）：org / plan / 权限点树 / 跨租户索引表 / 平台审计 |
| `tenant` | `webook_tenant_<n>` | N | 租户私有库：成员 / 部门 / 角色 / 矩阵 / 邀请 / 组织审计。**表内无 `org_id`** |
| `migrator` | `webook_migrator` | 1 | migrator 服务控制库：task / checkpoint / validate_log / audit_log / dead_letter |

`webook_test`（集成测试库）**不在本体系内**——它需要随时推平重建，走 GORM `AutoMigrate`。

## 目录

```
webook/migrations/
├── shared/     版本化迁移 → webook
├── platform/   版本化迁移 → webook_platform     （随 permission 实现落地）
├── tenant/     版本化迁移 → webook_tenant_<n>   （随 permission 实现落地）
├── migrator/   版本化迁移 → webook_migrator
└── tools/      非版本化、可选执行、幂等（按族拆文件）
    ├── views_shared.sql     17 个 v_*，覆盖 webook 全部业务表
    └── views_migrator.sql    5 个 v_*，覆盖 webook_migrator 全部业务表
```

**每张业务表都必须有 `v_<表名>`**，对所有纳管库族成立。`make -f mk/db.mk views-check` 是这条的门禁（缺口即非 0 退出）。

种子数据**不在这里**，按服务放 `<svc>/scripts/seed.sql`，走 `make -f mk/db.mk seed`。

## 日常命令

```bash
cd webook

make -f mk/db.mk up                       # 全族升到最新
make -f mk/db.mk up FAMILY=shared         # 单族
make -f mk/db.mk status                   # 各族各实例版本 + dirty
make -f mk/db.mk check                    # 校验：无 dirty + 到 head + 同族一致（CI 门禁）
make -f mk/db.mk drift FAMILY=shared      # 活库 vs 迁移重建 四层比对
make -f mk/db.mk seed                     # 灌开发种子
make -f mk/db.mk views                    # 建排查用视图（幂等）
```

## 改表

```bash
make -f mk/db.mk create FAMILY=shared NAME=add_article_space_id
# 编辑生成的 .up.sql 与 .down.sql —— 两个都要写，down 必须能真回滚
make -f mk/db.mk up FAMILY=shared
make -f mk/db.mk drift FAMILY=shared      # 确认活库与序列一致
```

**迁移文件能不能直接改，取决于它有没有「出门」**——出门 = 提交入 git，或在第二个环境执行过。

- **未出门** → **直接改原文件**，改完推平重建验证：丢库 → `up` → `seed` → `views` → 跑全部门禁。**不要另开补丁迁移**：那样 schema 的真相被拆成「基线 + 一串 ALTER」，读的人得在脑子里回放才知道最终长什么样。
- **已出门** → **禁止修改**，一律 `create` 新迁移。版本表只记版本号、不记内容哈希：改了内容，已执行过的环境不会重跑、未执行的环境跑新内容，同一版本号在不同环境对应不同 schema 且无从发现。
- 判定一句话：`git ls-files --error-unmatch <迁移文件>` 有输出（已跟踪）→ 走第二条。

DDL 本身受 `webook/CLAUDE.md`「数据表规范」10 条约束（单数表名 / 每列 COMMENT / bigint 毫秒 / utf8mb4_0900_ai_ci / 索引带表前缀）。

## 开租户

```bash
make -f mk/db.mk new-tenant TENANT=2      # CREATE DATABASE + 重放 tenant 族
make -f mk/db.mk list-tenants
```

整条幂等（建库 `IF NOT EXISTS` + 迁移靠版本表），失败可直接重跑。

## 连接参数

默认对齐 `<svc>/config/local.yaml`（`root@127.0.0.1:3306`）。其它环境用 env 覆盖，不改文件：

```bash
make -f mk/db.mk up DB_HOST=1.2.3.4 DB_PORT=3306 DB_USER=xx DB_PASS='yy'
```

DSN 是 URL 形式，**密码含 `@ : / ? # &` 必须先 URL 编码再传**。

## 排障

### dirty 状态阻塞 up

迁移执行到一半失败会留 dirty 标记。**不要盲目 force**——按顺序做：

```bash
# 1. 看清是哪个实例、卡在哪个版本
make -f mk/db.mk status

# 2. 人工确认库内实际状态：那个版本的 up.sql 里的语句，哪些已生效？
#    （看表 / 列 / 索引是否已存在）

# 3. 按实际状态钉正版本
#    该版本的语句全都生效了 → 钉到该版本
#    一条都没生效         → 钉到上一个版本
#    部分生效             → 先手工补齐或回退剩余语句，使库达到某个干净版本，再钉
make -f mk/db.mk force FAMILY=shared VERSION=<确认后的版本>

# 4. 复核
make -f mk/db.mk check
```

### drift 报出差异

说明活库与迁移序列不一致。常见来源是 GORM `AutoMigrate`——它仍在各服务启动路径跑（为什么还没摘见 `prd/migrations/ARCHITECTURE.md` §10）。处置：

- 差异是**该有的变更但没写迁移** → 补一个迁移把它固化
- 差异是**不该有的**（如改表名留下的孤儿表） → 写一个迁移删掉它，`down` 要能重建

### 回滚

```bash
make -f mk/db.mk down-one FAMILY=shared   # 只退一步，会先打印目标库名
```

**`down` 的破坏性随版本递减**：退最后一个迁移通常只丢一列；退到 `000001_baseline` 那一步会 DROP 全部业务表连数据。执行前先 `status` 看清当前版本、想清下一步 down 掉的是哪个迁移。

裸 `migrate down`（不带步数）要交互确认，非终端下会静默不执行还退 0——要全退必须显式 `down -all`。

## 与 GORM AutoMigrate 的关系

`AutoMigrate`（各服务 `ioc/db.go` 的 `dao.InitTable`）目前**仍在启动路径跑**，与迁移双轨并存。它不能改列类型、不能删列、无顺序、无回滚、无版本记录——所以它只是过渡态，摘除计划见 `prd/migrations/ARCHITECTURE.md` §11.2 阶段三。

在它摘除之前，**定期跑 `drift` 是必需的**：双轨可能让某个环境建出不一样的表，而这种分歧不会报错。

旧的 `<svc>/scripts/<svc>.sql` 人工 DDL 参考脚本**已于 2026-07-26 删除**（git 历史可查，最后存在于 commit `942802e`）：它们与在用的 `seed.sql` 同目录同后缀，误执行风险高于参考价值，而 DDL 真相源已经是 `migrations/`。该目录现在只放 `seed.sql`。
