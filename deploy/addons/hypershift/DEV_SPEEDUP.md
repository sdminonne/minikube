# Speeding Up HyperShift on minikube for Dev & Testing

## Baseline: Where the ~15 Minutes Go

Measured on Linux (`--driver=podman`, `2 × 6Gi / 2 vCPU` KubeVirt worker VMs, OCP `4.22.1` / `5.0.3`, `Console,Ingress` disabled):

| Phase | Typical Time | Bottleneck |
|---|---:|---|
| 1. Hosted Control Plane (`APIServerAvailable`) | ~2–3 min | Pulling & starting ~35 HCP pods (fast on repeat runs once cached in minikube's containerd) |
| 2. CDI RHCOS disk import (`DataVolume`) | ~1–3 min | Downloading ~1 GB+ RHCOS containerDisk from `quay.io` and converting to a 32 GiB disk per VM |
| 3. VM firstboot + MCO OS pivot + reboot | ~3–4 min | Pulling OS image inside VM, unpacking ~780 MiB into `/run/mco-extensions`, `rpm-ostree` pivot, and rebooting |
| 4. Guest `ClusterOperator` rollout (`InstallationComplete`) | ~8–9 min | Fresh VMs start with an **empty CRI-O cache** and pull OVN, CoreDNS, CSI, and `openshift-monitoring` (~15+ containers) from `quay.io` |

---

## 1. Quick Wins (Zero Extra Infrastructure)

### A. Avoid `--root-volume-cache-strategy=PVC` on minikube's default `standard` StorageClass (Use Default `RegistryPullNode` + `--root-volume-size 16`)
On clusters with a CSI driver that supports instant copy-on-write cloning (`snapshot` / `csi-clone`), `--root-volume-cache-strategy=PVC` speeds up multi-worker provisioning. **On minikube's default `standard` (`k8s.io/minikube-hostpath`) StorageClass, it is actually ~2.6× slower**:

- `StorageProfile/standard` has `cloneStrategy: copy` (host-assisted HTTP copy between `cdi-source-pod` and `cdi-target-pod`), so CDI streams the entire expanded raw `disk.img` (16–32 GiB) over HTTP/TLS for every VM.
- By contrast, the default strategy (`None` / omitted) uses CDI `RegistryPullNode`: minikube's `containerd` caches the ~1 GB compressed RHCOS `containerDisk` image locally after the first VM, so subsequent VMs (and recreated `HostedCluster`s on the same minikube) skip the network download and only run local `qcow2 → raw` conversion.

**Measured on Linux (`--driver=podman`, OCP `5.0.3`, `--root-volume-size 16`, `standard` StorageClass):**

| Strategy | VM #1 DV `Succeeded` | VM #2 DV `Succeeded` (scale 1→2) | Total (2 VMs) | Extra Disk |
|---|---:|---:|---:|---:|
| **Default (`RegistryPullNode`, no PVC cache)** | **67s** (cold pull + convert) | **35s** (warm containerd cache + convert) | **102s** | 0 GiB |
| **`--root-volume-cache-strategy=PVC`** | **158s** (32s cache DV + 126s HTTP clone) | **112s** (HTTP clone) | **270s** | +16 GiB |

**Recommendation on minikube:** omit `--root-volume-cache-strategy` (keep the default) and pass `--root-volume-size 16`. Only enable `--root-volume-cache-strategy=PVC` if you configure a CSI StorageClass with `snapshot` or `csi-clone` support.

### B. Disable optional cluster capabilities you don't need
```shell
--disable-cluster-capabilities Console,Ingress,ImageRegistry,openshift-samples,Insights,NodeTuning
```
- Eliminates image pulls and CPU/RAM contention inside the worker VMs.
- Also avoids `Console` / `Ingress` health-check failures when using `--service-publishing-strategy NodePort` without wildcard DNS or MetalLB.
- *(Note: `monitoring` is a core capability and still runs.)*

### C. Use 1 × `8Gi` / `4 vCPU` worker instead of 2 × `6Gi` / `2 vCPU` workers
- Only **1 VM** to import, boot, pivot, and populate CRI-O instead of 2.
- `8Gi` has enough headroom to schedule `prometheus-k8s-0` (which fails with `Insufficient memory` on a single `6Gi` node).
- `4 vCPU` speeds up `rpm-ostree` decompression during firstboot and `openshift-monitoring` startup.

### D. Use `--driver=podman` (rootful) or `--driver=docker` on Linux
Avoids nested virtualization (`Host KVM → minikube VM → KubeVirt VM`) by giving `virt-launcher` direct access to `/dev/kvm`.

### E. Iterate on `hypershift-operator` without recreating the `HostedCluster`
When testing operator changes that don't require a fresh cluster, keep the `HostedCluster` running and use the ~30s inner loop:
```shell
# In openshift/hypershift:
make build
podman build -f ./Dockerfile.dev -t localhost/hypershift-operator:dev .
podman save -o /tmp/hypershift-operator-dev.tar localhost/hypershift-operator:dev

# In minikube:
./out/minikube image load /tmp/hypershift-operator-dev.tar
./out/minikube kubectl -- rollout restart deployment/operator -n hypershift
./out/minikube kubectl -- rollout status deployment/operator -n hypershift
```

### F. Speed up `HostedCluster` teardown (~2 min saved)
`kube-apiserver`, `openshift-apiserver`, and `openshift-oauth-apiserver` have long graceful shutdown periods (~70–135s). When deleting a disposable test cluster:
```shell
./out/minikube kubectl -- delete nodepool example -n clusters --wait=false
./out/minikube kubectl -- delete hostedcluster example -n clusters --wait=false
sleep 5
./out/minikube kubectl -- delete pod --all -n clusters-example --grace-period=0 --force
./out/minikube kubectl -- wait --for=delete ns/clusters-example --timeout=90s
# Wipe leftover hostPath data so reusing the same cluster name does not mount stale etcd data
# (encrypted with the previous cluster's AES-CBC key, which breaks kube-apiserver /readyz):
./out/minikube ssh -- sudo rm -rf /tmp/hostpath-provisioner/clusters-example
```

### Combined Fast-Create Command

By default, `dev-cluster.sh create` uses **MetalLB + OpenShift HAProxy Router + `nip.io` wildcard DNS** (`--service-publishing-strategy Ingress`), automatically running `setup-ingress-router.sh` if `openshift-ingress/router-default` is not yet deployed:
```shell
# Optional: pre-configure MetalLB + OpenShift Router + nip.io wildcard DNS
./deploy/addons/hypershift/dev-cluster.sh setup-ingress

# Default (MetalLB + Ingress + nip.io wildcard DNS, keeps Console/Ingress enabled):
./deploy/addons/hypershift/dev-cluster.sh create

# Legacy NodePort mode (no MetalLB/Router; disables Console and Ingress):
./deploy/addons/hypershift/dev-cluster.sh create --nodeport
```

Equivalent manual `Ingress` command (for legacy `NodePort`, use `--service-publishing-strategy NodePort --base-domain example.com` and add `Console,Ingress` to `--disable-cluster-capabilities`):
```shell
ROUTER_IP=$(./out/minikube kubectl -- get svc router-default -n openshift-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

hypershift create cluster kubevirt \
  --name example \
  --node-pool-replicas 1 \
  --cores 4 \
  --memory 8Gi \
  --root-volume-size 16 \
  --base-domain "apps.${ROUTER_IP}.nip.io" \
  --service-publishing-strategy Ingress \
  --disable-cluster-capabilities ImageRegistry,openshift-samples,Insights,NodeTuning \
  --annotations hypershift.openshift.io/pod-security-admission-label-override=baseline \
  --pull-secret ../pull-secret.json \
  --release-image quay.io/openshift-release-dev/ocp-release:5.0.3-x86_64 \
  --generate-ssh
```

---

## 2. High-Impact Infrastructure Speedups

### A. Local Pull-Through Registry Mirror (Biggest Repeatable Win — Measured)
Every recreated worker VM starts with an empty CRI-O store and re-downloads ~2.2–2.3 GB of images (`machine-os-content`, OVN, CoreDNS, CSI, Prometheus, Thanos, etc.) from `quay.io`.

Running an HTTPS `registry:2` pull-through cache **inside minikube** (namespace `registry-mirror`, NodePort `30500` on `$(minikube ip):30500`, backed by `hostPath` `/var/lib/minikube/quay-mirror-cache`) and passing `--image-content-sources` + `--additional-trust-bundle` to `hypershift create cluster kubevirt`:
- Avoids host firewall issues (`virt-launcher` VMs already reach minikube's NodePorts directly).
- Persists the ~2.2 GB cache across `HostedCluster` recreations and `minikube stop` / `minikube start`.
- Authenticates upstream to `quay.io` using credentials from `../pull-secret.json`, while serving trusted HTTPS to guest VMs via `--additional-trust-bundle`.

**Measured on Linux (`--driver=podman`, OCP `5.0.3`, `1 × 8Gi / 4 vCPU`, `--root-volume-size 16`, optional capabilities disabled):**

| Run | Setup | Phase 1 (`HCP Available`) | Phase 2 (`DV Succeeded`) | Non-monitoring COs Ready | Phase 4 (`Install Complete`) | Mirror Cache |
|---|---|---:|---:|---:|---:|---:|
| **Original baseline** | `2 × 6Gi / 2 vCPU`, no mirror | ~2–3 min | ~1–3 min | ~10–11 min | **~15m00s** | — |
| **Fast flags only (`#2`)** | `1 × 8Gi / 4 vCPU` + disabled caps, no mirror | 91s (1m31s) | 84s (1m24s) | 514s (8m34s) | **859s (14m19s)** | — |
| **Cold mirror (`#1 + #2`)** | Same + cold pull-through mirror | 96s (1m36s) | 85s (1m25s) | 390s (6m30s) | **688s (11m28s)** | 104K → **2.2G** |
| **Warm mirror (`#1 + #2`)** | Same + warm pull-through mirror | 94s (1m34s) | 82s (1m22s) | **333s (5m33s)** | **623s (10m23s)** | 2.2G → **2.3G** |

- **Speedup:** **−3m01s (−35%)** to all non-monitoring operators ready (`8m34s → 5m33s`), and **−3m56s (−27.5%)** to full `InstallationComplete` (`14m19s → 10m23s`, ~4m37s faster than the original ~15 min baseline).
- **Remaining bottleneck:** with warm local pulls, OVN/CoreDNS/CSI finish in ~1 min after VM reboot; the remaining ~4m50s (`333s → 623s`) is `openshift-monitoring` sequential pod startup/reconciliation.

#### Quick Setup (`registry-mirror` in minikube)
1. **Generate a self-signed CA + TLS cert** with `subjectAltName=IP:$(./out/minikube ip)` and save the CA to `/tmp/quay-mirror-ca.crt`.
2. **Create namespace `registry-mirror`**, TLS secret `quay-mirror-tls`, and `quay-mirror-auth` (`username`/`password` from `../pull-secret.json`'s `quay.io` entry).
3. **Deploy `docker.io/library/registry:2`** with `REGISTRY_PROXY_REMOTEURL=https://quay.io`, `REGISTRY_PROXY_USERNAME/PASSWORD` from `quay-mirror-auth`, TLS certs mounted at `/certs`, and `hostPath` `/var/lib/minikube/quay-mirror-cache`, exposed via a `NodePort` Service on port `30500`.
4. **Create `/tmp/image-content-sources.yaml`** (note: OCP 5.x uses `ocp-v5.0-art-dev`, OCP 4.x uses `ocp-v4.0-art-dev` — include both):
   ```yaml
   - source: quay.io/openshift-release-dev/ocp-v5.0-art-dev
     mirrors:
       - 192.168.49.2:30500/openshift-release-dev/ocp-v5.0-art-dev
   - source: quay.io/openshift-release-dev/ocp-v4.0-art-dev
     mirrors:
       - 192.168.49.2:30500/openshift-release-dev/ocp-v4.0-art-dev
   - source: quay.io/openshift-release-dev/ocp-release
     mirrors:
       - 192.168.49.2:30500/openshift-release-dev/ocp-release
   ```
5. **Pass both flags to `hypershift create cluster kubevirt`**:
   ```shell
   --image-content-sources /tmp/image-content-sources.yaml \
   --additional-trust-bundle /tmp/quay-mirror-ca.crt
   ```

### B. Keep `minikube`, KubeVirt, and CDI Persistent Across Runs
Avoid `minikube delete` between HyperShift test runs. Keeping the minikube cluster alive preserves:
- All ~35 HCP control-plane images in minikube's containerd cache.
- KubeVirt and CDI deployments (no re-fetching manifests from GitHub).
- Any shared PVC boot-image cache if reused.

---

## 3. Deeper / Experimental Ideas

### A. Pre-Pivoted RHCOS Disk Image (Skips Phase 3 Reboot)
Phase 3 (~3–4 min) is spent pulling the OCP release's `rhel-coreos` layer, unpacking MCO extensions, running `rpm-ostree`, and rebooting.
- If the KubeVirt boot image already matches the exact OCP release's OS content (or is pre-baked once into a local registry/PVC), `machine-config-daemon-firstboot` sees no OS diff and skips the pivot + reboot.

### B. Tune `openshift-monitoring` for Local Dev (Non-Production Only)
If testing post-install behavior rather than monitoring itself, `openshift-monitoring` is the slowest operator (~5–6 min). On a local dev cluster, ensuring sufficient CPU (`--cores 4`) and fast local image pulls (registry mirror) is the cleanest way to shrink its startup time without breaking CVO reconciliation.

### C. Local/Embedded KubeVirt & CDI Manifests
- Currently, minikube's `kubevirt` addon fetches `kubevirt-operator.yaml` from GitHub at runtime (`deploy/addons/kubevirt/pod.yaml.tmpl`), and CDI is applied from GitHub URLs.
- Embedding or caching those manifests locally eliminates external fetches during cluster bootstrap and enables offline startups.
