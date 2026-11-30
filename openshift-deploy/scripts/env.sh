# shellcheck shell=bash
# Shared settings for the OpenShift deploy scripts. Sourced, not run.
# Override any value by exporting it before running a script.

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(dirname "${SCRIPTS_DIR}")"
REPO_DIR="$(dirname "${DEPLOY_DIR}")"

# Upstream release whose manifests and ghcr images are installed. The manifests
# must match the image tag, so the scripts work in a worktree of that tag.
ATE_TAG="${ATE_TAG:-v1.0.1}"
ATE_UPSTREAM="${ATE_UPSTREAM:-https://github.com/agent-substrate/substrate.git}"
ATE_IMAGE_REPO="${ATE_IMAGE_REPO:-ghcr.io/agent-substrate/substrate}"
WORKTREE="${WORKTREE:-$(dirname "${REPO_DIR}")/substrate-${ATE_TAG}}"

# Sandbox class to deploy: gvisor (default) or microvm. microvm needs worker
# nodes with /dev/kvm (nested virtualization or metal); 00-check-cluster.sh
# verifies that before anything is installed.
ATE_SANDBOX_CLASS="${ATE_SANDBOX_CLASS:-gvisor}"

# Worker images for the counter demo, pinned by digest
# (crane digest ghcr.io/agent-substrate/substrate/ateworker-<class>:v1.0.1).
WORKER_IMAGE_GVISOR="${WORKER_IMAGE_GVISOR:-${ATE_IMAGE_REPO}/ateworker-gvisor:${ATE_TAG}@sha256:fd0c6a46d6c69d485856171e632906e774594bea9d00011a4d7038be3e084a2a}"
WORKER_IMAGE_MICROVM="${WORKER_IMAGE_MICROVM:-${ATE_IMAGE_REPO}/ateworker-microvm:${ATE_TAG}@sha256:c424bf0ca945bf0b4328d40b2709030f56195e90d7a7599a92b74423769111ab}"

case "${ATE_SANDBOX_CLASS}" in
  gvisor)  WORKER_IMAGE="${WORKER_IMAGE:-${WORKER_IMAGE_GVISOR}}" ;;
  microvm) WORKER_IMAGE="${WORKER_IMAGE:-${WORKER_IMAGE_MICROVM}}" ;;
  *)
    echo "ATE_SANDBOX_CLASS must be gvisor or microvm, got '${ATE_SANDBOX_CLASS}'" >&2
    return 1
    ;;
esac

# Plain-HTTP registry for actor images (crane digest registry:3).
REGISTRY_IMAGE="${REGISTRY_IMAGE:-docker.io/library/registry:3@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c}"

# ate-setup --kind runs `docker info` as a preflight, and its microVM asset
# upload drives docker directly. docker-rustfs-shim.sh answers the preflight
# when Docker is not running (nothing in this install builds with Docker) and
# reruns the rustfs uploads in a pod on clusters whose nodes are not local
# docker containers. env.sh puts it on PATH as `docker` for ate-setup only.
SHIM_DIR="${SHIM_DIR:-/tmp/ate-shim}"

CONTEXT="${CONTEXT:-$(oc config current-context)}"
export NO_DEV_ENV=1

ate_setup() {
  mkdir -p "${SHIM_DIR}"
  ln -sf "${SCRIPTS_DIR}/docker-rustfs-shim.sh" "${SHIM_DIR}/docker"
  PATH="${SHIM_DIR}:${PATH}" "${WORKTREE}/bin/ate-setup" --context "${CONTEXT}" --kind "$@"
}
