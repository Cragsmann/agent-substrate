#!/usr/bin/env bash
# Builds the counter demo image with ko, pushes it to kind-registry through a
# port-forward, and pins the demo templates to it and to the ghcr worker image.
# Demo images are not published to ghcr, so this replaces ko:// resolution.
set -o errexit -o nounset -o pipefail
# shellcheck source=scripts/env.sh
source "$(dirname "$0")/env.sh"

cd "${WORKTREE}"
oc port-forward -n ate-system svc/kind-registry 5001:5000 >/tmp/ate-pf.log 2>&1 &
pf=$!
trap 'kill "${pf}" 2>/dev/null || true' EXIT
until curl -sf http://localhost:5001/v2/ >/dev/null; do sleep 1; done

# Build for every architecture the cluster's nodes run, not the workstation's:
# an amd64 counter on arm64 nodes (e.g. CRC on Apple Silicon) crashes the
# golden actor with "exec format error" from runsc.
platforms=()
for arch in $(oc get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}' | tr ' ' '\n' | sort -u); do
  platforms+=("--platform=linux/${arch}")
done
ref="$(KO_DOCKER_REPO=localhost:5001 go run github.com/google/ko@v0.18.0 \
  build "${platforms[@]}" -B ./demos/counter)"
echo "counter image: ${ref}"

cd demos/counter
# Reset the demo templates to pristine before editing, so re-running this
# script, or switching ATE_SANDBOX_CLASS, starts from the upstream tag.
git checkout -- .

if [[ "${ATE_SANDBOX_CLASS}" == "microvm" ]]; then
  # Rewrite the counter pool and actor template to the microVM shape, keeping
  # the demo-counter names: the demo's registration deploys and waits on
  # those, and the scripts patch and verify them by name. The upstream
  # microvm pair differs beyond the class: 2 replicas, a configRef, and a
  # 120s wakeup probe (microVM boots slower than the 30s default).
  sed -e 's/ate-demo-counter-microvm/ate-demo-counter/g' \
      -e 's/counter-microvm/counter/g' \
      counter-microvm.yaml.tmpl > counter.yaml.tmpl
  sed -e 's/ate-demo-counter-microvm/ate-demo-counter/g' \
      -e 's/counter-microvm/counter/g' \
      counter-microvm-template.yaml.tmpl > counter-template.yaml.tmpl
fi

sed -i.bak "s#image: ko://go.ate.dev/substrate/demos/counter#image: ${ref}#; s#image: localhost:5001/counter@sha256:[0-9a-f]*#image: ${ref}#" \
  counter-template.yaml.tmpl
sed -i.bak -e "s#workerImage: ko://go.ate.dev/substrate/cmd/ateworker-gvisor#workerImage: ${WORKER_IMAGE_GVISOR}#" \
            -e "s#workerImage: ko://go.ate.dev/substrate/cmd/ateworker-microvm#workerImage: ${WORKER_IMAGE_MICROVM}#" \
  counter.yaml.tmpl
rm -f ./*.bak
grep -n "image:" counter.yaml.tmpl counter-template.yaml.tmpl
