# Agent Ops Lab — Environment

Docker Compose sandbox that simulates a typical internet-company microservices architecture, with injectable faults and recorded ground-truth answers, used to train and evaluate an SRE/RCA (root-cause-analysis) troubleshooting agent.

## Related repos

- **[`spring-petclinic-microservices`](https://github.com/Jeromefromcn/spring-petclinic-microservices)** (fork) — business services (Customers/Vets/Visits/Gateway), modified with chaos toggles
- **[`ops-agent-toolkit-mcp`](https://github.com/Jeromefromcn/ops-agent-toolkit-mcp)** — MCP tool server the agent uses to query this environment (logs, metrics, traces, service health/config)

## Architecture

```
Frontend → API Gateway → Customers / Vets / Visits (Java, Spring Boot)
                              │
                    Consul (discovery + config KV)
                    PostgreSQL, Redis
                    Prometheus + Grafana, Loki, Jaeger
```

See [`ROADMAP.md`](./ROADMAP.md) for the full phased plan, component rationale, and architecture diagrams.

## Quick start

Prerequisites: Docker with Compose v2 and `curl`. The first `up` builds images, so check out `spring-petclinic-microservices` and `ops-agent-toolkit-mcp` next to this repo (or set `FORK_DIR` / `MCP_DIR`).

```bash
git clone <this-repo>
cd lab-environment

./scripts/dev.sh up    # builds missing images, starts staged, seeds Consul KV
```

Compose is the primary development and evaluation environment. The k3s deployment is a demo-on-demand variant managed from `docker-gitops` and is not required for evaluation — see `docker-gitops: docs/superpowers/specs/2026-12-06-lab-environment-demo-on-demand-design.md`.

Then open:

| Service | URL |
|---|---|
| App | http://localhost:180 |
| Grafana | http://localhost:3100 |
| Jaeger | http://localhost:16786 |
| Consul | http://localhost:8600 |
| Prometheus | http://localhost:9190 |
| MCP | http://localhost:8865/mcp |

## Trigger a fault

```bash
./scripts/inject-chaos.sh redis_connection_timeout
```

Scenarios and their ground truth are defined in [`scenarios/scenarios.yaml`](./scenarios/scenarios.yaml).

## Run a full evaluation

```bash
./scripts/dev.sh eval
```

Runs every scenario in sequence, triggers the agent, and scores its conclusion against ground truth. Results land in `eval/results/`.

## Stop and reset

```bash
./scripts/dev.sh down          # stop, keep volumes
./scripts/dev.sh reset --yes   # delete volumes, clean stack
```

## Tests

The Python test needs `pytest` and `PyYAML` (`pip install pytest pyyaml`).

```bash
python3 -m pytest tests/test_run_eval.py   # eval summary writing
./tests/test_config.sh                     # compose env + Prometheus label contract
./tests/test_dev.sh                        # dev.sh behaviour (stubbed docker/curl)
```

## Full plan

See [`ROADMAP.md`](./ROADMAP.md).
