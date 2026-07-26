-- comment 种子数据：评论盖楼（依赖 internal 的 user + published_article）
--
-- 占用 comment id 1~99；开头按 id 段 DELETE 再 INSERT，可重复执行。
--
-- 引用的都是**真实已发布**文章（status=2）与真实 uid（1 / 101 / 102）：
--   文章 1  「Go 并发编程入门」(uid 1)
--     ├─ 楼 id=1 (101)  ├─ id=2 (1 作者回复)  └─ id=3 (102 回楼中楼，pid=2)
--     └─ 楼 id=4 (102)
--   文章 4  「JWT 双 Token 认证实践」(uid 101)
--     └─ 楼 id=5 (1)    └─ id=6 (101 作者回复)
--   文章 16 「分布式限流算法对比」(uid 101)
--     └─ 楼 id=7 (102)
--   文章 29 「AI 绘画工具对比」(uid 102)
--     └─ 楼 id=8 (1)    └─ id=9 (101)
--
-- root_id = 所属楼的顶层评论 id（顶层填自己的 id）；pid = 直接父评论 id（顶层为 NULL）。
-- reply_cnt：顶层记该楼后代总数，非顶层记直接回复数。
-- pid 有自关联外键 ON DELETE CASCADE → 必须**先父后子**插入，且不能用 REPLACE INTO。

DELETE FROM `comment` WHERE `id` BETWEEN 1 AND 99;

-- 顶层（pid=NULL，root_id=自身）
INSERT INTO `comment` (`id`, `biz`, `biz_id`, `uid`, `root_id`, `pid`, `content`, `reply_cnt`, `created_at`, `updated_at`, `deleted_at`) VALUES
(1, 'article',  1, 101, 1, NULL, '初始栈 2KB 这个数在 Go 1.19 之后还是这样吗？我记得调过。',                      2, 1775300000000, 1775300000000, 0),
(4, 'article',  1, 102, 4, NULL, 'CSP 那段能配个 select + context 取消的例子就更完整了。',                        0, 1775301000000, 1775301000000, 0),
(5, 'article',  4,   1, 5, NULL, 'Refresh Token 放 httpOnly cookie 还是 localStorage？这块一直有争议。',          1, 1775302000000, 1775302000000, 0),
(7, 'article', 16, 102, 7, NULL, '滑动窗口用 Redis ZSET 实现的话，key 的过期怎么处理才不会漏？',                   0, 1775303000000, 1775303000000, 0),
(8, 'article', 29,   1, 8, NULL, 'RAG 的召回质量瓶颈基本都在 chunk 切分策略上，向量模型换来换去提升有限。',        1, 1775304000000, 1775304000000, 0);

-- 二级（先父后子）
INSERT INTO `comment` (`id`, `biz`, `biz_id`, `uid`, `root_id`, `pid`, `content`, `reply_cnt`, `created_at`, `updated_at`, `deleted_at`) VALUES
(2, 'article',  1,   1, 1, 1, '还是 2KB 起步，只是扩栈策略变了（连续栈 + 按需翻倍）。',              1, 1775300100000, 1775300100000, 0),
(6, 'article',  4, 101, 5, 5, 'httpOnly cookie 更安全，但跨域和移动端麻烦；本项目走 header + 前端内存。', 0, 1775302100000, 1775302100000, 0),
(9, 'article', 29, 101, 8, 8, '同意，我们最后是按语义段落切 + 重叠 128 token 才稳定下来。',           0, 1775304100000, 1775304100000, 0);

-- 三级（楼中楼）
INSERT INTO `comment` (`id`, `biz`, `biz_id`, `uid`, `root_id`, `pid`, `content`, `reply_cnt`, `created_at`, `updated_at`, `deleted_at`) VALUES
(3, 'article', 1, 102, 1, 2, '楼中楼示例：回的是 id=2 那条。扩栈那块有文档链接吗？', 0, 1775300200000, 1775300200000, 0);
