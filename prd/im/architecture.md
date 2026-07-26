# IM 即时通讯架构设计

> 配套需求见同目录 `prd.md`（已确认），原型见 `im.pen` / `prototypes/*.png`。
> 服务：**webook-im**（新独立服务，gRPC `:8111` + HTTP/WS `:8110`）+ **webook-core**（HTTP BFF 聚合）+ 前端。
> 关键决策：① 读扩散存储（消息单存会话 timeline，未读 = 位点差）；② WS 长连接终结在 im 服务自身（镜像 chat 的 SSE 直连范式）；③ P0 单副本部署，多实例路由写入 L2 演进不实现；④ P0 不引入 Kafka（离线通知 P1 再上 `im_events`）。

## 0. 调用拓扑

```
实时通道（主路径）：
  前端 WS wss://host/api/im/ws ──nginx(Upgrade 头,直连)──▶ webook-im HTTP:8110 /im/ws
      连接鉴权（JWT）→ ConnManager 注册 → 帧路由
      send 帧 → service.Send（relation 门控 → 落库 → 未读+1 → 推送在线接收方连接）→ ack 帧
      read / typing / ping 帧同理走 service / 直转发

HTTP 通道（列表/历史/兜底）：
  前端 /api/im/* → nginx / next rewrite 剥 /api → core HTTP /im/*（JWT）
      └─▶ core service.GRPCImService ──gRPC(etcd 发现)──▶ webook-im gRPC:8111
              │                                            service → repository(cache-aside) → dao + cache
              └─ BFF 聚合：user.FindByIds 填昵称/头像（presence 由 im gRPC 响应携带，core 不碰 im 的 Redis 键）

跨服务依赖：
  webook-im service ──gRPC──▶ relation.GetRelation（发送/邀请前拉黑门控；超时/不可用降级放行 + WARN）
```

**为什么独立服务而非并入 chat**：chat 是 AI 客服域（LLM/SSE/RAG），IM 是用户↔用户通讯域——业务模型、流量特征（长连接 vs LLM 流式）、发版节奏都不同；耦合部署互相放大故障面。→ 触发 CLAUDE.md「服务拆分」14 项清单（§7）。
**为什么 WS 终结在 im 而非 core**：core 是无状态 BFF，长连接是有状态资源（连接注册表、心跳、推送路由），混入 core 会让 core 无法自由扩容/重启；chat 的 SSE 直连（nginx `location` 独立路由）已验证此形态。
**为什么读扩散**：消息只写一份（message 表 per 会话 timeline），接收方各自维护已读位点；未读数 = 位点之后的条数（Redis 计数器加速）。写扩散（每人一份收件箱）对 ≤50 人群聊无收益，徒增一致性负担——feed 用写扩散是因为「关注流聚合上千作者」，IM 会话是天然聚合单元，场景不同。

## 1. 需求摘要

已登录用户可与任意未拉黑用户 1v1 私信、创建 ≤50 人群聊；消息经 WS 实时送达（P99 < 1s），离线补偿、断线重连按游标补拉；会话列表带未读数（99+ 封顶）、单聊有已读回执/在线状态/正在输入。做完的标志 = `prd.md` §7 七条验收全过。

## 2. 数据 + 接口

### 2.1 MySQL（新库 `im`，脚本 `im/scripts/im.sql`）

```sql
-- 会话：单聊 + 群聊统一一张表
CREATE TABLE `conversation` (
  `id`           bigint      NOT NULL AUTO_INCREMENT COMMENT '主键',
  `type`         tinyint     NOT NULL DEFAULT 1  COMMENT '类型：1=单聊 2=群聊',
  `single_key`   varchar(32)     NULL DEFAULT NULL COMMENT '单聊去重键 {小uid}_{大uid}；群聊为 NULL（唯一索引允许多 NULL）',
  `name`         varchar(64) NOT NULL DEFAULT '' COMMENT '群名（type=2；空则前端取前 3 成员昵称拼接）',
  `owner_id`     bigint      NOT NULL DEFAULT 0  COMMENT '群主 uid（type=2）',
  `member_count` int         NOT NULL DEFAULT 0  COMMENT '成员数含群主（type=2，上限 50）',
  `last_msg_id`  bigint      NOT NULL DEFAULT 0  COMMENT '最新消息 id（会话列表摘要/排序辅助）',
  `last_msg_at`  bigint      NOT NULL DEFAULT 0  COMMENT '最新消息时间（Unix 毫秒，会话列表排序键）',
  `created_at`   bigint      NOT NULL DEFAULT 0  COMMENT '创建时间（Unix 毫秒）',
  `updated_at`   bigint      NOT NULL DEFAULT 0  COMMENT '更新时间（Unix 毫秒）',
  `deleted_at`   bigint      NOT NULL DEFAULT 0  COMMENT '软删除时间（0=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE INDEX `uk_conversation_single_key` (`single_key` ASC) USING BTREE
) ENGINE = InnoDB CHARACTER SET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci ROW_FORMAT = Dynamic COMMENT = 'IM 会话（单聊/群聊）';

-- 会话成员：已读位点归属这里（读扩散核心）
CREATE TABLE `conversation_member` (
  `id`               bigint  NOT NULL AUTO_INCREMENT COMMENT '主键',
  `conversation_id`  bigint  NOT NULL DEFAULT 0 COMMENT '会话 id',
  `uid`              bigint  NOT NULL DEFAULT 0 COMMENT '成员 uid（单聊双方各一行）',
  `role`             tinyint NOT NULL DEFAULT 2 COMMENT '角色：1=群主 2=成员（单聊双方均 2）',
  `last_read_msg_id` bigint  NOT NULL DEFAULT 0 COMMENT '已读位点：该 id 及之前的消息均已读',
  `created_at`       bigint  NOT NULL DEFAULT 0 COMMENT '加入时间（Unix 毫秒）',
  `updated_at`       bigint  NOT NULL DEFAULT 0 COMMENT '更新时间（Unix 毫秒）',
  `deleted_at`       bigint  NOT NULL DEFAULT 0 COMMENT '软删除时间（0=未删；P1 退群/踢人用）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE INDEX `uk_conversation_member_dedup` (`conversation_id` ASC, `uid` ASC) USING BTREE,
  INDEX `idx_conversation_member_uid` (`uid` ASC) USING BTREE
) ENGINE = InnoDB CHARACTER SET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci ROW_FORMAT = Dynamic COMMENT = 'IM 会话成员与已读位点';

-- 消息：会话内顺序 = id 递增（单调、无并发歧义）
CREATE TABLE `message` (
  `id`              bigint        NOT NULL AUTO_INCREMENT COMMENT '主键，会话内消息顺序即 id 递增',
  `conversation_id` bigint        NOT NULL DEFAULT 0 COMMENT '会话 id',
  `sender_id`       bigint        NOT NULL DEFAULT 0 COMMENT '发送者 uid（系统消息为 0）',
  `msg_type`        tinyint       NOT NULL DEFAULT 1 COMMENT '类型：1=文本 100=系统消息（入群等）；2=图片 3=文章卡片 为 P1 预留值',
  `content`         varchar(2048) NOT NULL DEFAULT '' COMMENT '消息内容（文本 ≤2000 字）；系统消息为模板 JSON',
  `client_msg_id`   varchar(64)   NOT NULL DEFAULT '' COMMENT '客户端幂等 id（UUID）；系统消息由服务端生成，保证非空',
  `status`          tinyint       NOT NULL DEFAULT 1 COMMENT '状态：1=正常 2=已撤回（撤回逻辑 P1，字段先留）',
  `created_at`      bigint        NOT NULL DEFAULT 0 COMMENT '发送时间（Unix 毫秒）',
  `updated_at`      bigint        NOT NULL DEFAULT 0 COMMENT '更新时间（Unix 毫秒）',
  `deleted_at`      bigint        NOT NULL DEFAULT 0 COMMENT '软删除时间（0=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE INDEX `uk_message_dedup` (`conversation_id` ASC, `sender_id` ASC, `client_msg_id` ASC) USING BTREE,
  INDEX `idx_message_conversation_id_id` (`conversation_id` ASC, `id` ASC) USING BTREE
) ENGINE = InnoDB CHARACTER SET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci ROW_FORMAT = Dynamic COMMENT = 'IM 消息（读扩散，单存会话 timeline）';
```

查询走向：
- 历史消息：`WHERE conversation_id=? AND id<? ORDER BY id DESC LIMIT 30`（命中 `idx_message_conversation_id_id`，游标上翻）
- 会话列表：`conversation_member(uid)` → join `conversation` ORDER BY `last_msg_at` DESC LIMIT 20。单用户会话量小（<几百），join 后 filesort 可接受；**不**在 member 表冗余 `last_msg_at`（避免每条消息 ≤50 行写放大），量级变大再反范式（见 §5 前瞻-扩展性）
- 未读重建：`COUNT(*) WHERE conversation_id=? AND id>? AND sender_id<>?`（复用同一索引）

### 2.2 Redis（键在 `im/consts/cache.go` 定义）

| Key | 类型 | 内容 | 生命周期 |
|-----|------|------|---------|
| `im:unread:{uid}` | HASH | field=conversationId，value=未读数 | 新消息 pipeline HINCRBY（发送者不加）；MarkRead 时 HDEL field；TTL 7d+jitter，miss 按 §2.1 重建（限最近 100 会话） |
| `im:online:{uid}` | STRING | "1" | 有任一连接时 `SET EX 75`（30s 心跳刷新）；全部断开 DEL；进程崩溃 TTL 自然过期兜底 |
| `im:route:{uid}` | HASH | field=instanceId（**L2 预留，P0 不写**） | 多实例连接路由表，见 §6 |

- **未读数是可重建缓存**，真相源 = `last_read_msg_id` 位点 + message 表——Redis 全丢只影响角标短暂不准，MarkRead/重建自动修复。
- 全局角标 = `HVALS im:unread:{uid}` 求和（单次 O(会话数)，量小）；展示 99+ 封顶在前端。
- typing 信令**不落任何存储**，ConnManager 内存直转。

### 2.3 WebSocket 协议（`/im/ws`，握手 `?token={access_token}`）

> 浏览器 WS 无法带自定义 header → 用 query 传短时效 access token；仅 wss 传输；nginx 对该 location 关闭 access_log 的 query 记录（脱敏）。连接建立后 uid 绑定连接，后续帧不再逐帧鉴权。

统一信封 `{ "type": string, "data": object }`，字段命名与 HTTP VO 一字不差（`Id` 风格）：

| 方向 | type | data | 说明 |
|------|------|------|------|
| ↑ | `send` | `{clientMsgId, conversationId, peerId?, content}` | conversationId=0 且带 peerId 时服务端先 Upsert 单聊会话 |
| ↓ | `ack` | `{clientMsgId, msgId, conversationId, sentAt, code, reason}` | code=200 成功；403+`IM_BLOCKED` = 拉黑拒收；429 = 限流 |
| ↓ | `message` | `MessageVO{msgId, conversationId, senderId, msgType, content, sentAt}` | 新消息推送（含自己其它标签页的回显） |
| ↑ | `read` | `{conversationId, lastReadMsgId}` | 已读位点上报（打开会话/滚动到底时） |
| ↓ | `read_receipt` | `{conversationId, uid, lastReadMsgId}` | 单聊对端已读通知（群聊 P0 不推） |
| ↑↓ | `typing` | `{conversationId}` | 单聊正在输入，客户端 2s 节流，服务端直转在线对端；群聊 P0 不做 |
| ↑ | `ping` / ↓ `pong` | `{}` | 30s 心跳；服务端 75s 未见任何帧断开连接 |

**断线补拉协议**：重连成功后前端 ① 重拉会话列表（`/im/conversation/list`，未读数已含离线增量）；② 对当前打开的会话按本地最大 msgId 增量拉（`/im/message/list` 传 `afterMsgId`）。消息幂等靠 `clientMsgId` 唯一键，重发不产生重复行。

### 2.4 gRPC（新增 `api/proto/im/v1/im.proto`，生成方式对齐现有 8 个 proto）

```proto
service ImService {
  // 会话
  rpc UpsertSingleConversation(UpsertSingleConversationRequest) returns (UpsertSingleConversationResponse); // (uid, peerId) 取或建单聊
  rpc CreateGroup(CreateGroupRequest) returns (CreateGroupResponse);            // name, ownerId, memberIds（≥2，含群主 ≤50）
  rpc InviteMembers(InviteMembersRequest) returns (InviteMembersResponse);
  rpc ListConversations(ListConversationsRequest) returns (ListConversationsResponse); // uid, offset/limit → 会话+未读+最后消息+对端在线
  rpc ListMembers(ListMembersRequest) returns (ListMembersResponse);            // 群成员（含在线态、role）
  // 消息
  rpc SendMessage(SendMessageRequest) returns (SendMessageResponse);            // HTTP 兜底通道（与 WS send 收敛到同一 service 方法）
  rpc ListMessages(ListMessagesRequest) returns (ListMessagesResponse);         // beforeMsgId 上翻 / afterMsgId 补拉，二选一
  rpc MarkRead(MarkReadRequest) returns (MarkReadResponse);
  rpc TotalUnread(TotalUnreadRequest) returns (TotalUnreadResponse);            // Header 角标
}
```

- message 字段全 `Id` 风格（`ConversationId`/`MsgId`/`ClientMsgId`），与 Go domain / 前端 TS 一字不差。
- presence（在线布尔）由 `ListConversations`/`ListMembers` 响应携带——core BFF 不读 im 的 Redis 键，服务边界干净。
- 所有 rpc 都带 `uid` 并在 im service 校验成员资格（`IM_NOT_MEMBER`），不信任调用方。

### 2.5 core BFF HTTP 契约（`internal/web/im.go`，路由组 `/im` 不带 `/api`）

| Method | Path | Auth | Request | Success | 说明 |
|--------|------|------|---------|---------|------|
| POST | `/im/conversation/list` | JWT | `{offset, limit≤20}` | `{list:[ConversationVO], hasMore}` | VO 含昵称/头像（user 聚合）、未读、最后消息摘要、对端在线 |
| POST | `/im/conversation/upsert` | JWT | `{peerId}` | `ConversationVO` | 用户主页「发私信」入口 |
| POST | `/im/group/create` | JWT | `{name≤64, memberIds 2..49}` | `ConversationVO` | 建群并写入群系统消息 |
| POST | `/im/group/invite` | JWT | `{conversationId, memberIds}` | `{memberCount}` | 满 50 报 409 |
| POST | `/im/group/members` | JWT | `{conversationId}` | `{list:[MemberVO]}` | 昵称/头像/在线/role |
| POST | `/im/message/list` | JWT | `{conversationId, beforeMsgId?, afterMsgId?, limit≤30}` | `{list:[MessageVO], hasMore}` | 历史上翻 / 重连补拉 |
| POST | `/im/message/send` | JWT | `{clientMsgId, conversationId, peerId?, content 1..2000}` | `MessageVO` | WS 不可用时兜底 |
| POST | `/im/message/read` | JWT | `{conversationId, lastReadMsgId}` | `{}` | |
| POST | `/im/unread/total` | JWT | `{}` | `{total}` | Header 角标（99+ 前端封顶） |

错误码（`*errs.Error` sentinel，`code`≡HTTP status + `reason` 业务码 → 用户可见文案）：

| code | reason | 用户可见消息 |
|------|--------|------------|
| 400 | `ARGUMENT_INVALID` | 参数不合法（空消息/超 2000 字等，`metadata.field` 定位） |
| 401 | `UNAUTHENTICATED` | 请先登录 |
| 403 | `IM_BLOCKED` | 消息未能送达 |
| 403 | `IM_NOT_MEMBER` | 你不在该会话中 |
| 404 | `IM_CONVERSATION_NOT_FOUND` | 会话不存在 |
| 409 | `IM_GROUP_MEMBER_LIMIT` | 群成员已达上限（50 人） |
| 429 | `RATE_LIMITED` | 发送太频繁，请稍后再试 |

前端契约同步落 `webook-fe/types/im.ts` + `api/im.ts`（同一 PR 改，字段名与 pb/VO 一字不差）。

## 3. 关键流程

```
发送（WS send / HTTP send 收敛同一 service.Send）：
  校验（成员资格、长度、限流 30 条/10s per uid）
  → 单聊：relation.GetRelation(sender, peer) 双向拉黑任一命中 → ErrBlocked（ack 403；接收方永不可见）
        relation 超时(200ms)/不可用 → 放行 + WARN 日志（可用性 > 软约束，见 §5）
  → 事务：INSERT message（uk_message_dedup 幂等，冲突返回已存在行 = 重发去重）
         + UPDATE conversation SET last_msg_id, last_msg_at
  → Redis pipeline：对除发送者外每个成员 HINCRBY im:unread:{uid} {convId} 1（失败仅记日志，不阻断）
  → ConnManager：向所有在线成员连接（含发送者其它标签页）推 message 帧 → 回 ack

已读：read 帧/HTTP → UPDATE conversation_member.last_read_msg_id（仅前进不后退）
  → HDEL im:unread:{uid} {convId} → 单聊时向对端在线连接推 read_receipt

建群：校验人数（2..49+群主≤50）→ 邀请名单逐个 relation.GetRelation 过滤「拉黑了群主」的人
  → 事务：INSERT conversation(type=2) + 批量 INSERT conversation_member
  → INSERT 系统消息（msg_type=100，"xx 邀请 xx 加入了群聊"）→ 推送在线成员

连接生命周期：握手 JWT → ConnManager.Add(uid, conn) → SET im:online EX 75
  → 心跳循环刷 TTL → Close/超时 → Remove；该 uid 无连接时 DEL im:online
```

## 4. 风险

| 风险 | 应对 |
|------|------|
| WS 单副本重启 = 全员掉线 | 前端指数退避重连 + 补拉协议（§2.3）保证不丢消息；发版丢的只是几秒实时性 |
| 群消息写放大（unread ≤49 次 HINCRBY） | pipeline 一次 RTT；50 上限锁死放大系数 |
| 消息乱序 | 会话内顺序 = 自增 id，前端按 msgId 排序渲染；ack 乱序无害 |
| 重发导致重复消息 | `uk_message_dedup` 唯一键幂等，INSERT 冲突返回原行 |
| relation 门控增加发送延迟 | 200ms 超时 + 降级放行；relation 自身有缓存，P99 影响 <10ms |
| WS token 泄漏（query 传参） | 短时效 access token + wss + nginx 该 location 日志脱敏 |
| 未读数漂移（Redis 与位点不一致） | 未读是可重建缓存，MarkRead/TTL 过期重建自动收敛 |
| XSS | 消息纯文本渲染（React 默认转义），禁 `dangerouslySetInnerHTML` |

## 5. 前瞻设计（业务核心档）

**容量估算**（按当前项目量级放大 10×）：注册 1w、DAU 1k、在线峰值 ~300 连接、日消息 ~2w 条 → message 表年增 ~700w 行（bigint 主键 + 组合索引，3~5 年无压力）；Redis unread ~1k hash × 平均 20 field ≈ MB 级；发送峰值 QPS < 50。**单副本 + 现有 MySQL/Redis 余量充足**，触发扩容的第一信号是 WS 连接数 > 5k（见可观测性指标）。

**扩展性**：
- 消息类型面向能力：`msg_type` + `content`（文本/模板 JSON），P1 图片/文章卡片只加枚举值和渲染分支，不动表结构与协议信封
- 单聊/群聊统一 conversation 模型，P1 群管理（踢人/退群/改群名）只增 rpc 不改存储（member 软删 + 系统消息已预留）
- 新增使用方（如后续 worker 离线通知）经 gRPC/事件接入，不触碰 im 私有库
- 会话列表若因会话数增大 filesort 变慢 → member 表反范式冗余 `last_msg_at` + 复合索引（预案，量级到了再做）

**可用性**：
- Redis 挂：未读/在线降级（角标 0、显示离线），**消息收发主链路不依赖 Redis**（DB 直写 + 内存 ConnManager 推送）
- relation 挂：门控降级放行 + WARN（决策：IM 不可用的代价 > 拉黑软约束被短暂穿透）
- im 挂：前端顶部「连接中…」横幅 + HTTP 兜底同样不可用时禁用输入框；恢复后自动重连补拉
- 批量合并：未读 pipeline、user.FindByIds 聚合、ListConversations 一次带回 presence，无循环单调

**容错性**：
- 幂等：clientMsgId 唯一键（发送）、last_read_msg_id 仅前进（已读）、UpsertSingleConversation 靠 single_key 唯一键
- 并发安全：未读 HINCRBY 原子；位点更新 `WHERE last_read_msg_id < ?` 防回退；成员数上限在事务内 `SELECT ... FOR UPDATE` 校验
- 数据边界：content ≤2000 字、群 ≤50 人、limit ≤30、未读展示 99+ 封顶
- 事务边界：消息落库 + 会话摘要更新同事务；Redis/推送在事务外（失败可重建/可补拉）

**可观测性**：
- 指标（铁律 `webook_<subsystem>_*`，服务区分靠 job label）：`webook_ws_connections`（gauge）、`webook_ws_frames_total{type,direction}`、`webook_ws_send_duration_seconds`（histogram，含门控+落库+推送全程）；http/grpc/db 复用现有 builder
- 日志：send/deliver/降级路径结构化字段（uid、conversationId、msgId、clientMsgId、gate_result）
- 告警（`deploy/grafana/provisioning/alerting/im.yml`）：up、5xx、send P99 > 1s、WS 连接数突降 >50%（发版外）

## 6. L2 演进（不实现，只留路）

- **多实例**：`im:route:{uid}` 记录连接所在实例 → 跨实例经 Redis Pub/Sub `im:deliver:{instanceId}` 转发；ConnManager 抽 `Deliverer` 接口（本地/远程两实现）——P0 只有本地实现，**不预抽接口**（KISS：单 implementation 不抽象，多实例落地时再抽）
- **离线通知**：`im_events`（Kafka）→ worker 消费推送（对齐 worker 铁律「异步消费收拢 worker」）
- **群已读回执**：per-member 位点已具备，只差推送扇出策略
- **消息归档**：message 冷热分离（>6 个月移 archive 表），走 migrator 双写切流
- **presence 实时推送**：连接/断开事件广播给「打开着与我会话窗口」的用户（需 focus 上报）

## 7. 服务拆分同步清单（14 项，缺一视为半成品）

| 维度 | 落点 |
|------|------|
| 应用配置 | `im/config/{local,dev,staging,prod,test}.yaml`（otel.service_name=webook-im；`server.http.addr=:8110`、`server.grpc.addr=:8111`） |
| Wire DI | `im/wire.go` + `cd im && wire ./...` |
| Prometheus | `deploy/prometheus/prometheus.yml` 加 `job_name: webook-im` |
| 录制规则 | im 无 cron/lock 模式，本期不加 |
| Grafana 告警 | `deploy/grafana/provisioning/alerting/im.yml`（up/5xx/P99/goroutines + WS 连接数） |
| Grafana 看板 | services-overview 加 webook-im；dashboard service variable 生效 |
| Docker compose | `deploy/docker-compose.yaml` 服务定义 + healthcheck + nginx depends_on |
| Nginx | upstream `webook_im`；`location /api/im/ws`（Upgrade/Connection 头 + `proxy_read_timeout 300s` + 日志脱敏）；其余 `/api/im/*` 走 core 通用 location |
| 部署脚本 | `deploy/deploy.sh` logs/restart 覆盖 im |
| 部署变量 | `.env.<env>` + example：`IM_IMAGE_TAG` / `IM_APP_ENV`（example 按规范补齐非敏感值） |
| CI | `.github/workflows/webook-im-ci.yml`（paths 与其他服务互斥） |
| Dockerfile | `im/Dockerfile`（多阶段，context=webook/） |
| Metric 命名 | `webook_ws_*`（子系统命名，**禁止** `webook_im_*` 服务名前缀） |
| 文档 | `CHANGELOG.md` + `im/CLAUDE.md`（拆分原因/边界/接入方） |

前端同步：`next.config.ts` 无需加 WS rewrite（Next rewrite 不代理 WS）——WS 地址走 `NEXT_PUBLIC_IM_WS_URL`（dev 默认 `ws://localhost:8110/im/ws`，prod 留空走同源 `wss://host/api/im/ws`）。

## 8. 新依赖说明

| 依赖 | 用途 | 为什么 / 替代方案 |
|------|------|------------------|
| `github.com/gorilla/websocket` | WS 服务端 | 社区事实标准、文档最全、维护活跃（2022 后恢复）；替代 `github.com/coder/websocket`（原 nhooyr，context 原生但生态小）、`golang.org/x/net/websocket`（半弃用不考虑） |

## 9. 任务拆分（模块级，每步独立可验证）

| # | 任务 | 产出 | 验证 |
|---|------|------|------|
| 1 | proto 契约 | `api/proto/im/v1/im.proto` + 生成代码 | buf/protoc 生成通过 |
| 2 | 服务骨架 | `im/`（go.mod/config×5/ioc/wire/main/Dockerfile，拷 relation 模板改端口） | `go build` + 空服务起得来 |
| 3 | DAO | 3 表 model + `init_table.go` + `scripts/im.sql` | AutoMigrate + 建表脚本一致 |
| 4 | Repository + Cache | cache-aside（unread/presence）+ `consts/cache.go` | 单测（miss 重建/幂等） |
| 5 | Service | 会话/消息/群业务 + relation 门控 + 限流 | 单测（mock relation/repo） |
| 6 | WS 层 | ConnManager + `/im/ws` handler + 心跳 + 帧路由 | 集成测试（gorilla client 双连互发） |
| 7 | gRPC server | toPb + 9 rpc + etcd 注册 | integration/setup wire |
| 8 | core BFF | grpc client(ioc) + `GRPCImService`（昵称聚合）+ `web/im.go` + wire | handler 单测 + 手测 |
| 9 | 前端 | `types/im.ts` + `api/im.ts` + `hooks/useImSocket.ts` + `views/im/*` + Header 角标 + 主页入口 | 按 pen 原型实现，验收 A1-A7 |
| 10 | 部署同步 | §7 清单 14 项 | `grep -rn webook-im deploy/` 全对齐 |
| 11 | 集成测试 | `im/integration/`（真 MySQL/Redis + fake relation）+ `main.go` 锚文件 | `cd im && go test ./integration/...` |

依赖序：1→2→(3→4→5)→{6,7}→8→9；10、11 穿插在 7、9 后。
