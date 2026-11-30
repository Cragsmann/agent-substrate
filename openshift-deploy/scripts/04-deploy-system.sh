#!/usr/bin/env bash
# Installs the Agent Substrate control plane from the ghcr release images.
# --kind selects the kind manifests (rustfs S3 snapshots, no GKE dependencies);
# it does not require the cluster to be kind.
set -o errexit -o nounset -o pipefail
# shellcheck source=scripts/env.sh
source "$(dirname "$0")/env.sh"

cd "${WORKTREE}"
ate_setup --rollout-timeout 300s deploy ate-system \
  --sandbox-classes="${ATE_SANDBOX_CLASS}" \
  --storage-bucket-name=ate-snapshots \
  --image-repo "${ATE_IMAGE_REPO}" --image-tag "${ATE_TAG}" \
  --credential-provider='{"name":"k8s.io"}' \
  --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client \
  2>&1 | tee /tmp/ate-deploy.log

oc get pods -n ate-system

# ate-setup's kind profile stages microVM assets for the workstation's arch
# only (microVMArches in microvm.go). Stage each arch the cluster's nodes
# have that the workstation does not, or those workers never find their
# assets and stay waiting for sandbox-runtimes.json.
if [[ "${ATE_SANDBOX_CLASS}" == "microvm" ]]; then
  host_arch="$(uname -m)"
  case "${host_arch}" in
    x86_64) host_arch=amd64 ;;
    aarch64) host_arch=arm64 ;;
  esac
  for node_arch in $(oc get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}' | tr ' ' '\n' | sort -u); do
    if [[ "${node_arch}" != "${host_arch}" ]]; then
      "${SCRIPTS_DIR}/stage-microvm-assets.sh" "${node_arch}"
    fi
  done
fi
