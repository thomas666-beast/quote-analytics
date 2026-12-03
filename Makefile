# ---------------------------------------------------------------------------
# Quote Analytics — Makefile
# ---------------------------------------------------------------------------
# Usage: make <target>
# Run `make help` to list all targets.
# ---------------------------------------------------------------------------

COMPOSE      := docker compose
PG_SERVICE   := postgres
CH_SERVICE   := clickhouse
PG_USER      := app
PG_DB        := appdb
CH_USER      := app
CH_PASSWORD  := change-this-password
CH_DB        := analytics
API_HOST     := 127.0.0.1
API_PORT     := 8000
VENV         := .venv
PYTHON       := $(VENV)/bin/python
PIP          := $(VENV)/bin/pip
UVICORN      := $(VENV)/bin/uvicorn
REQUESTS     := 500
CONCURRENCY  := 20

.DEFAULT_GOAL := help

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------
.PHONY: help
help: ## Show this help
	@echo "Quote Analytics — available targets:"
	@echo ""
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'
	@echo ""

# ---------------------------------------------------------------------------
# Environment / setup
# ---------------------------------------------------------------------------
.PHONY: venv
venv: ## Create the Python virtualenv
	python3 -m venv $(VENV)

.PHONY: install
install: venv ## Install Python dependencies into the venv
	$(PIP) install --upgrade pip
	$(PIP) install -r requirements.txt

.PHONY: env
env: ## Create .env from .env.example if missing
	@if [ ! -f .env ]; then \
		cp .env.example .env; \
		echo "Created .env from .env.example — edit it if needed."; \
	else \
		echo ".env already exists, leaving it alone."; \
	fi

# ---------------------------------------------------------------------------
# Databases (Docker)
# ---------------------------------------------------------------------------
.PHONY: up
up: ## Start PostgreSQL + ClickHouse in the background
	$(COMPOSE) up -d
	@echo "Waiting for databases..."
	@sleep 5
	$(COMPOSE) ps

.PHONY: down
down: ## Stop the containers (keeps data volumes)
	$(COMPOSE) down

.PHONY: reset
reset: ## Stop containers AND delete data volumes (DESTRUCTIVE)
	$(COMPOSE) down -v
	@echo "Volumes removed. Run 'make up' and re-run the schema/seeding steps."

.PHONY: logs
logs: ## Tail logs from both databases
	$(COMPOSE) logs -f

.PHONY: ps
ps: ## Show container status
	$(COMPOSE) ps

# ---------------------------------------------------------------------------
# Database shells
# ---------------------------------------------------------------------------
.PHONY: psql
psql: ## Open a psql shell in PostgreSQL
	$(COMPOSE) exec $(PG_SERVICE) psql -U $(PG_USER) -d $(PG_DB)

.PHONY: ch
ch: ## Open a clickhouse-client shell
	$(COMPOSE) exec $(CH_SERVICE) clickhouse-client \
		--user $(CH_USER) --password $(CH_PASSWORD) --database $(CH_DB)

# ---------------------------------------------------------------------------
# API
# ---------------------------------------------------------------------------
.PHONY: run
run: ## Run the FastAPI server with auto-reload
	$(UVICORN) app:app --reload --host $(API_HOST) --port $(API_PORT)

# ---------------------------------------------------------------------------
# Load + analytics
# ---------------------------------------------------------------------------
.PHONY: load
load: ## Fire simulated traffic at the API
	$(PYTHON) simulate_users.py

.PHONY: quote
quote: ## Call GET /quote once and pretty-print
	@curl -s http://$(API_HOST):$(API_PORT)/quote | $(PYTHON) -m json.tool

.PHONY: stats
stats: ## Call GET /stats (top 10) and pretty-print
	@curl -s "http://$(API_HOST):$(API_PORT)/stats?limit=10" | $(PYTHON) -m json.tool

# ---------------------------------------------------------------------------
# Consistency checks
# ---------------------------------------------------------------------------
.PHONY: counts
counts: ## Compare event counts: Postgres vs ClickHouse raw vs ClickHouse MV
	@echo "Postgres quote_events:"
	@$(COMPOSE) exec -T $(PG_SERVICE) psql -U $(PG_USER) -d $(PG_DB) \
		-tc "SELECT count(*) FROM quote_events;"
	@echo "ClickHouse raw events + MV total:"
	@$(COMPOSE) exec -T $(CH_SERVICE) clickhouse-client \
		--user $(CH_USER) --password $(CH_PASSWORD) --database $(CH_DB) \
		--query "SELECT (SELECT count() FROM quote_events) AS raw, \
		                (SELECT sum(served_count) FROM quote_counts) AS mv"

.PHONY: parts
parts: ## Show active ClickHouse parts per table/partition
	@$(COMPOSE) exec -T $(CH_SERVICE) clickhouse-client \
		--user $(CH_USER) --password $(CH_PASSWORD) --database $(CH_DB) \
		--query "SELECT table, partition, count() AS parts, sum(rows) AS rows \
		         FROM system.parts WHERE active AND database = '$(CH_DB)' \
		         GROUP BY table, partition ORDER BY table, partition"

# ---------------------------------------------------------------------------
# One-shot convenience
# ---------------------------------------------------------------------------
.PHONY: first-run
first-run: up install env ## First-time setup: start DBs, create venv, install deps, create .env
	@echo ""
	@echo "First-run done. Next:"
	@echo "  1. If the DBs are empty, load the schema + 12 quotes (see README)."
	@echo "  2. make run        (in one terminal)"
	@echo "  3. make load       (in another terminal)"
	@echo "  4. make stats"
