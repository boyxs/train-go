-- 排查用时间换算视图 · migrator 族（库 webook_migrator，5 张表全覆盖）
--
-- 把 bigint 毫秒时间列换算成可读 datetime 供手工排查；非版本化、幂等、不参与 drift 判定。
-- 大字段（payload / tables_json / diff_detail）截断成 preview，要看全文直接查基表。
--
-- 时间列判空看基表列的可空性：`repaired_at` / `replayed_at` 是 NOT NULL DEFAULT 0，
-- 未发生用 0 表示，须按 `=0` 判空（写 `IS NULL` 会渲染成 1970-01-01）；
-- `task.deleted_at` 可空，0 与 NULL 都表示未删，用 COALESCE。

CREATE OR REPLACE VIEW `v_task` AS SELECT `id`,`name`,`mode`,`kind`,`source_type`,`sink_type`,`status`,`gray_percent`,`consistency`,LEFT(`tables_json`,80) AS `tables_preview`,from_unixtime(`created_at`/1000) AS `created_at`,from_unixtime(`updated_at`/1000) AS `updated_at`,IF(COALESCE(`deleted_at`,0)=0,NULL,from_unixtime(`deleted_at`/1000)) AS `deleted_at` FROM `task`;
CREATE OR REPLACE VIEW `v_checkpoint` AS SELECT `id`,`task_id`,`phase`,`shard_no`,`cursor_kind`,`cursor_value`,`progress_percent`,`last_lag_ms`,`version`,from_unixtime(`updated_at`/1000) AS `updated_at` FROM `checkpoint`;
CREATE OR REPLACE VIEW `v_validate_log` AS SELECT `id`,`task_id`,`direction`,`table_name`,`biz_id`,`mismatch_kind`,LEFT(`diff_detail`,80) AS `diff_preview`,`repaired`,from_unixtime(`created_at`/1000) AS `created_at`,IF(`repaired_at`=0,NULL,from_unixtime(`repaired_at`/1000)) AS `repaired_at` FROM `validate_log`;
CREATE OR REPLACE VIEW `v_audit_log` AS SELECT `id`,`task_id`,`actor`,`action`,`result`,`error_msg`,`client_ip`,LEFT(`payload`,80) AS `payload_preview`,from_unixtime(`created_at`/1000) AS `created_at` FROM `audit_log`;
CREATE OR REPLACE VIEW `v_dead_letter` AS SELECT `id`,`task_id`,`op`,`table_name`,`biz_id`,`retry_count`,`replayed`,`replay_failed`,`last_error`,LEFT(`payload`,80) AS `payload_preview`,from_unixtime(`created_at`/1000) AS `created_at`,IF(`replayed_at`=0,NULL,from_unixtime(`replayed_at`/1000)) AS `replayed_at` FROM `dead_letter`;
