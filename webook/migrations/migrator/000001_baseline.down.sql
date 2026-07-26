-- 回滚 migrator 族 baseline = 删掉该库全部在用表。
--
-- ⚠️ 破坏性：会清空 migrator 服务的任务 / 检查点 / 校验日志 / 审计 / 死信全部数据。
-- 正常运维不要执行；它存在只为满足 up/down 成对约定，以及空库重来的场景。
-- 线上回滚走备份恢复，不要 `migrate down`。

DROP TABLE IF EXISTS `task`;
DROP TABLE IF EXISTS `checkpoint`;
DROP TABLE IF EXISTS `validate_log`;
DROP TABLE IF EXISTS `audit_log`;
DROP TABLE IF EXISTS `dead_letter`;
