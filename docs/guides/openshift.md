---
title: "Installing on OpenShift"
linkTitle: "OpenShift"
weight: 19
description: >
  Install Agent Substrate on OpenShift: the cluster-scoped prerequisites, the node configuration, and what the --openshift overlay changes.
---

# Installing Agent Substrate on OpenShift

Agent Substrate installs on OpenShift with the stock `ate-setup deploy`, plus
one flag and a set of prerequisites that have no equivalent on a cluster
without SecurityContextConstraints.

Nothing here relaxes OpenShift's defaults cluster-wide. SELinux stays
enforcing, no workload becomes privileged, and `restricted-v2` remains the SCC
every pod that can live inside it gets. The three workloads that cannot —
atelet, the gVisor workers and the bundled PostgreSQL — get an SCC apiece,
bound to one ServiceAccount each, granting the specific thing each needs and
nothing beyond it. Every file under `openshift/` carries a header explaining
what it grants and what denial produced it; this guide is the order to apply
them in.

Verified against OpenShift 5.1, both single-node and three masters plus three
workers. The two shapes differ in ways that matter here: only the second runs
the workloads on machines that are not masters, and so only the second
exercises the `worker` half of [step 4](#4-node-configuration).

## What is different on OpenShift

| | Upstream install | On OpenShift |
|---|---|---|
| Container UID | pinned to `65532` in the manifests | assigned from the namespace's SCC range; `runAsNonRoot` still enforced |
| Binding `:443` | `CAP_NET_BIND_SERVICE` | the `net.ipv4.ip_unprivileged_port_start` pod sysctl, which is netns-scoped and grants nothing else |
| Actor image pulls | node pull secrets, kubelet credential providers | atelet pulls them itself; see [Locally built images](#locally-built-images) |
| Snapshot storage | a cloud bucket | a cloud bucket, or the in-cluster rustfs under `openshift/objectstore/` |
| atelet's `/var/lib/ate` | writable hostPath | needs an SELinux file context; see [Node configuration](#4-node-configuration) |
| Worker cgroup delegation | `/sys/fs/cgroup` remounted read-write by the worker | asked of CRI-O up front by annotation |
| Envoy metrics | a GKE `PodMonitoring` | an optional prometheus-operator `PodMonitor` |

The `--openshift` flag covers only the first, second, fourth and seventh rows,
because those are manifest changes. The rest are cluster-scoped or node-scoped
objects that an installer running with a user's credentials has no business
creating implicitly.

## Before you start

You need:

- `oc` authenticated as a user who can create `SecurityContextConstraints`,
  `ClusterRole`s and `MachineConfig`s — `cluster-admin` in practice.
- An `ate-setup` binary, and `ko` only if you intend to build images.
- Somewhere to put snapshots: either an object storage bucket, or the willingness
  to run the bundled rustfs (step 2).
- A maintenance window. Step 4 reboots every machine in both the `master` and
  `worker` pools. On a single-node cluster that is a full outage of several
  minutes.

Check the first one before anything else:

```bash
oc auth can-i create securitycontextconstraints.security.openshift.io
oc auth can-i create machineconfigs.machineconfiguration.openshift.io
```

## 1. Security context constraints

```bash
oc apply -f openshift/scc/
```

This creates the `ate-system` and `ate-demo-counter` namespaces up front — the
SCC role bindings have to name ServiceAccounts in them before `ate-setup` runs
— and four SCCs:

| SCC | ServiceAccount | Grants over `restricted-v2` |
|---|---|---|
| `substrate-atelet` | `ate-system/atelet` | `/var/lib/ate` and the two kubelet socket directories as hostPaths, `/dev` read-only, UID 0, the four file-ownership capabilities, a fixed MCS level, and the `ate_atelet.process` domain |
| `substrate-ateworker-gvisor` | `ate-demo-counter/ateworker` | the capability set `runsc` needs to build a sandbox, UID 0, the worker's own state hostPath, the same MCS level, and the `ate_worker.process` domain |
| `substrate-ateworker-microvm` | *(none — see below)* | the capability set a `kata` + `cloud-hypervisor` worker needs, UID 0, the worker's state hostPath and `/dev/net/tun`, the same MCS level and domain |
| `substrate-postgres` | `ate-system/substrate-postgres` | UID 0 and `fsGroup` 70, nothing else |

All four keep `allowPrivilegedContainer: false`,
`allowPrivilegeEscalation: false`, no host network, PID or IPC namespace, and
no host ports.

The first, second and fourth are each bound by a `RoleBinding` to exactly one
ServiceAccount. `substrate-ateworker-microvm` ships **unbound**: nothing in
this install creates a micro-VM `WorkerPool` (see [Known gaps](#known-gaps)), and
binding it would hand `ate-demo-counter`'s `ateworker` a capability set nothing
it runs needs. Bind it in the namespace of the first micro-VM pool:

```bash
oc create rolebinding substrate-ateworker-microvm-scc \
  --clusterrole=substrate-ateworker-microvm-scc \
  --serviceaccount=<namespace>:ateworker -n <namespace>
```

> [!NOTE]
> Binding both worker SCCs in one namespace is safe but not advisable. It is
> safe because their capability sets differ in both directions — a gVisor pod
> asks for `NET_RAW` and `IPC_LOCK`, which the micro-VM SCC does not allow, and
> a micro-VM pod asks for `MKNOD`, `FSETID` and `SETPCAP`, which the gVisor SCC
> does not — so each pod validates against exactly one of them and OpenShift's
> choice is not ordering-dependent. It is still better to bind only the SCC for
> the class that namespace actually runs.

> [!IMPORTANT]
> The worker SCC is bound **per namespace**, not cluster-wide. The shipped
> `RoleBinding` covers `ate-demo-counter` only. A `WorkerPool` in any other
> namespace needs its own copy of the `RoleBinding` at the bottom of
> `openshift/scc/11-ateworker-gvisor-scc.yaml`, pointing at that namespace's
> `ateworker` ServiceAccount. That is deliberate: it keeps each grant visible
> in a diff rather than hidden behind a cluster-wide binding.

The headers in each file list, item by item, which denial made the grant
necessary. Read them before adopting these on a cluster you care about —
`substrate-postgres` in particular exists only because the upstream PostgreSQL
image cannot start under an arbitrary UID, and it can be retired by an image
built around `nss_wrapper`.

## 2. Snapshot storage

Checkpoint and resume need an S3-compatible endpoint. If you have a real
bucket, point `--storage-bucket-name` and `--snapshot-location` at it and skip
this step.

Otherwise the bundled single-replica rustfs is enough for the demos:

```bash
./openshift/objectstore/create-credentials.sh   # generates ate-system/rustfs-credentials
oc apply -f openshift/objectstore/
```

The script generates the key pair rather than shipping one, and is a no-op if
the Secret already exists, so rerunning it will not rotate a key out from under
a running rustfs. A `NetworkPolicy` next to the Deployment admits only
`ate-api-server`, `atelet` and the bucket-init Job — reachability is the second
half of rustfs's access control, since both sidecars share one static key pair.

> [!WARNING]
> One replica, one PVC, no replication, no backups. If the volume is lost,
> every checkpoint is lost with it. This is lab storage.

Snapshot URIs stay `gs://…` even on rustfs. The scheme is part of the logical
name the control plane stores; the sidecar's own `ATE_STORAGE_BACKEND=s3`
decides how bytes actually move.

## 3. Internal registry access

Only needed if you will run images the release does not publish — the demo
actors, or a component built from a working tree. Skip it if every image comes
from `--image-repo`.

```bash
oc apply -f openshift/registry/
```

This creates the `ate-images` namespace (images live there rather than in a
demo namespace, so `ate-setup delete demo counter` does not take them with it),
a service-CA bundle for atelet to trust the registry's certificate, and four
read-only `system:image-puller` `RoleBinding`s scoped to `ate-images` alone.

Four, because there are two pull paths and the kubelet's spans namespaces.
atelet pulls actor images itself and anonymously, so its binding is for
`system:unauthenticated`. The kubelet pulls every other image as the pod's
ServiceAccount, and a ServiceAccount may pull from the internal registry in
its *own* namespace only — so one binding per namespace that runs a pod whose
image is in `ate-images`: `ate-system`,
`podcertificate-controller-system` (the installer gives the pod certificate
controller a namespace of its own), and `ate-demo-counter` (worker pods are
pulled in the pool's namespace, not in `ate-system`). Each fails with
`authentication required` when unbound, and a node that has already cached the
layer will hide that until something forces a re-pull.

The OpenShift convention is to push an image to the project that runs it,
which needs no binding at all — every project already grants its own
ServiceAccounts `system:image-puller` on itself. That is why nothing here
mentions `ate-system`'s own images. It does not reach the two images with more
than one consumer: actor images are pulled anonymously rather than by any
ServiceAccount, and `ateworker-gvisor` is pulled in whatever namespace a
`WorkerPool` is created in — names known only at runtime. Hence one project
that holds images and runs nothing, which bounds what a read-only grant to it
can expose.

The bundle is created empty and filled in by the service-CA operator, which
took up to a minute on the cluster this guide was written against. An atelet
that starts before then has no bundle to read and fails actor pulls with
`x509: certificate signed by unknown authority`; the later steps leave enough
time, but if you are scripting this, wait for it:

```bash
oc wait --for=jsonpath='{.data.service-ca\.crt}' \
  configmap/ate-registry-trust -n ate-system --timeout=5m
```

## 4. Node configuration

Three files. Apply them together — they are a single reboot.

```bash
oc apply -f openshift/node/99-ate-selinux-policy.yaml
oc apply -f openshift/node/99-ate-cgroup-delegation.yaml
oc apply -f openshift/node/99-ate-var-lib-label.yaml
```

| File | What it installs | Why |
|---|---|---|
| `99-ate-selinux-policy.yaml` | the `ate_substrate` SELinux module and the two udica templates it inherits from | gives atelet and the workers the domains their SCCs ask for; without it CRI-O cannot resolve the type and the sandbox fails to start |
| `99-ate-cgroup-delegation.yaml` | a CRI-O workload drop-in keyed on `cgroup2-mount-hierarchy-rw.crio.io` | lets a worker pod ask for a read-write cgroup v2 hierarchy instead of remounting one itself |
| `99-ate-var-lib-label.yaml` | a boot-time unit that labels `/var/lib/ate` `container_file_t` | the kubelet creates the hostPath as `var_lib_t`, which atelet may read but not write |

Each file holds *two* `MachineConfig`s, `99-master-…` and `99-worker-…`,
identical but for the name and the pool they select. Both are needed: a
`MachineConfig` selects exactly one pool, atelet is a DaemonSet so it runs on
every node, and on a cluster with dedicated workers the worker pods never land
on a master — those are tainted `NoSchedule`. A master-only install is the
shape that works on a single node and then fails on a real cluster, with the
worker pods stuck at CRI-O being unable to resolve `ate_worker.process`. Where
the worker pool has no machines, as on a single node, the worker document is
inert.

Do not hand-copy the pair. Edit the source — the `.cil`, the `.conf`, the
`.service` — and re-run the matching `generate-machineconfig.sh`, which emits
both documents from it.

> [!CAUTION]
> This drains and reboots every machine in **both** pools. On a single-node
> cluster the API is unavailable for several minutes.
>
> If a substrate is already running, the drain takes its worker pods with it,
> and every actor one was hosting ends up `ACTOR_STATE_CRASHED` with `worker
> pod went away while hosting the actor`. The actor itself survives, as does
> its last durable snapshot: `kubectl ate revert actor <name> -a <atespace>`
> puts it back to `ACTOR_STATE_SUSPENDED`, and the next request to it resumes
> from that snapshot. Only the progress made after the snapshot is lost.
> Prefer to do step 4 before there is anything running to lose.

Wait for the rollout on both pools, and check neither went `Degraded`:

```bash
pools=$(oc get mcp -o jsonpath='{range .items[?(@.status.machineCount>0)]}{.metadata.name} {end}')
for pool in $pools; do
  oc wait --for=condition=Updating=True machineconfigpool/$pool --timeout=10m
done
for pool in $pools; do
  oc wait --for=condition=Updated=True machineconfigpool/$pool --timeout=45m
  oc get mcp $pool -o jsonpath='{range .status.conditions[?(@.type=="Degraded")]}{.status} {.message}{end}'
done
```

Wait for `Updating` on every pool *before* waiting on `Updated` on any of them.
For the first minutes after the apply a pool still carries the conditions of
the update before it — `Updated=True`, `Updating=False` — so waiting on
`Updated=True` alone returns immediately, against the *previous* rollout, and
everything after it runs on a node that has not rebooted yet.

The pool list is computed rather than written out because a pool with no
machines never goes `Updating`. On a single-node cluster the node is in
`master` and `worker` is empty, so a hardcoded `for pool in master worker`
blocks for the full `--timeout` on `worker` and then fails — after the real
rollout has already happened. Deriving the list from `machineCount` also
covers custom pools, which a hardcoded list silently skips.

Timing varies more than you would expect: the Machine Config Operator set
`Updating=True` two seconds after the apply on one single-node cluster and
three minutes after it on another, and twelve seconds on the three-and-three
cluster. Pools roll in parallel, but within a pool machines are drained one at
a time, so budget on the order of ten minutes per machine in the largest pool.

> [!IMPORTANT]
> **Do not hand-edit a file one of these owns.** If `/etc/crio/crio.conf.d/99-ate-cgroup-delegation.conf`
> or the SELinux module on the node differs from what the rendered
> MachineConfig says it should be, the Machine Config Daemon marks the pool
> `Degraded=True` and refuses the *entire* update, including unrelated ones.
> Recovering means putting the file back byte for byte. Edit the source
> (`openshift/node/crio/ate-cgroup-delegation.conf`,
> `openshift/node/selinux/ate_substrate.cil`), re-run the matching
> `generate-machineconfig.sh`, and apply.

Verify on the nodes once they are back. Check at least one machine from each
pool — the whole point of the pair above is that the worker pool is configured
too, and only a worker node proves it:

```bash
for node in $(oc get nodes -o name); do
  echo "== $node"
  oc debug -q "$node" -- chroot /host sh -c \
    'cat /etc/crio/crio.conf.d/99-ate-cgroup-delegation.conf; \
     semodule -l | grep ate_substrate; getenforce; ls -Zd /var/lib/ate'
done
```

Expect, on every node, the drop-in's three lines, `ate_substrate`,
`Enforcing`, and `system_u:object_r:container_file_t:s0`. `oc debug` is used
rather than `ssh` because it needs no key and works on a cluster whose nodes
have no routable address.

## 5. Install the control plane

```bash
ate-setup deploy ate-system \
  --openshift --sandbox-classes=gvisor \
  --storage-bucket-name=ate-snapshots --snapshot-location=gs://ate-snapshots/ \
  --credential-provider='{"name":"k8s.io"}' \
  --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client \
  --image-repo ghcr.io/agent-substrate/substrate --image-tag v1.0.1 \
  --rollout-timeout 8m
```

`--rollout-timeout` is raised from its 60s default because a cluster pulling
every image for the first time will not have `atelet` ready in a minute.

`--openshift` layers the `openshift` kustomize component
(`manifests/ate-install/components/openshift/`) over every control plane apply.
It:

- removes the pinned `runAsUser`/`runAsGroup` from `ate-api-server`,
  `atenet-egress`, `atenet-router`'s Envoy sidecar, `k8s-credential-provider`
  and `postgres`, so the SCC assigns one from the namespace range;
- replaces the dropped `CAP_NET_BIND_SERVICE` with
  `net.ipv4.ip_unprivileged_port_start`, set to the lowest port the workload
  actually binds;
- points the objectstore sidecars at rustfs and mounts the credentials Secret;
- removes atelet's `--image-credential-provider-*` flags and the host mounts
  behind them, and adds the service-CA bundle through `SSL_CERT_DIR`;
- names the `substrate-postgres` ServiceAccount on the database StatefulSet;
- drops the GKE-only `PodMonitoring` object, which would otherwise fail the
  install before anything is applied.

Everything should be `Ready`:

```bash
oc -n ate-system get deploy,statefulset,job
```

## 6. The counter demo

```bash
ate-setup deploy demo counter --openshift \
  --storage-bucket-name=ate-snapshots --snapshot-location=gs://ate-snapshots/ \
  --image-repo ghcr.io/agent-substrate/substrate --image-tag v1.0.1 \
  --image-overrides counter=<your counter image by digest> \
  --rollout-timeout 8m
```

`deploy demo counter` has no `--sandbox-classes` flag; the pool names its class
itself. The `--image-overrides` entry is needed because no release publishes
the demo actor images — see [Locally built images](#locally-built-images).

The demo's `WorkerPool` carries the annotation that activates the CRI-O
workload from step 4:

```yaml
  template:
    annotations:
      cgroup2-mount-hierarchy-rw.crio.io: "true"
```

It is inert on a node without that drop-in and on runtimes other than CRI-O, so
it costs nothing on kind or GKE. **Any other `WorkerPool` you create on
OpenShift needs it too.** Only `counter` and `counter-microvm` carry it; the
rest of the bundled demos — jupyter, egress, egress-microvm,
claude-code-multiplex, parking, sandbox and multi-template — do not, and their
workers will exit at startup with `while setting up cgroup delegation` until
they do. Each also needs a `substrate-ateworker-gvisor`
`RoleBinding` in its namespace, and — on a from-source install, where the
worker image is in `ate-images` — a `system:image-puller` `RoleBinding` there
for `system:serviceaccounts:<namespace>`, or the pool's pods sit in
`ImagePullBackOff` with `authentication required`. `openshift/registry/` and
`openshift/scc/` ship all three for `ate-demo-counter` as the worked example.
The egress demo has been run this way, by applying them by hand after
`deploy demo egress`; the rest have not.

## 7. Verify

The install is only proven by an actor that keeps its memory across a
checkpoint. A Ready control plane is not a substitute.

```bash
kubectl ate create actor acc1 -a ate-demo-counter --template counter
kubectl ate proxy actor acc1 -a ate-demo-counter 8100:80 &

curl http://127.0.0.1:8100/    # preserved memory count: 1
curl http://127.0.0.1:8100/    # preserved memory count: 2
curl http://127.0.0.1:8100/    # preserved memory count: 3

kubectl ate suspend actor acc1 -a ate-demo-counter --mode=sync
kubectl ate get actor acc1 -a ate-demo-counter   # ACTOR_STATE_SUSPENDED, WORKER POD <none>

curl http://127.0.0.1:8100/    # preserved memory count: 4   <- not 1
kubectl ate get actor acc1 -a ate-demo-counter   # RUNNING again, on a different worker pod
```

The count resuming at 4 rather than resetting to 1 is the check: the actor was
checkpointed to object storage, its worker was released, and a different worker
restored it.

## Optional: the e2e suites

`internal/e2e/suites` runs against OpenShift, but the wrapper CI uses,
`hack/run-e2e-kind.sh`, sets up a kind cluster and exports kind-specific
environment. Driving `hack/run-e2e.sh` directly means supplying the same
things by hand.

The control plane has to be installed with `--e2e-tuning` and with the
suites' router client allowlisted, or every test that calls an actor fails
with `remote error: tls: unknown certificate`:

```bash
go run ./cmd/ate-setup deploy ate-system --openshift --e2e-tuning \
  --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-e2e-router-client/sa/router-client \
  …                                     # the rest as in step 5

go run ./cmd/ate-setup deploy demo counter --openshift   # fixtures the suites copy
go run ./cmd/ate-setup deploy demo egress   --openshift
```

Then run them with the bucket the install used and a StorageClass that
exists on the cluster (the default, `csi-nfs-sc`, is the kind one):

```bash
export BUCKET_NAME=ate-snapshots SNAPSHOT_LOCATION=gs://ate-snapshots/
hack/run-e2e.sh -args --storage-class <your-storageclass>
```

`BUCKET_NAME` and `SNAPSHOT_LOCATION` are exported by `run-e2e-kind.sh`, not
by `run-e2e.sh`; without them the snapshot tests fail with `environment
variable SNAPSHOT_LOCATION is not set`.

**Each namespace a suite creates needs the two things step 1 and step 4 gave
`ate-demo-counter`**, and nothing supplies them: a
`substrate-ateworker-gvisor` `RoleBinding` for its `ateworker` ServiceAccount,
and `cgroup2-mount-hierarchy-rw.crio.io` on its `WorkerPool`. They cannot be
applied up front, because the names are only known at test time — the harness
generates random ones labelled `ate.dev/e2e=true`, and the probe fixtures add
fixed `ate-e2e-*` ones that carry no label at all. Without them the pool's
ReplicaSet reports `FailedCreate … unable to validate against any security
context constraint` and the test times out waiting for a golden snapshot.
Dev-built images need a third: `system:image-puller` on `ate-images` for
`system:serviceaccounts:<namespace>`. A small loop that watches for those
namespaces and applies all three covers it; closing the gap properly means
either giving the harness an OpenShift mode or making the grant cluster-wide,
and the second is the thing this guide exists to avoid.

With that supplied, 19 of the 20 suites pass on single-node OpenShift 5.1.
The exception is `metrics`, which scrapes an `opentelemetry-collector`
Service that only the `--kind` overlay deploys. The egress suites
(`egresscredinject`, `egressmitm`, `networking`) additionally need
`hack/setup-e2e-egress-tls-kind.sh` — despite the name it only needs
`KUBECTL_CONTEXT`, and its patch is SCC-clean — or their local TLS origins
come back `503 upstream connect error`.

## Optional: Envoy metrics

`openshift/monitoring/atenet-router-podmonitor.yaml` is the prometheus-operator
equivalent of the GKE `PodMonitoring` the overlay drops. Nothing applies it,
and it does nothing until user workload monitoring is on, which is a
cluster-wide decision:

```bash
oc -n openshift-monitoring patch configmap cluster-monitoring-config \
  --type=merge -p '{"data":{"config.yaml":"enableUserWorkload: true\n"}}'
oc apply -f openshift/monitoring/
```

It collects Envoy's own view of request latency, which is context rather than
an SLI — the SLI is the OTLP `atenet.router.route.duration` histogram, which
needs none of this.

## Locally built images

Two kinds of image are not in a release: the demo actors, and any component you
are testing from a working tree. Both go through the internal registry from
step 3.

Expose it, log in, and push:

```bash
oc -n openshift-image-registry port-forward svc/image-registry 5001:5000 &
docker login localhost:5001 -u kubeadmin -p "$(oc whoami -t)"

KO_DOCKER_REPO=localhost:5001/ate-images \
  ko build -B --insecure-registry ./cmd/atecontroller
```

`oc whoami -t` prints nothing — and `docker login` then fails with `password is
empty` — when the kubeconfig authenticates with a client certificate rather
than a token, which is what an installer-generated `kubeadmin` kubeconfig does.
Either `oc login` first to trade the credentials for a token, or mint a scoped
one, which keeps the push off the cluster-admin credential entirely:

```bash
oc -n ate-images create sa image-pusher
oc -n ate-images policy add-role-to-user system:image-builder -z image-pusher
docker login localhost:5001 -u image-pusher \
  -p "$(oc -n ate-images create token image-pusher --duration=6h)"
```

`system:image-builder` in one project is push and pull on that project and
nothing else.

`--insecure-registry` is required: the registry's serving certificate has no
`localhost` SAN, and the port-forward makes you address it as `localhost`.
`-B` gives `$KO_DOCKER_REPO/<basename>` rather than `--bare`'s
`$KO_DOCKER_REPO` alone.

> [!TIP]
> `oc port-forward` is not durable, and an install that builds every component
> is long enough to outlive one. It exits whenever the API server or the
> registry pod restarts, and the next push fails with `connection refused`
> rather than anything that names the port-forward. Run it under a loop that
> restarts it if you are building more than an image or two.

**The path segment after the host is an OpenShift project, not a free-form
repository path, and it has to exist already.** `ate-images` here is the
project step 3 creates; substitute another only if you have created it and
granted the pull access [step 3](#3-internal-registry-access) describes for
`ate-images`. The registry does not create projects, and it does not refuse
the push until the end — blobs upload against any path, and only the manifest
is checked:

```
mounted blob: sha256:436cf547…
Error: PUT https://localhost:5001/v2/no-such-project/probe/manifests/t1:
  DENIED: requested access to the resource is denied
```

Then install it by digest, under the name the *cluster* resolves:

```bash
--image-overrides atecontroller=image-registry.openshift-image-registry.svc:5000/ate-images/atecontroller@sha256:…
```

`--image-overrides` references are used exactly as written and never looked up,
which is why the digest has to be in them: the host doing the install cannot
resolve `image-registry.openshift-image-registry.svc`.

## Known gaps

**The gVisor worker needs a controller newer than v1.0.1.** The worker's
atunnel listener binds `:443`, which it cannot do with
`CAP_NET_BIND_SERVICE` dropped. The fix is a pod sysctl
(`net.ipv4.ip_unprivileged_port_start: "443"`) that `atecontroller` sets on
every worker pod, in
`cmd/atecontroller/internal/controllers/workerpool_apply.go`. Release v1.0.1
predates it, so against that release the workers crash-loop with:

```
while opening atunnel listener: listen tcp :443: bind: permission denied
```

Until a release carries it, build `atecontroller` from source and install it
with `--image-overrides atecontroller=…` as above.

**`substrate-postgres` grants UID 0.** The upstream PostgreSQL image's
entrypoint starts as root and `gosu`-drops; `initdb` then calls `getpwuid()`,
which fails for an arbitrary UID with no passwd entry. An image layered with
`nss_wrapper`, the way the Red Hat `postgresql` images do it, would let this
SCC be retired in favour of `restricted-v2`. An install pointing
`ateapi.postgres` at an external database does not need the SCC at all.

**Only the counter demo is OpenShift-ready as deployed.** The egress demo has
been run, but only by hand-applying the cgroup annotation and the worker SCC
`RoleBinding` afterwards; the rest need the same and have not been run.

**Nothing grants a namespace created at runtime the worker SCC or pull
access.** Both are per namespace by design, and a `WorkerPool`'s namespace may
not exist until a user creates it. The e2e suites make their own namespaces,
so they hit this on every run — see
[Optional: the e2e suites](#optional-the-e2e-suites).

**`ate-setup` cannot stage the micro-VM assets on OpenShift.** The policy for
the class is complete and verified (below); only the asset plumbing is
missing. `--sandbox-classes=microvm` fails off kind because
`microVMBucket()` wants a GCS bucket and `gcloud`, while
`stageMicroVMAssetsToRustfs` shells out to
`docker run --network container:<kind-node>`, which has no OpenShift
equivalent. Note that `--sandbox-classes` selects *only* which SandboxConfigs
get installed — it does not change the control plane — so staging the four
assets and applying the rendered `microvm` SandboxConfig by hand is exactly
equivalent to what the flag would have done.

The assets are `cloud-hypervisor`, `virtiofsd`, `vmlinux` and `rootfs.img`,
each stored at `<bucket>/microvm-assets/<arch>/<sha256>` with the digests
`manifests/ate-install/sandboxconfig-microvm.yaml.tmpl` already lists. Sharing
the snapshot bucket is fine: the plugin's refusal is structural — it rejects
object names that parse as `atespaces/…/snapshots/…`, not ones that merely
share a bucket with snapshots. Render that template with `BUCKET_SCHEME=s3`
and `ASSET_BUCKET_NAME` set to the rustfs bucket, `oc apply` it, and bind
`substrate-ateworker-microvm` as in [step 1](#1-security-context-constraints).

Verified end to end on a single-node 5.1 cluster with `/dev/kvm`: the pool goes
2/2 Ready on `SandboxConfig microvm` with `RESOLVED=True`, the golden snapshot
builds, and a counter actor serves 1→2→3, suspends to `ACTOR_STATE_SUSPENDED`
with no worker pod, and resumes at **4** — the in-RAM counter, so guest memory
round-tripped. The worker pod runs under `substrate-ateworker-microvm` with
`privileged: false`, `allowPrivilegeEscalation: false` and `drop: [ALL]` plus
a named capability list; `cloud-hypervisor` and `virtiofsd` both run as
`ate_worker.process:s0:c700,c701` holding `/dev/kvm` (`kvm_device_t`) and
`/dev/net/tun` (`tun_tap_device_t`) with SELinux `Enforcing` and zero AVC
denials. So what remains is packaging, not policy.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `runAsUser: Invalid value: 65532: must be in the ranges: [1000xxxxxx, …]` | a manifest pinning a UID outside the namespace's SCC range | the `--openshift` flag is missing, or the workload is one the overlay does not patch yet |
| `no matches for kind "PodMonitoring" in version "monitoring.googleapis.com/v1"` | the GKE-only monitoring object | the `--openshift` flag is missing |
| `while setting up cgroup delegation` in a worker | the pool has no `cgroup2-mount-hierarchy-rw.crio.io` annotation, or step 4 was not applied | add the annotation; check the drop-in exists on the node |
| `listen tcp :443: bind: permission denied` in a worker | `atecontroller` predates the worker sysctl | see [Known gaps](#known-gaps) |
| `while recording the cache boot ID: … permission denied` in atelet | `/var/lib/ate` is `var_lib_t` | `99-ate-var-lib-label.yaml` was not applied, or the unit did not run — `systemctl status ate-var-lib-label.service` on the node |
| `Could not get direct transaction lock … BlockingIOError` from `ate-var-lib-label.service` | it ran concurrently with `semodule` in `ate-selinux-policy.service`, which holds the semanage lock for tens of seconds | the unit is ordered after the policy unit and retries; if it still loses, something else on the node holds the lock |
| worker pods stuck starting, CRI-O cannot resolve `ate_worker.process`, only on worker nodes | the `99-worker-…` half of step 4 is missing | apply the files from step 4 whole; each carries both pools |
| `error getting credentials - … docker-credential-<helper>: … permission denied` from `ate-setup` or `docker` | a `credsStore` in `~/.docker/config.json` naming a helper the environment cannot run | point `DOCKER_CONFIG` at a directory whose `config.json` has an `auths` entry and no `credsStore` |
| `authentication required` on an image pull | the `ate-images` pull bindings are missing | `oc apply -f openshift/registry/` |
| `x509: certificate signed by unknown authority` on an actor image pull | atelet does not trust the internal registry's service CA | `oc apply -f openshift/registry/`, then restart atelet |
| `machineconfigpool/master Degraded=True` | the on-disk file no longer matches the rendered MachineConfig | restore the file byte for byte; never hand-edit a managed file |
| `machineconfigpool/<pool> Degraded=True`, `failed to drain node … after 1 hour` | a pod the drain cannot evict, usually a `PodDisruptionBudget` at zero allowed disruptions because the replacement replica cannot schedule | find the blocker in the `machine-config-controller` log; the pool retries on its own once the eviction succeeds, so fix the pod rather than the pool |
| `ACTOR_STATE_CRASHED`, `worker pod went away while hosting the actor` | the node hosting the worker was drained or rebooted — step 4 does this to every node | `kubectl ate revert actor <name> -a <atespace>`, then send it a request to resume from its last snapshot |

`openshift/experiments/cgroup-delegation-pod.yaml` reproduces the worker's
cgroup setup with nothing else deployed, which is the fastest way to tell a
node-configuration problem from a Substrate one.

## See also

- [Operator Install](operator-install.md) — every setting the installer reads
- [Egress Credential Injection](egress-credential-injection.md) — what
  `--credential-provider` selects
- [Observability](observability.md) — the OTLP metrics that do not depend on
  the `PodMonitor` above
