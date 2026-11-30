#!/usr/bin/env bash
# Assembles and uploads the microVM sandbox assets for one architecture,
# for clusters whose nodes have a different arch than this workstation.
# ate-setup's kind profile stages only the host arch's assets (microVMArches
# in cmd/ate-setup/internal/steps/microvm.go), which is right on kind and
# wrong for, e.g., amd64 OpenShift nodes driven from an arm64 Mac. This
# assembles the same files ate-setup does, verifies them against the sha256
# digests the microvm SandboxConfig pins, and uploads them under those
# digests as object keys. atelet retries the fetch, so workers pick the
# assets up without a redeploy.
#
# Keep the versions in sync with the defaults in microvm.go.
set -o errexit -o nounset -o pipefail
# shellcheck source=scripts/env.sh
source "$(dirname "$0")/env.sh"

arch="${1:?usage: stage-microvm-assets.sh <amd64|arm64>}"
kata_version=4.3.1
cloud_hypervisor_version=v53.0
# Keep in sync with rustfsAWSCLIImage in microvm.go.
awscli_image=amazon/aws-cli:2.38.5@sha256:c8156a0e74e13929a42d7e60f0d4e14e7d28d980cd21822505d4bff80e5460c1
bucket="${STORAGE_BUCKET_NAME:-ate-snapshots}"

case "${arch}" in
  amd64) ch_asset=cloud-hypervisor-static ;;
  arm64) ch_asset=cloud-hypervisor-static-aarch64 ;;
  *)
    echo "unsupported arch '${arch}'" >&2
    exit 1
    ;;
esac

# digest prints the sha256 the SandboxConfig pins for an asset key.
# The layout in sandboxconfig-microvm.yaml.tmpl is:
#       <arch>:
#         <key>:
#           url: ...
#           sha256: "<hex>"
digest() { # <asset key>
  awk -v key="$1" -v arch="${arch}" '
    $0 == "      " arch ":" { inarch = 1; next }
    inarch && /^      [a-z0-9-]+:$/ { inarch = 0 }
    inarch && $0 == "        " key ":" { inkey = 1; next }
    inkey && /sha256:/ { gsub(/"/, "", $2); print $2; exit }
  ' "${WORKTREE}/manifests/ate-install/sandboxconfig-microvm.yaml.tmpl"
}

out="${WORKTREE}/bin/microvm-assets/${arch}"
mkdir -p "${out}"

# Every file must match the digest the SandboxConfig pins, or the upload
# would be of assets no worker will accept. check reports status; verify
# fails the script.
check() { # <file> <asset key>
  local want got
  want="$(digest "$2")"
  if [[ -z "${want}" ]]; then
    echo "could not read the ${arch} $2 digest from sandboxconfig-microvm.yaml.tmpl" >&2
    return 1
  fi
  [[ -f "$1" ]] || return 1
  got="$(shasum -a 256 "$1" | cut -d' ' -f1)"
  [[ "${got}" == "${want}" ]]
}
verify() { # <file> <asset key>
  if ! check "$@"; then
    echo "sha256 check failed for $1 ($2)" >&2
    exit 1
  fi
}

# Re-assemble only when a file is missing or does not match its pinned
# digest, so re-runs skip the ~600 MiB download.
if check "${out}/cloud-hypervisor" cloud-hypervisor \
  && check "${out}/virtiofsd" virtiofsd \
  && check "${out}/vmlinux" kata-kernel \
  && check "${out}/rootfs.img" kata-image; then
  echo ">> Assets already assembled in ${out}; skipping download."
else
  work="$(mktemp -d)"
  trap 'rm -rf "${work}"' EXIT

  echo ">> Downloading kata-static ${kata_version} (${arch})..."
  curl -fsSL -o "${work}/kata.tar.zst" \
    "https://github.com/kata-containers/kata-containers/releases/download/${kata_version}/kata-static-${kata_version}-${arch}.tar.zst"
  # Only the tree the assets live in; the full archive unpacks ~1 GiB.
  tar -xf "${work}/kata.tar.zst" -C "${work}" \
    opt/kata/share/kata-containers opt/kata/libexec/virtiofsd

  echo ">> Downloading cloud-hypervisor ${cloud_hypervisor_version} (${ch_asset})..."
  curl -fsSL -o "${out}/cloud-hypervisor" \
    "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/${cloud_hypervisor_version}/${ch_asset}"

  # The kernel, image and virtiofsd entries in the archive are symlinks; the
  # Go assembly chases them, so resolve the same way.
  real() { (cd "${work}" && python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"); }
  cp "$(real opt/kata/share/kata-containers/vmlinux.container)" "${out}/vmlinux"
  cp "$(real opt/kata/share/kata-containers/kata-containers.img)" "${out}/rootfs.img"
  cp "$(real opt/kata/libexec/virtiofsd)" "${out}/virtiofsd"

  verify "${out}/cloud-hypervisor" cloud-hypervisor
  verify "${out}/virtiofsd" virtiofsd
  verify "${out}/vmlinux" kata-kernel
  verify "${out}/rootfs.img" kata-image
fi

# s3 runs one aws CLI call through the docker shim, i.e. in the uploader
# pod inside the cluster. The node name is a placeholder: any name that is
# not a local docker container takes the pod path.
s3() { # <stdin file> <aws args...>
  local stdin_file="$1"
  shift
  bash "${SCRIPTS_DIR}/docker-rustfs-shim.sh" run --rm -i \
    --network container:openshift-node \
    -e AWS_ACCESS_KEY_ID=rustfsadmin -e AWS_SECRET_ACCESS_KEY=rustfsadmin \
    -e AWS_REGION=us-east-1 -e AWS_ENDPOINT_URL=http://rustfs.ate-system.svc:9000 \
    "${awscli_image}" "$@" < "${stdin_file}"
}

upload() { # <file> <asset key>
  local sha key
  sha="$(digest "$2")"
  key="microvm-assets/${arch}/${sha}"
  if s3 /dev/null s3api head-object --bucket "${bucket}" --key "${key}" >/dev/null 2>&1; then
    echo "   ${arch}/$2 already in s3://${bucket}/${key}; skipping."
    return
  fi
  echo "   ${arch}/$2 -> s3://${bucket}/${key}"
  s3 "$1" s3 cp - "s3://${bucket}/${key}"
}

echo ">> Uploading to s3://${bucket}/microvm-assets/${arch}/..."
upload "${out}/cloud-hypervisor" cloud-hypervisor
upload "${out}/virtiofsd" virtiofsd
upload "${out}/vmlinux" kata-kernel
upload "${out}/rootfs.img" kata-image
echo ">> Done."
