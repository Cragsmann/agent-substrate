#!/usr/bin/env bash
# Docker shim for ate-setup on clusters whose nodes are not local docker
# containers (OpenShift, GKE, ...). ate-setup uploads the microVM sandbox
# assets to the in-cluster rustfs with `docker run --network container:<node>`,
# which reaches the rustfs ClusterIP from a kind node's netns. Elsewhere that
# container does not exist, so this shim runs the same aws CLI call in a
# short-lived pod in ate-system instead, labeled app=atelet so rustfs's
# NetworkPolicy admits it (see manifests/ate-install/kind/rustfs.yaml).
# Every other docker invocation goes to the real docker unchanged, and
# `docker info` succeeds even when Docker is not running, covering
# ate-setup's preflight.
#
# env.sh puts a symlink to this script on PATH as `docker` for ate-setup only.
set -o errexit -o pipefail

self_dir="$(cd "$(dirname "$0")" && pwd)"

# real_docker runs the docker outside this shim's directory.
real_docker() {
  local bin
  bin="$(PATH="${PATH//"${self_dir}":/}" command -v docker || true)"
  if [[ -z "${bin}" ]]; then
    echo "docker-rustfs-shim: docker is not installed" >&2
    return 127
  fi
  "${bin}" "$@"
}

docker_up() { real_docker info >/dev/null 2>&1; }

# Not a `run`: pass through. `info` is ate-setup's preflight, which nothing
# in this install actually needs Docker for, so answer it when Docker is down.
if [[ "${1:-}" != "run" ]]; then
  if [[ "${1:-}" == "info" ]] && ! docker_up; then
    exit 0
  fi
  real_docker "$@"
  exit $?
fi
shift

# Parse `run --rm -i --network container:NODE -e K=V ... IMAGE ARGS...`.
# Docker flags precede the image; everything after it is the container's
# command (aws takes args like `-` for stdin, which are not docker flags).
# An unknown flag before the image fails loudly rather than being dropped.
node=""
image=""
envs=()
cmd=()
args=("$@")
i=0
while [[ ${i} -lt ${#args[@]} ]]; do
  a="${args[${i}]}"
  if [[ -n "${image}" ]]; then
    cmd+=("${a}")
    i=$((i + 1))
    continue
  fi
  case "${a}" in
    --network)
      node="${args[$((i + 1))]}"
      node="${node#container:}"
      i=$((i + 2))
      ;;
    -e)
      envs+=("${args[$((i + 1))]}")
      i=$((i + 2))
      ;;
    --rm|-i|-t|-d|--detach)
      i=$((i + 1))
      ;;
    -*)
      echo "docker-rustfs-shim: unhandled docker flag '${a}'" >&2
      exit 125
      ;;
    *)
      image="${a}"
      i=$((i + 1))
      ;;
  esac
done

# A node that is a local docker container means a kind cluster: use the real
# docker unchanged. No --network at all is not ours to rewrite either.
if [[ -z "${node}" ]] || real_docker inspect "${node}" >/dev/null 2>&1; then
  real_docker run "$@"
  exit $?
fi

# OpenShift (or any remote-node cluster): run the aws CLI in a pod instead.
# The pod runs the same image the docker invocation named. Its label admits
# it through rustfs's NetworkPolicy (manifests.patch adds the rule); it must
# not reuse an app= label, which the atelet DaemonSet and ate-api-server
# Deployment select, or they adopt and delete the pod.
ns=ate-system
up=rustfs-uploader
oc delete pod "${up}" -n "${ns}" --ignore-not-found >/dev/null 2>&1
oc run "${up}" -n "${ns}" --restart=Never --labels=ate.dev/rustfs-uploader=true \
  --image="${image}" --command -- sleep 600 >/dev/null
oc wait --for=condition=Ready "pod/${up}" -n "${ns}" --timeout=300s >/dev/null

# Point the CLI at the in-cluster service rather than the ClusterIP the
# docker invocation carried, and keep the credentials and region as given.
xenv=()
for e in ${envs[@]+"${envs[@]}"}; do
  case "${e}" in
    AWS_ENDPOINT_URL=*) e="AWS_ENDPOINT_URL=http://rustfs.${ns}.svc:9000" ;;
  esac
  xenv+=("${e}")
done

# The amazon/aws-cli image's entrypoint is `aws`; oc exec does not apply
# entrypoints, so name it. -i carries the asset bytes `s3 cp -` reads.
exec oc exec -i "${up}" -n "${ns}" -- \
  env ${xenv[@]+"${xenv[@]}"} aws ${cmd[@]+"${cmd[@]}"}
