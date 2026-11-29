DB_SERVICE := db

.PHONY: help setup start stop restart db-logs db-reset server test docker-clean

help:
	@echo "  setup         - pull Docker images and run mix setup"
	@echo "  start         - start PostgreSQL (waits until healthy)"
	@echo "  stop          - stop all services"
	@echo "  restart       - restart all services"
	@echo "  db-logs       - follow database logs"
	@echo "  db-reset      - drop, recreate, migrate and seed the dev database"
	@echo "  server        - start the Phoenix server"
	@echo "  test          - run the test suite"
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
