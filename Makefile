DB_SERVICE := db
DB_USER := ex_semantic_search
DB_NAME := ex_semantic_search_dev
BACKUP_DIR ?= backups
# Where original files are kept (see ExSemanticSearch.Storage / STORAGE_DIR)
STORAGE_DIR ?= $(or $(XDG_DATA_HOME),$(HOME)/.local/share)/ex_semantic_search/files

.PHONY: help setup start stop restart db-logs db-reset server test docker-clean backup restore

help:
	@echo "  setup         - pull Docker images and run mix setup"
	@echo "  start         - start PostgreSQL (waits until healthy)"
	@echo "  stop          - stop all services"
	@echo "  restart       - restart all services"
	@echo "  db-logs       - follow database logs"
	@echo "  db-reset      - drop, recreate, migrate and seed the dev database"
	@echo "  server        - start the Phoenix server"
	@echo "  test          - run the test suite"
	@echo "  backup        - back up the database and original files to $(BACKUP_DIR)/"
	@echo "  restore       - restore a backup: make restore STAMP=<timestamp> (stop the server first)"
	@echo "  docker-clean  - remove this project's containers and volumes (deletes DB data)"

setup:
	@docker compose pull
	@mix setup

start:
	@docker compose up -d --wait
	@echo "Database is up. Use 'make db-logs' to view logs."

stop:
	@docker compose down

restart: stop start

db-logs:
	@docker compose logs -f $(DB_SERVICE)

db-reset:
	@mix ecto.reset

server:
	@mix phx.server

test:
	@mix test

docker-clean:
	@docker compose down -v --remove-orphans

backup:
	@mkdir -p $(BACKUP_DIR)
	@stamp=$$(date +%Y%m%d-%H%M%S); \
	docker compose exec -T $(DB_SERVICE) pg_dump -U $(DB_USER) -d $(DB_NAME) -Fc > $(BACKUP_DIR)/db-$$stamp.dump && \
	mkdir -p "$(STORAGE_DIR)" && \
	tar -czf $(BACKUP_DIR)/files-$$stamp.tar.gz -C "$(STORAGE_DIR)" . && \
	echo "Backup $$stamp written to $(BACKUP_DIR)/ (db-$$stamp.dump, files-$$stamp.tar.gz)"

restore:
	@test -n "$(STAMP)" || { echo "Usage: make restore STAMP=<timestamp>"; ls $(BACKUP_DIR) 2>/dev/null; exit 1; }
	@test -f $(BACKUP_DIR)/db-$(STAMP).dump || { echo "No backup $(BACKUP_DIR)/db-$(STAMP).dump"; exit 1; }
	docker compose exec -T $(DB_SERVICE) pg_restore -U $(DB_USER) -d $(DB_NAME) --clean --if-exists --no-owner < $(BACKUP_DIR)/db-$(STAMP).dump
	mkdir -p "$(STORAGE_DIR)"
	tar -xzf $(BACKUP_DIR)/files-$(STAMP).tar.gz -C "$(STORAGE_DIR)"
	@echo "Restored backup $(STAMP)."
