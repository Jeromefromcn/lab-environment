#!/bin/bash
# Builds the 4 business-service images from the spring-petclinic-microservices
# fork, plus the ops-agent-toolkit-mcp image, and tags them as
# ops-lab/<service>:dev, matching what docker-compose.yml expects (see
# CLAUDE.md conventions: compose references pre-built tagged images, it does
# not build from either sibling repo's source directly).
set -euo pipefail

FORK_DIR="${FORK_DIR:-../spring-petclinic-microservices}"
MCP_DIR="${MCP_DIR:-../ops-agent-toolkit-mcp}"

if [ ! -d "$FORK_DIR" ]; then
  echo "error: fork not found at '$FORK_DIR'. Set FORK_DIR to its path." >&2
  exit 1
fi

if [ ! -d "$MCP_DIR" ]; then
  echo "error: ops-agent-toolkit-mcp not found at '$MCP_DIR'. Set MCP_DIR to its path." >&2
  exit 1
fi

# maven module dir -> short service name used by docker-compose.yml
declare -A SERVICES=(
  [spring-petclinic-customers-service]=customers-service
  [spring-petclinic-vets-service]=vets-service
  [spring-petclinic-visits-service]=visits-service
  [spring-petclinic-api-gateway]=api-gateway
)

MODULES=$(IFS=,; echo "${!SERVICES[*]}")

echo "Building modules: $MODULES"
(
  cd "$FORK_DIR"
  ./mvnw -pl "$MODULES" -am clean install \
    -PbuildDocker -Ddocker.image.prefix=ops-lab -DskipTests
)

for module in "${!SERVICES[@]}"; do
  service="${SERVICES[$module]}"
  src="ops-lab/${module}:latest"
  dst="ops-lab/${service}:dev"
  echo "Tagging $src -> $dst"
  docker tag "$src" "$dst"
done

echo "Building mcp-toolkit from $MCP_DIR"
docker build -t ops-lab/mcp-toolkit:dev "$MCP_DIR"

echo "Done. Images:"
docker images "ops-lab/*" --format "  {{.Repository}}:{{.Tag}}"
