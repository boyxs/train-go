-- shared 族 baseline（库 webook）：**现状快照，不是新建**。
--
-- 来源：活库 `mysqldump --no-data` 转幂等（CREATE TABLE IF NOT EXISTS、去 AUTO_INCREMENT=n）。
-- 语义：对已有库执行 = 全部 no-op，只在 schema_migrations 记版本 1；对空库执行 = 建全表。
-- 漂移基准：本文件。`make -f mk/db.mk drift FAMILY=shared` 四层比对活库与本序列。
--
-- 表归属（逻辑上属各服务，物理同库；所有租户共享，无 tenant_id）：
--   core        user / article / published_article / published_article_v1 / ai_click_events / article_ranking
--   comment     comment
--   interaction interaction / user_interaction
--   relation    relation_follow / relation_stats / relation_block
--   tag         tag / tagging / tag_follow
--   chat        conversation / message
CREATE TABLE IF NOT EXISTS `ai_click_events` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `user_id` bigint NOT NULL COMMENT '用户 id',
  `article_id` bigint NOT NULL COMMENT '被点开的文章 id',
  `conversation_id` bigint NOT NULL COMMENT '点击发生在哪个 AI 会话',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（Unix 毫秒，0/NULL=未删）',
  `source` varchar(32) NOT NULL DEFAULT 'ai_chat' COMMENT '来源渠道：ai_chat=AI 会话内点击',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_ai_click_events_dedup` (`user_id`,`article_id`,`conversation_id`,`source`),
  KEY `idx_ai_click_events_article_id` (`article_id`),
  KEY `idx_ai_click_events_created_at` (`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='AI 会话内文章点击埋点';
CREATE TABLE IF NOT EXISTS `article` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `title` longtext COMMENT '标题',
  `content` longtext COMMENT '正文（BLOB，查询时勿带出）',
  `abstract` longtext COMMENT '摘要（列表页展示）',
  `author_id` bigint DEFAULT NULL COMMENT '作者 id（关联 user.id）',
  `status` tinyint unsigned DEFAULT NULL COMMENT '状态：1=未发表 2=已发表 3=仅自己可见',
  `category` varchar(191) DEFAULT '' COMMENT '分类：tech/career/life/ai/other',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（0=未删，非零=删除毫秒戳）',
  PRIMARY KEY (`id`) USING BTREE,
  KEY `idx_article_author_id` (`author_id`) USING BTREE,
  KEY `idx_article_category` (`category`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='文章制作库（草稿区，作者可编辑）';
CREATE TABLE IF NOT EXISTS `article_ranking` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `date` varchar(10) NOT NULL COMMENT '日分区键 YYYY-MM-DD（业务时区 Asia/Shanghai）',
  `dimension` varchar(16) NOT NULL COMMENT '榜单维度：hot/new/best/category',
  `category` varchar(32) NOT NULL DEFAULT '' COMMENT '分区榜的分类（tech/career 等）；总榜为空串',
  `rank` bigint NOT NULL COMMENT '名次（1 起，1 = 第一名）',
  `article_id` bigint NOT NULL COMMENT '文章 id',
  `score` double DEFAULT NULL COMMENT '分数（hot=HotScore / new=publish_ms / best=WilsonLB）',
  `snapshot` json DEFAULT NULL COMMENT '条目快照 JSON（含标题/作者/互动数，归档冻结，article 变动不受影响）',
  `created_at` bigint DEFAULT NULL COMMENT '归档时间（Unix 毫秒）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uk_article_ranking_date_dim_cat_rank` (`date`,`dimension`,`category`,`rank`) USING BTREE,
  KEY `idx_article_ranking_date` (`date`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='文章榜单归档表（每天 cron 把 Redis Top100 落库）';
CREATE TABLE IF NOT EXISTS `comment` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `biz` varchar(32) DEFAULT NULL COMMENT '业务类型：article（P0 仅此）',
  `biz_id` bigint DEFAULT NULL COMMENT '业务对象 ID（文章 ID）',
  `uid` bigint DEFAULT NULL COMMENT '评论者用户 ID',
  `root_id` bigint DEFAULT NULL COMMENT '根评论 ID（一级评论=0；回复继承祖先 root_id）',
  `pid` bigint DEFAULT NULL COMMENT '父评论 ID（一级评论为 NULL；自关联外键）',
  `content` varchar(1000) DEFAULT NULL COMMENT '评论内容（业务限 ≤500 字）',
  `reply_cnt` bigint DEFAULT NULL COMMENT '回复数：一级评论=整楼回复数（写/删回复增减楼根）；楼内回复恒 0',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（0=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  KEY `idx_comment_biz_root` (`biz`,`biz_id`,`root_id`,`id`) USING BTREE,
  KEY `idx_comment_root` (`root_id`,`id`) USING BTREE,
  KEY `idx_comment_uid` (`uid`) USING BTREE,
  KEY `idx_comment_pid` (`pid`) USING BTREE,
  CONSTRAINT `fk_comment_parent_comment` FOREIGN KEY (`pid`) REFERENCES `comment` (`id`) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='评论（盖楼无限嵌套：root_id 标记楼，pid 直接父+自关联外键；点赞走 interaction）';
CREATE TABLE IF NOT EXISTS `conversation` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `user_id` bigint NOT NULL COMMENT '所属用户 id',
  `title` varchar(128) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci NOT NULL DEFAULT '' COMMENT '会话标题（首条用户消息摘要或用户自定义）',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒，取最后一条消息时间，会话列表按它倒序）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（Unix 毫秒，0/NULL=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  KEY `idx_conversation_user_updated` (`user_id`,`updated_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='AI 会话';
CREATE TABLE IF NOT EXISTS `interaction` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `biz` varchar(64) DEFAULT NULL COMMENT '业务类型：article/comment 等',
  `biz_id` bigint DEFAULT NULL COMMENT '业务对象 id（文章 id / 评论 id 等）',
  `read_count` bigint DEFAULT NULL COMMENT '阅读数',
  `like_count` bigint DEFAULT NULL COMMENT '点赞数',
  `collect_count` bigint DEFAULT NULL COMMENT '收藏数',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uk_interaction_biz` (`biz`,`biz_id`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='互动聚合表（每个业务对象一行，聚合阅读/点赞/收藏数）';
CREATE TABLE IF NOT EXISTS `message` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `conversation_id` bigint NOT NULL COMMENT '所属会话 id',
  `role` varchar(16) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci NOT NULL COMMENT '消息角色：user=用户 assistant=模型（system 由服务端拼、不落库）',
  `content` text CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci NOT NULL COMMENT '消息正文',
  `tool_calls` json DEFAULT NULL COMMENT '工具调用记录（JSON，无则 NULL）',
  `token_used` int NOT NULL DEFAULT '0' COMMENT '本条消息消耗的 token 数',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `feedback` tinyint NOT NULL DEFAULT '0' COMMENT '用户反馈：0=未评价 1=有帮助 -1=没帮助',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（Unix 毫秒，0/NULL=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  KEY `idx_message_conversation_created` (`conversation_id`,`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='AI 会话消息';
CREATE TABLE IF NOT EXISTS `published_article` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键（与制作库 article.id 一致）',
  `title` longtext COMMENT '标题（快照）',
  `content` longtext COMMENT '正文（快照，BLOB）',
  `abstract` longtext COMMENT '摘要（快照）',
  `author_id` bigint DEFAULT NULL COMMENT '作者 id',
  `status` tinyint unsigned DEFAULT NULL COMMENT '状态：2=公开可读 3=仅自己可见',
  `category` varchar(191) DEFAULT '' COMMENT '分类：tech/career/life/ai/other',
  `created_at` bigint DEFAULT NULL COMMENT '发布时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（0=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  KEY `idx_published_article_author_id` (`author_id`) USING BTREE,
  KEY `idx_published_article_category` (`category`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='文章线上库（读者可见，发布后从 article 同步而来）';
CREATE TABLE IF NOT EXISTS `published_article_v1` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `title` longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci COMMENT '标题（快照）',
  `content` longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci COMMENT '正文（快照，BLOB）',
  `abstract` varchar(256) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci DEFAULT NULL COMMENT '摘要（快照）',
  `author_id` bigint DEFAULT NULL COMMENT '作者 id',
  `status` tinyint unsigned DEFAULT NULL COMMENT '状态：2=公开可读 3=仅自己可见',
  `category` varchar(32) NOT NULL DEFAULT '' COMMENT '分类：tech/career/life/ai/other',
  `created_at` bigint DEFAULT NULL COMMENT '发布时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint NOT NULL DEFAULT '0' COMMENT '软删除时间（0=未删）',
  PRIMARY KEY (`id`) USING BTREE,
  KEY `idx_published_article_v1_author_id` (`author_id`) USING BTREE,
  KEY `idx_published_article_v1_category` (`category`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='文章线上库 NEW 侧（migratorsdk 双写演练目标）';
CREATE TABLE IF NOT EXISTS `relation_block` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `uid` bigint DEFAULT NULL COMMENT '拉黑发起者 uid',
  `blocked_uid` bigint DEFAULT NULL COMMENT '被拉黑者 uid',
  `created_at` bigint DEFAULT NULL COMMENT '拉黑时间（Unix 毫秒）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uk_relation_block_edge` (`uid`,`blocked_uid`) USING BTREE,
  KEY `idx_relation_block_uid` (`uid`) USING BTREE COMMENT '黑名单列表：实为 (uid,id)，供 ORDER BY id DESC 反向扫，勿当 uk 前缀冗余删掉'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='用户拉黑黑名单';
CREATE TABLE IF NOT EXISTS `relation_follow` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `follower_id` bigint DEFAULT NULL COMMENT '关注者 uid',
  `followee_id` bigint DEFAULT NULL COMMENT '被关注者 uid',
  `status` tinyint unsigned DEFAULT NULL COMMENT '关注状态：1=关注中 0=已取关（翻转不物理删）',
  `created_at` bigint DEFAULT NULL COMMENT '首次关注时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '最近状态变更时间（Unix 毫秒）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uk_relation_follow_edge` (`follower_id`,`followee_id`) USING BTREE,
  KEY `idx_relation_follow_er` (`follower_id`,`status`) USING BTREE COMMENT '我的关注列表；InnoDB 聚簇 id 已覆盖游标',
  KEY `idx_relation_follow_ee` (`followee_id`,`status`) USING BTREE COMMENT '我的粉丝列表 + feed 写扩散拉粉丝'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='用户关注边（单向 follower→followee；status 翻转维护）';
CREATE TABLE IF NOT EXISTS `relation_stats` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `uid` bigint DEFAULT NULL COMMENT '用户 uid',
  `followee_cnt` bigint DEFAULT NULL COMMENT '关注数：该用户关注了多少人',
  `follower_cnt` bigint DEFAULT NULL COMMENT '粉丝数：多少人关注该用户',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uk_relation_stats_uid` (`uid`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='用户关系聚合计数（每用户一行，关注/取关翻转时维护）';
CREATE TABLE IF NOT EXISTS `tag` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `name` varchar(30) NOT NULL DEFAULT '' COMMENT '标签展示名（CJK 原样保留）',
  `slug` varchar(30) NOT NULL DEFAULT '' COMMENT 'URL 友好标识（归一：小写/trim/空白折叠/剥 path 不安全字符）',
  `type` varchar(16) NOT NULL DEFAULT 'topic' COMMENT '标签命名空间：topic=内容主题（默认）',
  `description` varchar(255) NOT NULL DEFAULT '' COMMENT '标签描述',
  `ref_count` bigint NOT NULL DEFAULT '0' COMMENT '内容引用数（多少对象打了此标签，SyncByBiz 事务内 GREATEST 维护）',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `follow_count` bigint NOT NULL DEFAULT '0' COMMENT '关注数（多少用户关注此标签，tag_follow 翻转时 GREATEST 维护）',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_tag_slug` (`slug`,`type`),
  KEY `idx_tag_type_refcount` (`type`,`ref_count`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='标签';
CREATE TABLE IF NOT EXISTS `tag_follow` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `uid` bigint NOT NULL DEFAULT '0' COMMENT '关注者 uid',
  `tag_id` bigint NOT NULL DEFAULT '0' COMMENT '被关注标签 id（tag.id）',
  `status` tinyint unsigned NOT NULL DEFAULT '0' COMMENT '关注状态：1=关注中 0=已取关（翻转不物理删）',
  `created_at` bigint DEFAULT NULL COMMENT '首次关注时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '最近状态变更时间（Unix 毫秒）',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_tag_follow_edge` (`uid`,`tag_id`),
  KEY `idx_tag_follow_uid` (`uid`,`status`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='用户关注的标签';
CREATE TABLE IF NOT EXISTS `tagging` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `tag_id` bigint NOT NULL DEFAULT '0' COMMENT '标签 id（tag.id）',
  `biz` varchar(32) NOT NULL DEFAULT '' COMMENT '被标注对象业务类型（如 article；user/conversation 已预留）',
  `biz_id` bigint NOT NULL DEFAULT '0' COMMENT '被标注对象 id',
  `source` varchar(16) NOT NULL DEFAULT 'author' COMMENT '标注来源：author=作者手打 / ai=AI 推荐',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒；BizIdsByTag 按此倒序）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_tagging_dedup` (`biz`,`biz_id`,`tag_id`) COMMENT '打标去重；按 biz+biz_id 查走最左前缀',
  KEY `idx_tagging_tag_biz` (`tag_id`,`biz`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='业务对象打标关系';
CREATE TABLE IF NOT EXISTS `user` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `created_at` bigint DEFAULT NULL COMMENT '注册时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  `deleted_at` bigint unsigned DEFAULT NULL COMMENT '软删除时间（0=未删）',
  `email` varchar(191) DEFAULT NULL COMMENT '邮箱（登录凭证）',
  `password` varchar(256) DEFAULT NULL COMMENT 'bcrypt 密码',
  `nickname` varchar(50) DEFAULT NULL COMMENT '昵称（展示）',
  `birthday` bigint DEFAULT NULL COMMENT '生日（Unix 毫秒，0 点）',
  `about_me` text COMMENT '个人简介',
  `phone` varchar(191) DEFAULT NULL COMMENT '手机号（登录凭证）',
  `wechat_open_id` varchar(191) DEFAULT NULL COMMENT '微信 OpenID（登录凭证）',
  `wechat_union_id` longtext COMMENT '微信 UnionID（多端同用户识别）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uni_user_email` (`email`) USING BTREE,
  UNIQUE KEY `uni_user_phone` (`phone`) USING BTREE,
  UNIQUE KEY `uni_user_wechat_open_id` (`wechat_open_id`) USING BTREE,
  KEY `idx_user_deleted_at` (`deleted_at`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='用户账号（支持邮箱/手机/微信多种登录）';
CREATE TABLE IF NOT EXISTS `user_interaction` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '主键',
  `biz` varchar(64) DEFAULT NULL COMMENT '业务类型',
  `biz_id` bigint DEFAULT NULL COMMENT '业务对象 id',
  `user_id` bigint DEFAULT NULL COMMENT '用户 id',
  `liked` tinyint(1) DEFAULT NULL COMMENT '是否点赞：0=否 1=是',
  `collected` tinyint(1) DEFAULT NULL COMMENT '是否收藏：0=否 1=是',
  `created_at` bigint DEFAULT NULL COMMENT '创建时间（Unix 毫秒）',
  `updated_at` bigint DEFAULT NULL COMMENT '更新时间（Unix 毫秒）',
  PRIMARY KEY (`id`) USING BTREE,
  UNIQUE KEY `uk_user_interaction_biz` (`biz`,`biz_id`,`user_id`) USING BTREE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci ROW_FORMAT=DYNAMIC COMMENT='用户互动关系（每个 user × biz 一行，记录点赞/收藏状态）';

