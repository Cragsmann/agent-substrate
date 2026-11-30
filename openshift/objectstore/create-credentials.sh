#!/usr/bin/env bash
# Copyright 2026 The Agent Substrate Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Creates the ate-system/rustfs-credentials Secret that rustfs.yaml and the
# objectstore-plugin sidecars both read.
#
# The credentials are generated here rather than checked in, because a
# committed access key is a committed access key even on a lab cluster. Run
# this once before `oc apply -f openshift/objectstore/`; it is a no-op on a
# namespace that already has the Secret, so rerunning it will not rotate a
# key out from under a running rustfs.
#
#   ./openshift/objectstore/create-credentials.sh
#
# Rotating deliberately means deleting the Secret and restarting both rustfs
# and every workload with an objectstore-plugin sidecar.

set -euo pipefail
umask 077

ns=ate-system

if oc -n "${ns}" get secret rustfs-credentials >/dev/null 2>&1; then
  echo "secret ${ns}/rustfs-credentials already exists; leaving it alone"
  exit 0
fi

env_file="$(mktemp)"
trap 'rm -f -- "${env_file}"' EXIT

printf 'RUSTFS_ACCESS_KEY=%s\nRUSTFS_SECRET_KEY=%s\n' \
  "$(openssl rand -hex 10)" "$(openssl rand -hex 20)" > "${env_file}"

oc -n "${ns}" create secret generic rustfs-credentials --from-env-file="${env_file}"
