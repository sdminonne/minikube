#!/usr/bin/env bash
# Helper script implementing the dev quick wins from deploy/addons/hypershift/DEV_SPEEDUP.md:
#   - setup-ingress:   Configure MetalLB + OpenShift HAProxy Router + nip.io wildcard DNS
#   - create:          Fast HostedCluster creation (default: MetalLB + Ingress + nip.io
#                      wildcard DNS; use --nodeport for legacy NodePort mode; 1x 8Gi/4 vCPU,
#                      16 GiB root volume, default RegistryPullNode, auto-detects local
#                      quay.io registry mirror from setup-registry-mirror.sh)
#   - add-nodepool:    Add a KubeVirt NodePool with minikube quick-win defaults
#   - delete-nodepool: Delete a NodePool from an existing HostedCluster
#   - teardown:        Fast HostedCluster teardown (force-deletes HCP pods and wipes stale
#                      hostPath etcd data so reusing the cluster name works cleanly)
#   - reload-operator: ~30s hypershift-operator inner loop (build, load, rollout restart)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CLUSTER_NAME="${CLUSTER_NAME:-example}"
NAMESPACE="${NAMESPACE:-clusters}"
REPLICAS="${REPLICAS:-1}"
CORES="${CORES:-4}"
MEMORY="${MEMORY:-8Gi}"
ROOT_VOLUME_SIZE="${ROOT_VOLUME_SIZE:-16}"
BASE_DOMAIN_SET=false
if [[ -n "${BASE_DOMAIN+x}" ]]; then
  BASE_DOMAIN_SET=true
fi
BASE_DOMAIN="${BASE_DOMAIN:-}"
SERVICE_PUBLISHING_STRATEGY="${SERVICE_PUBLISHING_STRATEGY:-Ingress}"
DISABLE_CAPABILITIES_SET=false
if [[ -n "${DISABLE_CAPABILITIES+x}" ]]; then
  DISABLE_CAPABILITIES_SET=true
fi
DISABLE_CAPABILITIES="${DISABLE_CAPABILITIES:-}"
INGRESS_NAMESPACE="${INGRESS_NAMESPACE:-openshift-ingress}"
AUTO_SETUP_INGRESS=true
PULL_SECRET="${PULL_SECRET:-../pull-secret.json}"
RELEASE_IMAGE="${RELEASE_IMAGE:-quay.io/openshift-release-dev/ocp-release:5.0.3-x86_64}"
ICS_PATH="${ICS_PATH:-/tmp/image-content-sources.yaml}"
CA_PATH="${CA_PATH:-/tmp/quay-mirror-ca.crt}"
USE_MIRROR="auto"
DRY_RUN=false
PROFILE="${MINIKUBE_PROFILE:-}"

HYPERSHIFT_DIR="${HYPERSHIFT_DIR:-}"
OPERATOR_IMAGE="${OPERATOR_IMAGE:-localhost/hypershift-operator:dev}"
TARBALL_PATH="${TARBALL_PATH:-/tmp/hypershift-operator-dev.tar}"
CONTAINER_TOOL="${CONTAINER_TOOL:-}"
SKIP_BUILD=false
TEARDOWN_TIMEOUT="${TEARDOWN_TIMEOUT:-90s}"

if [[ -z "${MINIKUBE_BIN:-}" ]]; then
  if [[ -x "./out/minikube" ]]; then
    MINIKUBE_BIN="./out/minikube"
  else
    MINIKUBE_BIN="minikube"
  fi
fi

HYPERSHIFT_BIN="${HYPERSHIFT_BIN:-hypershift}"

usage() {
  cat <<EOF
Usage: $(basename "$0") <command> [options] [-- extra-args...]

Commands:
  setup-ingress      Configure MetalLB + OpenShift HAProxy Router + nip.io wildcard DNS
  create             Create a fast dev KubeVirt HostedCluster (default: MetalLB + Ingress; use --nodeport for NodePort)
  add-nodepool       Add a KubeVirt NodePool to an existing HostedCluster
  delete-nodepool    Delete a NodePool from an existing HostedCluster
  teardown           Fast-delete a HostedCluster and wipe stale hostPath etcd data
  reload-operator    Rebuild, load, and restart hypershift-operator without recreating the cluster

Global options:
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  -h, --help             Show this help message

Run '$(basename "$0") <command> --help' for command-specific options.
EOF
}

usage_create() {
  cat <<EOF
Usage: $(basename "$0") create [options] [-- extra-hypershift-args...]

Create a fast dev KubeVirt HostedCluster using DEV_SPEEDUP.md defaults.

Options:
  --name <name>          HostedCluster name (default: ${CLUSTER_NAME})
  --namespace <ns>       HostedCluster namespace (default: ${NAMESPACE})
  --replicas <n>         NodePool replica count (default: ${REPLICAS})
  --cores <n>            Worker VM vCPUs (default: ${CORES})
  --memory <size>        Worker VM memory (default: ${MEMORY})
  --root-volume-size <g> Worker root volume size in GiB (default: ${ROOT_VOLUME_SIZE})
  --nodeport             Use legacy NodePort publishing (disables Console,Ingress; no MetalLB/Router)
  --service-publishing-strategy <Ingress|NodePort>
                         Service publishing strategy (default: ${SERVICE_PUBLISHING_STRATEGY})
  --base-domain <dom>    Base domain (default: auto-detected apps.<router-ip>.nip.io in Ingress mode,
                         or example.com with --nodeport; pass "" for BaseDomainPassthrough)
  --no-setup-ingress     Do not auto-run setup-ingress-router.sh if router-default is missing
  --pull-secret <path>   Path to pull-secret.json (default: ${PULL_SECRET})
  --release-image <img>  OCP release image (default: ${RELEASE_IMAGE})
  --disable-capabilities <list|none>
                         Comma-separated capabilities to disable (default:
                         ImageRegistry,openshift-samples,Insights,NodeTuning in Ingress mode;
                         Console,Ingress,ImageRegistry,openshift-samples,Insights,NodeTuning with --nodeport)
  --ics <path>           image-content-sources YAML (default: ${ICS_PATH}, auto-used if present)
  --ca <path>            Additional trust bundle CA (default: ${CA_PATH}, auto-used if present)
  --no-mirror            Do not auto-attach local registry mirror flags
  --dry-run              Print the hypershift command without executing it
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  -h, --help             Show this help message
EOF
}

usage_add_nodepool() {
  cat <<EOF
Usage: $(basename "$0") add-nodepool [options] [-- extra-hypershift-args...]

Add a KubeVirt NodePool to an existing HostedCluster with minikube quick-win defaults.

Options:
  --cluster-name <name>  Target HostedCluster name (default: ${CLUSTER_NAME})
  --name <name>          NodePool name (default: <cluster-name>-workers)
  --namespace <ns>       HostedCluster namespace (default: ${NAMESPACE})
  --replicas <n>         NodePool replica count (default: ${REPLICAS})
  --cores <n>            Worker VM vCPUs (default: ${CORES})
  --memory <size>        Worker VM memory (default: ${MEMORY})
  --root-volume-size <g> Worker root volume size in GiB (default: ${ROOT_VOLUME_SIZE})
  --release-image <img>  Optional OCP release image (defaults to HostedCluster's release image)
  --dry-run              Print the hypershift command without executing it
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  -h, --help             Show this help message
EOF
}

usage_delete_nodepool() {
  cat <<EOF
Usage: $(basename "$0") delete-nodepool [options]

Delete a NodePool from an existing HostedCluster.

Options:
  --cluster-name <name>  Target HostedCluster name (default: ${CLUSTER_NAME}, used for default NodePool name)
  --name <name>          NodePool name (default: <cluster-name>-workers)
  --namespace <ns>       HostedCluster namespace (default: ${NAMESPACE})
  --timeout <dur>        Deletion wait timeout (default: 120s)
  --no-wait              Return immediately without waiting for deletion
  --dry-run              Print the kubectl command without executing it
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  -h, --help             Show this help message
EOF
}

usage_teardown() {
  cat <<EOF
Usage: $(basename "$0") teardown [options]

Fast-delete a HostedCluster, force-delete terminating API server pods, and wipe stale hostPath data.

Options:
  --name <name>          HostedCluster name (default: ${CLUSTER_NAME})
  --namespace <ns>       HostedCluster namespace (default: ${NAMESPACE})
  --timeout <dur>        Namespace deletion wait timeout (default: ${TEARDOWN_TIMEOUT})
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  -h, --help             Show this help message
EOF
}

usage_reload_operator() {
  cat <<EOF
Usage: $(basename "$0") reload-operator [options]

Rebuild, load into minikube, and restart hypershift-operator without recreating the cluster.

Options:
  --hypershift-dir <dir> Path to local openshift/hypershift checkout (or set HYPERSHIFT_DIR)
  --image <ref>          Operator image tag (default: ${OPERATOR_IMAGE})
  --tarball <path>       Temporary image tarball path (default: ${TARBALL_PATH})
  --container-tool <bin> Container tool: podman or docker (auto-detected)
  --skip-build           Skip 'make build' and container build; only load tarball and restart
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  -h, --help             Show this help message
EOF
}

mk() {
  if [[ -n "$PROFILE" ]]; then
    "$MINIKUBE_BIN" -p "$PROFILE" "$@"
  else
    "$MINIKUBE_BIN" "$@"
  fi
}

mk_kubectl() {
  mk kubectl -- "$@"
}

require_addons() {
  local addons_json
  addons_json="$(mk addons list -o json 2>/dev/null || true)"
  if [[ -z "$addons_json" ]]; then
    echo "Error: could not query minikube addons list. Is minikube running?" >&2
    exit 1
  fi
  local missing=()
  local addon
  for addon in "$@"; do
    if ! grep -qE "\"${addon}\":\{[^}]*\"Status\":\"enabled\"" <<<"$addons_json"; then
      missing+=("$addon")
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    local profile_flag=""
    if [[ -n "$PROFILE" ]]; then
      profile_flag=" -p ${PROFILE}"
    fi
    echo "Error: required minikube addon(s) not enabled: ${missing[*]}" >&2
    for addon in "${missing[@]}"; do
      echo "  Enable with: ${MINIKUBE_BIN}${profile_flag} addons enable ${addon}" >&2
    done
    exit 1
  fi
}

validate_k8s_name() {
  local label="$1"
  local val="$2"
  if [[ ! "$val" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
    echo "Error: invalid ${label} '${val}' (must be a valid Kubernetes DNS label)." >&2
    exit 1
  fi
}

cmd_create() {
  local extra_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --minikube)             MINIKUBE_BIN="$2"; shift 2 ;;
      --profile)              PROFILE="$2"; shift 2 ;;
      --name)                 CLUSTER_NAME="$2"; shift 2 ;;
      --namespace)            NAMESPACE="$2"; shift 2 ;;
      --replicas)             REPLICAS="$2"; shift 2 ;;
      --cores)                CORES="$2"; shift 2 ;;
      --memory)               MEMORY="$2"; shift 2 ;;
      --root-volume-size)     ROOT_VOLUME_SIZE="$2"; shift 2 ;;
      --nodeport)             SERVICE_PUBLISHING_STRATEGY="NodePort"; shift ;;
      --service-publishing-strategy)
                              SERVICE_PUBLISHING_STRATEGY="$2"; shift 2 ;;
      --base-domain)          BASE_DOMAIN="$2"; BASE_DOMAIN_SET=true; shift 2 ;;
      --no-setup-ingress)     AUTO_SETUP_INGRESS=false; shift ;;
      --pull-secret)          PULL_SECRET="$2"; shift 2 ;;
      --release-image)        RELEASE_IMAGE="$2"; shift 2 ;;
      --disable-capabilities) DISABLE_CAPABILITIES="$2"; DISABLE_CAPABILITIES_SET=true; shift 2 ;;
      --ics)                  ICS_PATH="$2"; USE_MIRROR="force"; shift 2 ;;
      --ca)                   CA_PATH="$2"; USE_MIRROR="force"; shift 2 ;;
      --no-mirror)            USE_MIRROR="no"; shift ;;
      --dry-run)              DRY_RUN=true; shift ;;
      -h|--help)              usage_create; exit 0 ;;
      --)                     shift; extra_args+=("$@"); break ;;
      *)
        echo "Error: unknown option for create: $1" >&2
        usage_create >&2
        exit 1
        ;;
    esac
  done

  validate_k8s_name "cluster name" "$CLUSTER_NAME"
  validate_k8s_name "namespace" "$NAMESPACE"

  if [[ "$DRY_RUN" == false ]]; then
    if ! command -v "$HYPERSHIFT_BIN" >/dev/null 2>&1; then
      echo "Error: '${HYPERSHIFT_BIN}' not found in PATH." >&2
      exit 1
    fi
    if [[ ! -f "$PULL_SECRET" ]]; then
      echo "Error: pull secret not found at '${PULL_SECRET}' (use --pull-secret <path>)." >&2
      exit 1
    fi
    if [[ "$SERVICE_PUBLISHING_STRATEGY" == "Ingress" && "$AUTO_SETUP_INGRESS" == false ]]; then
      require_addons kubevirt hypershift metallb
    else
      require_addons kubevirt hypershift
    fi
  fi

  if [[ "$SERVICE_PUBLISHING_STRATEGY" != "Ingress" && "$SERVICE_PUBLISHING_STRATEGY" != "NodePort" ]]; then
    echo "Error: invalid --service-publishing-strategy '${SERVICE_PUBLISHING_STRATEGY}' (expected Ingress or NodePort)." >&2
    exit 1
  fi

  if [[ "$SERVICE_PUBLISHING_STRATEGY" == "NodePort" ]]; then
    if [[ "$BASE_DOMAIN_SET" == false ]]; then
      BASE_DOMAIN="example.com"
    fi
    if [[ "$DISABLE_CAPABILITIES_SET" == false ]]; then
      DISABLE_CAPABILITIES="Console,Ingress,ImageRegistry,openshift-samples,Insights,NodeTuning"
    fi
  else
    if [[ "$DISABLE_CAPABILITIES_SET" == false ]]; then
      DISABLE_CAPABILITIES="ImageRegistry,openshift-samples,Insights,NodeTuning"
    fi

    local router_ip=""
    router_ip="$(mk_kubectl get svc router-default -n "$INGRESS_NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [[ -z "$router_ip" ]]; then
      if [[ "$DRY_RUN" == true ]]; then
        local mk_ip=""
        mk_ip="$(mk ip 2>/dev/null | tr -d '\r\n' || true)"
        if [[ -n "$mk_ip" ]]; then
          router_ip="${mk_ip%.*}.200"
        else
          router_ip="192.168.49.200"
        fi
        echo "Note: router-default not found yet; --dry-run assuming MetalLB IP ${router_ip} (run 'setup-ingress' first)." >&2
      elif [[ "$AUTO_SETUP_INGRESS" == true ]]; then
        echo "MetalLB + OpenShift Router not detected; running setup-ingress-router.sh..."
        local setup_args=(--minikube "$MINIKUBE_BIN")
        if [[ -n "$PROFILE" ]]; then
          setup_args+=(--profile "$PROFILE")
        fi
        "${SCRIPT_DIR}/setup-ingress-router.sh" "${setup_args[@]}"
        router_ip="$(mk_kubectl get svc router-default -n "$INGRESS_NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
      else
        echo "Error: ${INGRESS_NAMESPACE}/router-default has no LoadBalancer IP. Run '$(basename "$0") setup-ingress' or pass --nodeport." >&2
        exit 1
      fi
    fi

    if [[ "$BASE_DOMAIN_SET" == false ]]; then
      if [[ -z "$router_ip" ]]; then
        echo "Error: could not detect router LoadBalancer IP for wildcard DNS base domain." >&2
        exit 1
      fi
      BASE_DOMAIN="apps.${router_ip}.nip.io"
    fi
  fi

  local args=(
    create cluster kubevirt
    --name "$CLUSTER_NAME"
    --namespace "$NAMESPACE"
    --node-pool-replicas "$REPLICAS"
    --cores "$CORES"
    --memory "$MEMORY"
    --root-volume-size "$ROOT_VOLUME_SIZE"
    --service-publishing-strategy "$SERVICE_PUBLISHING_STRATEGY"
    --annotations hypershift.openshift.io/pod-security-admission-label-override=baseline
    --pull-secret "$PULL_SECRET"
    --release-image "$RELEASE_IMAGE"
    --generate-ssh
  )

  if [[ -n "$BASE_DOMAIN" ]]; then
    args+=(--base-domain "$BASE_DOMAIN")
  fi

  if [[ -n "$DISABLE_CAPABILITIES" && "$DISABLE_CAPABILITIES" != "none" ]]; then
    args+=(--disable-cluster-capabilities "$DISABLE_CAPABILITIES")
  fi

  if [[ "$USE_MIRROR" == "force" ]]; then
    if [[ "$DRY_RUN" == false && ( ! -f "$ICS_PATH" || ! -f "$CA_PATH" ) ]]; then
      echo "Error: mirror files not found (ics='${ICS_PATH}', ca='${CA_PATH}'). Run setup-registry-mirror.sh first." >&2
      exit 1
    fi
    args+=(--image-content-sources "$ICS_PATH" --additional-trust-bundle "$CA_PATH")
  elif [[ "$USE_MIRROR" == "auto" && -f "$ICS_PATH" && -f "$CA_PATH" ]]; then
    echo "Detected local registry mirror files (${ICS_PATH}, ${CA_PATH}); enabling mirror flags."
    args+=(--image-content-sources "$ICS_PATH" --additional-trust-bundle "$CA_PATH")
  fi

  if [[ ${#extra_args[@]} -gt 0 ]]; then
    args+=("${extra_args[@]}")
  fi

  if [[ "$DRY_RUN" == true ]]; then
    printf '%q ' "$HYPERSHIFT_BIN" "${args[@]}"
    printf '\n'
    return 0
  fi

  exec "$HYPERSHIFT_BIN" "${args[@]}"
}

cmd_add_nodepool() {
  local nodepool_name=""
  local np_release_image=""
  local extra_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --minikube)         MINIKUBE_BIN="$2"; shift 2 ;;
      --profile)          PROFILE="$2"; shift 2 ;;
      --cluster-name)     CLUSTER_NAME="$2"; shift 2 ;;
      --name)             nodepool_name="$2"; shift 2 ;;
      --namespace)        NAMESPACE="$2"; shift 2 ;;
      --replicas)         REPLICAS="$2"; shift 2 ;;
      --cores)            CORES="$2"; shift 2 ;;
      --memory)           MEMORY="$2"; shift 2 ;;
      --root-volume-size) ROOT_VOLUME_SIZE="$2"; shift 2 ;;
      --release-image)    np_release_image="$2"; shift 2 ;;
      --dry-run)          DRY_RUN=true; shift ;;
      -h|--help)          usage_add_nodepool; exit 0 ;;
      --)                 shift; extra_args+=("$@"); break ;;
      *)
        echo "Error: unknown option for add-nodepool: $1" >&2
        usage_add_nodepool >&2
        exit 1
        ;;
    esac
  done

  if [[ -z "$nodepool_name" ]]; then
    nodepool_name="${CLUSTER_NAME}-workers"
  fi

  validate_k8s_name "cluster name" "$CLUSTER_NAME"
  validate_k8s_name "nodepool name" "$nodepool_name"
  validate_k8s_name "namespace" "$NAMESPACE"

  if [[ "$DRY_RUN" == false ]]; then
    if ! command -v "$HYPERSHIFT_BIN" >/dev/null 2>&1; then
      echo "Error: '${HYPERSHIFT_BIN}' not found in PATH." >&2
      exit 1
    fi
    require_addons kubevirt hypershift
  fi

  local args=(
    create nodepool kubevirt
    --cluster-name "$CLUSTER_NAME"
    --name "$nodepool_name"
    --namespace "$NAMESPACE"
    --replicas "$REPLICAS"
    --cores "$CORES"
    --memory "$MEMORY"
    --root-volume-size "$ROOT_VOLUME_SIZE"
  )

  if [[ -n "$np_release_image" ]]; then
    args+=(--release-image "$np_release_image")
  fi

  if [[ ${#extra_args[@]} -gt 0 ]]; then
    args+=("${extra_args[@]}")
  fi

  if [[ "$DRY_RUN" == true ]]; then
    printf '%q ' "$HYPERSHIFT_BIN" "${args[@]}"
    printf '\n'
    return 0
  fi

  exec "$HYPERSHIFT_BIN" "${args[@]}"
}

cmd_delete_nodepool() {
  local nodepool_name=""
  local wait_delete=true
  local delete_timeout="120s"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --minikube)     MINIKUBE_BIN="$2"; shift 2 ;;
      --profile)      PROFILE="$2"; shift 2 ;;
      --cluster-name) CLUSTER_NAME="$2"; shift 2 ;;
      --name)         nodepool_name="$2"; shift 2 ;;
      --namespace)    NAMESPACE="$2"; shift 2 ;;
      --timeout)      delete_timeout="$2"; shift 2 ;;
      --no-wait)      wait_delete=false; shift ;;
      --dry-run)      DRY_RUN=true; shift ;;
      -h|--help)      usage_delete_nodepool; exit 0 ;;
      *)
        echo "Error: unknown option for delete-nodepool: $1" >&2
        usage_delete_nodepool >&2
        exit 1
        ;;
    esac
  done

  if [[ -z "$nodepool_name" ]]; then
    nodepool_name="${CLUSTER_NAME}-workers"
  fi

  validate_k8s_name "nodepool name" "$nodepool_name"
  validate_k8s_name "namespace" "$NAMESPACE"

  local kargs=(delete nodepool "$nodepool_name" -n "$NAMESPACE" --ignore-not-found)
  if [[ "$wait_delete" == true ]]; then
    kargs+=(--wait=true --timeout="$delete_timeout")
  else
    kargs+=(--wait=false)
  fi

  if [[ "$DRY_RUN" == true ]]; then
    if [[ -n "$PROFILE" ]]; then
      printf '%q ' "$MINIKUBE_BIN" -p "$PROFILE" kubectl -- "${kargs[@]}"
    else
      printf '%q ' "$MINIKUBE_BIN" kubectl -- "${kargs[@]}"
    fi
    printf '\n'
    return 0
  fi

  echo "Deleting NodePool '${NAMESPACE}/${nodepool_name}'..."
  mk_kubectl "${kargs[@]}"
}

cmd_teardown() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --minikube)  MINIKUBE_BIN="$2"; shift 2 ;;
      --profile)   PROFILE="$2"; shift 2 ;;
      --name)      CLUSTER_NAME="$2"; shift 2 ;;
      --namespace) NAMESPACE="$2"; shift 2 ;;
      --timeout)   TEARDOWN_TIMEOUT="$2"; shift 2 ;;
      -h|--help)   usage_teardown; exit 0 ;;
      *)
        echo "Error: unknown option for teardown: $1" >&2
        usage_teardown >&2
        exit 1
        ;;
    esac
  done

  validate_k8s_name "cluster name" "$CLUSTER_NAME"
  validate_k8s_name "namespace" "$NAMESPACE"

  local hcp_ns="${NAMESPACE}-${CLUSTER_NAME}"

  echo "Triggering async deletion of NodePool and HostedCluster '${NAMESPACE}/${CLUSTER_NAME}'..."
  mk_kubectl delete nodepool "$CLUSTER_NAME" -n "$NAMESPACE" --wait=false --ignore-not-found
  mk_kubectl delete hostedcluster "$CLUSTER_NAME" -n "$NAMESPACE" --wait=false --ignore-not-found

  if mk_kubectl get namespace "$hcp_ns" >/dev/null 2>&1; then
    echo "Waiting for namespace '${hcp_ns}' to enter Terminating phase (after CAPI/NodePool cleanup)..."
    for _ in $(seq 1 60); do
      phase="$(mk_kubectl get namespace "$hcp_ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      if [[ -z "$phase" || "$phase" == "Terminating" ]]; then
        break
      fi
      sleep 2
    done
    if mk_kubectl get namespace "$hcp_ns" >/dev/null 2>&1; then
      echo "Force-deleting pods in '${hcp_ns}' to bypass long graceful shutdown periods..."
      mk_kubectl delete pod --all -n "$hcp_ns" --grace-period=0 --force --ignore-not-found
      echo "Waiting for namespace '${hcp_ns}' to terminate (timeout: ${TEARDOWN_TIMEOUT})..."
      mk_kubectl wait --for=delete "ns/${hcp_ns}" --timeout="$TEARDOWN_TIMEOUT"
    fi
  else
    echo "Namespace '${hcp_ns}' does not exist; skipping pod force-delete."
  fi

  echo "Wiping leftover hostPath data '/tmp/hostpath-provisioner/${hcp_ns}' inside minikube..."
  mk ssh -- sudo rm -rf "/tmp/hostpath-provisioner/${hcp_ns}"

  echo "Fast teardown of '${NAMESPACE}/${CLUSTER_NAME}' complete."
}

cmd_reload_operator() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --minikube)       MINIKUBE_BIN="$2"; shift 2 ;;
      --profile)        PROFILE="$2"; shift 2 ;;
      --hypershift-dir) HYPERSHIFT_DIR="$2"; shift 2 ;;
      --image)          OPERATOR_IMAGE="$2"; shift 2 ;;
      --tarball)        TARBALL_PATH="$2"; shift 2 ;;
      --container-tool) CONTAINER_TOOL="$2"; shift 2 ;;
      --skip-build)     SKIP_BUILD=true; shift ;;
      -h|--help)        usage_reload_operator; exit 0 ;;
      *)
        echo "Error: unknown option for reload-operator: $1" >&2
        usage_reload_operator >&2
        exit 1
        ;;
    esac
  done

  require_addons hypershift

  if [[ "$SKIP_BUILD" == false ]]; then
    if [[ -z "$HYPERSHIFT_DIR" || ! -d "$HYPERSHIFT_DIR" ]]; then
      echo "Error: --hypershift-dir <path> (or HYPERSHIFT_DIR) must point to a valid openshift/hypershift checkout." >&2
      exit 1
    fi

    if [[ -z "$CONTAINER_TOOL" ]]; then
      if command -v podman >/dev/null 2>&1; then
        CONTAINER_TOOL="podman"
      elif command -v docker >/dev/null 2>&1; then
        CONTAINER_TOOL="docker"
      else
        echo "Error: neither 'podman' nor 'docker' found in PATH." >&2
        exit 1
      fi
    fi

    echo "Building hypershift binary and dev image '${OPERATOR_IMAGE}' in '${HYPERSHIFT_DIR}'..."
    (
      cd "$HYPERSHIFT_DIR"
      make build
      "$CONTAINER_TOOL" build -f ./Dockerfile.dev -t "$OPERATOR_IMAGE" .
      "$CONTAINER_TOOL" save -o "$TARBALL_PATH" "$OPERATOR_IMAGE"
    )
  elif [[ ! -f "$TARBALL_PATH" ]]; then
    echo "Error: --skip-build specified, but tarball not found at '${TARBALL_PATH}'." >&2
    exit 1
  fi

  echo "Loading '${TARBALL_PATH}' into minikube..."
  mk image load "$TARBALL_PATH"

  echo "Restarting deployment/operator in namespace 'hypershift'..."
  mk_kubectl rollout restart deployment/operator -n hypershift
  mk_kubectl rollout status deployment/operator -n hypershift
}

if [[ $# -lt 1 ]]; then
  usage >&2
  exit 1
fi

COMMAND="$1"
shift

case "$COMMAND" in
  setup-ingress)           exec "${SCRIPT_DIR}/setup-ingress-router.sh" "$@" ;;
  create)                  cmd_create "$@" ;;
  add-nodepool|nodepool)   cmd_add_nodepool "$@" ;;
  delete-nodepool)         cmd_delete_nodepool "$@" ;;
  teardown|delete|destroy) cmd_teardown "$@" ;;
  reload-operator)         cmd_reload_operator "$@" ;;
  -h|--help|help)
    case "${1:-}" in
      create)                  usage_create ;;
      add-nodepool|nodepool)   usage_add_nodepool ;;
      delete-nodepool)         usage_delete_nodepool ;;
      teardown|delete|destroy) usage_teardown ;;
      reload-operator)         usage_reload_operator ;;
      "")                      usage ;;
      *)
        echo "Error: unknown command '${1}'" >&2
        usage >&2
        exit 1
        ;;
    esac
    exit 0
    ;;
  *)
    echo "Error: unknown command '${COMMAND}'" >&2
    usage >&2
    exit 1
    ;;
esac
