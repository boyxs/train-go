-- 回滚 content baseline = 删掉内容主库全部业务表。
--
-- ⚠️ 破坏性：这会清空 user / article / comment / interaction / relation / tag / chat 的全部数据。
-- 正常运维**不要**执行本文件；它存在只为满足 golang-migrate 的 up/down 成对约定，
-- 以及空库上「建错了想推平重来」的场景。
-- 线上回滚请走备份恢复，不要 `migrate down`。
--
-- 唯一外键是 comment.pid 自关联，DROP 该表即连同解除，删除顺序不敏感。

DROP TABLE IF EXISTS `ai_click_events`;
DROP TABLE IF EXISTS `article`;
DROP TABLE IF EXISTS `article_ranking`;
DROP TABLE IF EXISTS `comment`;
DROP TABLE IF EXISTS `conversation`;
DROP TABLE IF EXISTS `interaction`;
DROP TABLE IF EXISTS `message`;
DROP TABLE IF EXISTS `published_article`;
DROP TABLE IF EXISTS `published_article_v1`;
DROP TABLE IF EXISTS `relation_block`;
DROP TABLE IF EXISTS `relation_follow`;
DROP TABLE IF EXISTS `relation_stats`;
DROP TABLE IF EXISTS `tag`;
DROP TABLE IF EXISTS `tag_follow`;
DROP TABLE IF EXISTS `tagging`;
DROP TABLE IF EXISTS `user`;
DROP TABLE IF EXISTS `user_interaction`;
