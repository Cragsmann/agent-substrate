# Deploying Agent Substrate v1.0.1 on OpenShift: lab retrospective

> [!NOTE]
> **Superseded.** This is the record of the first lab attempt, which stopped at
> the worker's cgroup delegation (section 4, stage C). That blocker is
> resolved: CRI-O is asked for a read-write cgroup v2 hierarchy up front
> instead of the worker remounting one, and the acceptance criterion in
> section 5 — `3 → 4`, not `3 → 1`, across a checkpoint — has since been met on
> the same cluster.
>
> For how to install, see **[docs/guides/openshift.md](docs/guides/openshift.md)**
> and the commented objects under `openshift/`. The lab helper manifests this
> page describes in section 7 (`atelet-lab-scc.yaml`, `rootfs.yaml`,
> `rustfs-smoke.yaml` and the rest) have been deleted; `openshift/` holds the
> reviewed versions of what they were prototyping.
>
> The sections below are kept for the diagnostic trail — in particular section
> 6, which is still the fastest way to tell these failure layers apart.

**Date:** 25 November 2026  
**Environment:** Disposable single-node OpenShift (SNO) `5.1.0-ec.2` on a libvirt/KVM VM, with CRI-O and SELinux enforcing. Initial certificate API checks were on `5.0.1`.  
**Goal:** Run the upstream gVisor Counter demo, let the actor checkpoint after idling, and confirm the same in-memory counter resumes on the next request. No external cloud storage was available. This is a lab record, not a supported install guide. Provisioning the cluster's storage backend is out of scope.

## Result

**The Substrate control plane came up after local installer and manifest changes. The Counter workers were admitted, but did not become Ready.** The last confirmed blocker was an enforcing SELinux denial of the gVisor worker's attempt to remount `/sys/fs/cgroup` read-write. Projected pod credentials and standalone S3 object I/O passed separate smoke tests. Neither a Substrate snapshot nor Counter checkpoint/resume was demonstrated on OpenShift.

## 1. Certificate APIs: discovery was necessary, but not enough

- On **OCP 5.0.1**, discovery at `/apis/certificates.k8s.io/v1beta1` returned `NotFound`. The stable `v1` endpoint served `certificatesigningrequests` but not `podcertificaterequests` or `clustertrustbundles`. Checking only beta would have been insufficient: the pinned Substrate clients can use stable or beta. As configured, that cluster did not expose the required resources.
- On **OCP 5.1.0-ec.2**, stable discovery exposed both required resources. The existing API-server serving trust bundle did not supply Substrate's signer. We deployed Substrate's pod certificate controller separately, then tested issuance and trust projection instead of treating discovery as a pass.
- The `v1.0.1` release assets did not include an `ate-setup` binary. We built it from `./cmd/ate-setup`. An initial command pointed at a nonexistent `substrate-install.yaml` in the checkout root; using explicit image repository and tag flags without that config path avoided the error. The controller-only deployment used prebuilt release images rather than applying an unresolved `ko://` manifest.
- A UBI 9 minimal smoke Pod using signer `podidentity.podcert.ate.dev/identity` and its matching trust bundle finished `Succeeded`, with its PodCertificateRequest `Issued=True`. The test checked that both projected files were nonempty without printing key material. **Issuance and projection passed.**

## 2. PostgreSQL and local object storage

### Bundled PostgreSQL

The bundled PostgreSQL Pod initially failed SCC admission: the Pod requested `fsGroup: 70` and the TLS reloader explicitly used UID `70`. The pending claim was not proof of a storage provisioning failure at that point: there was no admitted consumer. An administrator scoped a dedicated lab SCC to `ate-system/substrate-postgres` and wired that service account into the StatefulSet. The lab manifest retained that setting because a full install reapplies the bundled database.

There was also a historical capacity warning against the manifest's `500Gi` request. The later observation superseded it: `data-postgres-0` was **Bound** and `postgres-0` was **2/2 Ready**. We did not need to delete the live claim or repeat the earlier workaround proposal. API logs later showed completed database migrations and OpenFGA readiness before a separate listener failure.

### RustFS for snapshots

We adapted the upstream kind example into a private RustFS service on the SNO, with a separate PVC and Kubernetes Secret. The Pod initially stalled because `rustfs-credentials` was missing; it became Ready after the Secret was created. An in-cluster signed, path-style S3 smoke test created the `ate-snapshots` bucket and put, read back, compared, and deleted a test object. This proved authenticated bucket I/O for the smoke client, not a Substrate checkpoint.

Both the API server and atelet `objectstore-plugin` sidecars were set to the S3 backend with the same endpoint, region, path-style setting, and Secret-backed AWS credentials. The endpoint was the private RustFS Service on port `9000`. A narrow NetworkPolicy allowed those two Substrate workloads to reach it. The logical snapshot URI remained `gs://ate-snapshots/`, following the upstream kind convention; the plugins were configured to use S3, not GCS, for the underlying object I/O. A misindented `secretKeyRef` was corrected before deployment. No cloud credentials were fabricated, and `--kind` was not used against OpenShift.

## 3. Bringing up the control plane

The local installer was based on `v1.0.1`, with pinned release images and only the gVisor sandbox class selected. The non-kind installer expected GCP transfer-service-account settings even though the lab used S3. A local opt-in change to the early installer guard allowed the S3-only run. The installer also required an explicit credential-provider choice; the demo used `--credential-provider='{"enabled":false}'` to turn off actor egress credential injection, independently of the RustFS Secret.

A local render initially failed because the base Kustomization referenced files above its directory. Rendering the trusted checkout with `--load-restrictor=LoadRestrictionsNone` matched the installer's loading behavior. A subsequent full application partially succeeded before it failed to map Google's `PodMonitoring` resource; that metrics-only resource was omitted from the lab overlay. The already-created resources still needed their own diagnosis.

| Component | What failed | Lab change and observed result |
| --- | --- | --- |
| Router | The ReplicaSet could not create Pods under `restricted-v2` with Envoy's hard-coded UID `65532`. | Removed the fixed UID so OpenShift could assign one. A server-side Pod dry run under the controller identity passed admission; the router rollout was later Ready. |
| Egress | Another ReplicaSet was rejected for fixed UID and group settings. | Removed the Pod UID/GID/fsGroup pins and the Envoy UID pin. The replacement egress Pod was **3/3 Ready**. The SDS socket still requires a common effective UID between its producer and Envoy; that UID was not independently measured. |
| API server | Updated Pods crash-looped with `listen tcp :443: bind: permission denied`, after database and authorization initialization. | Set the Pod-scoped `net.ipv4.ip_unprivileged_port_start` to `443`, retaining the Service and ingress policy on port `443`. Both API Pods became Ready; the effective capability state before the fix was not established. |
| atelet admission and mounts | The stock node agent needed UID `0` and host paths. Once admitted, the Pod could not mount GKE-specific image-credential provider files absent from SNO. | Used a lab SCC scoped to `ate-system/atelet`, then removed the GKE-specific provider flags, mounts and volumes. The latter was a mount failure, not another SCC rejection. |
| atelet host-path access | Creating the cache boot-ID marker under `/var/lib/ate` failed. The node audit log showed an enforcing SELinux create denial against the original directory label. | Adjusted the SELinux label of the dedicated lab directory for atelet, without switching SELinux out of enforcing mode. The DaemonSet became Ready and the boot-ID marker was present. This did not establish worker access. |

The last control-plane listing showed the API server, controller, identity provider, router, egress, atelet, PostgreSQL and RustFS Ready. Atelet continued to log a separate background denial when trying to connect to the kubelet device-plugin socket to register `ate.dev/kvm`. The Counter `WorkerPool` resolved to `gvisor-default`, so that log did not explain the Counter startup failures. The kubelet socket was left unchanged; nested KVM and the microVM path were not validated.

## 4. Counter: three distinct failure stages

### Stage A: Pod admission

The Counter installer created its demo objects but timed out waiting for the generated Deployment. The `WorkerPool` requested three gVisor workers; the ReplicaSet's `FailedCreate` event showed SCC rejection for the generated Pod's host path, UID `0`, unconfined seccomp and added capabilities (including `SYS_ADMIN` and `NET_ADMIN`). This was not a scheduler failure or a KVM dependency.

A separate lab SCC (`counter-worker-lab`) was scoped to `ate-demo-counter/ateworker`. An SCC subject review passed, but the Deployment and ReplicaSet still showed earlier `FailedCreate` events. The API audit log distinguished history from current behavior: the last observed ReplicaSet-controller `403` was at **20:52:30 UTC**, followed by three ReplicaSet-controller Pod-create `201` responses at **21:01:22 UTC**. **Admission passed on retry; the workers still were not Ready.**

### Stage B: Shared host path and SELinux categories

The admitted workers next failed creating a directory under `/var/lib/ate/workers`. CRI-O inspection showed a read-write bind mount and UID/GID `0`, but the worker's SELinux category differed from the category on the existing lab directory. A read-only SELinux policy probe denied the original worker label both directory traversal and adding a name, while allowing both for atelet's label. Those probe messages were not the original syscall audit record.

One replacement worker was admitted with the same lab category as atelet and advanced past directory creation. Matching the categories deliberately reduced isolation between those two workloads and was accepted only as a diagnostic on this disposable node. It did not make the worker Ready.

### Stage C: Cgroup delegation — the stopping point

The replacement worker exited with:

```text
while setting up cgroup delegation: while remounting "/sys/fs/cgroup" read-write: permission denied
```

CRI-O's OCI configuration showed the expected shared label, `CAP_SYS_ADMIN` in the effective capability set, and `/sys/fs/cgroup` mounted `ro`. The time-correlated node audit record confirmed the failed operation: `mount` with `MS_REMOUNT|MS_BIND` returned `EACCES`; enforcing SELinux denied `{ remount }` from `container_t` to `cgroup_t` on the `filesystem` class (`permissive=0`). The metrics exporter timeout was a shutdown message, and the atelet kubelet-socket denials were separate events.

The [pinned delegation code](https://raw.githubusercontent.com/agent-substrate/substrate/v1.0.1/internal/ateworker/cgroup/cgroup.go) requires a private cgroup namespace and tries the remount when it cannot create its leaf cgroup. No verified CRI-O configuration that provides the required delegation while retaining both that namespace and SELinux enforcing was found for this lab. More SCC grants would not by themselves establish that the remount is allowed. Privileged mode and disabling SELinux were not tested or recommended.

## 5. Next steps and acceptance criteria

- **If OpenShift is the target:** Ask Substrate maintainers whether they support a writable delegated cgroup subtree on CRI-O with SELinux enforcing and a private cgroup namespace. Use the startup error and a sanitized AVC when discussing the blocker. Retest only when there is a documented configuration or a candidate fix to evaluate.
- **If the goal is a functional baseline:** Run the [pinned v1.0.1 kind quickstart](https://raw.githubusercontent.com/agent-substrate/substrate/v1.0.1/docs/get-started/quickstart.md) in a separate context. Treat any pass there as a Substrate baseline, not as OpenShift compatibility evidence. This separate baseline was not run as part of the SNO experiment.
- **If pausing the SNO demo:** Scale the Counter `WorkerPool` to zero, verify its Pods are gone, then remove the demo-only shared category override and SCC grant. Leave the control plane and data services alone. Cleanup was recommended, not observed.
- **What a pass looks like:** A gVisor worker becomes Ready; the Counter responds; the same actor idles, checkpoints and releases its worker; a later request increments the previous in-memory count instead of resetting it (for example, `3 → 4`, not `3 → 1`). A Ready control plane and a standalone object-storage smoke test are not substitutes for this check.

**Evidence basis:** Lab command output, Pod and rollout status, API and node audit records, and the pinned Substrate source. See also the [gVisor worker startup code](https://raw.githubusercontent.com/agent-substrate/substrate/v1.0.1/cmd/ateworker-gvisor/main.go) for the ordering of directory creation and cgroup delegation. No OpenShift compatibility, production readiness, or resume latency claim is made from this run.

## 6. What made the deployment hard to diagnose

There was no single error to fix. The failure moved from API discovery to installer validation, then to admission, kubelet mounts, process startup, and finally the node's enforcement of a kernel operation. Several failures overlapped after the partial apply, so the installer exit code could not tell us what was already running.

| Signal | What it actually told us | What it did not tell us |
| --- | --- | --- |
| Certificate API discovery returned the expected resource names | OpenShift accepted discovery requests for the APIs required by this install. | Whether the signer could issue a certificate and kubelet could mount it. The separate smoke Pod proved that. |
| SCC subject review returned `<none>` before the lab grant | The reviewed template was not allowed for that account. An earlier missing namespace response had not reached a usable review verdict. | Whether a subsequently admitted Pod could mount host paths or start. |
| Installer failed to map `PodMonitoring` | One resource from the base had no matching API on the lab. Other resources had already been applied. | Whether the router, egress, API, or atelet were healthy. Each needed its own rollout, events, or logs. |
| API Pods were `1/2` and restarting | The deployment created Pods; it was not another ReplicaSet admission failure. | Which container failed or why. The previous API log supplied the low-port bind error after database initialization. |
| Counter still showed `FailedCreate` after SCC review passed | A previous create had failed. The older event alone did not settle whether the latest retry passed. | Whether to grant more privileges. API audit later showed successful creates. |
| Replacement worker had `CAP_SYS_ADMIN` and the intended label | The configured capability and category were present; this was no longer the first directory failure. | Whether remount was allowed. Only the node audit identified enforcement as the failing check. |

### Checks that separated the failure layers

These are read-only lab checks, not instructions to apply the patch to another cluster. The Pod probe and object-store smoke also ran as separate tests; neither depended on Counter. `admin` was the lab kubeconfig context.

```bash
# Verify the actual negotiated certificate resources on the target cluster.
oc --context admin get --raw /apis/certificates.k8s.io/v1

# After an installer error, inventory what actually exists before changing it.
oc --context admin -n ate-system get deploy,ds,sts,pods
oc --context admin -n ate-system get events --sort-by=.lastTimestamp

# Before diagnosing worker process logs, distinguish no Pods from crashing Pods.
oc --context admin -n ate-demo-counter get workerpools.ate.dev,deploy,rs,pods
oc --context admin -n ate-demo-counter get events --sort-by=.lastTimestamp
```

For the final failure, the decisive sequence was: inspect the exact exited worker's CRI-O configuration; narrow node audit to its crash window; then match the `SYSCALL` and `AVC` records by the same audit event ID. A nearby atelet socket denial involved a different process and operation. The sanitized evidence below omits host and process identifiers:

```text
worker: while setting up cgroup delegation: while remounting "/sys/fs/cgroup" read-write: permission denied
CRI-O: CAP_SYS_ADMIN present; /sys/fs/cgroup mounted ro
SYSCALL: mount; MS_REMOUNT|MS_BIND; EACCES
AVC: denied { remount }; source type container_t; target type cgroup_t;
     class filesystem; permissive=0
```

The original worker-directory diagnosis was different: the SELinux policy probe showed denied `search` and `add_name` on both directories for the original worker context and allowed both for atelet's. The probe was not an original syscall trace. The fresh worker subsequently advanced to delegation, consistent with the directory problem having cleared. That single replacement did not establish that the rest of the worker pool had picked up the live change.

## 7. What `changes.patch` records—and what it cannot reproduce

### Edits to the upstream checkout

| File in the patch | Purpose in the lab |
| --- | --- |
| `cmd/ate-setup/internal/config/config.go` | Added the opt-in `ATE_LAB_RUSTFS=1` condition to the early transfer-service-account guard. This was a local installer exception, not a change to the runtime credential mechanism or upstream support. |
| `manifests/ate-install/ate-api-server.yaml` | Configured the S3 object-store sidecar and added the Pod-scoped `443` sysctl. Kept the existing API port. |
| `manifests/ate-install/atelet.yaml` | Configured the node-side S3 plugin and removed the GKE image-credential-provider flags, mounts, and volumes from the deployed source. |
| `manifests/ate-install/atenet-router.yaml` | Removed Envoy's fixed UID. |
| `manifests/ate-install/atenet-egress.yaml` | Removed fixed Pod UID/GID/fsGroup and Envoy UID. The egress manifest was applied separately by the installer. |
| `manifests/ate-install/base/kustomization.yaml` | Removed the Google `PodMonitoring` resource reference, not the router itself. |
| `manifests/ate-install/postgres/postgres.yaml` | Preserved the dedicated PostgreSQL service account on full reapplication. |

### Added helpers and live state

- `ate-cert-smoke.yaml` captures the certificate projection test. `atelet-pod.yaml` is an admission-review fixture, **not** the daemon manifest: it still shows the older image-credential-provider entries. Review the effective rendered Pod template when checking a changed installation.
- `rootfs.yaml` and `rootfs-pvc.yaml` are named somewhat confusingly: their objects are for **RustFS**, including the `rustfs-data` claim. `rustfs-smoke.yaml` and `rustfs-substrate-netpol.yaml` cover the bucket test and plugin traffic, respectively. `s.sh` generates and installs lab credentials; the report does not include generated values.
- `atelet-lab-scc.yaml`, `postgres-lab-scc.yaml`, and `counter-worker-lab-scc.yaml` capture the separate SCC definitions. Their presence in a checkout does not establish a live grant. The Counter SCC file still has `MustRunAs` without an explicit SELinux level. The shared category was a later live-only lab override, tested with a replacement Pod; the diff does not record that experiment's effective policy.
- The service-account grants, RustFS Secret and bucket creation, node label on `/var/lib/ate`, and effective labels of admitted Pods were live actions or observations. Applying a source diff alone does not reproduce those states or any of the audit outcomes.
- No worker delegation fix is in the patch. It is a snapshot of lab adaptations, not an install recipe or proof of a working Counter deployment.

## 8. Lessons and deciding when to retest

1. Test the smallest prerequisite at each layer. Certificate discovery, real projection, storage I/O, Pod admission, node startup, and stateful resume are separate results. Passing one should narrow the investigation, not certify the next.
2. After a partial apply, take a fresh inventory. Use current resource age, per-container status, and new events before acting on old rollout errors. For the Counter, API audit closed the loop on admission while node audit explained the next failure.
3. Keep checkout changes and live changes separate. Record which template was reviewed, the account and SCC actually used, and the node state when the test ran. Do not use the disposable lab's scoped exceptions as a shared-cluster profile.
4. The next useful OpenShift experiment requires a supported or reviewable way to delegate the worker's cgroup subtree on CRI-O while keeping SELinux enforcing and the private cgroup namespace. Retest one worker first. If it becomes Ready, check a checkpoint and subsequent restore of the same actor, not merely repeated requests while the original worker is warm. Treat latency as a separate measurement after correctness passes.
