# ── deploy/Makefile ──────────────────────────────────────────────────────────
# 资源受限时的低配部署入口：数据面 / 观测面 / 应用面三条线分开起，
# 应用服务**逐一** build + up（`docker compose build` 多服务时默认并行，小机会 OOM）。
#
# 与 ./deploy.sh 的关系：共用同一份 docker-compose.yaml + .env.<env>，
# deploy.sh 仍是服务器运维入口（down/nuke/rm/pull/--ghcr 等全量动作），
# 本文件只解决「分层起 + 串行构建」。两者可混用，project 名一致（webook-<env>）。
#
# 用法：cd deploy && make infra && make services
#      make services ENV=dev            # 换环境
#      make infra SVCS="webook-mysql webook-redis webook-etcd"   # 只起最小集
#
# recipe 内 echo 一律 ASCII：Windows GBK 终端下中文会 mojibake

ENV          ?= local
WAIT_TIMEOUT ?= 180

ENV_FILE := .env.$(ENV)
PROJECT  := webook-$(ENV)

# local 叠 override（build + 暴露宿主端口给 go run / DBeaver）；其余 env 只用主 compose（走 pull_policy）
ifeq ($(ENV),local)
COMPOSE := docker compose -p $(PROJECT) --env-file $(ENV_FILE) -f docker-compose.yaml -f docker-compose.local.yaml
else
COMPOSE := docker compose -p $(PROJECT) --env-file $(ENV_FILE) -f docker-compose.yaml
endif

# ── 服务分组 ──────────────────────────────────────────────────────────────────
# 数据面：应用运行的硬依赖
INFRA_SVCS := webook-mysql webook-redis webook-etcd webook-kafka webook-es webook-mongo
# 观测面：监控 + 链路 + exporter（ELK 在 elk profile 走 obs-elk；ollama 在 llm profile）
OBS_SVCS   := prometheus grafana zipkin otel-collector \
              webook-mysqld-exporter webook-redis-exporter webook-kafka-exporter webook-node-exporter
# 应用面（可构建）：按依赖顺序——gRPC 下游 → BFF → 异步 → 前端
BUILD_SVCS := webook-comment webook-interaction webook-relation webook-tag webook-search \
              webook-feed webook-chat webook-core webook-worker webook-migrator webook-fe
# nginx 无 build context（只 pull/up），放最后等上游就绪
APP_SVCS   := $(BUILD_SVCS) nginx

# SVCS 可覆盖任一分组（资源极紧时只起最小集）
INFRA := $(if $(SVCS),$(SVCS),$(INFRA_SVCS))
OBS   := $(if $(SVCS),$(SVCS),$(OBS_SVCS))
APPS  := $(if $(SVCS),$(SVCS),$(APP_SVCS))

.PHONY: help all infra obs obs-elk services service status logs down stop guard-env

help:
	@echo "deploy targets (ENV=local|dev|staging|prod, default local):"
	@echo "  make infra        - data plane: mysql redis etcd kafka es mongo (waits healthy)"
	@echo "  make obs          - observability: prometheus grafana zipkin otel + 4 exporters"
	@echo "  make obs-elk      - ELK stack (profile=elk, heavy, opt-in)"
	@echo "  make services     - app services ONE BY ONE (build then up; avoids parallel-build OOM)"
	@echo "  make service SVC=webook-core   - single service (build if local, then up)"
	@echo "  make all          - infra then services (no obs)"
	@echo "  make status       - docker compose ps"
	@echo "  make logs SVC=x   - follow logs (default webook-core)"
	@echo "  make stop         - stop all containers of this env (kept, up restores)"
	@echo "  make down         - stop + remove containers (volumes kept)"
	@echo ""
	@echo "  override group:   make infra SVCS=\"webook-mysql webook-redis\""
	@echo "  override timeout: make services WAIT_TIMEOUT=300"
	@echo ""
	@echo "  full ops (nuke/pull/--ghcr/regex match): use ./deploy.sh <env> <action>"

guard-env:
	@test -f $(ENV_FILE) || { echo "ERROR: $(ENV_FILE) not found. Run: cp $(ENV_FILE).example $(ENV_FILE)"; exit 1; }

# ── 数据面 ────────────────────────────────────────────────────────────────────
# --wait 等 healthcheck 通过再返回：应用服务起来时 mysql/kafka 必须已就绪，
# 否则 AutoMigrate / consumer 连接失败靠 restart 兜底，日志噪音大且慢。
infra: guard-env
	@echo "[infra] $(INFRA)"
	@$(COMPOSE) up -d --wait --wait-timeout $(WAIT_TIMEOUT) $(INFRA)
	@$(COMPOSE) ps $(INFRA)
	@echo "OK: data plane ready"

# ── 观测面 ────────────────────────────────────────────────────────────────────
obs: guard-env
	@echo "[obs] $(OBS)"
	@$(COMPOSE) up -d $(OBS)
	@$(COMPOSE) ps $(OBS)
	@echo "OK: observability up (grafana :3000, zipkin :9411, prometheus :9090)"

obs-elk: guard-env
	@echo "[obs-elk] logstash kibana filebeat (profile=elk)"
	@COMPOSE_PROFILES=elk $(COMPOSE) up -d webook-es-setup webook-logstash webook-kibana webook-filebeat
	@echo "OK: ELK up (kibana :5601)"

# ── 应用面（串行）─────────────────────────────────────────────────────────────
# 逐个调用 compose build：compose 对多个 service 会并行构建，
# COMPOSE_PARALLEL_LIMIT 只约束 up 的并发、管不到 build，--parallel 已废弃，
# 所以「一次只喂一个 service」是唯一可靠的串行手段。
services: guard-env
	@echo "[services] serial build+up: $(APPS)"
	@for s in $(APPS); do \
	  $(MAKE) --no-print-directory service ENV=$(ENV) SVC=$$s WAIT_TIMEOUT=$(WAIT_TIMEOUT) || exit 1; \
	done
	@echo "OK: all app services up"

service: guard-env
	@test -n "$(SVC)" || { echo "ERROR: SVC required, e.g. make service SVC=webook-core"; exit 1; }
	@echo "==> $(SVC)"
	@if [ "$(ENV)" = "local" ] && echo " $(BUILD_SVCS) " | grep -q " $(SVC) "; then \
	  echo "    [build] $(SVC)"; \
	  $(COMPOSE) build $(SVC) || exit 1; \
	fi
	@echo "    [up] $(SVC)"
	@$(COMPOSE) up -d --wait --wait-timeout $(WAIT_TIMEOUT) $(SVC)

all: infra services

# ── 运维 ──────────────────────────────────────────────────────────────────────
status: guard-env
	@$(COMPOSE) ps

logs: guard-env
	@$(COMPOSE) logs -f --tail=100 $(if $(SVC),$(SVC),webook-core)

stop: guard-env
	@$(COMPOSE) stop
	@echo "OK: $(ENV) stopped (containers kept)"

down: guard-env
	@$(COMPOSE) down
	@echo "OK: $(ENV) containers removed (volumes kept; use ./deploy.sh $(ENV) nuke to drop data)"
