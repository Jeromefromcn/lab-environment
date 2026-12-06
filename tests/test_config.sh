#!/bin/bash
# Contract tests for the compose env wiring and the Prometheus service labels
# the MCP tool layer consumes. No containers are started.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

echo "-- compose default env"
docker compose config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
assert svc["postgres"]["environment"]["POSTGRES_PASSWORD"] == "petclinic", "postgres"
for name in ("customers-service", "vets-service", "visits-service"):
    assert svc[name]["environment"]["DATA_DB_PASSWORD"] == "petclinic", name
assert svc["mcp-toolkit"]["environment"]["HEALTH_SOURCE"] == "compose"
print("   ok")
'

echo "-- compose DATA_DB_PASSWORD override"
DATA_DB_PASSWORD=override docker compose config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
assert svc["postgres"]["environment"]["POSTGRES_PASSWORD"] == "override", "postgres"
for name in ("customers-service", "vets-service", "visits-service"):
    assert svc[name]["environment"]["DATA_DB_PASSWORD"] == "override", name
print("   ok")
'

echo "-- prometheus service labels"
python3 - <<'PY'
import yaml
cfg = yaml.safe_load(open("observability/prometheus/prometheus.yml"))
job = next(j for j in cfg["scrape_configs"] if j["job_name"] == "spring-boot-services")
got = {sc["targets"][0]: sc["labels"] for sc in job["static_configs"]}
assert got == {
    "customers-service:8081": {"env": "lab", "service": "customers-service"},
    "vets-service:8083": {"env": "lab", "service": "vets-service"},
    "visits-service:8082": {"env": "lab", "service": "visits-service"},
    "api-gateway:8080": {"env": "lab", "service": "api-gateway"},
}, got
print("   ok")
PY

echo "all config tests passed"
