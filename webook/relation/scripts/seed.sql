-- relation 种子数据：关注 / 粉丝计数 / 拉黑（依赖 internal 的 user）
--
-- 占用三表 id 1~99；开头按 id 段 DELETE 再 INSERT，可重复执行。
--
-- 关注图（单向边；status: 1=已关注 0=已取关，取关是**翻转 status** 不是删行）：
--   1   → 101   ✅  （tommy 关注 林间有风）
--   1   → 102   ✅  （tommy 关注 半栈工程师）
--   101 → 1     ✅  （互关）
--   102 → 1     ✅
--   102 → 101   ❌ status=0（取关留痕：验证取关后不该出现在关注列表 / feed）
--
-- ⚠️ relation_stats 与上面 status=1 的边**严格自洽**：
--   uid 1  ：followee_cnt=2（关注 101/102）  follower_cnt=2（101/102 关注他）
--   uid 101：followee_cnt=1（关注 1）        follower_cnt=1（1 关注他；102 已取关不算）
--   uid 102：followee_cnt=1（关注 1；对 101 已取关）follower_cnt=1（1 关注他）
--
-- 关注流可测性：uid 1 关注了 101 和 102 → 他的关注流应能看到
-- 101 的 5 篇 + 102 的 4 篇已发布文章（共 9 篇），且不含自己的。

DELETE FROM `relation_follow` WHERE `id` BETWEEN 1 AND 99;
DELETE FROM `relation_stats`  WHERE `id` BETWEEN 1 AND 99;
DELETE FROM `relation_block`  WHERE `id` BETWEEN 1 AND 99;

-- ── 关注边 ──────────────────────────────────────────────────────────────────
INSERT INTO `relation_follow` (`id`, `follower_id`, `followee_id`, `status`, `created_at`, `updated_at`) VALUES
(1,   1, 101, 1, 1775330000000, 1775330000000),
(2,   1, 102, 1, 1775330100000, 1775330100000),
(3, 101,   1, 1, 1775330200000, 1775330200000),
(4, 102,   1, 1, 1775330300000, 1775330300000),
(5, 102, 101, 0, 1775330400000, 1775330900000);

-- ── 聚合计数 ────────────────────────────────────────────────────────────────
INSERT INTO `relation_stats` (`id`, `uid`, `followee_cnt`, `follower_cnt`, `created_at`, `updated_at`) VALUES
(1,   1, 2, 2, 1775330000000, 1775330900000),
(2, 101, 1, 1, 1775330200000, 1775330900000),
(3, 102, 1, 1, 1775330300000, 1775330900000);

-- ── 拉黑（取消拉黑=物理删，所以这里只放真实生效的边）────────────────────────
-- 101 拉黑 102。**刻意不让 uid 1 拉黑任何人**：拉黑会静默过滤掉拉黑方自己看到的内容，
--    而 uid 1 是关注流主验证路径（应恰好 9 篇），让它拉黑会让断言少几篇且原因不在关注表里。
-- 断言：uid 101 的关注流只应看到 uid 1 的 7 篇。
INSERT INTO `relation_block` (`id`, `uid`, `blocked_uid`, `created_at`) VALUES
(1, 101, 102, 1775331000000);
