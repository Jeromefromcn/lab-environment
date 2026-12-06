# Compose as the Primary Dev/Eval Environment

Date: 2026-12-06

## Context

- The lab currently runs on k3s: namespace `lab-environment`, ArgoCD Application
  `k3s/argocd/apps/lab-environment.yaml` in `docker-gitops`, always-on on
  `vps-oracle2` since 2026-09-24.
- The compose path in this repo has not been updated since 2026-07-27. The three
  commits after that date are k3s-oriented: image git-SHA tags plus a k3s import
  script, the DB password moved to a SealedSecret, and K8s-native service
  discovery recorded in the cross-repo contract.
- The eval harness is compose-coupled: `scripts/inject-chaos.sh` uses
  `docker compose exec -T consul`; `eval/mcp-config.json` points at
  `http://localhost:8865/mcp`; `scripts/init-consul-kv.sh` defaults to
  `localhost:8600`.
- The MCP tool layer has drifted K8s-native: `get_service_health` reads
  EndpointSlices and pods through an in-cluster service account, and
  `query_metric` builds `metric{service="<name>"}` while the compose Prometheus
  config currently sets only `env: lab`.
- The eval results in `eval/results/` are from 2026-07-31, before the k3s
  migration. No RCA evaluation has run against the k3s lab.

## Decision

Compose is the only always-on development and evaluation environment. The k3s
`lab-environment` app becomes demo-on-demand; the k3s cluster and its other
workloads are unchanged. The docker-gitops side is specified separately in
`docker-gitops: docs/superpowers/specs/2026-12-06-lab-environment-demo-on-demand-design.md`.

## Goals

- One command to bring the full compose stack up, reset it, run the eval suite,
  and inspect status.
- A clean, reproducible environment for every eval run.
- `get_service_health` and `query_metric` return correct data on compose.
- No changes to the k3s manifests from this repo.

## Non-goals

- Parity with the k3s lab: no Istio ambient, waypoint, canary, PDB, quota,
  mTLS, ServiceAccounts, traffic-generator, or multi-replica rollouts in
  compose.
- New fault scenarios or eval metrics.
- A second copy of the cross-repo contract. The contract stays in `CLAUDE.md`.

## Contract changes

The source of truth remains `CLAUDE.md` section "Cross-repo contract". Add
these rows:

| Concern | Convention | Consumed by |
|---|---|---|
| DB password | Compose sets `DATA_DB_PASSWORD` on Postgres and the three business services. k3s keeps the `lab-db-credentials` SealedSecret. | Fork datasource `${data.db.password}` |
| Health source | `HEALTH_SOURCE=compose` in compose; `k8s` in k3s. | MCP `get_service_health` |
| Metrics service label | Every Prometheus target carries `service: <service-name>`. | MCP `query_metric` |
| Dev entry point | `scripts/dev.sh up\|down\|reset\|eval\|status`. | Operator |

## Design

### 1. `docker-compose.yml`

- Point `postgres` at the same variable, so overriding it does not leave the
  services authenticating against a server that still expects the default:

  ```yaml
  POSTGRES_PASSWORD: ${DATA_DB_PASSWORD:-petclinic}
  ```

  Postgres applies this only when it initialises an empty volume; overriding
  on an existing stack needs `./scripts/dev.sh reset --yes`.

- Add to `customers-service`, `vets-service`, `visits-service`:

  ```yaml
  DATA_DB_PASSWORD: ${DATA_DB_PASSWORD:-petclinic}
  ```

- Add to `mcp-toolkit`:

  ```yaml
  HEALTH_SOURCE: compose
  ```

- Keep the existing ports, health checks, resource limits and logging config.

### 2. Prometheus

Replace the single `spring-boot-services` static config with one entry per
service, each carrying both labels:

```yaml
  - job_name: spring-boot-services
    metrics_path: /actuator/prometheus
    static_configs:
      - targets: ["customers-service:8081"]
        labels:
          env: lab
          service: customers-service
      - targets: ["vets-service:8083"]
        labels:
          env: lab
          service: vets-service
      - targets: ["visits-service:8082"]
        labels:
          env: lab
          service: visits-service
      - targets: ["api-gateway:8080"]
        labels:
          env: lab
          service: api-gateway
```

This makes the MCP `query_metric` query
`metric{service="<name>"}` work unchanged on compose.

### 3. `scripts/dev.sh`

A thin wrapper around the existing scripts. Commands:

| Command | Behaviour |
|---|---|
| `up` | If any `ops-lab/*:dev` image is missing, run `scripts/build.sh`. Then run `scripts/staged-up.sh`, which seeds Consul KV between stages. Wait for `http://localhost:180/api/vet/vets` to return 200 (timeout 300 s). Print the browser URLs. |
| `down` | `docker compose down`. Keeps volumes; Consul is `-dev` and non-persistent. |
| `reset` | Requires `--yes`. `docker compose down -v`, then `up`. |
| `eval` | `exec scripts/run-eval.sh "$@"`. |
| `status` | `docker compose ps` plus an HTTP check of the four business services' `/actuator/health`. |
| `logs [service...]` | `docker compose logs -f "$@"`. |

Implementation notes:

- `set -euo pipefail`; resolve the repo root from `${BASH_SOURCE[0]}`.
- Use `docker compose` (v2); do not add a v1 fallback.
- Do not print secrets. The default DB password is `petclinic`, matching the
  compose Postgres service.

### 4. `scripts/init-consul-kv.sh`

Update the comment only. The password is deliberately not seeded:

- compose supplies it as `DATA_DB_PASSWORD`;
- k3s supplies it from the `lab-db-credentials` SealedSecret.

No KV change.

### 5. README and `CLAUDE.md`

- State that compose is the primary dev/eval path.
- State that the k3s deployment is a demo-on-demand variant, managed from
  `docker-gitops`, and is not required for evaluation.
- Link the docker-gitops demo-on-demand spec by repo name and path.

## Acceptance

1. On a clean machine with images built, `./scripts/dev.sh up` brings the full
   stack up and the gateway serves.
2. `./scripts/dev.sh eval` runs every scenario in `scenarios/scenarios.yaml` and
   writes `eval/results/<run-id>/`.
3. `get_service_health` returns one passing instance for each of the four
   business services on compose.
4. `query_metric` returns data for a known Spring Boot HTTP metric. Verify the
   exact metric name against `http://localhost:9190/actuator/prometheus` at
   implementation time; do not assume it in advance.
5. `./scripts/dev.sh reset --yes` returns to a clean stack.
6. `./scripts/dev.sh down` stops the stack without deleting volumes.

## Risks

- Compose bit-rot: budget two to four days. Validate service discovery, the DB
  password and the metrics label before touching docker-gitops.
- Four-core host: staged startup is mandatory; do not boot all JVMs at once.
- Secret handling: the `petclinic` default is for local development only. Never
  commit a real credential.
- Metrics label drift: the contract row is the single source; the MCP query must
  not change.
- MCP dependency: `get_service_health` on compose requires the MCP spec's
  `HEALTH_SOURCE=compose` fallback.

## Rollout

1. Commit this spec and the implementation plan.
2. Implement the compose changes and `dev.sh`; smoke-test the stack.
3. Implement the MCP fallback (separate spec in `ops-agent-toolkit-mcp`).
4. Run the eval suite end-to-end.
5. Only then demote the k3s lab in `docker-gitops`.

## Rollback

The compose changes are additive and reversible. This spec does not modify the
k3s manifests or the running k3s lab.
