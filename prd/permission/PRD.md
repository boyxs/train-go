# SaaS 权限系统（permission）— 产品需求文档

> **一句话**：给小微书补上组织维度的权限地基——谁（成员/部门）在哪个组织以什么身份（角色）在什么范围（数据权限）能做什么（权限点），组织能用什么由套餐决定，一切授权变更可追溯。
>
> **两个面**：①租户侧「组织设置」（组织/成员/部门/角色/权限矩阵/数据权限/审计）②平台运营侧「平台管理」（租户/套餐/菜单权限点/平台审计）。两面**共用同一套 RBAC 机制、零特殊分支**。
>
> **一条主张**：权限点注册制 + 菜单化管理——任何服务「注册权限点 + 挂中间件」即可接入鉴权，权限系统本身不认识任何具体业务。
>
> 原型：`prototypes/01~10-*.png` · pen 源：`permission.pen` · 架构：`ARCHITECTURE.md`

---

## 1. 模块概述

### 1.1 为什么现在做

| 现状 | 缺什么 |
|------|--------|
| 用户体系是平台全局单角色，无组织概念 | 团队协作与商业化分层（套餐）都没有承载物 |
| 管理类操作没有权限收口 | 想扩任何管理面都缺鉴权地基，只能在业务里散写判断 |
| 平台自身也需要运营面（开通/禁用租户、控制功能边界） | 若为运营面另造一套机制，等于同一件事写两遍 |

### 1.2 组织的定位（决定后续一切）

**组织 = 共管的对外发布主体，不是围墙花园。**

组织解决的是「多人共管一个对外账号 + 投稿审核流」，**不改变内容的对外公开性**。套餐卖的是**协作能力与席位**，不是「让内容看不见」。

这个定位不是风格偏好，是被已有事实逼出来的结论：小微书的内容分发（关注流写扩散、热榜、全文检索）全部建在**公开内容池**之上。若组织默认把内容围起来，这些已建成的能力对新内容整体失效——等于用权限系统废掉分发系统。

由此，权限拆成**两条正交轴**，本模块**只做轴 B**：

| 轴 | 管什么 | 存在哪 | 判定方式 | 不可达时 |
|----|--------|--------|---------|---------|
| **A · 发布域** | 内容对谁可见（私密 / 组织内 / 全站公开，默认全站公开） | 内容自身字段（**下期引入**） | 单字段比较 | 必须能继续读 |
| **B · 操作权限** | 谁能写 / 删 / 审 / 管 | RBAC（本模块） | ∪(角色) ∩ 套餐 | **fail-closed 拒绝** |

两轴**不得相交**。两条铁律与其推导见 `ARCHITECTURE.md §1.2`：读者路径永不查 permission 服务；`data_scope` 只服务组织内管理视图。

### 1.3 可复用的既有能力

| 已有 | 本模块怎么用 |
|------|------------|
| 用户注册/登录 + JWT（`x-access-token`/`x-refresh-token`） | 在其上叠加租户上下文，不改认证 |
| 用户资料体系（uid/昵称/头像） | 成员列表由 core BFF 批量聚合，permission 只存 uid |
| 统一响应 `{code,msg,data}` + Gin 中间件链 | 权限中间件按既有模式挂接 |

### 1.4 交付范围（全部待建）

**租户侧**

- ⬜ 组织：我的组织 / 切换（**自助创建移 P1**，见 §4）
- ⬜ 成员管理：列表（含部门）/ 邀请 / 调整角色 / 调整部门 / 禁用 / 移除
- ⬜ 部门管理：部门树 CRUD（≤5 层）+ 成员归属
- ⬜ 角色：4 个预置系统角色 + 自定义角色；**功能权限矩阵 + 数据权限范围**
- ⬜ 审计日志（P1）

**平台运营侧（系统租户 org=1）**

- ⬜ 租户管理：开通 / 换套餐续期 / 禁用启用 / 列表检索
- ⬜ 租户套餐：套餐 CRUD + 套餐×权限点矩阵（套餐 = 租户功能边界）
- ⬜ 菜单/权限点管理：树形管理（目录/菜单可视化管理，按钮型代码注册 + UI 管展示）
- ⬜ 平台审计（复用审计能力，记在系统租户下）

> **能力不新增，只加深**：上面六项能力（租户/成员/部门/角色/套餐/审计）从本期就全部在线，后续不是「加能力」而是「把每项推深」。本期 = 演进路线的**阶段一**，P1 ≈ 阶段二，P2 的各项分别落在阶段三/四/五——**每项都有明确落点，不是无限期搁置**。完整路线（含各阶段的局限、改进优先级、阶段间触发条件）见 `ARCHITECTURE.md §11`。

---

## 2. 页面清单

租户侧挂「组织设置」布局（左导航：成员/部门/角色/审计/组织信息）；平台侧挂「平台管理」布局（仅系统租户成员可见入口，左导航：租户/套餐/菜单/平台审计）。移动端租户侧收横滑 Tab，平台后台桌面优先（移动 P2）。

| # | 页面 | 路由 | 权限码 | 原型 |
|---|------|------|--------|------|
| 1 | 成员管理 | `/org/members` | `member:view` | 01-成员管理.png |
| 2 | 邀请成员（弹窗） | `/org/members` 弹层 | `member:invite` | 02-邀请成员弹窗.png |
| 3 | 角色管理 | `/org/roles` | `role:view` | 03-角色管理.png |
| 4 | 角色权限配置（功能矩阵 + 数据权限） | `/org/roles/[id]` | `role:matrix`（系统角色只读） | 04-角色权限配置.png |
| 5 | 审计日志 | `/org/audit` | `audit:view` | 05-审计日志.png |
| 6 | 成员管理（移动端 `<768px`） | 同 1 | 同 1 | 06-成员管理-移动.png |
| 7 | 部门管理 | `/org/depts` | `dept:view` | 07-部门管理.png |
| 8 | 租户管理（平台） | `/platform/tenants` | `platform:tenant:view` | 08-租户管理.png |
| 9 | 租户套餐（平台） | `/platform/plans` | `platform:plan:view` | 09-租户套餐.png |
| 10 | 菜单/权限点管理（平台） | `/platform/menus` | `platform:menu:view` | 10-菜单管理.png |
| — | 组织信息 | `/org/settings` | `org:view` | 无独立原型（左导航已体现） |
| — | 平台审计 | `/platform/audit` | `platform:audit:view` | 复用 05 样式 |
| — | 组织切换器（含「平台管理」入口） | Header 全局 | 登录 | 体现在 01/08 |
| — | 403 / 租户停用兜底页 | 越权直访 | — | P1，无独立原型 |

---

## 3. API 接口

统一 `{code,msg,data}`；租户上下文经 `x-org-id`（平台侧固定 `1`）；分页用 POST。

### 3.1 租户侧（18 个）

| Method | 路径 | 说明 | 权限码 |
|--------|------|------|--------|
| POST | `/org` | 自助创建组织（默认 Free），创建者成为 Owner —— **P1**，需运行时建库 + provisioning 状态机 | JWT（≤3 个/人） |
| GET | `/org/list` | 我加入的组织（含 planCode、是否平台成员标识） | JWT |
| POST | `/org/member/list` | 成员分页 `{page,size,q,roleId,deptId,status}` | `member:view` |
| POST | `/org/member/invite` | 批量邮箱邀请 `{emails[]≤20, roleId, deptId?}` | `member:invite` |
| POST | `/org/invite/accept` | 受邀接受 `{token}`（幂等） | JWT |
| PUT | `/org/member/:id/roles` | 调整角色 `{roleIds[]≥1}` | `member:manage` |
| PUT | `/org/member/:id/dept` | 调整部门 `{deptId}`（0=未分配） | `member:manage` |
| PUT | `/org/member/:id/status` | 启用 / 禁用 | `member:manage` |
| DELETE | `/org/member/:id` | 移除成员 | `member:remove` |
| GET | `/org/dept/tree` | 部门树（含各部门成员数） | `dept:view` |
| POST/PUT/DELETE | `/org/dept[/:id]` | 部门 CRUD `{parentId,name≤20,sort}`；有成员/子部门禁删 | `dept:manage` |
| GET | `/org/role/list` | 角色列表（成员数、系统/自定义） | `role:view` |
| POST/PUT/DELETE | `/org/role[/:id]` | 自定义角色 CRUD（≤20/org，绑定禁删）（P1） | `role:crud` |
| GET | `/org/role/:id/permissions` | 角色配置回显 `{codes[],dataScope,deptIds[]}` | `role:view` |
| PUT | `/org/role/:id/permissions` | 保存 `{codes[],dataScope:1..5,deptIds[]}`（系统角色 403；codes ⊆ 套餐） | `role:matrix` |
| GET | `/permission/tree` | 当前租户可见权限树（**已按套餐裁剪**，配矩阵用） | JWT |
| GET | `/org/member/me/permissions` | 我的 `{roleCodes[],permCodes[],dataScope,deptIds[],menus[]}`（前端渲染源） | JWT + `x-org-id` |
| POST | `/org/audit/list` | 审计分页（P1） | `audit:view` |

### 3.2 平台侧（12 个）

| Method | 路径 | 说明 | 权限码 |
|--------|------|------|--------|
| POST | `/platform/tenant/list` | 租户分页 `{page,size,q,planId,status}` | `platform:tenant:view` |
| POST | `/platform/tenant` | 开通租户 `{name,ownerEmail,planId,expiresAt}`（owner 未注册则挂邀请） | `platform:tenant:manage` |
| PUT | `/platform/tenant/:id/plan` | 换套餐 / 续期 `{planId,expiresAt}`（0=永久） | `platform:tenant:manage` |
| PUT | `/platform/tenant/:id/status` | 禁用 / 启用（禁用 = 全员即时 403） | `platform:tenant:manage` |
| POST | `/platform/tenant/:id/retry` | **重试 provisioning**（status=2 卡住的租户） | `platform:tenant:manage` |
| GET | `/platform/plan/list` | 套餐列表（含绑定租户数） | `platform:plan:view` |
| POST/PUT/DELETE | `/platform/plan[/:id]` | 套餐 CRUD `{name≤20,memberLimit,remark}`；绑定租户禁删 | `platform:plan:manage` |
| GET | `/platform/plan/:id/permissions` | 套餐权限点集合 | `platform:plan:view` |
| PUT | `/platform/plan/:id/permissions` | 保存套餐矩阵 `{codes[]}`（`platform:*` 仅 Platform 套餐可含） | `platform:plan:manage` |
| GET | `/platform/menu/tree` | 全量菜单/权限点树（含隐藏） | `platform:menu:view` |
| POST/PUT/DELETE | `/platform/menu[/:id]` | 目录/菜单全字段可管；按钮型仅展示字段；有子节点/被套餐引用禁删 | `platform:menu:manage` |
| POST | `/platform/audit/list` | 平台审计 | `platform:audit:view` |

### 3.3 鉴权失败语义

| 场景 | 返回 |
|------|------|
| 未登录 | `401` |
| 非该组织成员 / 成员被禁用 | `403 ORG_FORBIDDEN` |
| 租户被禁用 / 已过期 | `403 TENANT_DISABLED` / `403 TENANT_EXPIRED` |
| 租户仍在开通中（status=2） | `403 TENANT_PROVISIONING` |
| 缺权限码 | `403 PERMISSION_DENIED` |

> 完整错误码表（含保护规则类）见 `ARCHITECTURE.md §4.2`。接口变更前后端同步。

---

## 4. 用户故事

### P0 — 核心路径

| 角色 | 操作 | 价值 |
|------|------|------|
| 用户 | 多组织切换（P0 只有系统租户 org=1 + 默认业务租户 org=2） | 进入自己所属空间 |
| Owner/Admin | 邀请成员、调整角色/部门、禁用/移除 | 团队治理 |
| Owner/Admin | 维护部门树，把成员挂到部门 | 组织结构化 |
| Admin | 给角色配功能权限矩阵 + 数据权限范围 | 精细授权 |
| 成员 | 只看到 套餐∩角色 允许的菜单/按钮 | 界面即权限 |
| 平台运营 | 开通租户、指定套餐与有效期 | 商业化管控 |
| 平台运营 | 禁用违规租户（全员即时失效） | 平台治理 |
| 平台运营 | 看到开通中/开通失败的租户并重试 | 半成品租户不会静默卡死 |
| 系统 | API 层按 套餐∩角色 拦截（403），fail-closed | 安全兜底 |

### P1 — 首版应有

| 角色 | 操作 | 价值 |
|------|------|------|
| 用户 | **自助创建组织**（Free 套餐）成为 Owner | 零门槛开团队空间（需 provisioning 状态机，故从 P0 下调） |
| 平台运营 | 新建/编辑套餐并配功能边界；给租户换套餐/续期 | 套餐化售卖 |
| 平台超管 | 菜单管理：调整目录/菜单可见性、排序、图标 | 运营自助 |
| Admin | 自定义角色 CRUD（`role:crud`）；审计日志查询 | 精细化 + 可追溯 |
| Owner | 转让所有权 | 组织生命周期 |
| 成员 | 越权 / 租户过期看到明确兜底页 | 明确反馈 |

### P2 — 后续迭代

| 角色 | 操作 | 价值 |
|------|------|------|
| Admin | 岗位（纯标签无权限语义）、用户组 | 大团队补充维度 |
| 企业 | SSO（OIDC/SAML）/ SCIM 同步 | 企业集成 |
| 平台 | 套餐计费订单、租户运营看板、登录日志/在线用户/强制下线 | 商业化闭环 + 账号安全 |
| 平台 | 内容治理（举报队列/下架/限流/封号，`platform:content:*`） | 公开内容平台的合规能力 |
| 系统 | 敏感操作二人复核 | 高危动作管控 |

---

## 5. 数据模型

> 细化（列/索引/约束）见 `ARCHITECTURE.md §3`。时间列一律 bigint 毫秒；硬删风格 + `status` 位 + 审计留痕。

### 5.1 存储拓扑：每租户一个独立数据库

```
webook              内容主库 —— C 端公共池（文章/评论/互动/关注/标签/用户），permission 不碰
webook_platform     平台库   —— 1 个，超管的地盘 + 两张跨租户索引表
webook_tenant_<n>   租户库   —— N 个（P0 只有 tenant_2），表内一律无 org_id
```

**收益**：租户私有表在自己库里，**没有 `org_id` 列可漏**——从此不存在「忘写 `WHERE org_id=?` 导致跨租户泄漏」这一整类 bug。

**代价**（五项，全部有对策，见 `ARCHITECTURE.md §3.4`）：需要两张跨库索引表 · 跨库无事务 · 系统角色每库一份 · 菜单只能废弃不能物理删 · 连接池数量受 MySQL 上限约束。

DDL 走 golang-migrate（`webook/migrations/`），`make -f mk/db.mk up` 一键升全部库。

### 5.2 平台库 `webook_platform`（7 表）

| 表 | 职责 | 关键点 |
|----|------|--------|
| `org` | 租户 | `plan_id` · `expires_at`(0=永久) · **`status`(2 开通中 / 1 正常 / 0 禁用)** · `member_count` |
| `plan` | 套餐 | name · code · `member_limit` · status · remark；种子 Free/Pro/Enterprise/Platform |
| `plan_permission` | 套餐边界 | uk(plan_id, permission_code) |
| `permission` | 菜单/权限点树（全局定义，租户不可改） | code 唯一 · `parent_id` · type(dir/menu/button) · path/icon/visible/sort · status；**代码管语义、DB 管展示** |
| `org_member_index` | uid → org 反查（「我加入的组织」） | uk(uid, org_id)；分库后跨库反查的**必需**索引表 |
| `org_invite_index` | token → org 路由 | uni(token)；`/org/invite/accept` 只带 token，没它不知道去哪个租户库 |
| `audit_log` | 平台动作审计（P1） | operator_uid · action · target · detail · ip |

### 5.3 租户库 `webook_tenant_<n>`（8 表 × N，表内一律无 `org_id`）

| 表 | 职责 | 关键点 |
|----|------|--------|
| `org_member` | 成员关系 | `dept_id`(0=未分配)；uk(uid) |
| `dept` | 部门树 | parent_id · name · sort · 层级≤5；uk(parent_id, name) |
| `role` | 角色 | code · type · **`data_scope`**(1全部/2自定义/3本部门/4本部门及以下/5仅本人)；uk(code)。**4 个系统角色由开库种子写入，每库一份** |
| `user_role` | 成员↔角色 | 多角色取并集；uk(uid, role_id) |
| `role_dept` | 自定义数据范围 | data_scope=2 时的 role↔dept 集合 |
| `role_permission` | 角色矩阵 | uk(role_id, permission_code)；`permission_code` 跨库引用平台库 → 菜单只废弃不物理删 |
| `org_invite` | 邀请 | token 唯一 · 72h · status |
| `audit_log` | 组织动作审计（P1） | operator_uid · action · target · detail · ip |

### 5.4 权限计算语义

**有效权限 = ∪(成员各角色权限) ∩ 套餐权限**，且租户 `status=1` 且未过期。

- **套餐降级不物理清角色矩阵**：`role_permission` 原样保留，只在 `∩` 时被裁剪，升回套餐自动恢复。这样做的理由是**降级要可逆**——若降级即删数据，客户升回来得重配一遍矩阵，而运营改错套餐是常见操作。
- **多角色数据权限取最宽**（1 > 4 > 3 > 2 > 5）：多角色的语义是能力叠加，取最窄会让加一个角色反而变少权限，违反直觉。
- **角色是集合不是层级**：无角色继承（RBAC0 + 数据范围约束），多角色靠并集表达，不引入祖先链求解。

### 5.5 预置角色与套餐

| 角色 | 默认权限 | 数据权限 |
|------|---------|---------|
| Owner | 全部（含 `org:manage` 转让/解散） | 全部 |
| Admin | 除 `org:manage` 外全部管理面 | 全部 |
| Editor | 内容域读写（`article:*`，本期只注册不挂路由） | 本部门及以下 |
| Viewer | 内容域只读 | 仅本人 |

| 套餐 | 边界 | 成员上限 |
|------|------|---------|
| Free | 成员 / 角色查看与配矩阵（`role:matrix`）/ 组织信息；**无部门、无审计、无 `role:crud`** | 10 |
| Pro | 租户侧全功能（含 `role:crud`、部门、审计） | 200 |
| Enterprise | 租户侧全功能（+ 未来 SSO） | 500 |
| Platform | 全功能 + `platform:*`（仅系统租户绑定，不可分配给普通租户） | — |

> **`role:matrix` 与 `role:crud` 必须是两个码**：Free 的边界是「能配现有角色的权限，但不能造新角色」。若两件事共用一个码，这条边界在套餐矩阵里根本无法表达。

---

## 6. 用户流程

### 6.1 租户开通（双通道 + 统一 provisioning）

```
自助（P1）：用户 → 组织切换器「创建组织」 → 默认 Free/10 人 → 成为 Owner
运营：平台后台「开通租户」 → 填名称 + Owner 邮箱 + 套餐 + 有效期
  ├─ 邮箱已注册 → 直接建 org + 授 Owner
  └─ 未注册     → 挂邀请，注册接受后生效

两通道共用同一段 provisioning（P0 手工执行，P1 才自动化）：
  平台库插 org(status=2 开通中)
    → CREATE DATABASE webook_tenant_<id>
    → 跑 migrations/tenant（建表 + 4 系统角色种子）
    → 租户库插 Owner 的 org_member / user_role
    → 平台库写 org_member_index
    → org.status=1 正常
  ├─ 任一步失败 → status 停在 2，该租户全接口 403 TENANT_PROVISIONING
  │              超管在租户列表看到「开通中」并可「重试」（整段幂等）
  └─ P0 手工：make -f mk/db.mk new-tenant TENANT=<id>
```

### 6.2 配置角色（功能 + 数据权限）

```
角色管理 → 角色权限配置页
  ├─ 功能权限：**树形勾选**（目录 → 菜单 → 按钮 三层缩进 + 三态级联 + 展开收起）
  │            仅展示套餐内的点；租户侧共 16 个可授予权限点
  │            三态：全选 / 半选（自身已授予但按钮未全给，或 dir 后代部分授予）/ 未选
  │            ⚠️ 目录（dir）节点勾选只是「全选本组」的操作入口，**不产生授权记录**
  │            服务端保存时：父级补全 + 剔除 dir:* + ∩ 套餐 → ARCHITECTURE.md §4.3
  ├─ 数据权限：单选 全部/自定义/本部门/本部门及以下/仅本人；选「自定义」展开部门树多选
  ├─ 系统角色 → 整页只读锁定
  └─ 保存 → 二次确认（影响 N 名成员）→ 相关成员权限缓存精确失效（≤5s 生效）
```

### 6.3 套餐管控（平台）

```
套餐管理 → 选/建套餐 → 勾选功能边界 → 保存 → 绑定该套餐的所有租户即时生效（∩ 裁剪）
租户管理 → 换套餐 / 续期 / 禁用 / 重试开通
  ├─ 禁用 / 过期 → 该租户全员权限查询返回租户态 → 全接口 403 + 前端兜底页
  └─ 恢复 / 续期 → 即时恢复（角色矩阵数据从未被清）
```

### 6.4 鉴权链路（系统）

```
请求 → JWT(401) → RequirePermission(code)：
  uid + x-org-id → 查有效权限（缓存优先）
  ├─ 三重校验：成员在且正常 → 租户正常且未过期 → code ∈ (∪角色 ∩ 套餐)
  ├─ 数据权限：响应附 dataScope + deptIds，**组织内管理视图**查询按 scope 拼过滤（下期）
  │            ↳ 读者路径（文章/feed/搜索/热榜）不挂本中间件、不带 x-org-id、不消费 scope
  └─ permission 服务不可达 → 403（fail-closed，仅管理面）
```

---

## 7. 设计规范

全局以 `webook-fe/.claude/rules/design-tokens.md` 为真相源，本模块补充以下三组。

### 7.1 徽章与状态色

| 类别 | 取值（底色 / 字色） |
|------|-------------------|
| 角色徽章 | Owner `#F0FDFA`/`#0D9488` · Admin `#DBEAFE`/`#2563EB` · Editor `#FFFBEB`/`#D97706` · Viewer `#F3F4F6`/`#6B7280` · 自定义 `#E0E7FF`/`#6366F1` |
| 成员状态 | 正常 `#F0FDF4`/`#22C55E` · 已禁用 `#F3F4F6`/`#9CA3AF` · 待接受 `#FFFBEB`/`#D97706` |
| 套餐徽章 | Free `#F3F4F6`/`#6B7280` · Pro `#DBEAFE`/`#2563EB` · Enterprise `#E0E7FF`/`#6366F1` · Platform `#F0FDFA`/`#0D9488` |
| 租户状态 | 正常 / 已禁用 同成员状态 · 已过期 `#FFFBEB`/`#D97706` · **开通中 `#EFF6FF`/`#2563EB`** |
| 菜单类型徽章 | 目录 `#F3F4F6`/`#6B7280` · 菜单 `#F0FDFA`/`#0D9488` · 按钮 `#E0E7FF`/`#6366F1` |

> 「开通中」用蓝系表示「进行中」，与 正常绿 / 禁用灰 / 过期琥珀 四态一眼可分。它与 Pro 套餐徽章同为蓝系但位于不同列，且底色更浅（`#EFF6FF` vs `#DBEAFE`）。

### 7.2 管理面组件

- Table 白卡 r12，表头 `#F9FAFB` 12/600，行高 56（租户表 60）
- 树形表格：子级行左缩进 24px/层 + chevron 展开符；部门树选中项浅 teal 底
- 平台管理布局与组织设置同构（左导航 200px），Header 组织切换器处显示「平台管理」标识
- 权限矩阵：模块卡片 + 复选框网格，卡头带「N/M 项」计数与模块级全选（半选态用 minus 图标）

### 7.3 交互

- 破坏性操作 Modal 二次确认（danger 主按钮）
- 系统角色页整页只读，标锁 icon
- 加载 skeleton、空态带引导、错误态可重试（5 态齐）
- 权限不足的按钮**不渲染**（不是禁用），菜单同理

---

## 8. 边界与约束

| 维度 | 约束 |
|------|------|
| 租户 | **每租户一独立库**；自助创建 ≤3 个/人（P1）；成员上限 = 套餐 `member_limit`（Free 10 / Pro 200 / Ent 500）；禁用或过期 → 全员即时 403 |
| 分库 | 租户库表内无 `org_id`；跨租户反查只走平台库两张索引表；跨库无事务（配额与成员分两段 + 补偿）；菜单只废弃不物理删 |
| 套餐 | 绑定租户的套餐禁删；`platform:*` 仅 Platform 套餐可含；换套餐/改矩阵即时生效（∩ 裁剪，不清角色数据） |
| 部门 | 层级 ≤5；同级同名唯一；有成员或子部门禁删；成员单部门归属（多部门 P2） |
| 数据权限 | 5 档；多角色取最宽；本期只**供数**（scope + deptIds），消费方下期；**仅服务组织内管理视图，永不参与读者可见性判定** |
| Owner 保护 | Owner 唯一；不可被移除/禁用/改角色；转让 P1；不能移除自己 |
| 分级管理 | Admin 不可操作 Owner；仅 Owner 授/撤 Admin；禁自操作（防把自己锁死） |
| 系统角色/菜单 | 系统角色矩阵只读；按钮型权限点新增走代码注册（UI 只管展示字段），目录/菜单可 UI 全管；被引用节点禁删 |
| 自定义角色 | ≤20/org；名称 ≤20 字符；绑定成员禁删；需 `role:crud`（Pro 起） |
| 邀请 | 单次 ≤20 邮箱；72h 过期；同邮箱 pending 唯一（重发 = 刷新 token）；接受时套餐满员则失败提示 |
| 权限生效 | 角色/矩阵/成员变更 ≤5s（精确失效）；套餐/租户级变更 ≤5s（版本号批量失效） |
| 审计 | 只记管理动作；平台动作记系统租户；保留 180 天（P1） |
| 分页/多端 | pageSize ≤50；租户侧响应式，平台后台桌面优先（移动 P2） |

---

## 9. 验收标准

**AC1 · 自助创建（P1）**：Given 登录用户 When 创建组织 Then 库 `webook_tenant_<新 id>` 建好并跑完迁移、成为 Owner、套餐 = Free、上限 10 人、部门/审计菜单不可见；provisioning 中途失败则 `org.status` 停在 2、接口返 `TENANT_PROVISIONING`、超管可重试且幂等

**AC2 · 邀请成员**：Given Admin When 输入 2 邮箱 + 角色 Editor + 部门「内容部」发送 Then 生成 pending（72h）；接受后成员列表出现，角色/部门正确

**AC3 · API 越权兜底**：Given Viewer When 直调 `PUT /org/role/:id/permissions` Then `403 PERMISSION_DENIED`，数据无变更

**AC4 · 权限变更即时生效**：Given Editor 在线 When Admin 改其为 Viewer Then ≤5s 其写入口消失、写接口 403

**AC5 · 功能 + 数据权限矩阵**：Given Admin 配置「实习编辑」 When 勾 `article:view` + dataScope = 仅本人 保存 Then 该角色成员菜单只剩对应项，且**组织内管理视图**查询仅返回本人数据（消费方接入后；C 端读者可见性不受影响）；系统角色页只读

**AC6 · 保护规则**：Given Admin When 对 Owner 操作 / 移除自己 Then 按钮禁用或 403

**AC7 · 审计（P1）**：Given Admin 移除成员 When 查审计 Then 首条含 操作人 / `member.remove` / 对象 / 时间 / IP

**AC8 · 邀请过期**：Given 邀请超 72h When 打开链接 Then 失效页；列表可重发

**AC9 · 套餐裁剪可逆**：Given 租户 Pro→Free When 平台改套餐 Then ≤5s 该租户全员部门/审计菜单消失、对应接口 403；**角色矩阵数据未被清除，升回 Pro 自动恢复原样**

**AC10 · 租户禁用/过期**：Given 平台禁用租户（或到期） When 该租户任意成员访问任意组织接口 Then `403 TENANT_DISABLED` / `TENANT_EXPIRED` + 前端兜底页；启用/续期后恢复

**AC11 · 部门树**：Given Admin When 在「内容部」下建「编辑组」并把成员移入 Then 树与成员数正确；删除有成员的部门被拒绝

**AC12 · 菜单管理**：Given 平台超管 When 隐藏「审计日志」菜单（visible=0） Then 所有租户前端该菜单消失；按钮型点在 UI 新增被引导走代码注册

**AC13 · 套餐边界可表达**：Given Free 租户的 Admin When 打开角色管理 Then 能进「配置权限矩阵」（`role:matrix`），但「新建角色」入口不可见、直调 `POST /org/role` 返 403（`role:crud` 不在 Free 套餐内）

---

## 10. 决策台账

### 10.1 已定案（含理由）

| 决策 | 结论 | 为什么 |
|------|------|--------|
| 平台侧机制 | 系统租户 `org.id=1` + Platform 套餐 | 平台与租户共用一套 RBAC、零特殊分支——为运营面另造机制等于同一件事写两遍 |
| 组织定位 | 共管的对外发布主体，内容默认全站公开 | 已建成的分发能力（关注流/热榜/检索）建在公开池上，围墙会让它们对新内容整体失效 |
| 权限双轴 | 发布域（下期）与操作权限（本期）不相交 | 两者失败策略相反：管理面可 fail-closed，读者路径不可 |
| 套餐语义 | `∩` 裁剪，不物理清角色矩阵 | 降级必须可逆；运营改错套餐是常见操作 |
| 菜单管理边界 | 代码管语义 / DB 管展示；目录菜单可 UI 全管、按钮走代码注册 | 权限码是代码契约，UI 能造码就会造出无人实现的死码 |
| RBAC 代际 | RBAC0 + 数据范围约束（无角色继承） | 多角色并集已够用；继承会引入祖先链求解与环检测，收益不抵复杂度 |
| 树形 vs 平铺 | 部门/菜单走树；角色/租户/权限矩阵走平铺 | 只有真正有父子的数据才配树；角色是集合、租户之间无父子 |
| 存储隔离 | database-per-tenant（平台库 1 + 租户库 N + 内容公共池） | 消灭「漏写 `WHERE org_id`」整类泄漏；代价五项均有对策 |
| DDL 管理 | golang-migrate + `make -f mk/db.mk` | 分库后一次改表要在 N 个库执行，需要版本与顺序保证 |
| `role:manage` 拆分 | 拆成 `role:matrix` + `role:crud`（26 个权限点） | Free 的边界是「能配现有角色、不能造新角色」，共用一个码表达不出来 |
| 目录型权限点的 code | 约定 `dir:<module>`，永不参与鉴权，菜单页灰显 | `permission.code` 是唯一非空键，必须有值；显示 `—` 会让超管以为不存在 |
| 多级租户 | 本期不做 | 需重定义权限/套餐继承、跨租户可见性、成员穿透，并把鉴权热路径改成沿祖先链求解 |

### 10.2 未决项

每项都标了落在演进路线的哪个阶段（阶段定义见 `ARCHITECTURE.md §11`），避免变成无限期待办。

| 项 | 状态 | 落点 | 说明 |
|----|------|------|------|
| org 级批量失效实现 | ⬜ | 阶段一 | 版本号方案 vs scan DEL —— 见 `ARCHITECTURE.md §3.6`（已倾向版本号，本期内定） |
| 开通租户时 Owner 未注册 | ⬜ | 阶段一 | 挂邀请 vs 先建占位账号（倾向挂邀请，避免产生无人认领的账号） |
| 邀请触达 | ⬜ | 阶段二 | 无邮件基础设施，本期走「复制邀请链接」，接邮件服务时改为自动发出 |
| 数据权限消费形态 | 🟡 | 阶段三 | **消费范围已定**（只服务组织内管理视图）；注入形态（ctx 注入 vs 统一 DAO 过滤 helper）留消费方接入期定 |
| 平台内容治理 | ⬜ | **阶段三** | `platform:content:*`（举报队列/下架/限流/封号），机制复用系统租户 + Platform 套餐。**排在收费之前**——公开内容平台缺下架能力是合规风险，不能收费只是收入延迟 |
| 岗位（post） | ⬜ | 阶段四 | 纯标签无权限语义，表结构预研不建 |
| 多级租户 | ⬜ | 阶段五 | 默认不做；开之前先回答「子租户是否共享套餐/成员/内容」 |

---

## 11. 原型同步

### 11.1 产物清单

| 产物 | 路径 | pen frame id |
|------|------|--------------|
| PRD / 架构 | `PRD.md` · `ARCHITECTURE.md` | — |
| 原型 pen 源 | `permission.pen` | — |
| 01 成员管理 | `prototypes/01-成员管理.png` | `C3TJ9` |
| 02 邀请成员弹窗 | `prototypes/02-邀请成员弹窗.png` | `CrEH4` |
| 03 角色管理 | `prototypes/03-角色管理.png` | `A0qEXt` |
| 04 角色权限配置 | `prototypes/04-角色权限配置.png` | `E6yXi` |
| 05 审计日志 | `prototypes/05-审计日志.png` | `bMLL0` |
| 06 成员管理（移动） | `prototypes/06-成员管理-移动.png` | `ZBq7Q` |
| 07 部门管理 | `prototypes/07-部门管理.png` | `Lle6B` |
| 08 租户管理（平台） | `prototypes/08-租户管理.png` | `n7sW5` |
| 09 租户套餐（平台） | `prototypes/09-租户套餐.png` | `Sljt6` |
| 10 菜单管理（平台） | `prototypes/10-菜单管理.png` | `ibUgH` |

### 11.2 各屏刻意选择的状态（勿"修正"）

原型只能展示单一状态，因此**选哪个状态是设计决定**，不是随手取值。下面三处如果被改成"更正常"的状态，反而会让该屏失去它要证明的东西：

| 屏 | 选的状态 | 为什么必须是它 |
|----|---------|--------------|
| 04 角色权限配置 | 自定义角色「实习编辑」；数据权限=仅本人；权限树覆盖**三态**（成员管理半选=只读授权 · 内容管理半选=2/4 按钮 · 其余未选） | 系统角色是只读态，展示不出勾选交互；三态必须同屏可见，否则实现者不知道半选长什么样、也不知道「有菜单无按钮」是合法的只读授权（详见 `ARCHITECTURE.md §4.3`） |
| 08 租户管理 | 五行覆盖 正常 / 已禁用 / 已过期 / **开通中** 四态 | 「开通中」是分库 provisioning 引入的新状态，超管必须能看见并重试——只画正常态等于把这条链路藏起来 |
| 09 租户套餐 | 选中 **Free**（不是 Pro） | Free 的边界同时含 全选（成员/内容）· **半选**（角色 2/3、审计与组织 2/3）· 未选（部门 0/2、平台 0/7）三态。**Pro 是全选，恰好把「边界」这件事隐藏了**；且 `角色管理 2/3` 正是拆分 `role:matrix` / `role:crud` 的价值证明 |

### 11.3 同步规则

pen 改动必须三件事一起做，缺一不可：① MCP 改 pen ② `export_nodes` 覆盖对应 PNG ③ 同步本 PRD 与 ARCHITECTURE。

**④ MCP 改完必须人工在 Pencil 中按 Ctrl+S**——MCP 的改动只进内存、不置应用 dirty 位（见 §11.4 第 1 条）。

原型与文档的一致性以**权限点注册表**（`ARCHITECTURE.md §3.7`）为对齐锚点：原型 04 的模块分组项数、原型 09 的套餐边界计数、原型 10 的树形层级与 code 列，都必须能在注册表里逐条对上。

**全量核查手法**（`.pen` 是加密文件不能直接 grep）：`export_html` 把全部 frame 导成 HTML 到临时目录，再 grep 陈旧字符串（如拆分前的 `role:manage`、旧计数 `2/2 项`）与应存在的新内容。本轮即以此确认 10 屏里只有 09 需要改。

### 11.4 Pencil 操作笔记（实测）

| # | 现象 | 应对 |
|---|------|------|
| 1 | MCP 改动**不置应用 dirty 位**，合成键（SendKeys Ctrl+S）可能被 UIPI 拦截 | 改完 pen 必须**人工**在 Pencil 中切到该文档按 Ctrl+S，否则改动只在内存 |
| 2 | `export_nodes` 的 `outputDir` 指向 `prd/**` 会报误导性错误 `wrong .pen file`；输出目录不存在时同样报此错 | 先建目录、导到会话 scratchpad，再 move 改名到 `prototypes/` |
| 3 | **多个 nodeIds 一次批量导出会失败**（同样报 `wrong .pen file`），单帧导出正常 | 逐帧调用 `export_nodes` |
| 4 | `batch_design` 的 `Copy` 里 `descendants` 键必须用**源节点的真实 id** | 先 `batch_get` 拿到源子节点 id 再复制；键写错会被静默忽略，复制体变成源的原样克隆 |
| 5 | 单元格被 `enabled:false` 后，Pencil 会把当时的尺寸/坐标烘焙成 `fill_container(233)` + `x/y` | 不要复用被烘焙过的节点。需要新单元格时从**未禁用**的干净单元格 `Copy`，死格直接 `Delete` 而不是留着禁用 |
