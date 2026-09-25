#!/bin/bash
# Builds the 4 business-service images from the spring-petclinic-microservices
# fork, plus the ops-agent-toolkit-mcp image, and tags them as
# ops-lab/<service>:dev, matching what docker-compose.yml expects (see
# CLAUDE.md conventions: compose references pre-built tagged images, it does
# not build from either sibling repo's source directly).
set -euo pipefail

FORK_DIR="${FORK_DIR:-../spring-petclinic-microservices}"
MCP_DIR="${MCP_DIR:-../ops-agent-toolkit-mcp}"

# The fork's pom.xml defaults container.platform to linux/amd64. On an arm64
# host that forces QEMU emulation, which crashes during
# `java -Djarmode=layertools -jar application.jar extract` (exit 255).
# Default to the host's native arch so the build stays native; override with
# CONTAINER_PLATFORM if a specific target is needed.
case "$(uname -m)" in
  x86_64) DEFAULT_PLATFORM=linux/amd64 ;;
  aarch64|arm64) DEFAULT_PLATFORM=linux/arm64 ;;
  *) DEFAULT_PLATFORM="" ;;
esac
CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-$DEFAULT_PLATFORM}"

if [ ! -d "$FORK_DIR" ]; then
  echo "error: fork not found at '$FORK_DIR'. Set FORK_DIR to its path." >&2
  exit 1
fi

if [ ! -d "$MCP_DIR" ]; then
  echo "error: ops-agent-toolkit-mcp not found at '$MCP_DIR'. Set MCP_DIR to its path." >&2
  exit 1
fi

# Immutable tags: a tag must identify exactly one commit, so refuse to build
# from a dirty tree.
for repo in "$FORK_DIR" "$MCP_DIR"; do
  if [ -n "$(git -C "$repo" status --porcelain)" ]; then
    echo "error: '$repo' has uncommitted changes; commit first so the image tag means something." >&2
    exit 1
  fi
done
FORK_TAG=$(git -C "$FORK_DIR" rev-parse --short=12 HEAD)
MCP_TAG=$(git -C "$MCP_DIR" rev-parse --short=12 HEAD)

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
    -PbuildDocker -Ddocker.image.prefix=ops-lab -DskipTests \
    ${CONTAINER_PLATFORM:+-Dcontainer.platform=$CONTAINER_PLATFORM}
)

for module in "${!SERVICES[@]}"; do
  service="${SERVICES[$module]}"
  src="ops-lab/${module}:latest"
  for tag in dev "$FORK_TAG"; do
    echo "Tagging $src -> ops-lab/${service}:${tag}"
    docker tag "$src" "ops-lab/${service}:${tag}"
  done
done

echo "Building mcp-toolkit from $MCP_DIR"
docker build -t ops-lab/mcp-toolkit:dev -t "ops-lab/mcp-toolkit:${MCP_TAG}" "$MCP_DIR"

echo "Done. Images:"
docker images "ops-lab/*" --format "  {{.Repository}}:{{.Tag}}"

echo "FORK_TAG=${FORK_TAG}"
echo "MCP_TAG=${MCP_TAG}"
