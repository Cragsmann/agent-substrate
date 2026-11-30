#!/usr/bin/env bash
# Checks that the logged-in cluster can run Agent Substrate.
# Requires Kubernetes 1.37+ (OCP 5.1+), where ClusterTrustBundle and
# PodCertificateRequest are GA in certificates.k8s.io/v1.
set -o errexit -o nounset -o pipefail
# shellcheck source=scripts/env.sh
source "$(dirname "$0")/env.sh"

echo "context: ${CONTEXT}"
oc whoami --show-server
oc version | tail -2
oc get infrastructure cluster -o jsonpath='platform: {.status.platform}{"\n"}'
oc get nodes -o custom-columns=NAME:.metadata.name,TYPE:.metadata.labels.node\\.kubernetes\\.io/instance-type,ARCH:.status.nodeInfo.architecture

missing=0
for r in clustertrustbundles podcertificaterequests; do
  if oc api-resources --api-group=certificates.k8s.io -o name | grep -q "^${r}\."; then
    echo "ok: ${r}"
  else
    echo "MISSING: ${r} (needs Kubernetes 1.37+ / OCP 5.1+)" >&2
    missing=1
  fi
done

# The microVM sandbox needs /dev/kvm on the nodes its workers run on. Without
# it the device plugin never advertises ate.dev/kvm and the worker pods stay
# Pending. GCP exposes it only with nested virtualization enabled on the VM
# (or on metal instances); cluster-bot/CI clusters have neither.
if [[ "${ATE_SANDBOX_CLASS:-}" == "microvm" ]]; then
  kvm=0
  for node in $(oc get nodes -l node-role.kubernetes.io/worker= -o name); do
    if oc debug "${node}" -- chroot /host sh -c 'test -e /dev/kvm' >/dev/null 2>&1; then
      echo "ok: ${node##*/} has /dev/kvm"
      kvm=1
    fi
  done
  if [[ "${kvm}" -eq 0 ]]; then
    echo "MISSING: no worker node has /dev/kvm; the microVM class needs nested virtualization or metal instances" >&2
    missing=1
  fi
fi
exit "${missing}"
