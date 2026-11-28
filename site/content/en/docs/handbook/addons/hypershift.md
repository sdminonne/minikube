---
title: "Using the HyperShift Addon"
linkTitle: "HyperShift"
weight: 1
date: 2025-11-09
---

## Prerequisites

- [KubeVirt addon]({{< ref "/docs/handbook/addons/kubevirt" >}}) enabled for hosting local KubeVirt guest clusters
- `hypershift` CLI installed (can be extracted from `quay.io/hypershift/hypershift-operator:latest`)

### Resource Sizing

- **Base footprint (minikube + KubeVirt + CDI + 1 Hosted Control Plane):** ~9–10 GB RAM and ~15 GB disk.
- **Per KubeVirt worker node:** Add **~4.5–5 GB RAM** (4 GiB default guest VM memory + ~300–500 MiB `virt-launcher`/QEMU overhead) and **~20–30 GB disk** (32 GiB default RHCOS root volume).

| Setup | Recommended `--cpus` | Recommended `--memory` | Recommended `--disk-size` |
|---|---|---|---|
| **0 workers** (HCP only) | `4` | `10240` (10 GB) | `20g` |
| **1 worker** (`--memory 4Gi`) | `6` – `8` | `14336` – `16384` (14–16 GB) | `50g` |
| **2 workers** (`--memory 4Gi`) | `8`+ | `18432` – `20480` (18–20 GB) | `80g` |
| **3 workers** (`--memory 4Gi`) | `8` – `12` | `24576` – `28672` (24–28 GB) | `120g` |

> **Tip:** On hosts with limited resources, you can reduce per-worker requirements by passing `--memory 2Gi` (or `3Gi`) and `--root-volume-size 16` to `hypershift create cluster kubevirt` or `hypershift create nodepool kubevirt`.

### Enable HyperShift on minikube

Start minikube with sufficient resources and enable the `kubevirt` and `hypershift` addons. If you plan to scale up to **3 worker nodes** later, allocate the memory and disk upfront when creating the minikube cluster (even though you will initially create the `HostedCluster` with `--node-pool-replicas 0`):

```shell
# Sized for 1 worker node:
minikube start --cpus=8 --memory=16384 --disk-size=50g

# Or sized upfront to support up to 3 worker nodes:
minikube start --cpus=8 --memory=28672 --disk-size=120g

minikube addons enable kubevirt
minikube addons enable hypershift --images="HypershiftOperator=quay.io/hypershift/hypershift-operator:latest"
```

#### Using the `docker` or `podman` Driver (Faster Worker VM Performance)

With `--driver=kvm2`, KubeVirt worker VMs run inside nested virtualization (`Host KVM` → `minikube VM` → `KubeVirt worker VM`). On Linux, you can eliminate the outer VM layer by using the `docker` or `podman` driver (`--driver=docker` or `--driver=podman`), which runs minikube in a privileged container with direct access to the host's `/dev/kvm`, `/dev/vhost-net`, and `/dev/net/tun`:

```shell
# Using Docker (sized for up to 3 worker nodes)
minikube start --driver=docker --cpus=8 --memory=28672 --disk-size=120g
minikube addons enable kubevirt
minikube addons enable hypershift --images="HypershiftOperator=quay.io/hypershift/hypershift-operator:latest"

# Using Podman in rootful mode (sized for up to 3 worker nodes)
minikube start --driver=podman --container-runtime=containerd --cpus=8 --memory=28672 --disk-size=120g
minikube addons enable kubevirt
minikube addons enable hypershift --images="HypershiftOperator=quay.io/hypershift/hypershift-operator:latest"
```

> **Note for Podman:**
> - Keep Podman in **rootful** mode (minikube's default, which invokes `sudo podman`) and do **not** set `rootless=true`. KubeVirt's `virt-handler` and `virt-launcher` pods require real root privileges on `/dev/kvm`, `/dev/net/tun`, and device cgroups, which fail inside a rootless Podman user namespace.
> - Unlike Docker, Podman defaults to a 2,048 process limit per container (`pids_limit = 2048` in `containers.conf`), which can be exhausted when running KubeVirt, CDI, a Hosted Control Plane, and worker VMs inside the minikube container (`fork/exec ...: resource temporarily unavailable`). If your minikube binary does not already pass `--pids-limit=-1`, remove the limit on the host cgroup for the running minikube container with:
>   ```shell
>   echo max | sudo tee /sys/fs/cgroup/libpod_parent/libpod-*/pids.max
>   ```

Once enabled, verify that the HyperShift operator pod is running in the `hypershift` namespace:

```shell
minikube kubectl -- get pods -n hypershift
```

#### Using a Custom HyperShift Operator Image

You can override the default HyperShift operator image (`quay.io/hypershift/hypershift-operator:latest`) using the `HypershiftOperator` image key with `--images` and/or `--registries`. This updates both the `operator` container and the `init-environment` init container.

1. **Enable with a custom image from a registry** (pass the full `<registry>/<repo>:<tag>` or `@sha256:...` reference; minikube clears the default `quay.io` registry when `--images` is set):

   ```shell
   minikube addons enable hypershift \
     --images="HypershiftOperator=quay.io/my-org/hypershift-operator:my-tag"
   ```

   To override only the registry (while keeping the default `hypershift/hypershift-operator:latest` image path), or to specify registry and image separately:

   ```shell
   # Override only the registry
   minikube addons enable hypershift \
     --registries="HypershiftOperator=my-registry.example.com"

   # Override both registry and image path
   minikube addons enable hypershift \
     --registries="HypershiftOperator=my-registry.example.com" \
     --images="HypershiftOperator=my-org/hypershift-operator:my-tag"
   ```

   You can also override the KubeVirt CAPI provider image in the same `--images` flag using a comma-separated list (for example, `--images="HypershiftOperator=...,KubevirtCapiProvider=..."`).

2. **Switch the image when the addon is already enabled** by passing `--refresh`:

   ```shell
   minikube addons enable hypershift --refresh \
     --images="HypershiftOperator=quay.io/my-org/hypershift-operator:my-tag"
   ```

3. **Test a locally built operator image** (because the deployment uses `imagePullPolicy: IfNotPresent`, load the image into minikube first):

   ```shell
   # Load a locally built image into minikube
   minikube image load localhost/hypershift-operator:dev

   # Enable (or refresh) the addon using the loaded image
   minikube addons enable hypershift --refresh \
     --images="HypershiftOperator=localhost/hypershift-operator:dev"
   ```

4. **Verify the custom image is deployed and running**:

   ```shell
   minikube kubectl -- rollout status deployment/operator -n hypershift
   minikube kubectl -- get deployment operator -n hypershift \
     -o jsonpath='init: {.spec.template.spec.initContainers[0].image}{"\n"}operator: {.spec.template.spec.containers[0].image}{"\n"}'
   minikube kubectl -- get pods -n hypershift
   ```

#### End-to-End Local Development Flow (from `minikube` and `hypershift` Repositories)

To test local changes to both this `minikube` repository and an `openshift/hypershift` checkout without pushing to a remote registry:

1. **Build and start minikube from this repository**:

   ```shell
   # From the minikube repository root
   make

   ./out/minikube start --driver=podman --container-runtime=containerd \
     --cpus=8 --memory=28672 --disk-size=120g
   ./out/minikube addons enable kubevirt
   ```

2. **Build `localhost/hypershift-operator:dev` from your `openshift/hypershift` checkout**:

   ```shell
   # From the openshift/hypershift repository root
   make build
   podman build -f ./Dockerfile.dev -t localhost/hypershift-operator:dev .
   # (Or with Docker: docker build -f ./Dockerfile.dev -t localhost/hypershift-operator:dev .)
   ```

3. **Load the image into minikube**:

   ```shell
   # If using Docker (or rootful Podman matching minikube):
   ./out/minikube image load localhost/hypershift-operator:dev

   # If you built with rootless Podman while minikube runs in rootful Podman,
   # export to a tarball first so minikube can load it reliably:
   podman save -o /tmp/hypershift-operator-dev.tar localhost/hypershift-operator:dev
   ./out/minikube image load /tmp/hypershift-operator-dev.tar
   ```

eventually you check with
   ```shell
    ./out/minikube image ls --format table
   ````

4. **Enable the `hypershift` addon using the local image and verify**:

   ```shell
   ./out/minikube addons enable hypershift \
     --images="HypershiftOperator=localhost/hypershift-operator:dev"

   ./out/minikube kubectl -- rollout status deployment/operator -n hypershift
   ./out/minikube kubectl -- get deployment operator -n hypershift \
     -o jsonpath='init: {.spec.template.spec.initContainers[0].image}{"\n"}operator: {.spec.template.spec.containers[0].image}{"\n"}'
   ./out/minikube kubectl -- get pods -n hypershift
   ```

5. **Iterate on operator code changes** (rebuild, reload the same tag, and restart the deployment):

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

### Install the HyperShift CLI

If you do not already have the `hypershift` CLI installed, you can extract the matching binary from the operator container image:

```shell
podman create --name hs-cli quay.io/hypershift/hypershift-operator:latest
podman cp hs-cli:/usr/bin/hypershift ~/.local/bin/hypershift
podman rm hs-cli
chmod +x ~/.local/bin/hypershift
```

### Create a Hosted Control Plane (HCP)

1. Prepare a pull secret file (or a dummy secret when testing public images):

   ```shell
   echo '{"auths":{"fake":{"auth":"aWQ6cGFzcwo="}}}' > pull-secret.json
   ```

2. Create a KubeVirt `HostedCluster` with `--node-pool-replicas 0` (so the Hosted Control Plane is deployed and verified first before provisioning worker VMs), `--base-domain`, `--service-publishing-strategy NodePort`, and the `baseline` PodSecurity override annotation:

   ```shell
   hypershift create cluster kubevirt \
     --name example \
     --node-pool-replicas 0 \
     --base-domain example.com \
     --service-publishing-strategy NodePort \
     --annotations hypershift.openshift.io/pod-security-admission-label-override=baseline \
     --pull-secret ../pull-secret.json \
     --release-image quay.io/openshift-release-dev/ocp-release:4.22.1-x86_64 \
     --generate-ssh
   ```

3. Monitor the `HostedCluster` and its control plane pods in the `clusters-example` namespace until `AVAILABLE` is `True`:

   ```shell
   minikube kubectl -- get hostedclusters -n clusters -w
   minikube kubectl -- get pods -n clusters-example
   ```

4. Generate the `kubeconfig` for the `example` Hosted Control Plane and query its API server:

   ```shell
   hypershift create kubeconfig --name example --namespace clusters > example.kubeconfig
   minikube kubectl -- --kubeconfig=example.kubeconfig --cluster=cluster get namespaces
   ```

### Provision Worker Nodes with a NodePool

To provision KubeVirt worker VMs for the `HostedCluster`:

1. Install the Containerized Data Importer (CDI) on the management cluster and wait for it to become available (up to 7 minutes) so KubeVirt can import the node root disk `DataVolume`:

   ```shell
   export CDI_VERSION=v1.61.0
   minikube kubectl -- create -f https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI_VERSION/cdi-operator.yaml
   minikube kubectl -- create -f https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI_VERSION/cdi-cr.yaml
   minikube kubectl -- wait --for=condition=Available cdi/cdi -n cdi --timeout=7m
   ```

2. Scale the default `NodePool` created with the cluster (for example to `1` or up to `3` worker nodes) or create a new `NodePool`:

   ```shell
   # Scale the existing NodePool to 1 worker node (or up to 3)
   minikube kubectl -- scale nodepool example -n clusters --replicas=1

   # Or create an additional NodePool using the hypershift CLI
   hypershift create nodepool kubevirt \
     --cluster-name example \
     --name example-workers \
     --replicas 1 \
     --cores 2 \
     --memory 4Gi \
     --root-volume-size 16
   ```

   > **Note:** On minikube's default `standard` (`k8s.io/minikube-hostpath`) StorageClass, omit `--root-volume-cache-strategy=PVC` (keep the default `RegistryPullNode`). Because `minikube-hostpath` uses CDI host-assisted cloning (`cloneStrategy: copy`), PVC caching streams the full expanded raw disk over HTTP per VM and is slower than letting `containerd` cache the ~1 GB RHCOS `containerDisk` image locally. Only use `--root-volume-cache-strategy=PVC` with a CSI StorageClass that supports snapshots or CSI cloning.

3. Monitor the `NodePool`, KubeVirt `VirtualMachine`, and guest cluster `Node` status:

   ```shell
   minikube kubectl -- get nodepools -n clusters
   minikube kubectl -- get vm -n clusters-example
   minikube kubectl -- --kubeconfig=example.kubeconfig --cluster=cluster get nodes
   ```

### Deprovision Worker Nodes and the Hosted Control Plane

1. **Scale down or delete a `NodePool`** to deprovision its KubeVirt worker VMs:

   ```shell
   # Scale the NodePool down to 0 worker nodes
   minikube kubectl -- scale nodepool example -n clusters --replicas=0

   # Or delete an additional NodePool
   minikube kubectl -- delete nodepool example-workers -n clusters
   ```

2. **Destroy the `HostedCluster`** and its control plane namespace (`clusters-example`):

   ```shell
   hypershift destroy cluster kubevirt --name example --namespace clusters
   ```

   Alternatively, you can delete the `NodePool` and `HostedCluster` resources directly via `kubectl`:

   ```shell
   minikube kubectl -- delete nodepool example -n clusters
   minikube kubectl -- delete hostedcluster example -n clusters
   ```

### Disable HyperShift

To disable the `hypershift` and `kubevirt` addons (or delete the minikube cluster completely), run:

```shell
minikube addons disable hypershift
minikube addons disable kubevirt

# Or remove the entire minikube cluster:
minikube delete
```

### More Information

See the official [HyperShift documentation](https://hypershift-docs.netlify.app/) for more details on creating and managing `HostedCluster` resources.
