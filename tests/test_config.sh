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

echo "-- published ports bind via BIND_IP"
BIND_IP= docker compose config --format json | python3 -c '
import json, sys
published = {
    "consul": "8600", "prometheus": "9190", "grafana": "3100",
    "jaeger": "16786", "mcp-toolkit": "8865", "api-gateway": "180",
}
svc = json.load(sys.stdin)["services"]
for name, host_port in published.items():
    ports = svc[name]["ports"]
    assert len(ports) == 1, (name, ports)
    assert ports[0]["host_ip"] == "0.0.0.0", (name, ports[0])
    assert str(ports[0]["published"]) == host_port, (name, ports[0])
print("   ok")
'

echo "-- BIND_IP override"
BIND_IP=100.64.0.5 docker compose config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
for name in ("consul", "prometheus", "grafana", "jaeger", "mcp-toolkit", "api-gateway"):
    assert svc[name]["ports"][0]["host_ip"] == "100.64.0.5", name
print("   ok")
'

echo "-- no bare host port mappings remain"
if grep -Eq '^[[:space:]]+- "[0-9]+:[0-9]+"' docker-compose.yml; then
  echo "   found a bare host:container port mapping" >&2
  exit 1
fi
echo "   ok"

echo "all config tests passed"
