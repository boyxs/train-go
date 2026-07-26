# ── webook/mk/db.mk ── 数据库迁移（golang-migrate）───────────────────────────
#
# 核心概念 —— 库族（FAMILY）：一套版本化迁移序列 + 它适用的物理库集合。
#   shared    → webook              1 实例   所有租户共享的主库
#   platform  → webook_platform     1 实例   平台库（permission）
#   tenant    → webook_tenant_<n>   N 实例   每租户一库，**同一序列在 N 个库重放**
#   migrator  → webook_migrator     1 实例   migrator 服务控制库
# tenant 是唯一「1 序列 : N 实例」的族——这就是用 FAMILY 而不是库名做一级概念的原因。
#
# 用法（在 webook/ 下）：
#   make -f mk/db.mk help
#   make -f mk/db.mk up                      全族升到最新
#   make -f mk/db.mk up FAMILY=shared        单族
#   make -f mk/db.mk status                  各族各实例版本 + dirty
#   make -f mk/db.mk check                   校验：无 dirty + 版本齐 + 同族一致（CI 门禁，失败非 0）
#   make -f mk/db.mk drift FAMILY=shared     活库 vs 迁移重建 四层比对（失败非 0）
#   make -f mk/db.mk create FAMILY=shared NAME=add_xxx
#   make -f mk/db.mk down-one FAMILY=shared  回滚一步
#   make -f mk/db.mk force FAMILY=shared VERSION=1
#   make -f mk/db.mk new-tenant TENANT=2     建租户库 + 重放 tenant 族
#   make -f mk/db.mk seed [SVC=x]            灌开发种子
#   make -f mk/db.mk views [FAMILY=x]        建排查用视图（幂等，非版本化）
#   make -f mk/db.mk views-check             校验每张表都有 v_<表名>（CI 门禁，失败非 0）
#   make -f mk/db.mk comments-check          校验每张表 + 每一列都有 COMMENT（CI 门禁，失败非 0）
#
# 连接参数默认对齐 <svc>/config/local.yaml；其它环境用 env 覆盖，不改文件：
#   make -f mk/db.mk up DB_HOST=1.2.3.4 DB_PASS='xxx'
# ⚠️ DSN 是 URL 形式：密码含 @ : / ? # & 必须先 URL 编码再传。
#
# 为何 multiStatements=true 必加：一个迁移文件内有多条语句（shared baseline 17 个 CREATE TABLE），
# go-sql-driver 默认禁多语句，漏掉会报 Error 1064 syntax error。
#
# recipe 内 echo 一律 ASCII：Windows GBK 终端下中文会 mojibake。

DB_HOST ?= 127.0.0.1
DB_PORT ?= 3306
DB_USER ?= root
DB_PASS ?= 13520

SHARED_DB     ?= webook
PLATFORM_DB   ?= webook_platform
MIGRATOR_DB   ?= webook_migrator
TENANT_DB_FMT ?= webook_tenant_%d
TENANT_DB_LIKE ?= webook_tenant_%

# 全族升级顺序：先共享主库与平台库，再租户库（租户库的种子可能引用平台库的权限点）
FAMILIES   ?= shared platform migrator tenant
# 种子执行顺序即依赖顺序：internal 建 user/article，其余服务的 uid/biz_id 都指向它
SEED_ORDER ?= internal comment interaction relation tag chat

GOBIN_DIR := $(subst \,/,$(shell go env GOPATH))/bin
MIGRATE   ?= $(if $(shell command -v migrate 2>/dev/null),migrate,$(GOBIN_DIR)/migrate)
MYSQL     ?= mysql
MYSQL_ARGS := -u$(DB_USER) --password=$(DB_PASS) -h$(DB_HOST) -P$(DB_PORT)

# ── 族 → 库 的唯一映射 ────────────────────────────────────────────────────────
# **新增一个单实例库族，只需改 FAMILY_DB_MAP 这一行 + 建 migrations/<族>/ 目录。**
# guard-family 的白名单、DB_OF、status / check / views-check 的遍历全部从这里派生，
# 不再各写一份 case 分支——那样加族时漏改一处，该族就会在门禁里被静默跳过。
FAMILY_DB_MAP := shared:$(SHARED_DB) platform:$(PLATFORM_DB) migrator:$(MIGRATOR_DB)
# 多实例族（同一序列在 N 个库重放），实例集合运行时从 SHOW DATABASES 解析
FAMILY_MULTI  := tenant
FAMILY_NAMES  := $(foreach e,$(FAMILY_DB_MAP),$(firstword $(subst :, ,$(e)))) $(FAMILY_MULTI)

# $(call DSN,<dbname>)
DSN = mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$(1)?multiStatements=true
# $(call DB_OF,<family>) —— 单实例族的库名；多实例族返空（调用方须走 TENANT_DBS 分支）
DB_OF = $(patsubst $(1):%,%,$(filter $(1):%,$(FAMILY_DB_MAP)))
# $(call HAS_SQL,<family>) —— 该族目录里有无迁移文件
HAS_SQL = $(wildcard migrations/$(1)/*.sql)
# 惰性求值：只有用到时才连 MySQL，help/create 不会白连一次
TENANT_DBS = $(shell $(MYSQL) $(MYSQL_ARGS) -N -B -e "SHOW DATABASES LIKE '$(TENANT_DB_LIKE)';" 2>/dev/null)

# ── schema 比对 / 覆盖率门禁共用的 SQL 片段 ──────────────────────────────────
# BIZ_TBL = 业务表的定义，drift / views-check / comments-check 三道共用一份。
#   排除视图：视图非版本化，scratch 库跑迁移不会建，不排除则必然误报漂移。
#   排除 schema_migrations：migrate 的记账表，**两侧都要排**，只排一侧它自己就成假差异。
BIZ_TBL := TABLE_TYPE='BASE TABLE' AND TABLE_NAME<>'schema_migrations'
DRIFT_COL_SIG := CONCAT_WS('|',c.TABLE_NAME,c.COLUMN_NAME,c.COLUMN_TYPE,c.IS_NULLABLE,COALESCE(c.COLUMN_DEFAULT,'~NULL~'),c.EXTRA,c.COLUMN_COMMENT)
DRIFT_IDX_SIG := CONCAT_WS('|',TABLE_NAME,INDEX_NAME,SEQ_IN_INDEX,COLUMN_NAME,NON_UNIQUE,INDEX_TYPE)
DRIFT_OPT_SIG := CONCAT_WS('|',TABLE_NAME,ENGINE,TABLE_COLLATION,COALESCE(TABLE_COMMENT,''))

# ── 门禁反空转：空库必须 FAIL ────────────────────────────────────────────────
# views-check / comments-check 是覆盖率门禁：遍历现有表找违规，空库零违规会被误判为合格。
# 故数覆盖率前先断言业务表数非 0；查不到（n 为空）同样 FAIL——没法验证就不放行。
EMPTY_GUARD = n=$$($(MYSQL) $(MYSQL_ARGS) -N -B -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$$d' AND $(BIZ_TBL);" 2>/dev/null); \
	    if [ "$${n:-0}" -eq 0 ]; then printf '%-30s EMPTY: 0 business tables (run up + seed; a gate must not vouch for an empty db)\n' "$$d"; fail=1; continue; fi;

.PHONY: help install guard-migrate guard-family guard-family-instance \
        up up-family up-tenants status check drift create down-one force \
        new-tenant list-tenants seed seed-list views views-family views-check comments-check

help:
	@echo "db migration targets (run from webook/):"
	@echo "  FAMILY is one of: shared | platform | tenant | migrator"
	@echo ""
	@echo "  install                                 - install/update migrate CLI (mysql tag)"
	@echo "  up [FAMILY=x]                           - migrate up (all families when FAMILY omitted)"
	@echo "  status                                  - version + dirty of every instance"
	@echo "  check                                   - CI gate: no dirty + at head + peers in sync"
	@echo "  drift FAMILY=x [TENANT=n]               - live dump vs replayed scratch db (4-layer diff)"
	@echo "  create FAMILY=x NAME=add_xxx            - scaffold up/down pair"
	@echo "  down-one FAMILY=x [TENANT=n]            - roll back ONE migration"
	@echo "  force FAMILY=x VERSION=n [TENANT=n]     - clear dirty, pin version"
	@echo "  new-tenant TENANT=n                     - CREATE DATABASE + replay tenant family"
	@echo "  list-tenants                            - existing tenant databases"
	@echo "  seed [SVC=x]                            - load dev seed data (order: SEED_ORDER)"
	@echo "  views [FAMILY=x]                        - create debug views (idempotent, not versioned)"
	@echo "  views-check                             - CI gate: every table has a v_<table> view"
	@echo "  comments-check                          - CI gate: every table and column has a COMMENT"
	@echo ""
	@echo "  conn override: DB_HOST= DB_PORT= DB_USER= DB_PASS= (default matches config/local.yaml)"

# migrate CLI 必须带 mysql build tag 编译，否则报 "unknown driver mysql"
install:
	@echo "[install] golang-migrate CLI (mysql driver)"
	@go install -tags 'mysql' github.com/golang-migrate/migrate/v4/cmd/migrate@latest
	@echo "OK: $$($(MIGRATE) -version 2>&1)"

guard-migrate:
	@$(MIGRATE) -version >/dev/null 2>&1 || { echo "migrate CLI missing, installing..."; $(MAKE) -f mk/db.mk --no-print-directory install; }

# 只校验族名合法——create 往目录写文件，不需要知道是哪个实例
guard-family:
	@case " $(FAMILY_NAMES) " in \
	  *" $(FAMILY) "*) ;; \
	  *) echo "ERROR: FAMILY required, one of: $(FAMILY_NAMES)"; exit 1 ;; \
	esac

# 还要能定位到具体实例——down-one / force / drift 用
guard-family-instance: guard-family
	@if [ "$(FAMILY)" = "tenant" ] && [ -z "$(TENANT)" ]; then \
	  echo "ERROR: FAMILY=tenant also needs TENANT=<n> (which tenant database to act on)"; exit 1; \
	fi

# ── 升级 ──────────────────────────────────────────────────────────────────────
# 不带 FAMILY 时按 FAMILIES 顺序全升；任一族失败立即停止，不让版本参差扩大。
up: guard-migrate
	@if [ -n "$(FAMILY)" ]; then \
	  $(MAKE) -f mk/db.mk --no-print-directory up-family FAMILY=$(FAMILY); \
	else \
	  for f in $(FAMILIES); do \
	    $(MAKE) -f mk/db.mk --no-print-directory up-family FAMILY=$$f || exit 1; \
	  done; \
	  echo "OK: all families at head"; \
	fi

up-family: guard-migrate guard-family
	@if [ -z "$(call HAS_SQL,$(FAMILY))" ]; then \
	  echo "[up] skip $(FAMILY): no migration in migrations/$(FAMILY) yet"; \
	elif [ "$(FAMILY)" = "tenant" ]; then \
	  $(MAKE) -f mk/db.mk --no-print-directory up-tenants; \
	else \
	  echo "[up] $(call DB_OF,$(FAMILY)) ($(FAMILY))"; \
	  $(MIGRATE) -path migrations/$(FAMILY) -database "$(call DSN,$(call DB_OF,$(FAMILY)))" up; \
	fi

# 遍历所有已存在的租户库；一个失败即整体失败（不静默跳过，避免库间版本悄悄错位）
up-tenants: guard-migrate
	@if [ -z "$(TENANT_DBS)" ]; then \
	  echo "[up] no tenant db yet (create one: make -f mk/db.mk new-tenant TENANT=2)"; \
	else \
	  for d in $(TENANT_DBS); do \
	    echo "[up] $$d (tenant)"; \
	    $(MIGRATE) -path migrations/tenant -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$d?multiStatements=true" up || exit 1; \
	  done; \
	fi

# ── 查看 ──────────────────────────────────────────────────────────────────────
status: guard-migrate
	@for e in $(FAMILY_DB_MAP); do \
	  f=$${e%%:*}; db=$${e#*:}; \
	  printf '%-30s ' "$$db ($$f)"; \
	  if ls migrations/$$f/*.sql >/dev/null 2>&1; then \
	    $(MIGRATE) -path migrations/$$f -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$db?multiStatements=true" version 2>&1 || true; \
	  else echo "(no migration yet)"; fi; \
	done
	@if ! ls migrations/tenant/*.sql >/dev/null 2>&1; then \
	  printf '%-30s (no migration yet)\n' "$(TENANT_DB_LIKE) (tenant)"; \
	elif [ -z "$(TENANT_DBS)" ]; then \
	  printf '%-30s (no tenant db yet)\n' "$(TENANT_DB_LIKE) (tenant)"; \
	else \
	  for d in $(TENANT_DBS); do \
	    printf '%-30s ' "$$d (tenant)"; \
	    $(MIGRATE) -path migrations/tenant -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$d?multiStatements=true" version 2>&1 || true; \
	  done; \
	fi

list-tenants:
	@if [ -z "$(TENANT_DBS)" ]; then echo "(none)"; else for d in $(TENANT_DBS); do echo "$$d"; done; fi

# ── CI 门禁：校验（失败必须非 0）────────────────────────────────────────────────
# 三件事：① 无 dirty ② 每个实例已到该族目录的最大版本 ③ 同族多实例版本一致
check: guard-migrate
	@fail=0; \
	for e in $(FAMILY_DB_MAP) $(foreach m,$(FAMILY_MULTI),$(m):@multi); do \
	  f=$${e%%:*}; dbs=$${e#*:}; \
	  if ! ls migrations/$$f/*.sql >/dev/null 2>&1; then \
	    printf '%-30s %s\n' "$$f" "SKIP (no migration)"; continue; \
	  fi; \
	  head=$$(ls migrations/$$f/*.up.sql | sed -E 's|.*/([0-9]+)_.*|\1|' | sort -n | tail -1 | sed 's/^0*//'); \
	  if [ "$$dbs" = "@multi" ]; then dbs="$(TENANT_DBS)"; fi; \
	  if [ -z "$$dbs" ]; then printf '%-30s %s\n' "$$f" "SKIP (no instance)"; continue; fi; \
	  peer=""; \
	  for d in $$dbs; do \
	    out=$$($(MIGRATE) -path migrations/$$f -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$d?multiStatements=true" version 2>&1); \
	    ver=$$(echo "$$out" | tr -d '\r' | awk '{print $$1}'); \
	    case "$$out" in *dirty*) printf '%-30s FAIL dirty (version %s)\n' "$$d" "$$ver"; fail=1; continue;; esac; \
	    case "$$out" in *error*|*Error*) printf '%-30s FAIL %s\n' "$$d" "$$out"; fail=1; continue;; esac; \
	    if [ "$$ver" != "$$head" ]; then printf '%-30s FAIL version %s, head is %s\n' "$$d" "$$ver" "$$head"; fail=1; continue; fi; \
	    if [ -n "$$peer" ] && [ "$$peer" != "$$ver" ]; then printf '%-30s FAIL peers out of sync (%s vs %s)\n' "$$d" "$$ver" "$$peer"; fail=1; continue; fi; \
	    peer="$$ver"; \
	    printf '%-30s ok (version %s)\n' "$$d" "$$ver"; \
	  done; \
	done; \
	if [ $$fail -ne 0 ]; then echo "FAIL: check did not pass"; exit 1; fi; \
	echo "OK: no dirty, all instances at head, peers in sync"

# ── 漂移检测（失败必须非 0）────────────────────────────────────────────────────
# 活库 dump 对比「空库跑完本族全序列」的结果：表 / 列 / 索引 / 引擎+排序规则 四层比对。
# AutoMigrate 仍在各服务启动路径跑，只要它还在，活库就可能与迁移序列分歧且不报错。
drift: guard-migrate guard-family-instance
	@if [ -z "$(call HAS_SQL,$(FAMILY))" ]; then echo "ERROR: migrations/$(FAMILY) is empty"; exit 1; fi
	@live=$$(if [ "$(FAMILY)" = "tenant" ]; then printf '$(TENANT_DB_FMT)' $(TENANT); else echo "$(call DB_OF,$(FAMILY))"; fi); \
	scratch="$${live}_drift_check"; \
	echo "[drift] live=$$live  scratch=$$scratch  family=$(FAMILY)"; \
	$(MYSQL) $(MYSQL_ARGS) -e "DROP DATABASE IF EXISTS \`$$scratch\`; CREATE DATABASE \`$$scratch\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;" 2>/dev/null; \
	$(MIGRATE) -path migrations/$(FAMILY) -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$scratch?multiStatements=true" up >/dev/null 2>&1 \
	  || { echo "FAIL: replaying $(FAMILY) into scratch failed"; $(MYSQL) $(MYSQL_ARGS) -e "DROP DATABASE IF EXISTS \`$$scratch\`;" 2>/dev/null; exit 1; }; \
	diffout=$$($(MYSQL) $(MYSQL_ARGS) -N -B -e "\
	  SELECT CONCAT('TABLE  ', sig) FROM ( \
	    SELECT TABLE_NAME sig FROM information_schema.TABLES WHERE TABLE_SCHEMA='$$live'    AND $(BIZ_TBL) \
	    UNION ALL \
	    SELECT TABLE_NAME     FROM information_schema.TABLES WHERE TABLE_SCHEMA='$$scratch' AND $(BIZ_TBL) \
	  ) x GROUP BY sig HAVING COUNT(*)<>2; \
	  SELECT CONCAT('COLUMN ', sig) FROM ( \
	    SELECT $(DRIFT_COL_SIG) sig FROM information_schema.COLUMNS c JOIN information_schema.TABLES t USING (TABLE_SCHEMA,TABLE_NAME) WHERE c.TABLE_SCHEMA='$$live'    AND t.$(BIZ_TBL) \
	    UNION ALL \
	    SELECT $(DRIFT_COL_SIG)     FROM information_schema.COLUMNS c JOIN information_schema.TABLES t USING (TABLE_SCHEMA,TABLE_NAME) WHERE c.TABLE_SCHEMA='$$scratch' AND t.$(BIZ_TBL) \
	  ) x GROUP BY sig HAVING COUNT(*)<>2; \
	  SELECT CONCAT('INDEX  ', sig) FROM ( \
	    SELECT $(DRIFT_IDX_SIG) sig FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='$$live'    AND TABLE_NAME<>'schema_migrations' \
	    UNION ALL \
	    SELECT $(DRIFT_IDX_SIG)     FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='$$scratch' AND TABLE_NAME<>'schema_migrations' \
	  ) x GROUP BY sig HAVING COUNT(*)<>2; \
	  SELECT CONCAT('OPTION ', sig) FROM ( \
	    SELECT $(DRIFT_OPT_SIG) sig FROM information_schema.TABLES WHERE TABLE_SCHEMA='$$live'    AND $(BIZ_TBL) \
	    UNION ALL \
	    SELECT $(DRIFT_OPT_SIG)     FROM information_schema.TABLES WHERE TABLE_SCHEMA='$$scratch' AND $(BIZ_TBL) \
	  ) x GROUP BY sig HAVING COUNT(*)<>2;" 2>/dev/null); \
	$(MYSQL) $(MYSQL_ARGS) -e "DROP DATABASE IF EXISTS \`$$scratch\`;" 2>/dev/null; \
	if [ -n "$$diffout" ]; then \
	  echo "FAIL: drift detected between $$live and migrations/$(FAMILY)"; \
	  echo "$$diffout"; \
	  exit 1; \
	fi; \
	echo "OK: $$live matches migrations/$(FAMILY) (tables/columns/indexes/options)"

# ── 新建 / 回滚 ───────────────────────────────────────────────────────────────
# -seq 生成 6 位递增序号（NNNNNN_xxx.up.sql + .down.sql）
create: guard-migrate guard-family
	@test -n "$(NAME)" || { echo "ERROR: NAME required, e.g. NAME=add_article_space_id"; exit 1; }
	@$(MIGRATE) create -ext sql -dir migrations/$(FAMILY) -seq $(NAME)
	@echo "OK: edit the generated .up.sql / .down.sql (both!), then: make -f mk/db.mk up FAMILY=$(FAMILY)"

down-one: guard-migrate guard-family-instance
	@db=$$(if [ "$(FAMILY)" = "tenant" ]; then printf '$(TENANT_DB_FMT)' $(TENANT); else echo "$(call DB_OF,$(FAMILY))"; fi); \
	echo "WARN: rolling back ONE migration on $$db"; \
	$(MIGRATE) -path migrations/$(FAMILY) -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$db?multiStatements=true" down 1

# 迁移中途失败会留 dirty 标记阻塞后续 up；**先人工确认库内实际状态**再 force 钉正
force: guard-migrate guard-family-instance
	@test -n "$(VERSION)" || { echo "ERROR: VERSION required (the version the db actually is at)"; exit 1; }
	@db=$$(if [ "$(FAMILY)" = "tenant" ]; then printf '$(TENANT_DB_FMT)' $(TENANT); else echo "$(call DB_OF,$(FAMILY))"; fi); \
	$(MIGRATE) -path migrations/$(FAMILY) -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$db?multiStatements=true" force $(VERSION); \
	echo "OK: $$db forced to version $(VERSION)"

# ── 开租户 ────────────────────────────────────────────────────────────────────
# 建库 + 重放 tenant 族。建库幂等、迁移由版本表保证幂等，整条可重复执行。
new-tenant: guard-migrate
	@test -n "$(TENANT)" || { echo "ERROR: TENANT required, e.g. make -f mk/db.mk new-tenant TENANT=2"; exit 1; }
	@ls migrations/tenant/*.sql >/dev/null 2>&1 || { echo "ERROR: migrations/tenant is empty -- nothing to replay"; exit 1; }
	@db=$$(printf '$(TENANT_DB_FMT)' $(TENANT)); \
	echo "[create db] $$db"; \
	$(MYSQL) $(MYSQL_ARGS) -e "CREATE DATABASE IF NOT EXISTS \`$$db\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;" 2>/dev/null; \
	echo "[up] $$db (tenant)"; \
	$(MIGRATE) -path migrations/tenant -database "mysql://$(DB_USER):$(DB_PASS)@tcp($(DB_HOST):$(DB_PORT))/$$db?multiStatements=true" up; \
	echo "OK: tenant db $$db ready"

# ── 种子数据（非版本化，只进开发库）──────────────────────────────────────────
# 迁移在所有环境 up，种子只该进开发/联调库——所以种子不进 migrations/。
# SEED_ORDER 即依赖顺序：internal 建 user/article，其余服务的 uid/biz_id 都指向它。
# 登录账号：3236447743@qq.com(uid 1) / 123456@qq.com(uid 101)，密码统一 @12345678a
#           uid 102 是手机注册账号（18608261234，无邮箱无密码，走短信登录）
seed:
	@test "$(SHARED_DB)" != "" || { echo "ERROR: SHARED_DB empty"; exit 1; }
	@case "$(SHARED_DB)" in *prod*) echo "ERROR: refusing to seed a db whose name contains 'prod' ($(SHARED_DB))"; exit 1 ;; esac
	@echo "[seed] target db: $(SHARED_DB)"
	@for s in $(if $(SVC),$(SVC),$(SEED_ORDER)); do \
	  f="$$s/scripts/seed.sql"; \
	  if [ ! -f "$$f" ]; then echo "  SKIP $$s (no $$f)"; continue; fi; \
	  printf '  %-12s ' "$$s"; \
	  err=$$($(MYSQL) $(MYSQL_ARGS) --default-character-set=utf8mb4 "$(SHARED_DB)" < "$$f" 2>&1 \
	         | grep -v "Using a password" || true); \
	  if [ -n "$$err" ]; then echo "FAIL"; echo "$$err"; exit 1; fi; \
	  echo "ok"; \
	done
	@echo "OK: seeded ($(if $(SVC),$(SVC),$(SEED_ORDER)))"
	@echo "     login: 3236447743@qq.com (uid 1) | 123456@qq.com (uid 101)   pass: @12345678a"
	@echo "     uid 102 = phone-only account 18608261234 (no email/password, SMS login)"

seed-list:
	@for s in $(SEED_ORDER); do \
	  f="$$s/scripts/seed.sql"; \
	  if [ -f "$$f" ]; then printf '%-12s %s\n' "$$s" "$$f"; else printf '%-12s (none)\n' "$$s"; fi; \
	done

# ── 排查用视图（非版本化、可选执行、幂等）────────────────────────────────────
# 视图是排查工具不是业务 schema，不占版本号——这样 prod 可以选择不建，且改视图不发版。
# 按族拆文件：migrations/tools/views_<族>.sql。不带 FAMILY 时把有 views 文件的族全跑一遍。
# 每张业务表都要有 v_<表名>，覆盖率由 views-check 把关。
views:
	@if [ -n "$(FAMILY)" ]; then \
	  $(MAKE) -f mk/db.mk --no-print-directory views-family FAMILY=$(FAMILY); \
	else \
	  for f in $(FAMILIES); do \
	    test -f migrations/tools/views_$$f.sql || continue; \
	    $(MAKE) -f mk/db.mk --no-print-directory views-family FAMILY=$$f || exit 1; \
	  done; \
	fi

# 多实例族（tenant）必须遍历全部实例：只按 TENANT 算单个库名时，不传 TENANT 会 printf 出垃圾库名。
views-family: guard-family
	@f=migrations/tools/views_$(FAMILY).sql; \
	test -f $$f || { echo "[views] skip $(FAMILY): no $$f"; exit 0; }; \
	if [ -n "$(filter $(FAMILY),$(FAMILY_MULTI))" ]; then \
	  if [ -n "$(TENANT)" ]; then dbs=$$(printf '$(TENANT_DB_FMT)' $(TENANT)); else dbs="$(TENANT_DBS)"; fi; \
	  if [ -z "$$dbs" ]; then echo "[views] skip $(FAMILY): no instance yet"; exit 0; fi; \
	else \
	  dbs="$(call DB_OF,$(FAMILY))"; \
	  test -n "$$dbs" || { echo "ERROR: cannot resolve database for FAMILY=$(FAMILY)"; exit 1; }; \
	fi; \
	for db in $$dbs; do \
	  echo "[views] $$db <- $$f"; \
	  err=$$($(MYSQL) $(MYSQL_ARGS) --default-character-set=utf8mb4 "$$db" < $$f 2>&1 \
	         | grep -v "Using a password" || true); \
	  if [ -n "$$err" ]; then echo "FAIL"; echo "$$err"; exit 1; fi; \
	  echo "OK: debug views created/replaced on $$db"; \
	done

# 注释覆盖自查：每张表 + 每一列都必须有 COMMENT，缺一即非 0 退出。
# AutoMigrate 不生成 COMMENT 而 baseline 从活库 dump，没这道门禁新表/新列会悄悄没注释。
comments-check:
	@fail=0; \
	for e in $(FAMILY_DB_MAP) $(foreach m,$(FAMILY_MULTI),$(m):@multi); do \
	  f=$${e%%:*}; dbs=$${e#*:}; \
	  test -n "$(call HAS_SQL,$$f)" -o -d migrations/$$f || continue; \
	  ls migrations/$$f/*.sql >/dev/null 2>&1 || continue; \
	  if [ "$$dbs" = "@multi" ]; then dbs="$(TENANT_DBS)"; fi; \
	  for d in $$dbs; do \
	    $(EMPTY_GUARD) \
	    misstbl=$$($(MYSQL) $(MYSQL_ARGS) -N -B -e "SELECT GROUP_CONCAT(TABLE_NAME SEPARATOR ', ') FROM information_schema.TABLES WHERE TABLE_SCHEMA='$$d' AND $(BIZ_TBL) AND COALESCE(TABLE_COMMENT,'')='';" 2>/dev/null); \
	    if [ -n "$$misstbl" ] && [ "$$misstbl" != "NULL" ]; then printf '%-30s MISSING table comments: %s\n' "$$d" "$$misstbl"; fail=1; fi; \
	    miss=$$($(MYSQL) $(MYSQL_ARGS) -N -B -e "SELECT GROUP_CONCAT(CONCAT(c.TABLE_NAME,'.',c.COLUMN_NAME) SEPARATOR ', ') FROM information_schema.COLUMNS c JOIN information_schema.TABLES t USING (TABLE_SCHEMA,TABLE_NAME) WHERE c.TABLE_SCHEMA='$$d' AND t.TABLE_TYPE='BASE TABLE' AND c.TABLE_NAME<>'schema_migrations' AND c.COLUMN_COMMENT='';" 2>/dev/null); \
	    if [ -n "$$miss" ] && [ "$$miss" != "NULL" ]; then printf '%-30s MISSING column comments: %s\n' "$$d" "$$miss"; fail=1; fi; \
	    if [ -z "$$misstbl$$miss" ] || { [ "$$misstbl" = "NULL" ] && [ "$$miss" = "NULL" ]; }; then printf '%-30s ok (every table and column has a comment)\n' "$$d"; fi; \
	  done; \
	done; \
	if [ $$fail -ne 0 ]; then echo "FAIL: comment coverage incomplete"; exit 1; fi; \
	echo "OK: table + column comment coverage complete"

# 视图覆盖自查：每张业务表都必须有 v_<表名>，输出任何行即为缺口（CI 可用，失败非 0）
views-check:
	@fail=0; \
	for e in $(FAMILY_DB_MAP) $(foreach m,$(FAMILY_MULTI),$(m):@multi); do \
	  f=$${e%%:*}; dbs=$${e#*:}; \
	  test -f migrations/tools/views_$$f.sql || continue; \
	  if [ "$$dbs" = "@multi" ]; then dbs="$(TENANT_DBS)"; fi; \
	  for d in $$dbs; do \
	    $(EMPTY_GUARD) \
	    miss=$$($(MYSQL) $(MYSQL_ARGS) -N -B -e "SELECT GROUP_CONCAT(t.TABLE_NAME) FROM information_schema.TABLES t LEFT JOIN information_schema.TABLES v ON v.TABLE_SCHEMA='$$d' AND v.TABLE_TYPE='VIEW' AND v.TABLE_NAME=CONCAT('v_',t.TABLE_NAME) WHERE t.TABLE_SCHEMA='$$d' AND t.TABLE_TYPE='BASE TABLE' AND t.TABLE_NAME<>'schema_migrations' AND v.TABLE_NAME IS NULL;" 2>/dev/null); \
	    if [ -n "$$miss" ] && [ "$$miss" != "NULL" ]; then printf '%-30s MISSING views: %s\n' "$$d" "$$miss"; fail=1; \
	    else printf '%-30s ok (every table has a view)\n' "$$d"; fi; \
	  done; \
	done; \
	if [ $$fail -ne 0 ]; then echo "FAIL: view coverage incomplete"; exit 1; fi; \
	echo "OK: view coverage complete"
