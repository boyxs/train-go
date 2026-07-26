# 编码规则

## 1. 文件读取

- **同一会话内禁止重复 Read 同一文件**：首次 Read 后记住内容，后续引用之前的结果
- Read 大文件用 `offset` + `limit` 只读需要的部分，不全量读
- Edit 前必须 Read 目标文件（首次），不基于记忆或猜测修改

## 2. 文件修改

- 修改源代码（`.go` `.tsx` `.ts` `.js`）必须使用 Edit 工具，禁止 `sed -i` / `awk` / `perl -i` / Python 脚本改写
  - **Python 改写在 Windows 上会把 LF 换成 CRLF**（文本模式写入按 `os.linesep` 翻译），`goimports -l` 会把整个文件判为未格式化 → `make verify` 的 fmt-check 直接失败。真实踩过。批量改 `.md` / `.sql` 可以用脚本，源代码一律 Edit
- 每次 Edit 后立即 build + lint 验证，不积累多文件后验证
- **多模块仓库提交前必跑 `cd webook && make verify`**（fmt-check + 各模块 workspace build/vet + **GOWORK=off** 构建）——`GOWORK=off` 等同 Docker/CI 的解析方式，能抓到 workspace 模式（go.work 的 `use`）会**掩盖**的 replace 路径错配 / 依赖漂移（如 `../api` 误写成 `../api0`：workspace 下照跑绿、Docker/CI 里必炸）
- 批量重命名/替换超过 3 个文件时，逐文件 Edit 并逐个验证

## 3. Wire 依赖注入

- **禁止手动编辑 `wire_gen.go`**，只修改 `wire.go`，然后运行 wire 自动生成（多模块：逐模块在其目录内跑）：
  - 各服务模块：`cd webook/<svc> && wire ./...`（`<svc>`=internal/chat/comment/interaction/migrator/relation/worker；`wire ./...` 会覆盖该模块根 + 其 `integration/setup` 的全部 wire.go）
  - 一键重生成全部模块：`cd webook && make wire`
- 修改 Provider 签名（加/删参数）、新增/删除 Provider 时，改 `wire.go` 后立即跑 wire 验证
- Provider Set 按模块组织（`searchProviderSet`、`chatProviderSet`），新模块新建 Set

## 4. Mock 生成

- **禁止手动编辑 `mocks/` 下的 mock 文件**，修改接口后运行 `make -f mk/mock.mk mockgen` 自动重新生成
- mock 文件由 mockgen 根据 source 接口自动生成，手动改了也会被覆盖

## 5. 时间存储

全链路统一 `int64`（Unix 毫秒时间戳），禁止在任何层使用 `time.Time` 存储时间字段。

**规则**：
- DAO model：`CreatedAt int64 \`gorm:"autoCreateTime:milli"\``，`UpdatedAt int64 \`gorm:"autoUpdateTime:milli"\``
- Domain model / Web VO：`int64`，直接传递，不做 `.Format()`
- 前端：`number`，用 `dayjs(timestamp).format('YYYY-MM-DD HH:mm')` 展示
- ES mapping：`"type": "date", "format": "epoch_millis"`
- MySQL 列类型：`bigint`
- DAO 内手动赋时间：`time.Now().UnixMilli()`
- 软删除：`DeletedAt soft_delete.DeletedAt \`gorm:"softDelete:milli"\``
- 新建表 `deleted_at` 列必须 `bigint NOT NULL DEFAULT 0`
- **给已有表加 `deleted_at` 列后**，必须手动执行 `UPDATE table SET deleted_at = 0 WHERE deleted_at IS NULL` + `ALTER TABLE MODIFY deleted_at bigint NOT NULL DEFAULT 0`，GORM AutoMigrate 不会自动处理已有行的 NULL 值（改列这件事现在走迁移文件，见 §6）

## 6. 数据库迁移与分库

**DDL 唯一真相源 = `webook/migrations/<FAMILY>/`**（golang-migrate），命令走 `cd webook && make -f mk/db.mk <target>`。

**库族（FAMILY）** = 一套版本化迁移序列 + 它适用的物理库集合，四族：`shared`(webook) · `platform`(webook_platform) · `tenant`(webook_tenant_<n>，**1 序列 : N 实例**) · `migrator`(webook_migrator)。`webook_test` 刻意不纳管（要能随时推平重建）。

- **改表一律新增迁移**：`make -f mk/db.mk create FAMILY=<shared|platform|tenant|migrator> NAME=add_xxx` 生成 `NNNNNN_add_xxx.up.sql` + `.down.sql` 两个文件，两个都要写（`down` 要能真回滚，不许留空壳）。写完跑 `make -f mk/db.mk drift FAMILY=x` 确认活库与序列一致。
- **迁移文件能不能直接改，取决于它有没有"出门"**（这条有前提，别机械套用）：
  - **尚未提交 git、且只在开发机执行过** → **直接改原文件**，改完推平重建验证（丢库 → `up` → `seed` → `views` → 六门禁）。**不要另开补丁迁移**：那样 schema 的真相被拆成「基线 + 一串 ALTER」，读的人得在脑子里回放才知道最终长什么样。
  - **已提交 git，或在任何第二个环境执行过** → **禁止修改**，一律新增迁移。因为版本表只记版本号、不记内容哈希：改了内容，已执行过的环境不会重跑、未执行的环境跑新内容，同一版本号在不同环境对应不同 schema 且**无从发现**。
  - 判定就一句话：`git ls-files --error-unmatch <迁移文件>` 有输出（已跟踪）→ 走第二条。
- **每张表 + 每列必须有 COMMENT，且与表/列一起写进迁移**：门禁 `make -f mk/db.mk comments-check`（缺一即非 0 退出）。**原因：`AutoMigrate` 不生成 COMMENT**，而 baseline 是从活库 dump 的——只要 AutoMigrate 还在启动路径跑，新加列就可能悄悄没注释。本项目真实踩过：删除 `<svc>/scripts/<svc>.sql` 归档时列注释随之丢失（归档曾是它们唯一的记录处），注释原文从 git commit `942802e` 回收后**直接并入两族 baseline**（按上一条第一分支改原文件，**不开 `add_column_comments` 补丁迁移**）。另注：本门禁与 `views-check` 都是「遍历现有表找违规」，**空库会零违规通过**，故两者均先断言业务表数非 0，空库直接 FAIL。
- **禁止只改 Go struct 靠 `AutoMigrate` 建表/加列**：`AutoMigrate`（`dao.InitTable`）已退为**集成测试与空库快速起步**专用，不是建表手段。它不能改列类型、不能删列、无顺序、无回滚。
- **`<svc>/scripts/<svc>.sql` 已删除**（2026-07-26，git 历史可查）：它们曾是人工 DDL 参考，与在用的 `seed.sql` 同目录同后缀、误执行风险高。该目录现在只放 `seed.sql`，别再往里加 DDL。
- 迁移文件内可写多条语句（DSN 带 `multiStatements=true`）；DDL 本身仍受 `webook/CLAUDE.md`「数据表规范」10 条约束（单数表名 / 每列 COMMENT / bigint 毫秒 / utf8mb4_0900_ai_ci / 索引带表前缀）。
- 迁移中断会留 dirty 标记阻塞后续 `up`：**先人工确认库内实际状态**，再 `make -f mk/db.mk force FAMILY=x VERSION=n` 钉正，别盲目 force（固定步骤见 `webook/migrations/README.md` 排障节）。
- **`down` 是破坏性的**：`down-one` 只退一步，退到 `000001_baseline` 那一步会 **DROP 全部业务表连数据**。执行前先 `make -f mk/db.mk status` 看清当前版本、想清下一步 down 掉的是哪个迁移。裸 `migrate down`（不带步数）要交互确认，非终端下会静默不执行还退 0——要全退必须显式 `down -all`。
- **种子数据不进 `migrations/`**：迁移在所有环境都会 `up`，种子只该进开发库。种子按服务放 `<svc>/scripts/seed.sql`，走 `make -f mk/db.mk seed`；只占 id 1~99、文件开头按 id 段 `DELETE` 再 `INSERT` 保证可重复执行；**禁用 `REPLACE INTO`**（`comment.pid` 自关联 `ON DELETE CASCADE`，隐式 DELETE 会级联删子级）；计数列必须与明细行自洽。详见 `webook/CLAUDE.md`「种子数据」。

**分库拓扑（database-per-tenant）**：`webook`（内容公共池，现有 9 服务共用，无 `tenant_id`）+ `webook_platform`（平台库）+ `webook_tenant_<n>`（每租户一库，**表内无 `org_id` 列**）。

- **内容数据不进租户库**（文章/评论/互动/关注/标签/用户留公共池），否则全站推荐流/热榜/搜索要跨 N 库聚合。
- **租户库 DAO 注入 `tenantdb.Resolver` 而非 `*gorm.DB`**，方法内 `r.DB(ctx)` 按 ctx 的 orgId 路由；**ctx 无 orgId 直接返错，禁止 fallback 到任何默认库**（写错库=跨租户污染）。仅 permission 服务涉及，其它服务照旧注入单个 `*gorm.DB`。
- **跨库无事务**：涉及平台库 + 租户库的写操作（开租户 / 配额 + 成员）拆两段 + 失败补偿，禁止假装能一个事务盖住。

细节见 `webook/migrations/README.md` 与 `prd/permission/ARCHITECTURE.md §3`。

## 7. 缓存规则

- Cache-Aside 必须完整：读（查缓存 → miss → 查 DB → 回填）、写（写 DB → 清缓存）
- 写操作后必须清对应缓存，包括 `UpdateStatus` 等状态变更
- TTL 必须加随机 jitter（0~5min），防止缓存雪崩
- 多步 Redis 操作（如 HSet + Expire）用 Pipeline 保证原子性
- 新增 Redis 键在 `internal/consts/cache.go` 定义 Pattern

## 8. 查询性能

- 列表/分页查询用 `.Select()` 指定字段，排除大字段（Content BLOB）
- 权限校验尽量合并到 UPDATE/DELETE 的 WHERE 条件中，避免先 SELECT 再 UPDATE 的 N+1 模式
- 批量查询（如列表页查互动数据）优先走缓存，miss 再查 DB

## 9. Go 类型命名

- **所有 struct 必须导出（大写开头）**，禁止小写未导出的 struct 实现接口
- **接口用最通用的名字，实现用 `{技术}{业务}{领域}{层}` 组合前缀**：
  - 技术前缀描述实现方式：`Gorm`、`Redis`、`Cache`、`ES`
  - 业务前缀描述所属业务：`AI`、`Search` 等
  - 两者可组合，不同业务各自有独立的全链路实现
  - 例：`AIClickEventService`、`CacheAIClickEventRepository`、`GormAIClickEventDAO`、`RedisAIClickEventCache`
- 领域命名要通用化，不要绑定单一来源。例如点击追踪不叫 `AIClick`（只有 AI 场景），叫 `ClickEvent`（通用） + `Source` 字段区分来源
- **通用模块的方法名同样不得硬编码具体 biz**：已有 `biz` 入参就别把业务名写进方法名。用通用名 `BizIdsByTag(tagId, biz, limit)`，**禁止** `ArticleIdsByTag`（本项目真实踩过——通用标签系统的 DAO 方法名塞了 `Article`，被打回）。DAO/service/gRPC 的通用层方法、message 名一律 `Biz*` 而非某业务名；只有明确单业务的服务（如 search 专搜 article_v1）才可用业务名。

## 10. 测试文件组织

- **一个源文件的测试集中在一个 `_test.go`**：`foo.go` 的测试全写 `foo_test.go`，禁止拆成 `foo_a_test.go`/`foo_b_test.go` 等多份。
- 已拆的要合并（如 `pkg/ginx` 的 `wrapper.go` 应只有 `wrapper_test.go`，不留 `wrapper_errs_test.go`/`wrapper_variants_test.go`）。
- 包级共享测试工具（helper/mock/fixture）放 `<pkg>_test.go` 或 `export_test.go`，不为单个测试单开文件。
- 新增测试优先加进对应已有 `_test.go`，不新建文件。
