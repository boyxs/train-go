# SaaS 权限系统（多租户 RBAC）— 架构设计

> 配套：`PRD.md` · 原型 `prototypes/01~10-*.png`

## 技术栈基线

| 维度 | 选型 | 为什么 |
|------|------|--------|
| 服务形态 | permission 独立 gRPC 服务（`8090/8091`），core 作 HTTP BFF | 权限是横向基础设施，独立服务才能被任意服务接入；HTTP 只在 core 收口，避免每个服务各写一套鉴权 |
| 授权模型 | 表驱动 RBAC0 + 数据范围约束 + 套餐边界 | 判定只是「码是否在集合里」+「范围枚举比较」，表 + 集合运算足够（不引策略引擎，见 §7） |
| 有效权限 | `∪(成员各角色) ∩ 套餐`，且租户正常未过期 | 角色管「这个人能做什么」，套餐管「这个组织买了什么」，两者相交才是真实权限 |
| 平台运营侧 | 系统租户 `org.id=1` + Platform 套餐 | 与租户侧共用同一套 RBAC、零特殊分支——为运营面另造机制等于同一件事写两遍 |
| 存储 | **每租户一个独立数据库** + 平台库 1 个 + 内容公共池（不碰） | 租户私有表内无 `org_id` 列可漏，消灭「忘写 `WHERE org_id`」整类泄漏 |
| 缓存 | Redis：权限集 + 两级版本号 + 权限树 | 热路径不能每次回源两个库；版本号让 org/全局级失效是 O(1) |
| 失败策略 | 管理面 **fail-closed**（403），读者路径**永不接入** | 管理面「安全 > 可用」；读者路径若耦合，权限服务一挂全站内容不可读 |
| 服务发现 / DDL | etcd（与仓内其它 gRPC 服务一致）／ golang-migrate | 沿用既有范式，不引新机制 |

**原则**：严格落地 10 屏原型 · P0/P1 之外不做 · 契约先于拆分（演进路线见 §11）

---

## 1. 需求与定位

### 1.1 需求摘要

为小微书引入完整多租户权限平台：**租户侧**（组织/成员/部门/角色/功能矩阵/数据权限/审计）+ **平台运营侧**（租户管理/租户套餐/菜单权限点/平台审计）。

做完的标准 = 10 屏原型全部有真实接口支撑；有效权限 = **∪(角色权限) ∩ 套餐权限**（且租户正常未过期）；任何服务「注册权限点 + 挂中间件」即可接入；越权/越界在 API 层 403 兜底。

**本期不给内容域（文章/评论）挂权限码。**

### 1.2 权限双轴与两条铁律

组织的定位是**共管的对外发布主体，不是围墙花园**（推导见 `PRD.md §1.2`）。由此权限分两条正交轴，本期只做轴 B：

| 轴 | 管什么 | 存在哪 | 判定 | 不可达时 |
|----|--------|--------|------|---------|
| **A · 发布域** | 内容对谁可见（私密/组织内/全站公开，默认公开） | 内容自身字段（**下期**） | 单字段比较 | 必须能继续读 |
| **B · 操作权限** | 谁能写/删/审/管 | RBAC（本模块） | ∪(角色) ∩ 套餐 | **fail-closed** |

**两条铁律，下期内容域接入不得违反：**

| # | 铁律 | 推导 |
|---|------|------|
| **铁律 1** | **读者路径永不查 permission 服务**——文章详情 / feed / 搜索 / 热榜的可见性判定只依据内容自身的发布域字段，不做权限码交集 | §2.4 已定 fail-closed：permission 不可达即 403。读路径若耦合，permission 一挂全站内容 403，已建成的 feed / search / ranking 全部陪葬。「安全 > 可用」对管理面成立，对读路径不成立 |
| **铁律 2** | **`data_scope` 只服务组织内的管理视图**（审核列表「我能看见哪些同事的稿子」、组织内统计），**绝不参与读者可见性判定** | 两者语义正交且会直接冲突：一篇已发布（全站可见）的文章配 `data_scope=仅本人`，读者可见性无定义。部门维度的数据范围是组织内治理语义，公开可见性是内容分发语义 |

> 原型 04「数据权限」栏文案「决定该角色成员可见的数据范围」按铁律 2 理解 = **组织管理视图内**的数据范围。`article:*` 权限点本期注册但不挂路由（§5 回归项），内容默认全站公开的现状不变。

---

## 2. 架构总览

### 2.1 整体架构

```
 ┌────────────────────────── 客户端（webook-fe）──────────────────────────┐
 │  app/(platform)/*         app/(org)/*              app/(main)/*        │
 │  平台超管（左菜单）         租户管理（左菜单）          C 端内容（顶部 nav）  │
 └────────┬──────────────────────┬──────────────────────────┬────────────┘
          │ x-org-id: 1          │ x-org-id: <当前 org>      │ 不带 x-org-id
          └──────────┬───────────┘                          │
                     ▼                                       │
        ┌────────────────────────────────┐                   │
        │  core BFF (Go, :8010)           │                  │
        │  JWT(401) → RequirePermission   │                  │
        │  仅挂 /org/* /platform/*        │                   │
        │       /permission/*             │                  │
        │  + user 昵称头像聚合             │                   │
        └────────────┬───────────────────┘                   │
                     │ gRPC :8091（超时 500ms，不可达=403）     │ 内容域原样直连
                     ▼                                        ▼
   ┌─────────────────────────────────┐      ┌───────────────────────────┐
   │  permission (Go)                 │     │ article · comment · feed   │
   │  grpc  → pb ↔ domain             │     │ tag · relation · search    │
   │  service → 保护规则 / ∩ 语义 / 审计 │     │ ranking · interaction      │
   │  repo    → Cache-Aside / 三级失效  │     └─────────────┬─────────────┘
   │  ┌────────────┬─────────────────┐│                    │
   │  │ 平台库 DAO  │ 租户库 DAO       ││                    │
   │  │ 固定 gorm.DB│ tenantdb.Resolver││                   │
   │  └──────┬─────┴────────┬────────┘│                    │
   └─────────┼──────────────┼─────────┘                    │
             ▼              ▼                               ▼
 ┌────────────────────┐ ┌────────────────────┐ ┌────────────────────────┐
 │ webook_platform    │ │ webook_tenant_<n>  │ │ webook（内容公共池）      │
 │ org / plan         │ │ org_member / dept  │ │ user / article / comment │
 │ permission 权限点树 │ │ role / 矩阵 / invite│ │ interaction / relation   │
 │ + 两张跨库索引表    │ │ **表内无 org_id**   │ │ tag / ranking            │
 │   （uid→org,       │ │                    │ │ **无 tenant_id**         │
 │     token→org）    │ │  N 个（LRU 池化）   │ │ permission 完全不碰       │
 └─────────┬──────────┘ └─────────┬──────────┘ └────────────────────────┘
           └───────────┬──────────┘
                       ▼
              ┌──────────────────────────────────────────┐
              │ Redis                                     │
              │ perm:set:{org}:{uid}:g{gver}:o{over} 权限集 │
              │ perm:gver / perm:over:{org}  两级版本号     │
              │ perm:tree                     权限点树      │
              └──────────────────────────────────────────┘
```

**读这张图的三个要点：**

1. **右侧那条链路完全不经过 permission**，这不是性能优化，是 §1.2 铁律 1 的物理体现——permission 整个挂掉，C 端读内容不受任何影响。图上「不带 `x-org-id`」这一笔就是约束本身：拦截器按路径前缀白名单注入，C 端读路径拿不到组织上下文，也就不可能被误当过滤条件。
2. **权限判定只有一个入口**：`core BFF` 的 `RequirePermission` 中间件。三个 UI 面走同一个中间件，平台面只是固定携带 `x-org-id: 1`——所以平台侧没有任何特殊分支。
3. **写入方向从不跨库合并**：平台库与租户库各有自己的 DAO 族，`tenantdb.Resolver` 按 ctx 的 orgId 路由。跨两库的动作（开租户、配额与成员）一律拆成两段 + 补偿，图上没有任何一条线把两个库连起来。

### 2.2 关键架构决策

| 决策 | 取舍 |
|------|------|
| **权限判定收口 core 中间件，不下沉到各服务** | 各服务自己校验 = 每处都可能漏；收口一处的代价是 core 成为管理面必经节点，可接受（管理面 QPS 极低） |
| **管理面 fail-closed，读者路径不接入** | 前者宁可拒绝也不放行；后者不能因权限服务故障而不可读。两条路径失败策略相反，所以必须物理隔离而非用开关切换 |
| **每租户一库，而非共享表 + 租户列** | 换来「无 `org_id` 列可漏」，代价是两张跨库索引表 + 跨库无事务 + 连接池受限。选它是因为漏写租户条件的后果是数据泄漏，而它极易在新增查询时发生 |
| **∩ 套餐在写缓存前完成** | 缓存里存的是「已裁剪的最终权限集」，热路径零计算；代价是套餐变更要靠 org 版本号失效整租户，而不是逐 key 改写 |
| **两级版本号（全局 + org），不用 scan DEL** | org/全局级失效 O(1)、无 key 风暴；代价是旧 key 靠 TTL 自清，短期多占一点内存 |
| **权限点语义由代码定义，展示由 DB 定义** | UI 能造码就会造出无人实现的死码；但图标排序是运营诉求，不该每次改都发版。所以 code/type/module 走代码，name/icon/sort/visible 走 DB |
| **契约先于拆分** | 权限点注册表与 gRPC 契约在阶段一定死（§11），后续演进只加点不改形，物理分片是 Resolver 内部变更而非重构 |

### 2.3 服务边界

| 服务 | 端口 HTTP/gRPC | 独占数据 | 对外 | 依赖 |
|------|---------------|---------|------|------|
| **permission**（新建） | `8090/8091` | 平台库 `webook_platform`（7 表）+ 租户库 `webook_tenant_<n>`（8 表/库 × N）+ Redis（权限集/权限树缓存） | 租户侧 + 平台侧全量 gRPC | MySQL、Redis |
| **core**（BFF，不变） | `8010/8011` | MySQL `user`（昵称聚合，不动） | 新增 HTTP `/org/*`、`/permission/*`、`/platform/*` | permission gRPC |

- 服务发现走 etcd（与仓内其它 gRPC 服务一致）；permission 自身配置纯静态本地加载。
- 端口铁律：permission 独占 `809x` 段。
- Metric 命名 `webook_db_*` / `webook_grpc_*` / `webook_cache_*`，**禁止** `webook_permission_*`——服务维度靠 Prometheus 自动注入的 `job` label 区分。
- user 信息归属：permission 只存 `uid`，昵称/头像/邮箱由 core BFF 批量聚合。
- **平台侧零特殊分支**：系统租户 `org.id=1` 绑「Platform 套餐」（唯一含 `platform:*` 点的套餐）；平台运营人员 = 系统租户成员；平台路由与租户路由走**同一个**鉴权中间件（`x-org-id=1` 由前端平台入口固定携带）。

### 2.4 鉴权链路（热路径）

```
HTTP 请求 → core JWT 中间件(401)
         → RequirePermission("member:invite")：
             uid = claims · orgId = header[x-org-id]
             → permission.MemberPermissions(orgId, uid)   [gRPC, 超时 500ms]
                 ├─ Redis perm:set:{org}:{uid}:g{gver}:o{over} 命中直返
                 └─ miss → 两库回源：
                     ① 平台库 webook_platform
                        org(status/expires_at/plan_id) + org_member_index(uid,org_id) 判成员
                        + plan_permission 取套餐边界
                     ② 租户库 webook_tenant_{org}（tenantdb.Resolver 路由）
                        org_member(status/dept_id) + ∪(user_role → role_permission)
                        + role.data_scope 取最宽 + role_dept/dept 展开 dept_ids
                     → ∩ 套餐后落缓存（TTL 10min + jitter）
             ├─ 非成员 / 成员被禁用   → 403 ORG_FORBIDDEN
             ├─ 租户禁用 / 过期       → 403 TENANT_DISABLED / TENANT_EXPIRED
             ├─ 租户仍在开通中        → 403 TENANT_PROVISIONING
             ├─ code ∉ 有效权限集     → 403 PERMISSION_DENIED
             ├─ permission 不可达     → 403（fail-closed，禁止 fail-open）
             └─ 通过 → handler（orgId / dataScope / deptIds 注入 ctx 供下游）
```

- `x-org-id` 是**不可信选择器**：权限永远来自该 (org, uid) 的 DB/缓存事实，伪造 header 拿不到非成员组织的任何权限。
- 一次 RPC 完成 成员 + 租户 + 权限 三重校验；**`∩ 套餐` 在写缓存前完成**，热路径零额外计算。
- 数据权限本期只**供数**（scope + deptIds 进 ctx），消费方下期接入，且消费范围限于组织内管理视图（§1.2 铁律 2）。
- 本中间件**只挂管理面路由**（`/org/*`、`/permission/*`、`/platform/*`）；C 端读路径不挂、不带 `x-org-id`（§1.2 铁律 1）。

---

## 3. 数据

> DDL 铁律：单数表名 · 每列 COMMENT · bigint 毫秒 · utf8mb4_0900_ai_ci · 索引名带表前缀。硬删风格 + `status` 位，管理动作靠 `audit_log` 留痕。
>
> DDL 落 `webook/migrations/{platform,tenant}/`，golang-migrate 管版本（`make -f mk/db.mk up`）。

### 3.1 分库拓扑（database-per-tenant）

```
webook              内容主库 —— C 端公共池，现有 9 服务共用，permission 不碰
webook_platform     平台库   —— 1 个，超管的地盘 + 两张跨租户索引表
webook_tenant_<n>   租户库   —— N 个（P0 只有 tenant_2），表内一律无 org_id
```

**核心收益**：租户私有表在自己库里，**没有 `org_id` 列可漏**——从此不存在「忘写 `WHERE org_id=?` 导致跨租户泄漏」这一整类 bug。这是选择分库而非共享表加租户列的唯一理由，也是足够的理由：那类 bug 一旦发生就是数据泄漏，而它极易在新增查询时被漏掉。代价见 §3.4。

### 3.2 平台库 `webook_platform`（7 表）

| 表 | 关键列 | 约束 / 索引 |
|----|--------|------------|
| `org` | name(30) · logo · owner_uid · **plan_id** · **expires_at**(0=永久) · **status(2 开通中 / 1 正常 / 0 禁用)** · member_count | `idx_org_owner(owner_uid)` · `idx_org_plan(plan_id)` |
| `plan` | name(20) · code(32) · **member_limit** · status · remark | `uni_plan_code(code)` |
| `plan_permission` | plan_id · permission_code | `uk_plan_permission(plan_id,permission_code)` |
| `permission` | code(64) 唯一 · name(30) · **parent_id**(0=根) · type(**dir/menu/button**) · module(32) · **path**(64) · **icon**(32) · **visible**(1/0) · sort · status(1启用/0废弃) | `uni_permission_code(code)` · `idx_permission_parent(parent_id)` |
| **`org_member_index`** | uid · org_id · status | `uk_org_member_index(uid,org_id)` · `idx_org_member_index_org(org_id)` |
| **`org_invite_index`** | token(32) · org_id · status · expires_at | `uni_org_invite_index_token(token)` |
| `audit_log`（平台动作，P1） | operator_uid · action(64) · target_type(32) · target_id · detail json · ip(45) | `idx_audit_log_time(created_at)` |

> **两张索引表是分库的硬性代价，不是可选优化：**
> - `org_member_index` —— 用户登录后要列出「我加入的组织」，分库后这个反查横跨 N 个库，不建索引表就只能遍历所有租户库。
> - `org_invite_index` —— `/org/invite/accept` 只带 token，**不知道该去哪个租户库**验证。没有 token → org_id 的路由表，接受邀请这条链路直接断掉。
>
> 两表都是「平台库写、平台库读」的路由层，与租户库内的 `org_member` / `org_invite` 构成**双写**（跨库不可能同事务，补偿见 §3.4 变化 4）。

### 3.3 租户库 `webook_tenant_<n>`（8 表 × N，一律无 `org_id` 列）

| 表 | 关键列 | 约束 / 索引 |
|----|--------|------------|
| `org_member` | uid · **dept_id**(0=未分配) · status(1/0) · invited_by | `uk_org_member_uid(uid)` · `idx_org_member_dept(dept_id)` |
| `dept` | parent_id(0=根) · name(20) · sort · status | `uk_dept_sibling(parent_id,name)` |
| `role` | name(20) · code(32) · type(1系统/2自定义) · **data_scope**(1全部/2自定义/3本部门/4本部门及以下/5仅本人) · description | `uk_role_code(code)` |
| `user_role` | uid · role_id | `uk_user_role_grant(uid,role_id)` · `idx_user_role_role(role_id)` |
| `role_dept` | role_id · dept_id（data_scope=2 的自定义集） | `uk_role_dept(role_id,dept_id)` |
| `role_permission` | role_id · permission_code | `uk_role_permission(role_id,permission_code)` |
| `org_invite` | inviter_uid · email(254) · role_id · dept_id · token(32) · status(0pending/1accepted/2revoked) · expires_at | `uni_org_invite_token(token)` · `idx_org_invite_status(status)` |
| `audit_log`（组织动作，P1） | operator_uid · action(64) · target_type(32) · target_id · detail json · ip(45) | `idx_audit_log_time(created_at)` |

### 3.4 分库带来的四个语义变化（实现时必须遵守）

| # | 变化 | 处理 |
|---|------|------|
| 1 | **系统角色模板从「全局一行」变成「每库一份」**——分库后没有可共享的库位放模板 | 4 个系统角色（Owner/Admin/Editor/Viewer）+ 默认矩阵由 `migrations/tenant/` 的种子迁移写入，**开库即有**；改模板要遍历所有租户库（`make -f mk/db.mk up` 已覆盖），属低频运营动作 |
| 2 | **`role_permission.permission_code` 跨库引用平台库的 `permission`**，菜单删除想查「有没有角色引用」要遍历 N 库 | 菜单**只允许废弃不允许物理删**（`status=0`）。`DeleteMenu` 的 `MENU_REFERENCED` 检查只查平台库的 `plan_permission` + 子节点，**跳过跨租户 `role_permission` 检查**——不物理删就不会有悬空引用 |
| 3 | **跨租户聚合无法 JOIN**（超管看「全平台成员总数」） | 靠平台库的汇总列（`org.member_count`）+ `org_member_index` 计数，不遍历租户库 |
| 4 | **开通租户跨 2 库无事务**（平台库建 org → CREATE DATABASE → 跑迁移 → 建 Owner + 双写索引） | `org.status=2 开通中` 状态机 + 幂等重试，全部就绪才置 1；卡住的租户在超管列表可见（原型 08 的「开通中」行）并可重试。**P0 不做自动化**：手工 `make -f mk/db.mk new-tenant TENANT=n`，自助创建组织移 P1 |

### 3.5 权限语义要点

- **RBAC0 + 约束，不是角色继承**：`role` 无 `parent_id`。多角色靠**权限并集**（`∪`）表达，数据范围靠 `data_scope` 约束（多角色取最宽）。实现时**禁止引入角色继承求解**（无祖先链、无传递闭包表）——并集已覆盖全部需求，继承会带来环检测与求解顺序问题，收益不抵复杂度。
- **有效权限 = ∪(角色) ∩ 套餐**：套餐降级**不物理清** `role_permission`，只在 `∩` 时裁剪，升回自动恢复。理由是**降级必须可逆**：若降级即删数据，客户升回来要重配一遍矩阵，而运营改错套餐是常见操作。角色矩阵配置 UI 只展示套餐内的点（`/permission/tree` 已按套餐裁剪）。
- **菜单树 = `permission` 表树形化**：**代码管语义**（code/type/module 由 `registry.go` 声明、启动幂等 upsert，按钮型新增必须走代码），**DB 管展示**（name/path/icon/sort/visible 以 DB 为准、启动同步不覆盖）。分工的理由：权限码是代码契约，让 UI 能造码就会造出无人实现的死码；而展示字段是运营诉求，不该每次改图标都发版。目录/菜单可 UI 全管；废弃置 `status=0` 不物理删。
- **数据权限展开在 permission 侧**：scope=3 → 本部门 id；scope=4 → 本部门 + 递归子树（≤5 层，**租户库 `dept` 全表就是该 org 的部门**，一次拉全表内存建树，不需要 `WHERE org_id`）；scope=2 → `role_dept` 并集；多角色取最宽（1 > 4 > 3 > 2 > 5）。
- **配额原子性（分库后拆两段）**：① 平台库内 `UPDATE org SET member_count=member_count+1 WHERE id=? AND member_count < <该 plan 的 member_limit>`（org 与 plan 同库可同事务，affected=0 → 满员拒绝）；② 租户库内插 `org_member`。**两段跨库无法同事务**：先占配额再落成员，②失败则补偿 `member_count-1`（`GREATEST(0,·)` 防负）；补偿失败留 WARN + 指标，配额偏大不影响安全（只会少收一个人）。移除成员同理反向。创建组织配额 ≤3 走平台库 `COUNT FOR UPDATE`。
- **种子数据分两处**：**平台库**（`migrations/platform/` 种子）—— `plan` 4 档 + 各自 `plan_permission`、`permission` 权限点树（§3.7）、`org` id=1 系统租户 + id=2 默认业务租户、初始平台 Owner 的 `org_member_index`；**租户库**（`migrations/tenant/` 种子）—— 4 个系统角色 + 默认矩阵 + Owner 的 `org_member`/`user_role`。`registry.go` 保留但**只负责权限点的代码侧语义 upsert**，建表与种子交给 migrate。

### 3.6 缓存（`permission/consts/cache.go`）

| key | 值 | TTL | 失效 |
|-----|----|----|------|
| `perm:set:{org}:{uid}:g{gver}:o{over}` | JSON{tenantStatus, roleCodes, permCodes(∩后), dataScope, deptIds} | 10min + jitter | **单人级**：改角色/部门/禁用/移除 → 精确 DEL 当前版本 key；**角色级**：改矩阵/删角色 → `idx_user_role_role` 反查绑定 uid（≤ member_limit）pipeline DEL |
| `perm:over:{org}`（org 版本号） | int | 常驻 | **org 级**：换套餐/续期/禁用启用/改套餐矩阵（该套餐所有 org）→ INCR，旧 key 靠 TTL 自清 |
| `perm:gver`（全局版本号） | int | 常驻 | **全局级**：菜单/权限点变更（visible/新增/废弃）→ INCR |
| `perm:tree`（全量权限树） | JSON | 30min + jitter | 菜单管理写路径 DEL |

- 读路径：`MGET perm:gver, perm:over:{org}`（1 RTT）→ 拼 set key → GET；miss 回源。**org/全局变更 O(1) 失效全租户**，无 scan、无 key 风暴——这是选版本号而非 scan DEL 的原因。
- Redis 故障时读回源 DB（性能降级不失能）；写失效失败记 WARN + 计数指标（脏窗 ≤15min）。
- Cache-Aside 全在 repository 层（`RedisPermissionCache`），Service 不碰 Redis。

### 3.7 权限点注册表（`registry.go` + 平台库种子的唯一清单）

**26 个权限点**。`parent` 用 code 表示层级；`module` 是原型 04 的分组维度，与 `parent_id` 正交（一个 module 可跨 dir，一个 dir 可含多 module）。

**目录（3）**

| code | name | type | parent | module | path |
|------|------|------|--------|--------|------|
| `dir:org` | 组织设置 | dir | — | org | `/org` |
| `dir:platform` | 平台管理 | dir | — | platform | `/platform` |
| `dir:content` | 内容管理 | dir | — | article | — |

**租户侧（16）**

| code | name | type | parent | module | path |
|------|------|------|--------|--------|------|
| `member:view` | 成员管理 | menu | `dir:org` | member | `/org/members` |
| `member:invite` | 邀请成员 | button | `member:view` | member | — |
| `member:manage` | 调整成员角色/部门/状态 | button | `member:view` | member | — |
| `member:remove` | 移除成员 | button | `member:view` | member | — |
| `dept:view` | 部门管理 | menu | `dir:org` | dept | `/org/depts` |
| `dept:manage` | 部门增删改 | button | `dept:view` | dept | — |
| `role:view` | 角色管理 | menu | `dir:org` | role | `/org/roles` |
| `role:matrix` | 配置权限矩阵 | button | `role:view` | role | — |
| `role:crud` | 自定义角色增删改 | button | `role:view` | role | — |
| `audit:view` | 审计日志 | menu | `dir:org` | org | `/org/audit` |
| `org:view` | 组织信息 | menu | `dir:org` | org | `/org/settings` |
| `org:manage` | 修改组织信息/转让/解散 | button | `org:view` | org | — |
| `article:view` | 查看文章 | button | `dir:content` | article | — |
| `article:create` | 新建草稿 | button | `dir:content` | article | — |
| `article:publish` | 发布文章 | button | `dir:content` | article | — |
| `article:delete` | 删除文章 | button | `dir:content` | article | — |

**平台侧（7）**

| code | name | type | parent | module | path |
|------|------|------|--------|--------|------|
| `platform:tenant:view` | 租户管理 | menu | `dir:platform` | platform | `/platform/tenants` |
| `platform:tenant:manage` | 开通/换套餐/禁用/重试开通 | button | `platform:tenant:view` | platform | — |
| `platform:plan:view` | 租户套餐 | menu | `dir:platform` | platform | `/platform/plans` |
| `platform:plan:manage` | 套餐 CRUD + 矩阵 | button | `platform:plan:view` | platform | — |
| `platform:menu:view` | 菜单/权限点管理 | menu | `dir:platform` | platform | `/platform/menus` |
| `platform:menu:manage` | 菜单增改/可见性 | button | `platform:menu:view` | platform | — |
| `platform:audit:view` | 平台审计 | menu | `dir:platform` | platform | `/platform/audit` |

**三条约定**

1. **目录型也必须有 code**（`permission.code` 是 NOT NULL 唯一键），约定 `dir:<module>` 前缀。目录 code **永不参与鉴权**（`RequirePermission` 拒绝 `dir:*`）；原型 10 的「权限编码」列对目录以灰字显示真实 code，而不是显示 `—`——DB 里确实有值，显示 `—` 会让超管以为不存在。
2. **`role:matrix` 与 `role:crud` 必须分开**：Free 套餐的边界是「能配现有角色的权限，但不能造新角色」。若「配矩阵」与「角色 CRUD」共用一个码，这条边界在套餐矩阵里根本无法表达。
3. **`article:*` 归在 `dir:content` 下、无 menu 节点**：本期只注册不挂路由（§1.2），等轴 A 发布域落地后再决定是否给它建菜单。

**原型对齐锚点**：原型 04 的 5 个模块卡项数 = 成员 4 · 部门 2 · 角色 3 · 内容 4 · 审计与组织 3 = **16**，正是上表租户侧全集（module `org` 在 UI 里显示为「审计与组织」）。原型 10 的树形层级 = 上表 `parent` 关系。

### 3.8 分库配置形状（`permission/config/*.yaml`，5 份同构）

```yaml
data:
  mysql:
    platform_dsn: "root:${MYSQL_PASS}@tcp(webook-mysql:3306)/webook_platform?parseTime=true&loc=UTC"
    tenant_dsn_template: "root:${MYSQL_PASS}@tcp(webook-mysql:3306)/webook_tenant_%d?parseTime=true&loc=UTC"
    tenant_pool:
      max_pools: 32          # LRU 上限；× max_open_conns 不得逼近 MySQL max_connections(默认 151)
      max_open_conns: 5
      max_idle_conns: 2
      idle_ttl: 30m          # 池空闲多久后回收
```

- 沿用既有约定：密码走 `${MYSQL_PASS}` 占位（local/test 可明文）、叶子键 snake_case、时间值 duration 字符串。
- **`platform_dsn` / `tenant_dsn_template` 是两个新键**，不复用现有 `data.mysql.dsn`（那是内容主库，permission 不连）。
- **演进接缝**：未来要按 orgId 选不同 MySQL 实例时，把 `tenant_dsn_template` 从 string 换成 `[]{shard_range, dsn_template}` 即可，改动收在 Resolver 内部，DAO 不动。

---

## 4. 接口

### 4.1 gRPC 契约（`api/proto/permission/v1/permission.proto`，新建）

```proto
service PermissionService {
  // 组织（租户侧）
  rpc CreateOrg(CreateOrgReq) returns (Org);
  rpc MyOrgs(MyOrgsReq) returns (OrgList);
  // 成员
  rpc PageMembers(PageMembersReq) returns (PageMembersResp);      // 支持 q/roleId/deptId/status
  rpc InviteMembers(InviteMembersReq) returns (InviteMembersResp);
  rpc AcceptInvite(AcceptInviteReq) returns (AcceptInviteResp);
  rpc ChangeMemberRoles(ChangeMemberRolesReq) returns (google.protobuf.Empty);
  rpc ChangeMemberDept(ChangeMemberDeptReq) returns (google.protobuf.Empty);
  rpc ChangeMemberStatus(ChangeMemberStatusReq) returns (google.protobuf.Empty);
  rpc RemoveMember(RemoveMemberReq) returns (google.protobuf.Empty);
  // 部门
  rpc DeptTree(DeptTreeReq) returns (DeptTreeResp);               // 含各部门成员数
  rpc CreateDept(CreateDeptReq) returns (Dept);
  rpc UpdateDept(UpdateDeptReq) returns (google.protobuf.Empty);
  rpc DeleteDept(DeleteDeptReq) returns (google.protobuf.Empty);  // 有成员/子部门 → FailedPrecondition
  // 角色 & 矩阵（含数据权限）
  rpc ListRoles(ListRolesReq) returns (RoleList);
  rpc CreateRole(CreateRoleReq) returns (Role);                   // P1，需 role:crud
  rpc UpdateRole(UpdateRoleReq) returns (google.protobuf.Empty);  // P1，需 role:crud
  rpc DeleteRole(DeleteRoleReq) returns (google.protobuf.Empty);  // P1，需 role:crud
  rpc RolePermissions(RolePermissionsReq) returns (RolePermissionsResp);      // codes+dataScope+deptIds
  rpc SaveRolePermissions(SaveRolePermissionsReq) returns (google.protobuf.Empty);  // 需 role:matrix
  // 鉴权（热路径）+ 权限树
  rpc MemberPermissions(MemberPermissionsReq) returns (MemberPermissionsResp);
  rpc PermissionTree(PermissionTreeReq) returns (PermissionTreeResp);  // scope=tenant 按套餐裁剪 / scope=all 平台全量
  // 平台侧（operator 必须是系统租户成员 + platform:* 码，服务端复核）
  rpc PageTenants(PageTenantsReq) returns (PageTenantsResp);
  rpc CreateTenant(CreateTenantReq) returns (Org);                // ownerEmail 未注册 → 挂邀请
  rpc ChangeTenantPlan(ChangeTenantPlanReq) returns (google.protobuf.Empty);
  rpc ChangeTenantStatus(ChangeTenantStatusReq) returns (google.protobuf.Empty);
  rpc RetryProvisioning(RetryProvisioningReq) returns (google.protobuf.Empty);  // status=2 卡住的租户
  rpc ListPlans(ListPlansReq) returns (PlanList);
  rpc CreatePlan(CreatePlanReq) returns (Plan);
  rpc UpdatePlan(UpdatePlanReq) returns (google.protobuf.Empty);
  rpc DeletePlan(DeletePlanReq) returns (google.protobuf.Empty);  // 绑定租户 → FailedPrecondition
  rpc PlanPermissions(PlanPermissionsReq) returns (PermissionCodes);
  rpc SavePlanPermissions(SavePlanPermissionsReq) returns (google.protobuf.Empty);
  rpc CreateMenu(CreateMenuReq) returns (Permission);             // 仅 dir/menu；button → InvalidArgument
  rpc UpdateMenu(UpdateMenuReq) returns (google.protobuf.Empty);  // 展示字段全类型可改
  rpc DeleteMenu(DeleteMenuReq) returns (google.protobuf.Empty);  // 有子/被套餐引用 → FailedPrecondition
  // 审计（P1）
  rpc WriteAudit(WriteAuditReq) returns (google.protobuf.Empty);
  rpc PageAuditLogs(PageAuditLogsReq) returns (PageAuditLogsResp);
}

message MemberPermissionsReq  { int64 org_id=1; int64 uid=2; }
message MemberPermissionsResp { bool is_member=1; int32 member_status=2;
                                int32 tenant_status=3;   // 1正常 / 2禁用 / 3过期 / 4开通中
                                repeated string role_codes=4;
                                repeated string perm_codes=5;   // ∩ 套餐后
                                int32 data_scope=6; repeated int64 dept_ids=7; }
```

- 所有写 RPC 带 `operator_uid`；保护规则（Owner 不可动 / 仅 Owner 授 Admin / 禁自操作 / 系统角色只读 / `platform:*` 仅 Platform 套餐）**全部收口 permission service 层**，core 不重复实现。
- gRPC `codes` → core 映射 `*errs.Error`。

### 4.2 HTTP 契约（core BFF）

30 个接口全表见 `PRD.md §3`（租户侧 18 + 平台侧 12），形状即契约单一源；本节只列映射与错误码。

- 路由 `/org/*`、`/permission/tree`、`/platform/*`，**不带 `/api` 前缀**；分页 POST + `ginx.PageResult`；`ginx.WrapReq[T]` + validator 校验。
- 平台路由挂同一 `RequirePermission("platform:*")` 中间件（前端平台入口固定 `x-org-id: 1`）。

**错误 sentinel**（`internal/errs/permission.go`，全带 `.WithReason`）：

| reason | HTTP | 用户消息 |
|--------|------|---------|
| `ORG_FORBIDDEN` | 403 | 你不在该组织或已被禁用 |
| `TENANT_DISABLED` / `TENANT_EXPIRED` | 403 | 该组织已被停用 / 服务已到期，请联系平台 |
| `TENANT_PROVISIONING` | 403 | 该组织正在开通中，请稍后再试 |
| `PERMISSION_DENIED` | 403 | 无权限执行此操作，请联系管理员 |
| `OWNER_PROTECTED` / `SELF_OPERATION_FORBIDDEN` | 403/400 | 所有者不可被操作 / 不能对自己执行该操作 |
| `ADMIN_GRANT_FORBIDDEN` | 403 | 仅所有者可授予或撤销管理员 |
| `ROLE_SYSTEM_READONLY` / `ROLE_BOUND` | 403/409 | 系统角色不可修改 / 角色仍有成员绑定 |
| `DEPT_NOT_EMPTY` / `DEPT_DEPTH_EXCEEDED` | 409/400 | 部门下仍有成员或子部门 / 部门层级超过 5 级 |
| `ORG_CREATE_LIMIT` / `ORG_MEMBER_LIMIT` | 400 | 创建组织已达上限（3 个）/ 组织成员已达套餐上限 |
| `INVITE_EXPIRED` / `INVITE_INVALID` | 400 | 邀请已过期，请联系管理员重发 / 邀请无效 |
| `PLAN_BOUND` / `PLAN_PLATFORM_RESERVED` | 409/403 | 套餐仍有租户绑定 / platform 权限仅系统套餐可含 |
| `MENU_REFERENCED` / `MENU_CODE_READONLY` | 409/403 | 菜单被套餐引用或仍有子节点 / 按钮型权限点需代码注册 |

**幂等**：uk 兜底（member_uid / user_role / role_permission / plan_permission / invite_token / dept_sibling）+ AcceptInvite 重复返「已加入」+ token CAS + 矩阵/套餐保存走事务内 diff + provisioning 整段可重试。

### 4.3 前端消费（webook-fe）

**三个 UI 面各自独立 route group + layout**（不共用 `(main)`，因为导航形态根本不同）：

| 面 | route group | 页面 | 导航形态 |
|----|-------------|------|---------|
| 平台超管 | `app/(platform)/platform/*` | `{tenants,plans,menus,audit}` | 左侧菜单 200px（原型 08/09/10） |
| 租户管理 | `app/(org)/org/*` | `{members,depts,roles,roles/[id],settings,audit}` | 左侧菜单 200px（原型 01~07） |
| C 端内容 | `app/(main)/*` 现有 | 广场 / 文章 / 个人主页等 | 顶部 nav + 三栏，与权限系统无交集 |

- `api/org.ts` / `api/permission.ts` / `api/platform.ts`；axios 拦截器按**路径前缀白名单**注入 `x-org-id`——仅 `/org/*`、`/permission/*`、`/platform/*`（平台路由固定 `1`）。**禁止全局注入**：C 端读路径无组织上下文，全局带上迟早被误当过滤条件（§1.2 铁律 1）。
- `usePermission()`：`/org/member/me/permissions` 进 context；`<PermissionGuard code>` 控按钮（**无权限不渲染，不是禁用**）；菜单按 `menus`（menu 型码 ∩ visible）渲染；「平台管理」入口仅当用户是系统租户成员。
- **uniapp（后续多端）只消费 core 的 HTTP JSON BFF**，契约不需要为它改动；权限接口本就只服务两个管理面，多端首期不覆盖管理面。

**树形 / 平铺渲染的判定依据**（避免实现期反复）：

| 页面 | 渲染 | 依据 |
|------|------|------|
| 部门管理（07） | **树**（左侧 chevron 树 + 右侧成员表） | `dept.parent_id`，天然层级 |
| 菜单/权限点管理（10） | **树形表格**（缩进 24px/层 + chevron） | `permission.parent_id`，dir→menu→button 三层 |
| 角色管理（03）、租户管理（08） | **平铺表** | 数据本身非层级——角色是**集合**（无 `parent_id`）、租户之间无父子；且租户列表需分页/排序/多条件检索，树做不到 |
| 角色权限矩阵（04） | **树形**（dir → menu → button 三层缩进 + 三态级联勾选 + 展开收起） | 与 `permission.parent_id` **同构**：UI 结构 = 数据结构，实现时无需 flatten；父子关系一眼可见；`dir` 层不丢失；父节点一次勾选即批量授权。收益与代价见下 |

**04 权限树的三态语义**（必须成文，否则实现必然分歧）

| 状态 | 含义 |
|------|------|
| ☑ 全选 | 该节点权限已授予，**且**其下按钮全部授予 |
| ⊟ 半选 | 该节点自身已授予、但其下按钮未全授予；或该节点是 `dir`（本身不可授予）而其后代部分授予 |
| ☐ 未选 | 该节点及其全部后代均未授予 |

原型 04 呈现的即是这三态：`成员管理` 半选（菜单已授予、三个按钮全未授予——这是**合法的只读授权**）· `内容管理` 半选（4 个按钮中授予 2 个）· `部门管理`/`角色管理`/`审计日志` 未选。

**树形引入的新风险：`dir` 节点的 checkbox 不产生授权记录**

`dir:*` 永不参与鉴权（§3.7 约定 1）。树形把 `dir` 画到了界面上，勾选它**只是「全选本组」的批量操作入口**——`SaveRolePermissions` 必须**剔除提交 codes 里的 `dir:*`**，不得写进 `role_permission`。

> 这是从扁平改树形后新增的风险点：扁平分组时 `dir` 根本不出现在 UI 上，改树形后它出现了，实现者极易顺手存进去。存了之后不会立刻报错，只会让 `role_permission` 里堆积永不参与判定的脏码。

**父子约束仍必须在服务端兜住**（UI 级联可被绕过——直接调接口即可）：

| 层 | 约束 |
|----|------|
| 前端 | 三态级联：勾菜单 → 连带勾其下全部按钮；勾任一按钮 → 自动勾上其菜单；取消菜单 → 取消其下全部按钮 |
| 服务端 `SaveRolePermissions` | ① **父级补全**：codes 里出现 button 就自动带上其 `parent` menu（幂等、不报错）；② **剔除 `dir:*`**；③ 结果再 `∩ 套餐` |

> 补全而非拒绝，是因为「勾了按钮没带菜单」是意图明确的疏漏，静默补齐比报错打断更合理；反向的「有菜单无按钮」是合法的只读授权，不做任何处理。

**代价**（选树形要接受的两条）：① 父子联动会连带勾中一批，误点影响面大于扁平网格——靠三态可见 + 折叠全部缓解；② 纵向占屏高于卡片式分组，若将来要做 04 的移动端形态需另行设计（当前租户侧移动端只覆盖成员管理，见原型 06）。

> **多级租户（集团 → 子公司）本期不做**：需 `org.parent_id` + 路径物化，且权限继承 / 套餐继承 / 跨租户可见性 / 成员是否穿透四件事全部要重新定义，鉴权热路径要改成沿祖先链求解。若要开，先回答「子租户是否共享套餐 / 成员 / 内容」。

---

## 5. 风险

| 维度 | 应对 |
|------|------|
| **安全** | fail-closed；`x-org-id` 仅作不可信选择器；平台接口双保险（中间件 `platform:*` 码 + service 层复核 operator 是系统租户成员）；提权规则收口 service；邀请 token 128bit 随机一次性；`audit_log` 只 insert |
| **并发** | 配额原子 UPDATE；并发接受邀请靠 uk + CAS；矩阵/套餐保存走事务 diff；部门删除与成员移入并发 → 删除事务内 `COUNT(member)+COUNT(child) FOR UPDATE` 复核 |
| **性能** | 热路径 = 1 gRPC + 2 次 Redis RTT（版本号 MGET + set GET）；miss 回源 **2 库**（均 uid 粒度走 uk）；部门树租户库全表一次拉取内存建树（≤5 层、部门数几十级别）；成员列表昵称批量聚合防 N+1；角色级失效 pipeline DEL ≤ member_limit 个 key |
| **连接池（分库新增）** | `tenantdb.Resolver` LRU 池化租户库连接（默认 32 池 × `MaxOpenConns=5`），空闲 30min 回收；**MySQL `max_connections` 默认 151**，租户数上限与池参数必须一起算，超了要么提 `max_connections` 要么降池上限。P0 只 1 个业务租户，接缝先留出来 |
| **一致性** | 单人/角色级精确 DEL ≤1 RTT 生效；org/全局级版本号 INCR O(1) 生效（满足 ≤5s）；DEL/INCR 失败降级 TTL 兜底（≤15min 脏窗，WARN + 指标） |
| **回归** | 全新服务 + core 纯新增；`article:*` 只注册不挂路由，内容域行为不变；`org.id=1` 种子与既有业务无交集；内容主库 `webook` 完全不动 |

---

## 6. 任务拆分

> 五阶段，粒度 2–5min/项。P1 = 服务核心（租户侧），P2 = 平台侧能力，P3 = core BFF，P4 = 前端，P5 = 部署（检查表见 §9）。

**P1 · permission 服务核心（`webook/permission/`，包平铺，不套 internal/）**

| # | 任务 | 依赖 | 验收 |
|---|------|------|------|
| 1 | 迁移文件 `migrations/platform/`（7 表 + 种子含 26 权限点）+ `migrations/tenant/`（8 表 + 4 系统角色种子）+ dao model + `TableName()`；`make -f mk/db.mk up FAMILY=platform && new-tenant TENANT=2` 跑通 | 无 | SQL ↔ struct 对齐；重复 up = no change；`drift FAMILY=platform` 零差异 |
| 1b | `pkg/tenantdb`：`Resolver`（LRU 池 + `tenant_dsn_template` + 空闲回收 + ctx 无 orgId 报错） | 1 | resolver_test：命中/新建/回收/缺 orgId 全绿 |
| 2 | `registry.go`：只做权限点代码侧语义 upsert（code/type/module；展示字段不覆盖、废弃置 `status=0`） | 1 | 重复启动幂等；废弃点 status=0 |
| 3 | `GormOrgDAO`（配额/MyOrgs/原子 member_count 联动 plan.member_limit）+ `GormOrgMemberDAO`（Page 含 dept 筛选/状态/部门变更/删除） | 1 | dao_test：配额/套餐上限/uk 全绿 |
| 4 | `GormDeptDAO`（树查/CRUD/层级≤5/同级唯一/删除复核）+ `GormRoleDAO` + `GormUserRoleDAO` + `GormRoleDeptDAO` + `GormRolePermissionDAO`（矩阵 diff + data_scope） | 1 | dao_test：树/矩阵/数据权限全绿 |
| 5 | `GormPlanDAO`（CRUD/绑定禁删/plan_permission diff）+ `GormPermissionDAO`（树/菜单 CRUD/引用禁删）+ `GormOrgInviteDAO` + 两张索引表 DAO + `GormAuditLogDAO` | 1 | dao_test 全绿 |
| 6 | `RedisPermissionCache`：set(∩后)/tree Get/Set/Del + `perm:gver`/`perm:over:{org}` INCR/MGET + jitter；consts Pattern | 无 | cache_test：版本翻转命中失效全绿 |
| 7 | `CachePermissionRepository`：MemberPermissions（成员 + 租户态 + ∪∩ + scope 展开）Cache-Aside + 三级失效 | 3-6 | repo_test：三级失效链路全绿 |
| 8 | `InternalPermissionService`（租户侧）：组织/成员/邀请/部门/角色矩阵 + 保护规则 + 审计埋点 | 7 | service_test：AC1-AC8/AC11/AC13 全覆盖 |
| 9 | `permission.proto` + regen；`grpc/PermissionServer`（租户侧 rpc）；wire + 5 份 config(:8091) + integration(main.go 锚) | 8 | `wire ./... && go test ./...` 绿 |

**P2 · 平台侧能力**

| # | 任务 | 依赖 | 验收 |
|---|------|------|------|
| 10 | 租户管理 service+rpc（Page/Create/ChangePlan/ChangeStatus/**RetryProvisioning** + over INCR + 平台审计） | 9 | AC10 过；换套餐 ≤5s 生效；卡住租户可重试 |
| 11 | 套餐管理 service+rpc（CRUD/矩阵 diff/`platform:*` 校验/绑定禁删 + 同套餐全 org over INCR） | 9 | AC9 过 |
| 12 | 菜单管理 service+rpc（dir/menu CRUD/button 仅展示字段/引用禁删 + gver INCR + tree 缓存 DEL） | 9 | AC12 过 |

**P3 · core BFF 接线**

| # | 任务 | 依赖 | 验收 |
|---|------|------|------|
| 13 | ioc：etcd 解析 `permissionv1.PermissionServiceClient`；`GRPCPermissionService`（user 聚合、codes→errs 映射、邀请 URL） | 9 | service_test（mock）全绿 |
| 14 | `RequirePermission(code)` 中间件（claims + x-org-id → 三重校验 → fail-closed → ctx 注入 scope）+ sentinel | 13 | middleware_test：401/403 全分支 |
| 15 | `PermissionHandler` + `PlatformHandler`（30 路由，`ginx.WrapReq` + PageResult）+ 路由注册 | 14 | web_test 全绿；无 `/api` 前缀 |
| 16 | core wire regen + `make wire` + `make verify`（GOWORK=off） | 15 | 全绿 |

**P4 · 前端（webook-fe）**

| # | 任务 | 依赖 | 验收 |
|---|------|------|------|
| 17 | `api/{org,permission,platform}.ts` + axios `x-org-id` 白名单注入 + org 切换器（含平台入口） | 15 | 切换/进平台可用 |
| 18 | `usePermission` + `<PermissionGuard>` + `(org)`/`(platform)` 双 layout（menu 码过滤） | 17 | 无权限菜单/按钮不渲染 |
| 19 | 成员管理 + 邀请弹窗 + 移动端（原型 01/02/06）；部门管理页（07） | 18 | 5 态齐；AC2/AC6/AC11 过 |
| 20 | 角色管理 + 权限配置页（03/04：5 模块矩阵 + 数据权限 5 档 + 系统角色只读）+ 审计页（05，P1） | 18 | AC5/AC13 过 |
| 21 | 平台侧：租户管理（08，含开通中态与重试）+ 套餐管理（09）+ 菜单管理（10） | 18 | AC9/AC10/AC12 过 |

**P5 · 部署 + 可观测（收尾 `grep -rn permission` 全仓核对）**

| # | 任务 | 依赖 | 验收 |
|---|------|------|------|
| 22 | Dockerfile + compose（healthcheck / depends_on mysql,redis,etcd）+ deploy.sh + `.env.*(.example)` `PERMISSION_IMAGE_TAG` | 9 | `./deploy.sh local` 起全栈 |
| 23 | prometheus job + rules + grafana 告警/看板 + nginx 确认（HTTP 走 core，无新 upstream） | 22 | 监控见 `job=permission` |
| 24 | CI workflow（paths 互斥）+ `permission/CLAUDE.md` + 端口台账 + CHANGELOG | 22 | CI 触发；§9 检查表无遗漏 |

---

## 7. 前瞻性设计

按「业务核心」档启用（权限 = 安全基础设施 + 多方接入 + 不可逆操作）。

| 维度 | 问题 | 方案 |
|------|------|------|
| **扩展性** | 第二个服务 / 新菜单接入要改多少？ | 面向能力：接入 = registry 注册权限点 + 挂中间件，核心与存储零改动；套餐机制天然支持功能分层售卖；`permission.code` 不硬编码任何业务 |
| **可用性** | permission 挂了主流程能跑吗？ | 管理面 fail-closed 403（安全 > 可用，显式取舍）；内容域不受影响（未挂码）；Redis 挂回源 DB；gRPC 500ms 超时 |
| **容错性** | 重复 / 并发 / 极端输入安全吗？ | 全写路径 uk 兜底 + 原子 UPDATE 配额 + token CAS + 矩阵 diff 幂等 + `GREATEST(0,·)` 防负 + 部门层级与同级唯一约束 + provisioning 整段可重试 |
| **可观测性** | 5 分钟能定位吗？ | `audit_log` 双面留痕；拒绝路径结构化日志（who/org/code/reason）；指标：鉴权 QPS / 拒绝数 / 缓存命中率 / 版本号 INCR 次数 / 失效失败计数 |

**为什么不引策略引擎**：本模块的判定是「码是否在集合里」+「数据范围枚举」两件事，用表 + 集合运算即可，无需策略语言与规则求解器。引入会带来策略与 DB 的双真相源、调试黑盒化、以及为 26 个权限点养一套 DSL 的成本。若将来出现「按资源属性动态判定」（如「只能改自己部门在本季度创建的稿子」）这类需求，再评估。

## 8. 分层与依赖注入

### 8.1 permission 服务分层

`grpc/`（PermissionServer：toPb + 参数校验）→ `service/`（InternalPermissionService：保护规则/配额/∩ 语义/审计埋点/事务边界）→ `repository/`（CachePermissionRepository + Org/Dept/Role/Plan/Menu/Invite Repository：Cache-Aside + 三级失效）→ `dao/`（GormXxxDAO，事务在 DAO）+ `cache/`（RedisPermissionCache）；另有 `ioc/`、`consts/`、`registry.go`。构造函数返回接口；`toDomain`/`toEntity` 单条 + `slicex.Map`。

**分库让 DAO 分成两类**（新增 `pkg/tenantdb`）：

| 类别 | 注入什么 | 取库方式 | 有哪些 |
|------|---------|---------|--------|
| 平台库 DAO | 固定 `*gorm.DB`（平台库） | 直接用 | `GormOrgDAO` / `GormPlanDAO` / `GormPermissionDAO` / `GormOrgMemberIndexDAO` / `GormOrgInviteIndexDAO` / 平台 `GormAuditLogDAO` |
| 租户库 DAO | `tenantdb.Resolver` | 方法内 `r.DB(ctx)`，orgId 从 ctx 取 | `GormOrgMemberDAO` / `GormDeptDAO` / `GormRoleDAO` / `GormUserRoleDAO` / `GormRoleDeptDAO` / `GormRolePermissionDAO` / `GormOrgInviteDAO` / 组织 `GormAuditLogDAO` |

`pkg/tenantdb`：`Resolver.DB(ctx) (*gorm.DB, error)` —— 从 ctx 取 orgId → LRU 查池 → miss 则按 `tenant_dsn_template` 建池（复用既有 gormprom + tracing plugin 注册链，指标 `webook_db_*` 不变）。**ctx 无 orgId 直接返错**，不给任何默认库兜底——写错库等于跨租户污染，宁可失败。

### 8.2 core 侧

`web/PermissionHandler` + `PlatformHandler`（只调 service + toVO）→ `service/GRPCPermissionService`（持 client + userRepo 聚合）→ 下游 gRPC；中间件 `internal/web/middleware/permission.go`（依赖 service 接口）。

### 8.3 Wire 变更

- **permission**：mysql（平台库）+ tenantdb.Resolver + redis + DAO + cache + repos + service + PermissionServer + grpcx server + registry 同步 hook（`permissionProviderSet`）；`integration/setup` wire 装配 + `integration/main.go` 锚。
- **core**：`permissionv1.PermissionServiceClient`（etcd）、`GRPCPermissionService`、两个 Handler、`RequirePermission` provider；`wire ./...` + `make wire` + `make verify`。

## 9. 服务拆分检查表（permission，8090/8091）

| 维度 | 落点 |
|------|------|
| 应用配置 | `permission/config/{local,dev,staging,prod,test}.yaml`：**`data.mysql.platform_dsn` + `tenant_dsn_template` + `tenant_pool`** + redis + grpc `:8091` + `otel.service_name=permission` |
| Wire / Dockerfile / CI | `wire.go` + regen；多阶段构建 context=`webook/`；`permission-ci.yml`（paths 互斥） |
| Prometheus / Grafana | `job=permission :8090` + rules；`alerting/permission.yml`（up/5xx/P99/goroutines）+ services-overview |
| Compose / Nginx | 服务定义 + healthcheck + core depends_on；HTTP 走 core BFF，无新 upstream |
| 部署脚本 / 变量 | `deploy.sh` + `.env.*` 的 `PERMISSION_IMAGE_TAG` / `APP_ENV` |
| 数据库 | `migrations/{platform,tenant}` 纳入 `make -f mk/db.mk`；开租户走 `new-tenant TENANT=<id>` |
| Metric / 文档 | `webook_*` 通用命名；`permission/CLAUDE.md` + CHANGELOG + 端口台账 |

> 发版：推 `webook-permission-v*` tag + 同步 `deploy/.env.prod.example` 的 `PERMISSION_IMAGE_TAG`。

## 10. 本轮不做

**范围边界**：内容域挂权限码（下期）· 岗位/用户组（P2，纯标签无权限语义）· 数据权限的内容域消费（本期只供数）· SSO/SCIM/计费订单（P2）· 登录日志/在线用户/强制下线（P2，属 core 认证域）· 多部门归属（单部门）· 前端动态路由（静态路由 + 码过滤，不做运行时 component 动态加载）· 多角色 UI（模型支持，UI 单选）· core 本地二级缓存 · 策略引擎。

**分库相关**：

- **自助创建组织（`POST /org`）移 P1** —— 需运行时 `CREATE DATABASE` + 跑迁移 + 跨库 provisioning 状态机。P0 只有 `org.id=1`（系统租户）与 `org.id=2`（默认业务租户），建库走 `make -f mk/db.mk new-tenant TENANT=2`。
- 租户库分片到多 MySQL 实例（当前单实例多库，`tenant_dsn_template` 已留出接缝）。
- 跨租户报表 / 全平台聚合查询（只用平台库汇总列）。
- 租户库的自动备份与按租户导出（运维话题，P2）。

上述每一项都在 §11 的演进路线里有明确落点，不是无限期搁置。

---

## 11. 渐进式演进路线

§6 任务拆分回答的是「本期怎么写完」，本节回答的是「这套权限系统随规模与业务怎么长」——两者维度不同，不可互相替代。

**能力不新增，只加深**：租户/成员/部门/角色/套餐/审计六项能力从阶段一就全部在线，后续阶段是把每项从基础版往深处推。**数据结构与契约全程一致**：权限点注册表（§3.7）、分库拓扑（§3.1）、gRPC 契约（§4.1）在阶段一定型，后续升级只增组件、换实现路径，**不迁移数据、不改契约**。可按当前处境直接选定某阶段落地，也可逐级推进。

### 11.1 阶段选型速查

| 阶段 | 什么时候进 | 能力深度 | 新增依赖 |
|------|-----------|---------|---------|
| **一 · 双面骨架** | 自己用，租户 ≤5 | 两面管理台基础版全上线；租户手工开库；26 权限点定型；审计只写不查 | MySQL 多库 · Redis · etcd |
| **二 · 可交付** | 开始有不是自己的租户 | 自助创建组织（provisioning 自动化 + 重试）；审计可查；邀请邮件；停用/越权兜底页；自定义角色 CRUD；Owner 转让 | 邮件服务 |
| **三 · 可负责** | 内容对公众可见的那一刻 | 平台内容治理 `platform:content:*`（举报队列/下架/限流/封号）；数据权限消费落地（组织内投稿审核流） | — |
| **四 · 可售卖 / 可进企业** | 开始收费 / 接企业客户 | 套餐计费与订单；租户运营看板；SSO(OIDC/SAML) + SCIM；敏感操作二人复核；登录日志/在线用户/强制下线 | 支付 · 企业 IdP |
| **五 · 可扩规模** | 租户数达数百，或单实例扛不住 | 租户库分片到多 MySQL 实例；core 本地二级缓存；跨租户报表走数仓；多级租户（仅当业务确需） | 多 MySQL 实例 · 数仓 |

> **阶段三排在收费之前，是有意的排序。** 公开内容平台没有举报下架能力是**合规风险**，而不能收费只是**收入延迟**——前者可能让整个产品停摆，后者不会。这条排序不因商业压力调整。

### 11.2 各阶段内容与局限

**阶段一 · 双面骨架**（= 本期 P0，§6 的 P1~P5 任务即此阶段）

目标：10 屏原型全部有真实接口支撑，两面管理台可用。

- 权限：26 个权限点定型（§3.7）；`RequirePermission` 收口 core；fail-closed
- 存储：平台库 + 租户库分库到位，表内无 `org_id`；迁移走 `mk/db.mk`
- 租户：手工 `make new-tenant`；`status=2 开通中` 状态机与重试接口先做出来（因为手工建库同样会半途失败）
- 审计：只写不查（`audit_log` 落库，查询页在阶段二）

**局限**（明说清楚，避免误判成完成态）：开租户要人工介入 · 邀请只能复制链接 · 数据权限只供数无消费方 · 内容域只注册权限点不挂路由 · 越权只有 403 没有友好兜底页。

**阶段二 · 可交付**

目标：能把租户交给不是自己的人用。

- 自助创建组织：把阶段一的手工 provisioning 自动化（建库 → 迁移 → 种子 → 双写索引 → 置 `status=1`），失败停在 `status=2` 且可重试
- 邀请触达：接邮件服务，`org_invite` 的链接从「手工复制」变成「自动发出」
- 审计查询页 + 停用/越权/开通中三种兜底页
- 自定义角色 CRUD（`role:crud`）与 Owner 转让

这一阶段不加任何新的存储或契约，全是把阶段一留的接缝接上。

**阶段三 · 可负责**

目标：对公众内容负得起责任，以及让数据权限真正生效。

- `platform:content:*`：举报队列 / 下架 / 限流 / 封号。机制完全复用系统租户 + Platform 套餐，**不需要新的权限机制**——这正是「两面共用一套 RBAC」在阶段一就定下的红利
- 数据权限消费：组织内投稿审核流按 `data_scope` 过滤「我能看见哪些同事的稿子」。注入形态（ctx vs DAO helper）在这一阶段定，**但不得越界到读者路径**（§1.2 铁律 2）

**阶段四 · 可售卖 / 可进企业**

目标：能收钱，能过企业采购。

- 套餐计费与订单：套餐已是功能边界的载体，此处只加「钱」的维度，不动权限模型
- SSO(OIDC/SAML) + SCIM：身份来源外置，`org_member` 从「邀请产生」变为「同步产生」，权限判定链路不变
- 敏感操作二人复核、登录日志 / 在线用户 / 强制下线（后三项属 core 认证域）

**阶段五 · 可扩规模**

目标：租户数或流量超出单实例。

- 租户库分片：`tenant_dsn_template` 从 string 换成分片规则表，改动收在 `tenantdb.Resolver` 内部，**DAO 与表结构一行不动**（接缝在 §3.8 已留）
- core 本地二级缓存：热路径再省一跳 gRPC
- 跨租户报表走数仓：平台库汇总列扛不住复杂分析时
- 多级租户（集团→子公司）：**默认不做**，开之前必须先回答「子租户是否共享套餐/成员/内容」（§4.3）

可选阶段，多数情况停在三或四即可。

### 11.3 关键改进优先级与落点

| 改进项 | 优先级 | 落在阶段 |
|--------|--------|---------|
| provisioning 状态机 + 重试 | 高（手工建库也会失败） | 一（可重试）→ 二（自助触发） |
| 内容治理 `platform:content:*` | **高（合规）** | 三 |
| 审计查询 | 高 | 一（只写）→ 二（可查） |
| 邀请触达（邮件） | 中 | 二 |
| 兜底页（403 / 停用 / 开通中） | 中 | 二 |
| 数据权限消费 | 中 | 三 |
| 套餐计费 / 订单 | 业务驱动 | 四 |
| SSO / SCIM | 客户驱动 | 四 |
| 租户库分片 | 规模驱动 | 五 |
| core 本地二级缓存 | 规模驱动 | 五 |
| 多级租户 | 业务驱动（默认不做） | 五 |

### 11.4 阶段间关系

```
一 双面骨架（MySQL 多库 + Redis + etcd，26 权限点与契约定型）
  │ 要交给别人用 → 自助开通 / 触达 / 可查可兜底
二 可交付（+邮件，provisioning 自动化 / 审计查询 / 兜底页 / role:crud）
  │ 内容已对公众可见 → 必须能下架、能追责
三 可负责（platform:content:* 治理 / 数据权限消费）      ← 合规底线，不可跳
  │ 要收钱、要进企业采购
四 可售卖·可进企业（+支付+IdP，计费 / SSO / SCIM / 二人复核）
  │ 租户数或流量超出单实例
五 可扩规模（+多实例+数仓，分片 / 二级缓存 / 跨租户报表）
```

### 11.5 核心原则

- **契约先于能力**：权限点注册表与 gRPC 契约在阶段一定死，后续只加权限点、不改形状。新增管理能力的唯一姿势是「注册权限点 + 挂中间件」，**不得为任何能力开特殊分支**——平台侧当初就是这样并进来的。
- **存储结构全程一致**：分库拓扑与库内表结构阶段一定型。阶段五的分片是 `Resolver` 解析规则变更，不是数据迁移。
- **合规先于收入**：阶段三不因商业压力后置（理由见 §11.1 注）。
- **两条路径永不合流**：管理面 fail-closed、读者路径不接入权限服务，这条约束贯穿全部阶段，任何阶段的新增能力都不得违反 §1.2 两条铁律。
- **可停在任意阶段**：每个阶段都是完整可上线单元，按当前处境选定即可，不必为了「架构完整」提前做后面的阶段。
