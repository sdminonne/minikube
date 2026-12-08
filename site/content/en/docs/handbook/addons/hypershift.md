---
title: "Using the HyperShift Addon"
linkTitle: "HyperShift"
weight: 1
date: 2025-11-09
---

## Prerequisites

- [KubeVirt addon]({{< ref "/docs/handbook/addons/kubevirt" >}}) enabled for hosting local KubeVirt guest clusters
- `hypershift` CLI installed. If you do not have it yet, extract it from the operator image:

  ```shell
  podman create --name hs-cli quay.io/hypershift/hypershift-operator:latest
  podman cp hs-cli:/usr/bin/hypershift ~/.local/bin/hypershift
  podman rm hs-cli
  chmod +x ~/.local/bin/hypershift
  ```

### Resource Sizing

- **Base footprint (minikube + KubeVirt + CDI + 1 Hosted Control Plane):** ~9–10 GB RAM, ~15 GB disk.
- **Per KubeVirt worker node:** +4.5–5 GB RAM (4 GiB default guest VM + QEMU overhead) and +20–30 GB disk (32 GiB default RHCOS root volume).

| Setup | `--cpus` | `--memory` | `--disk-size` |
|---|---|---|---|
| **0 workers** (HCP only) | `4` | `10240` (10 GB) | `20g` |
| **1 worker** (`--memory 4Gi`) | `6`–`8` | `14336`–`16384` (14–16 GB) | `50g` |
| **2 workers** (`--memory 4Gi`) | `8`+ | `18432`–`20480` (18–20 GB) | `80g` |
| **3 workers** (`--memory 4Gi`) | `8`–`12` | `24576`–`28672` (24–28 GB) | `120g` |

> **Tip:** On constrained hosts, reduce per-worker requirements with `--memory 2Gi` (or `3Gi`) and `--root-volume-size 16`.

## Enable HyperShift on minikube

On Linux, use `--driver=podman` (rootful) or `--driver=docker` instead of `kvm2` to avoid nested virtualization and give KubeVirt direct access to `/dev/kvm`. Allocate memory and disk upfront for the maximum number of workers you plan to run:

```shell
# Rootful Podman (sized for 1 worker; use --memory=28672 --disk-size=120g for up to 3 workers)
minikube start --driver=podman --container-runtime=containerd --cpus=8 --memory=16384 --disk-size=50g

# Or with Docker:
# minikube start --driver=docker --cpus=8 --memory=16384 --disk-size=50g

minikube addons enable kubevirt
minikube addons enable hypershift
```

Verify the operator pod is running:

```shell
minikube kubectl -- get pods -n hypershift
```

> **Linux host notes (`docker` / `podman` drivers):**
> - **Rootful Podman only:** Do not set `rootless=true`. KubeVirt's `virt-handler` and `virt-launcher` require real root access to `/dev/kvm`, `/dev/net/tun`, and device cgroups.
> - **Podman PIDs limit:** Podman defaults to `pids_limit = 2048`, which can be exhausted by KubeVirt + HCP + worker VMs (`resource temporarily unavailable`). If your minikube build does not pass `--pids-limit=-1`, raise it on the host cgroup:
>   ```shell
>   echo max | sudo tee /sys/fs/cgroup/libpod_parent/libpod-*/pids.max
>   ```
> - **Host `inotify` limits:** Containers share the host kernel's `fs.inotify.max_user_instances` (default `128` on Fedora/RHEL), which can cause `Too many open files` errors. Increase it persistently:
>   ```shell
>   cat <<'EOF' | sudo tee /etc/sysctl.d/99-minikube-inotify.conf
>   fs.inotify.max_user_instances = 1024
>   fs.inotify.max_user_watches = 524288
>   EOF
>   sudo sysctl --system
>   ```

## Enable Ingress, MetalLB, and Wildcard DNS

By default, HyperShift KubeVirt uses `--service-publishing-strategy Ingress` (`LoadBalancer` for `kube-apiserver`, and OpenShift `Route`s with TLS passthrough + wildcard DNS for `oauth`, `konnectivity`, `ignition`, and `*.apps`).

Configure MetalLB and deploy an OpenShift HAProxy Router inside minikube:

```shell
./deploy/addons/hypershift/dev-cluster.sh setup-ingress
```

This idempotently:
1. Enables minikube's `metallb` addon with an IPv4 pool derived from `minikube ip` (`<subnet>.200-<subnet>.250`, overridable via `--lb-range`).
2. Deploys `openshift-ingress/router-default` behind a `LoadBalancer` Service with wildcard routes and canonical hostname `router-default.apps.<router-ip>.nip.io`.
3. Runs a `route-host-admitter` sidecar so HyperShift's `BaseDomainPassthrough` (`--base-domain ""`) works on vanilla Kubernetes.

> **Note (`nip.io` wildcard DNS):** `*.apps.<router-ip>.nip.io` resolves to `<router-ip>` without `/etc/hosts` or a local DNS server, but requires internet DNS and can be blocked by routers with DNS rebinding protection. Pass `--domain <custom-domain>` (e.g., `sslip.io` or a local DNS domain) to override it.

## Create a Hosted Control Plane

1. Create a pull secret (or a dummy secret when testing public images):

   ```shell
   echo '{"auths":{"fake":{"auth":"aWQ6cGFzcwo="}}}' > pull-secret.json
   ```

2. Create a KubeVirt `HostedCluster` with `--node-pool-replicas 0` to verify the control plane before adding worker VMs:

   ```shell
   ROUTER_IP=$(minikube kubectl -- get svc router-default -n openshift-ingress \
     -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

   hypershift create cluster kubevirt \
     --name example \
     --node-pool-replicas 0 \
     --base-domain "apps.${ROUTER_IP}.nip.io" \
     --service-publishing-strategy Ingress \
     --annotations hypershift.openshift.io/pod-security-admission-label-override=baseline \
     --pull-secret pull-secret.json \
     --release-image quay.io/openshift-release-dev/ocp-release:5.0.3-x86_64 \
     --generate-ssh
   ```

   > **Note:** If you skipped MetalLB and the OpenShift Router, pass `--service-publishing-strategy NodePort --base-domain example.com` instead.

3. Monitor the `HostedCluster` until `AVAILABLE` is `True` (and `STAGE` reaches `InstallationComplete` once workers are added):

   ```shell
   minikube kubectl -- get hostedcluster example -n clusters -w \
     -o custom-columns='NAME:.metadata.name,STAGE:.status.installation.stage,AVAILABLE:.status.conditions[?(@.type=="Available")].status,CV_MSG:.status.conditions[?(@.type=="ClusterVersionProgressing")].message'

   minikube kubectl -- get pods -n clusters-example
   ```

   `status.installation.stage` progresses through `Initializing` → `InfrastructureReady` → `ControlPlaneProvisioning` → `APIServerAvailable` → `WorkerAvailable` → `WaitingForOperators` → `InstallationComplete`.

4. Generate the guest `kubeconfig` and query its API server:

   ```shell
   hypershift create kubeconfig --name example --namespace clusters > example.kubeconfig
   minikube kubectl -- --kubeconfig=example.kubeconfig --cluster=cluster get namespaces
   ```

### Fast Local Dev Cluster

For faster end-to-end local dev clusters (requires CDI installed below), use the helper script:

```shell
# Default: MetalLB + OpenShift Router + nip.io (auto-runs setup-ingress if needed)
./deploy/addons/hypershift/dev-cluster.sh create

# Legacy NodePort mode (no MetalLB/Router; also disables Console and Ingress)
./deploy/addons/hypershift/dev-cluster.sh create --nodeport
```

This provisions **1 × `8Gi` / `4 vCPU`** worker with `--root-volume-size 16`, omits `--root-volume-cache-strategy=PVC`, disables optional capabilities (`ImageRegistry,openshift-samples,Insights,NodeTuning`), and automatically attaches a local `quay.io` mirror if configured via `./deploy/addons/hypershift/setup-registry-mirror.sh`.

## Provision Worker Nodes

1. Install the Containerized Data Importer (CDI) so KubeVirt can import worker root disk `DataVolume`s:

   ```shell
   export CDI_VERSION=v1.61.0
   minikube kubectl -- create -f https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI_VERSION/cdi-operator.yaml
   minikube kubectl -- create -f https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI_VERSION/cdi-cr.yaml
   minikube kubectl -- wait --for=condition=Available cdi/cdi -n cdi --timeout=7m
   ```

2. Scale the default `NodePool` or create a new one:

   ```shell
   # Scale the existing NodePool
   minikube kubectl -- scale nodepool example -n clusters --replicas=1

   # Or create an additional NodePool
   hypershift create nodepool kubevirt \
     --cluster-name example \
     --name example-workers \
     --replicas 1 \
     --cores 2 \
     --memory 4Gi \
     --root-volume-size 16
   ```

   > **Note:** On minikube's default `standard` (`k8s.io/minikube-hostpath`) StorageClass, omit `--root-volume-cache-strategy=PVC`. Host-assisted PVC cloning streams the full expanded raw disk over HTTP per VM and is slower than the default `RegistryPullNode` strategy, which reuses minikube's `containerd` cache.
   >
   > **Tip:** Run `./deploy/addons/hypershift/dev-cluster.sh add-nodepool --cluster-name example --name example-workers` to create a NodePool with the dev defaults (`1 × 8Gi / 4 vCPU`, `--root-volume-size 16`).

3. Monitor the `NodePool`, KubeVirt `VirtualMachine`, and guest cluster status:

   ```shell
   minikube kubectl -- get nodepools -n clusters
   minikube kubectl -- get vm -n clusters-example
   minikube kubectl -- --kubeconfig=example.kubeconfig --cluster=cluster get nodes,clusterversion,co
   ```

## Customizing and Developing the Operator

### Custom Operator Image

Override the default operator image (`quay.io/hypershift/hypershift-operator:latest`) via `--images` / `--registries` (updates both the `operator` and `init-environment` containers) or via `minikube addons configure hypershift`:

```shell
# Override full image reference (add --refresh if the addon is already enabled)
minikube addons enable hypershift --refresh \
  --images="HypershiftOperator=quay.io/my-org/hypershift-operator:my-tag"

# Override only the registry (keeps hypershift/hypershift-operator:latest)
minikube addons enable hypershift --refresh \
  --registries="HypershiftOperator=my-registry.example.com"

# Or configure persistently (interactive or via JSON file)
minikube addons configure hypershift
# minikube addons configure hypershift -f hypershift-addon.json
```

You can also override the KubeVirt CAPI provider image with `KubevirtCapiProvider=...` in `--images`, or set `"operator-image"` and `"capk-image"` under `"addons.hypershift"` in a JSON config file.

Verify the active image:

```shell
minikube kubectl -- rollout status deployment/operator -n hypershift
minikube kubectl -- get deployment operator -n hypershift \
  -o jsonpath='init: {.spec.template.spec.initContainers[0].image}{"\n"}operator: {.spec.template.spec.containers[0].image}{"\n"}'
```

### Local Operator Development Loop

To test local `openshift/hypershift` changes without pushing to a remote registry (substitute `./out/minikube` if testing a local minikube build):

```shell
# 1. Build from your openshift/hypershift checkout
make build
podman build -f ./Dockerfile.dev -t localhost/hypershift-operator:dev .

# 2. Load into minikube (export to a tarball first if building with rootless Podman)
podman save -o /tmp/hypershift-operator-dev.tar localhost/hypershift-operator:dev
minikube image load /tmp/hypershift-operator-dev.tar

# 3. Enable/refresh the addon (first time) or restart the deployment (subsequent iterations)
minikube addons enable hypershift --refresh \
  --images="HypershiftOperator=localhost/hypershift-operator:dev"
# On subsequent rebuilds of the same tag:
# minikube kubectl -- rollout restart deployment/operator -n hypershift
```

> **Tip:** Run `./deploy/addons/hypershift/dev-cluster.sh reload-operator --hypershift-dir /path/to/hypershift` to execute this rebuild-and-reload loop in one command.

## Running HyperShift KubeVirt E2E Tests

With minikube running (recommended `--cpus=8 --memory=28672 --disk-size=120g`) and `kubevirt`, `hypershift`, CDI, and `setup-ingress` enabled (plus optionally `./deploy/addons/hypershift/setup-registry-mirror.sh --pull-secret pull-secret.json`), build and run a targeted KubeVirt e2e test from your `openshift/hypershift` checkout:

```shell
make e2e

./bin/test-e2e \
  -test.v \
  -test.timeout=45m \
  -test.run='^TestCreateCluster$' \
  --e2e.platform=KubeVirt \
  --e2e.pull-secret-file=/path/to/pull-secret.json \
  --e2e.latest-release-image=quay.io/openshift-release-dev/ocp-release:5.0.3-x86_64 \
  --e2e.node-pool-replicas=1 \
  --e2e.kubevirt-node-memory=8Gi \
  --e2e.kubevirt-node-cores=4 \
  --e2e.kubevirt-root-volume-size=16 \
  --e2e.kubevirt-root-volume-volume-mode=Filesystem
```

> **Note:** `--e2e.kubevirt-root-volume-volume-mode=Filesystem` is required on minikube's default `minikube-hostpath` StorageClass (the e2e default is `Block`). Run one test at a time to stay within local resource limits.

| Category | Status on minikube | Notes |
|---|---|---|
| `TestCreateCluster` | Supported | Requires `setup-ingress` and `Filesystem` volume mode |
| `TestNodePool` | Partially supported | Run specific subtests via `-test.run='^TestNodePool/Main/...'` |
| `RWX` / `Block` / CSI snapshot tests (live migration, PVC cache) | Not supported | Requires a CSI StorageClass with `RWX`/snapshot support |
| Full parallel e2e suite | Not recommended | Typically exceeds single-node local RAM/CPU |

## Teardown and Cleanup

1. **Scale down or delete a `NodePool`** and **destroy the `HostedCluster`**:

   ```shell
   minikube kubectl -- scale nodepool example -n clusters --replicas=0
   hypershift destroy cluster kubevirt --name example --namespace clusters
   ```

2. **Fast teardown for disposable dev clusters** (~2 min faster; force-deletes control plane pods and wipes `hostPath` data so reusing the same cluster name does not mount stale etcd data):

   ```shell
   ./deploy/addons/hypershift/dev-cluster.sh teardown --name example
   ```

   Or manually:

   ```shell
   minikube kubectl -- delete nodepool,hostedcluster example -n clusters --wait=false
   minikube kubectl -- delete pod --all -n clusters-example --grace-period=0 --force
   minikube kubectl -- wait --for=delete ns/clusters-example --timeout=90s
   minikube ssh -- sudo rm -rf /tmp/hostpath-provisioner/clusters-example
   ```

3. **Disable the addons** (or remove the minikube cluster):

   ```shell
   minikube addons disable hypershift
   minikube addons disable kubevirt
   # Or: minikube delete
   ```

## More Information

See the official [HyperShift documentation](https://hypershift-docs.netlify.app/) for more details on creating and managing `HostedCluster` resources.
