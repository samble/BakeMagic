# Common development tasks. Run `make` (or `make help`) to list them.

.DEFAULT_GOAL := help

UV ?= uv
NPM ?= npm
RUN := $(UV) run
DOCKER ?= docker
IMAGE ?= bakemagic
# Tag images with the short commit hash (plus -dirty when there are uncommitted changes).
TAG ?= $(shell git describe --always --dirty 2>/dev/null || echo dev)
# docker-run uses the host's network (Linux), so localhost inside the container is this
# machine: it reaches a Postgres that only listens on 127.0.0.1.
DOCKER_PORT ?= 8080
DOCKER_DATABASE_URL ?= postgresql+psycopg://bakemagic:bakemagic@localhost:5432/bakemagic
# aws-docker-build: Graviton (arm64) image on base images pinned by digest, so a commit
# always builds the same way. Refresh the digests with `make aws-base-digests`.
AWS_PLATFORM ?= linux/arm64
AWS_TAG ?= $(TAG)-arm64
AWS_PYTHON_IMAGE ?= python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
AWS_NODE_IMAGE ?= node:26-slim@sha256:abe7e5a82b61a8ef67b315b85497c9e65173387ccf2f4a029248184b8e020be5
AWS_UV_IMAGE ?= ghcr.io/astral-sh/uv:0.13.10@sha256:a3ea1357342c1a4bf9a0c53a3deb1b55379aefa037338d8113d5771efa01774f
DOCKER_RUN := $(DOCKER) run --rm --init --network host -e DATABASE_URL=$(DOCKER_DATABASE_URL)

.PHONY: help sync frontend-install setup dev dev-backend dev-frontend migrate db-reset seed-db \
	test test-backend test-frontend test-smoke lint docker-build docker-run aws-docker-build aws-base-digests \
	aws-setup aws-push aws-deploy aws-seed-db aws-restart aws-url aws-teardown

help: ## List the available commands
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  \033[36m%-17s\033[0m %s\n", $$1, $$2}'

# ---------- setup ----------

sync: ## Install the backend and dev tools into .venv with uv (from uv.lock)
	$(UV) sync

frontend-install: ## Install frontend dependencies
	cd frontend && $(NPM) install

setup: sync frontend-install ## sync + frontend-install

# ---------- run ----------

dev: ## Run the backend (:8000) and frontend (:5173) dev servers; Ctrl-C stops both
	@trap 'kill 0' INT TERM; \
	$(MAKE) --no-print-directory dev-backend & \
	$(MAKE) --no-print-directory dev-frontend & \
	wait

dev-backend: ## Run the API with auto-reload on :8000
	$(RUN) fastapi dev app/main.py --port 8000

dev-frontend: ## Run the Vite dev server on :5173 (proxies /api to :8000)
	cd frontend && $(NPM) run dev

# ---------- database ----------

migrate: ## Apply all pending migrations
	$(RUN) alembic upgrade head

db-reset: ## Drop ALL tables and data, then re-run migrations (asks first; YES=1 skips)
	$(RUN) python scripts/drop_tables.py $(if $(YES),--yes)
	$(MAKE) --no-print-directory migrate

seed-db: migrate ## Load the sample data in seed/ (after migrating); expects those ids to be free
	$(RUN) alembic -n seed upgrade head

# ---------- checks ----------

test: test-backend test-frontend test-smoke ## Run all tests

test-backend: ## Run the pytest suite (in-memory SQLite, no database needed)
	$(RUN) pytest

test-frontend: ## Lint and type-check the frontend
	cd frontend && $(NPM) run lint && $(NPM) exec -- tsc -b

test-smoke: ## Start the real API and built frontend on spare ports and check they respond
	NPM=$(NPM) scripts/smoke.sh

lint: ## Lint backend (ruff) and frontend (oxlint)
	$(RUN) ruff check .
	cd frontend && $(NPM) run lint

# ---------- docker ----------

docker-build: ## Build the app image (API + frontend), tagged bakemagic:<commit> and :latest (IMAGE=, TAG= override)
	$(DOCKER) build -t $(IMAGE):$(TAG) -t $(IMAGE):latest .

docker-run: docker-build ## Build, migrate, then run the image on :8080 (DOCKER_PORT=, DOCKER_DATABASE_URL=); Ctrl-C stops it
	$(DOCKER_RUN) $(IMAGE):$(TAG) alembic upgrade head
	@echo "BakeMagic on http://localhost:$(DOCKER_PORT) (API docs at /api/docs)"
	$(DOCKER_RUN) $(IMAGE):$(TAG) fastapi run app/web.py --port $(DOCKER_PORT)

aws-docker-build: ## Build for AWS Graviton (arm64) on digest-pinned bases, tagged bakemagic:<commit>-arm64
	@$(DOCKER) buildx inspect | grep -q '$(AWS_PLATFORM)' || { \
		echo "This Docker can't build $(AWS_PLATFORM) images. Register QEMU emulation, e.g.:"; \
		echo "  sudo apt install qemu-user-static   (persists across reboots)"; \
		echo "  docker run --privileged --rm tonistiigi/binfmt --install arm64   (until reboot)"; \
		exit 1; }
	$(DOCKER) build --platform $(AWS_PLATFORM) \
		--build-arg PYTHON_IMAGE=$(AWS_PYTHON_IMAGE) \
		--build-arg NODE_IMAGE=$(AWS_NODE_IMAGE) \
		--build-arg UV_IMAGE=$(AWS_UV_IMAGE) \
		-t $(IMAGE):$(AWS_TAG) .

aws-base-digests: ## Print the current digests of the base images, to refresh the pins above
	@for ref in $(foreach i,$(AWS_PYTHON_IMAGE) $(AWS_NODE_IMAGE) $(AWS_UV_IMAGE),$(firstword $(subst @, ,$(i)))); do \
		echo "$$ref@$$($(DOCKER) buildx imagetools inspect $$ref | awk '/^Digest:/ {print $$2}')"; \
	 done

# ---------- AWS (ECS on Fargate; see infra/aws.sh) ----------

aws-setup: ## Create/update the ECR repo, log group, IAM roles, ECS cluster and firewall rule (ALLOWED_CIDR=)
	infra/aws.sh setup

aws-push: aws-docker-build ## Build the arm64 image and push it to ECR
	infra/aws.sh push $(AWS_TAG)

aws-deploy: aws-push ## Push, run migrations, then roll the ECS service onto the new image
	infra/aws.sh deploy $(AWS_TAG)

aws-seed-db: ## Load the sample data in seed/ into the AWS database (run after aws-deploy; expects those ids free)
	infra/aws.sh seed

aws-restart: ## Restart the ECS tasks on the same image
	infra/aws.sh restart

aws-url: ## Print the app's current public address
	infra/aws.sh url

aws-teardown: ## Delete the ECS service/cluster, ECR repo, logs and IAM roles; keeps the database (asks first; YES=1 skips)
	YES=$(YES) infra/aws.sh teardown
