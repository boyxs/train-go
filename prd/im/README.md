# IM 即时通讯

人对人即时通讯：1v1 私信 + 群聊，WebSocket 实时下发。独立服务 `webook-im`（8110/8111），与 AI 客服（`prd/chat/`）分属不同业务域。

## 导航

| 文档 | 内容 |
|------|------|
| [prd.md](./prd.md) | 需求：用户故事 / 页面清单 / API 草案 / 边界 / 验收标准 |
| [architecture.md](./architecture.md) | 架构设计（architect 阶段产出） |
| [im.pen](./im.pen) | Pencil 原型源文件（实现读 pen 精确属性，禁止看 PNG 目测） |
| [prototypes/](./prototypes/) | PNG 导出（评审用） |

## 原型索引

| 文件 | 页面 |
|------|------|
| `prototypes/01-消息中心.png` | 桌面双栏：会话列表 + 单聊窗口（含已读/在线/正在输入/失败重发状态） |
| `prototypes/02-群聊窗口.png` | 群消息（发送者昵称）+ 成员侧栏 + 系统消息 |
| `prototypes/03-发起群聊.png` | 建群弹窗：选人（关注/粉丝候选）+ 群名 + 50 人上限 |
| `prototypes/04-移动端.png` | <768px 单栏两级：列表页 / 聊天窗 |
