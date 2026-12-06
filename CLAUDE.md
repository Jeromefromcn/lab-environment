# CLAUDE.md

Keep any additions to this file short and direct.

## Project

Docker Compose orchestration for an agent ops-troubleshooting sandbox. Simulates a microservices production environment with injectable faults, used to train and evaluate an SRE/RCA agent.

## Repo role

This repo owns: compose files, chaos scenario configs, build/eval scripts, observability configs (Prometheus/Grafana/Loki). It does NOT own application source code (see [`spring-petclinic-microservices`](https://github.com/Jeromefromcn/spring-petclinic-microservices) fork) or the MCP tool server (see [`ops-agent-toolkit-mcp`](https://github.com/Jeromefromcn/ops-agent-toolkit-mcp)).

## Cross-repo contract

These 3 repos don't share Claude Code session context — a session working in the fork or MCP repo has no memory of what this repo assumes. This file is the single source of truth for every value shared across repos; the fork's and MCP's `CLAUDE.md` link here instead of repeating them. **Before implementing anything in the fork or MCP repo that touches Consul KV, service discovery, or DB config, read this table first.**

| Concern | Convention | Consumed by |
|---|---|---|
| Consul KV static config | `config/<service>/data/<key>` (`db.host`, `db.port`, `db.name`, `db.user`, `redis.host`, `redis.port`). `db.password` is not in KV — it comes from the `lab-db-credentials` Secret as env `DATA_DB_PASSWORD` — seeded by `scripts/init-consul-kv.sh` | fork services, via `spring-cloud-starter-consul-config` (DB config not yet consumed on the fork side — see its `CHANGES.md`) |
| Consul KV chaos toggles | `chaos/<service>/<name>` — a separate top-level prefix, deliberately NOT under `config/`, so a toggle write never triggers Spring Cloud Consul Config's watch/refresh | fork's chaos-toggle watcher (planned, not yet implemented — see fork's `CHANGES.md`); MCP's `toggle_chaos_scenario` / `get_active_chaos_scenario` |
| Service names | `customers-service`, `vets-service`, `visits-service`, `api-gateway` — must equal `spring.application.name` in each fork service | K8s Service names (DNS), both KV conventions above |
| Service discovery | Compose: Docker network DNS (`http://<service>:<port>`). k3s: K8s Service DNS + Istio mesh load balancing. Consul is config center + chaos toggles only — no service registration | fork (`petclinic.services.*-url`), MCP `get_service_health` (via `HEALTH_SOURCE`) |
| DB names | `customers`, `vets`, `visits` (`POSTGRES_MULTIPLE_DATABASES` in `docker-compose.yml`) — must equal the `db.name` KV value seeded per service | fork's datasource config (planned, not yet implemented) |
| Chaos toggle names | `slow-query-enabled`, `downstream-error` (customers-service); `redis-timeout`, `slow-query-enabled` (visits-service) | `scripts/init-consul-kv.sh`, `scenarios/scenarios.yaml`, fork's chaos toggles (planned), MCP |
| Services actually deployed | Only `customers-service`, `vets-service`, `visits-service`, `api-gateway` are built/run. `admin-server` and `genai-service` exist in the fork's Maven reactor but are never built into `ops-lab/*` images or referenced in `docker-compose.yml` — no further work should target them | `scripts/build.sh`, `docker-compose.yml` |
| DB password | Compose sets `DATA_DB_PASSWORD` (default `petclinic`) on Postgres and the three business services. k3s keeps the `lab-db-credentials` SealedSecret. | Fork datasource `${data.db.password}` |
| Health source | `HEALTH_SOURCE=compose` in compose; `k8s` in k3s. | MCP `get_service_health` |
| Metrics service label | Every Prometheus `spring-boot-services` target carries `service: <service-name>`. | MCP `query_metric` |
| Dev entry point | `scripts/dev.sh up\|down\|reset\|eval\|status\|logs`. | Operator |

## Key commands

- `./scripts/build.sh` — build service images from the petclinic fork + the MCP server image, tag all as `ops-lab/<service>:dev`
- `./scripts/init-consul-kv.sh` — seed base config into Consul KV. Run after every `docker-compose up` — Consul runs in `-dev` mode and does not persist data.
- `./scripts/inject-chaos.sh <scenario>` — trigger a fault from `scenarios/scenarios.yaml`
- `./scripts/run-eval.sh` — batch-run all scenarios, score agent accuracy against ground truth. Requires `python3` + `PyYAML` (`pip install pyyaml`) and a logged-in `claude` CLI on PATH.
- `./scripts/dev.sh up` — build missing images, start the stack in staged order, wait for the gateway. Prefer this over the individual scripts. `down` keeps volumes; `reset --yes` deletes them; `eval` wraps `run-eval.sh`; `status` checks the four services' health.
- `./tests/test_config.sh` / `./tests/test_dev.sh` — contract (compose env, Prometheus labels) and `dev.sh` behaviour tests; no live stack needed.
- `./scripts/staged-up.sh` — start the stack in dependency-ordered, paced stages instead of all ~14 containers at once (this host has 4 cores; simultaneous JVM boots spike CPU to ~100%). Prefer this over plain `up -d`. Seeds Consul KV itself between stages 1 and 2, before any business service starts.
- `./scripts/staged-restart.sh` — restart the 4 business services one at a time (e.g. after `build.sh` produces new images). Prefer this over `docker-compose restart <services>`, which relaunches all 4 JVMs at once and spikes CPU the same way an unstaged startup does.
- `docker-compose up -d` / `docker-compose down -v` — start everything at once (fine for a quick restart when things are already warm) / fully reset the environment

## Conventions

- Compose references pre-built, tagged images (`ops-lab/<service>:dev`) — it does not build from the fork's source path directly. Build and orchestration are decoupled.
- Only expose ports actually needed in a browser (gateway, Grafana, Jaeger UI, Consul UI). Internal services (DB, Redis, Kafka, business services) stay on the compose network only.
- Every fault scenario in `scenarios.yaml` MUST have a `ground_truth` field — evaluation is scored against it.
- Don't add new middleware without updating `ROADMAP.md`'s component table.
- Every service sets `TZ: Asia/Hong_Kong` — this host runs other projects, keep container timestamps/logs on local time.
- Every service sets a bounded `logging` driver (`json-file`, `max-size: 10m`, `max-file: 3`) and a `deploy.resources.limits.memory` — this is a shared host, don't let one container's logs or memory use run unbounded.

## Full plan

See `ROADMAP.md` for phases, architecture, and rationale.
