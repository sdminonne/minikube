#!/usr/bin/env bash
# Sets up MetalLB + OpenShift HAProxy Router + nip.io wildcard DNS inside minikube
# so HyperShift KubeVirt HostedClusters can use --service-publishing-strategy Ingress
# (LoadBalancer for APIServer + OpenShift Routes with TLS passthrough & wildcard DNS),
# matching what HyperShift's KubeVirt e2e suite expects.

set -euo pipefail

NAMESPACE="${NAMESPACE:-openshift-ingress}"
ROUTER_IMAGE="${ROUTER_IMAGE:-quay.io/openshift/origin-haproxy-router:5.0}"
KUBECTL_IMAGE="${KUBECTL_IMAGE:-docker.io/bitnami/kubectl:latest}"
LB_RANGE="${LB_RANGE:-}"
DOMAIN="${DOMAIN:-}"
PROFILE="${MINIKUBE_PROFILE:-}"
DELETE_MODE=false

if [[ -z "${MINIKUBE_BIN:-}" ]]; then
  if [[ -x "./out/minikube" ]]; then
    MINIKUBE_BIN="./out/minikube"
  else
    MINIKUBE_BIN="minikube"
  fi
fi

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Idempotently configures MetalLB and deploys an OpenShift HAProxy Router inside
minikube with nip.io wildcard DNS, enabling --service-publishing-strategy Ingress
for HyperShift KubeVirt HostedClusters and e2e tests.

Options:
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  --lb-range <a-b>       MetalLB IPv4 address pool (default: <minikube-subnet>.200-<subnet>.250)
  --domain <dom>         Wildcard router domain (default: apps.<router-lb-ip>.nip.io)
  --router-image <img>   OpenShift HAProxy router image (default: ${ROUTER_IMAGE})
  --kubectl-image <img>  Sidecar kubectl image for Route host admission (default: ${KUBECTL_IMAGE})
  --namespace <ns>       Router namespace (default: ${NAMESPACE})
  --delete               Remove the router deployment and namespace (leaves metallb enabled)
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --minikube)      MINIKUBE_BIN="$2"; shift 2 ;;
    --profile)       PROFILE="$2"; shift 2 ;;
    --lb-range)      LB_RANGE="$2"; shift 2 ;;
    --domain)        DOMAIN="$2"; shift 2 ;;
    --router-image)  ROUTER_IMAGE="$2"; shift 2 ;;
    --kubectl-image) KUBECTL_IMAGE="$2"; shift 2 ;;
    --namespace)     NAMESPACE="$2"; shift 2 ;;
    --delete)        DELETE_MODE=true; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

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

require_addon() {
  local addon="$1"
  local reason="${2:-}"
  local addons_json
  addons_json="$(mk addons list -o json 2>/dev/null || true)"
  if ! grep -qE "\"${addon}\":\{[^}]*\"Status\":\"enabled\"" <<<"$addons_json"; then
    local profile_flag=""
    if [[ -n "$PROFILE" ]]; then
      profile_flag=" -p ${PROFILE}"
    fi
    echo "Error: required minikube addon '${addon}' is not enabled${reason:+ (${reason})}." >&2
    echo "Enable it with: ${MINIKUBE_BIN}${profile_flag} addons enable ${addon}" >&2
    exit 1
  fi
}

if [[ "$DELETE_MODE" == true ]]; then
  echo "Deleting OpenShift router resources..."
  mk_kubectl delete namespace "$NAMESPACE" --ignore-not-found
  mk_kubectl delete clusterrolebinding openshift-ingress-router --ignore-not-found
  mk_kubectl delete clusterrole openshift-ingress-router --ignore-not-found
  echo "Removed OpenShift router (MetalLB addon left intact)."
  exit 0
fi

require_addon hypershift "provides the routes.route.openshift.io CRD"
if ! mk_kubectl get crd routes.route.openshift.io >/dev/null 2>&1; then
  echo "Error: CRD 'routes.route.openshift.io' not found. Ensure the 'hypershift' addon finished initializing." >&2
  exit 1
fi

MINIKUBE_IP="$(mk ip | tr -d '\r\n')"
if [[ -z "$MINIKUBE_IP" ]]; then
  echo "Error: could not determine minikube IP. Is minikube running?" >&2
  exit 1
fi

if [[ -z "$LB_RANGE" ]]; then
  SUBNET_PREFIX="${MINIKUBE_IP%.*}"
  LB_RANGE="${SUBNET_PREFIX}.200-${SUBNET_PREFIX}.250"
fi

echo "==> 1/4 Enabling and configuring MetalLB (pool: ${LB_RANGE})..."
mk addons enable metallb >/dev/null

mk_kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  namespace: metallb-system
  name: config
data:
  config: |
    address-pools:
    - name: default
      protocol: layer2
      addresses:
      - ${LB_RANGE}
EOF

mk_kubectl rollout status deployment/controller -n metallb-system --timeout=120s
mk_kubectl rollout status daemonset/speaker -n metallb-system --timeout=120s

echo "==> 2/4 Creating '${NAMESPACE}' namespace, RBAC, and LoadBalancer Service..."
mk_kubectl apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${NAMESPACE}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: router
  namespace: ${NAMESPACE}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: openshift-ingress-router
rules:
  - apiGroups: [""]
    resources: ["endpoints", "namespaces", "nodes", "services"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["discovery.k8s.io"]
    resources: ["endpointslices"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["route.openshift.io"]
    resources: ["routes"]
    verbs: ["get", "list", "watch", "patch", "update"]
  - apiGroups: ["route.openshift.io"]
    resources: ["routes/status"]
    verbs: ["get", "update", "patch"]
  - apiGroups: ["route.openshift.io"]
    resources: ["routes/custom-host"]
    verbs: ["create"]
  - apiGroups: ["authentication.k8s.io"]
    resources: ["tokenreviews"]
    verbs: ["create"]
  - apiGroups: ["authorization.k8s.io"]
    resources: ["subjectaccessreviews"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: openshift-ingress-router
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: openshift-ingress-router
subjects:
  - kind: ServiceAccount
    name: router
    namespace: ${NAMESPACE}
---
apiVersion: v1
kind: Service
metadata:
  name: router-default
  namespace: ${NAMESPACE}
  labels:
    ingresscontroller.operator.openshift.io/deployment-ingresscontroller: default
spec:
  type: LoadBalancer
  selector:
    ingresscontroller.operator.openshift.io/deployment-ingresscontroller: default
  ports:
    - name: http
      port: 80
      targetPort: 8080
      protocol: TCP
    - name: https
      port: 443
      targetPort: 8443
      protocol: TCP
EOF

echo "==> 3/4 Waiting for MetalLB to assign External-IP to ${NAMESPACE}/router-default..."
ROUTER_IP=""
for _ in $(seq 1 60); do
  ROUTER_IP="$(mk_kubectl get svc router-default -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  if [[ -n "$ROUTER_IP" ]]; then
    break
  fi
  sleep 2
done

if [[ -z "$ROUTER_IP" ]]; then
  echo "Error: timed out waiting for LoadBalancer IP on ${NAMESPACE}/router-default." >&2
  mk_kubectl describe svc router-default -n "$NAMESPACE" >&2 || true
  exit 1
fi

if [[ -z "$DOMAIN" ]]; then
  DOMAIN="apps.${ROUTER_IP}.nip.io"
fi

echo "==> 4/4 Deploying OpenShift HAProxy Router (IP: ${ROUTER_IP}, domain: ${DOMAIN})..."
mk_kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: router-default
  namespace: ${NAMESPACE}
  labels:
    ingresscontroller.operator.openshift.io/deployment-ingresscontroller: default
spec:
  replicas: 1
  selector:
    matchLabels:
      ingresscontroller.operator.openshift.io/deployment-ingresscontroller: default
  template:
    metadata:
      labels:
        ingresscontroller.operator.openshift.io/deployment-ingresscontroller: default
    spec:
      serviceAccountName: router
      containers:
        - name: router
          image: ${ROUTER_IMAGE}
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
            - name: https
              containerPort: 8443
              protocol: TCP
            - name: stats
              containerPort: 1936
              protocol: TCP
          env:
            - name: ROUTER_SERVICE_NAME
              value: default
            - name: ROUTER_SERVICE_NAMESPACE
              value: ${NAMESPACE}
            - name: ROUTER_CANONICAL_HOSTNAME
              value: router-default.${DOMAIN}
            - name: ROUTER_DOMAIN
              value: ${DOMAIN}
            - name: ROUTER_SUBDOMAIN
              value: '\${name}-\${namespace}.${DOMAIN}'
            - name: ROUTER_ALLOW_WILDCARD_ROUTES
              value: "true"
            - name: ROUTER_DISABLE_NAMESPACE_OWNERSHIP_CHECK
              value: "true"
            - name: ROUTER_SERVICE_HTTP_PORT
              value: "8080"
            - name: ROUTER_SERVICE_HTTPS_PORT
              value: "8443"
            - name: STATS_PORT
              value: "1936"
            - name: ROUTER_METRICS_TYPE
              value: haproxy
          livenessProbe:
            httpGet:
              path: /healthz
              port: 1936
            initialDelaySeconds: 10
            periodSeconds: 10
          readinessProbe:
            httpGet:
              path: /healthz/ready
              port: 1936
            initialDelaySeconds: 5
            periodSeconds: 5
        - name: route-host-admitter
          image: ${KUBECTL_IMAGE}
          imagePullPolicy: IfNotPresent
          command:
            - /bin/sh
            - -c
            - |
              set -u
              DOMAIN="${DOMAIN}"
              while true; do
                kubectl get routes.route.openshift.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.host}{"\n"}{end}' 2>/dev/null | \
                while read -r ns name host; do
                  if [ -n "\$ns" ] && [ -n "\$name" ] && [ -z "\$host" ]; then
                    gen_host="\${name}-\${ns}.\${DOMAIN}"
                    echo "Admitting route \${ns}/\${name} with spec.host=\${gen_host}"
                    kubectl patch route.route.openshift.io "\$name" -n "\$ns" --type=merge -p "{\"spec\":{\"host\":\"\${gen_host}\"}}" >/dev/null 2>&1 || true
                  fi
                done
                sleep 2
              done
EOF

mk_kubectl rollout status deployment/router-default -n "$NAMESPACE" --timeout=180s

cat <<EOF

OpenShift HAProxy Router + MetalLB setup complete!
  MetalLB pool:      ${LB_RANGE}
  Router LB IP:      ${ROUTER_IP}
  Wildcard domain:   *.${DOMAIN}
  Canonical host:    router-default.${DOMAIN}

HyperShift KubeVirt clusters can now use '--service-publishing-strategy Ingress'
(the default in dev-cluster.sh) and '--base-domain ${DOMAIN}' (or empty for
BaseDomainPassthrough, as used by HyperShift's KubeVirt e2e suite).
EOF
