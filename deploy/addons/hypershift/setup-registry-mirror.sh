#!/usr/bin/env bash
# Sets up an in-minikube HTTPS pull-through registry:2 mirror for quay.io
# to speed up repeated HyperShift KubeVirt worker VM provisioning.
#
# See deploy/addons/hypershift/DEV_SPEEDUP.md for details and benchmarks.

set -euo pipefail

NAMESPACE="${NAMESPACE:-registry-mirror}"
NODE_PORT="${NODE_PORT:-30500}"
CACHE_DIR="${CACHE_DIR:-/var/lib/minikube/quay-mirror-cache}"
PULL_SECRET="${PULL_SECRET:-../pull-secret.json}"
CA_OUT="${CA_OUT:-/tmp/quay-mirror-ca.crt}"
ICS_OUT="${ICS_OUT:-/tmp/image-content-sources.yaml}"
REGISTRY_IMAGE="${REGISTRY_IMAGE:-docker.io/library/registry:2}"
PROFILE="${MINIKUBE_PROFILE:-}"
FORCE_CERTS=false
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

Deploys an idempotent HTTPS pull-through quay.io cache (registry:2) inside
minikube and generates the CA bundle and image-content-sources YAML for
'hypershift create cluster kubevirt'.

Options:
  --pull-secret <path>   Path to pull-secret.json with quay.io auth (default: ${PULL_SECRET})
  --minikube <bin>       minikube binary to use (default: ${MINIKUBE_BIN})
  --profile <name>       minikube profile name (optional)
  --namespace <ns>       Kubernetes namespace (default: ${NAMESPACE})
  --node-port <port>     NodePort for the mirror service (default: ${NODE_PORT})
  --cache-dir <path>     hostPath cache directory in minikube (default: ${CACHE_DIR})
  --ca-out <path>        Output path for CA certificate (default: ${CA_OUT})
  --ics-out <path>       Output path for image-content-sources YAML (default: ${ICS_OUT})
  --force-certs          Regenerate CA and server TLS certificate even if IP matches
  --delete               Remove the mirror namespace from minikube (preserves hostPath cache)
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pull-secret) PULL_SECRET="$2"; shift 2 ;;
    --minikube)    MINIKUBE_BIN="$2"; shift 2 ;;
    --profile)     PROFILE="$2"; shift 2 ;;
    --namespace)   NAMESPACE="$2"; shift 2 ;;
    --node-port)   NODE_PORT="$2"; shift 2 ;;
    --cache-dir)   CACHE_DIR="$2"; shift 2 ;;
    --ca-out)      CA_OUT="$2"; shift 2 ;;
    --ics-out)     ICS_OUT="$2"; shift 2 ;;
    --force-certs) FORCE_CERTS=true; shift ;;
    --delete)      DELETE_MODE=true; shift ;;
    -h|--help)     usage; exit 0 ;;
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

if [[ "$DELETE_MODE" == true ]]; then
  echo "Deleting namespace '${NAMESPACE}'..."
  mk_kubectl delete namespace "$NAMESPACE" --ignore-not-found
  echo "Done. Cached blobs in '${CACHE_DIR}' inside minikube were preserved."
  exit 0
fi

for cmd in openssl base64; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: required tool '$cmd' not found in PATH." >&2
    exit 1
  fi
done

if [[ ! -f "$PULL_SECRET" ]]; then
  echo "Error: pull secret not found at '${PULL_SECRET}' (use --pull-secret <path>)." >&2
  exit 1
fi

extract_quay_auth() {
  local auth_b64=""
  if command -v jq >/dev/null 2>&1; then
    auth_b64="$(jq -r '.auths["quay.io"].auth // .auths["https://quay.io"].auth // empty' "$PULL_SECRET")"
  elif command -v python3 >/dev/null 2>&1; then
    auth_b64="$(python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    auths = json.load(f).get("auths", {})
entry = auths.get("quay.io") or auths.get("https://quay.io") or {}
print(entry.get("auth", ""))
' "$PULL_SECRET")"
  else
    echo "Error: either 'jq' or 'python3' is required to parse ${PULL_SECRET}." >&2
    exit 1
  fi

  if [[ -z "$auth_b64" ]]; then
    echo "Error: no 'quay.io' auth entry found in '${PULL_SECRET}'." >&2
    exit 1
  fi

  local decoded
  decoded="$(printf '%s' "$auth_b64" | base64 -d)"
  QUAY_USER="${decoded%%:*}"
  QUAY_PASS="${decoded#*:}"
  if [[ -z "$QUAY_USER" || -z "$QUAY_PASS" || "$decoded" != *:* ]]; then
    echo "Error: failed to decode 'username:password' from quay.io auth in '${PULL_SECRET}'." >&2
    exit 1
  fi
}

echo "Querying minikube IP..."
MINIKUBE_IP="$(mk ip 2>/dev/null || true)"
if [[ -z "$MINIKUBE_IP" ]]; then
  echo "Error: failed to determine minikube IP. Is minikube running?" >&2
  exit 1
fi
echo "Minikube IP: ${MINIKUBE_IP}"

extract_quay_auth

echo "Ensuring namespace '${NAMESPACE}' exists..."
mk_kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | mk_kubectl apply -f -

# Check if existing TLS secret and CA file already match the current minikube IP.
NEED_CERTS=true
if [[ "$FORCE_CERTS" == false && -f "$CA_OUT" ]]; then
  if existing_crt="$(mk_kubectl get secret quay-mirror-tls -n "$NAMESPACE" -o jsonpath='{.data.tls\.crt}' 2>/dev/null)" && [[ -n "$existing_crt" ]]; then
    if printf '%s' "$existing_crt" | base64 -d | openssl x509 -noout -ext subjectAltName 2>/dev/null | grep -q "IP Address:${MINIKUBE_IP}"; then
      echo "Reusing existing CA (${CA_OUT}) and TLS secret matching IP ${MINIKUBE_IP}."
      NEED_CERTS=false
    fi
  fi
fi

RESTART_NEEDED=false
if [[ "$NEED_CERTS" == true ]]; then
  echo "Generating self-signed CA and server certificate for IP ${MINIKUBE_IP}..."
  TMPDIR_CERTS="$(mktemp -d)"
  trap 'rm -rf "$TMPDIR_CERTS"' EXIT

  openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
    -keyout "${TMPDIR_CERTS}/ca.key" \
    -out "${TMPDIR_CERTS}/ca.crt" \
    -subj "/CN=minikube-quay-mirror-ca" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1

  cat > "${TMPDIR_CERTS}/server.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:${MINIKUBE_IP}
EOF

  openssl req -newkey rsa:2048 -nodes \
    -keyout "${TMPDIR_CERTS}/tls.key" \
    -out "${TMPDIR_CERTS}/tls.csr" \
    -subj "/CN=${MINIKUBE_IP}" >/dev/null 2>&1

  openssl x509 -req -sha256 -days 3650 \
    -in "${TMPDIR_CERTS}/tls.csr" \
    -CA "${TMPDIR_CERTS}/ca.crt" \
    -CAkey "${TMPDIR_CERTS}/ca.key" \
    -CAcreateserial \
    -out "${TMPDIR_CERTS}/tls.crt" \
    -extfile "${TMPDIR_CERTS}/server.ext" >/dev/null 2>&1

  mkdir -p "$(dirname "$CA_OUT")"
  cp "${TMPDIR_CERTS}/ca.crt" "$CA_OUT"

  mk_kubectl create secret tls quay-mirror-tls \
    -n "$NAMESPACE" \
    --cert="${TMPDIR_CERTS}/tls.crt" \
    --key="${TMPDIR_CERTS}/tls.key" \
    --dry-run=client -o yaml | mk_kubectl apply -f -

  RESTART_NEEDED=true
fi

echo "Updating upstream quay.io credentials secret 'quay-mirror-auth'..."
mk_kubectl create secret generic quay-mirror-auth \
  -n "$NAMESPACE" \
  --from-literal=username="$QUAY_USER" \
  --from-literal=password="$QUAY_PASS" \
  --dry-run=client -o yaml | mk_kubectl apply -f -

echo "Deploying registry:2 pull-through mirror (NodePort ${NODE_PORT}, hostPath ${CACHE_DIR})..."
cat <<EOF | mk_kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: quay-mirror
  namespace: ${NAMESPACE}
  labels:
    app: quay-mirror
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: quay-mirror
  template:
    metadata:
      labels:
        app: quay-mirror
    spec:
      containers:
        - name: registry
          image: ${REGISTRY_IMAGE}
          imagePullPolicy: IfNotPresent
          ports:
            - name: https
              containerPort: 5000
          env:
            - name: REGISTRY_HTTP_ADDR
              value: "0.0.0.0:5000"
            - name: REGISTRY_HTTP_TLS_CERTIFICATE
              value: "/certs/tls.crt"
            - name: REGISTRY_HTTP_TLS_KEY
              value: "/certs/tls.key"
            - name: REGISTRY_PROXY_REMOTEURL
              value: "https://quay.io"
            - name: REGISTRY_PROXY_USERNAME
              valueFrom:
                secretKeyRef:
                  name: quay-mirror-auth
                  key: username
            - name: REGISTRY_PROXY_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: quay-mirror-auth
                  key: password
          volumeMounts:
            - name: certs
              mountPath: /certs
              readOnly: true
            - name: cache
              mountPath: /var/lib/registry
          readinessProbe:
            httpGet:
              path: /v2/
              port: 5000
              scheme: HTTPS
            initialDelaySeconds: 2
            periodSeconds: 5
          livenessProbe:
            httpGet:
              path: /v2/
              port: 5000
              scheme: HTTPS
            initialDelaySeconds: 5
            periodSeconds: 15
      volumes:
        - name: certs
          secret:
            secretName: quay-mirror-tls
        - name: cache
          hostPath:
            path: ${CACHE_DIR}
            type: DirectoryOrCreate
---
apiVersion: v1
kind: Service
metadata:
  name: quay-mirror
  namespace: ${NAMESPACE}
  labels:
    app: quay-mirror
spec:
  type: NodePort
  selector:
    app: quay-mirror
  ports:
    - name: https
      port: 5000
      targetPort: 5000
      nodePort: ${NODE_PORT}
EOF

if [[ "$RESTART_NEEDED" == true ]]; then
  mk_kubectl rollout restart deployment/quay-mirror -n "$NAMESPACE" >/dev/null
fi

echo "Waiting for quay-mirror deployment to become ready..."
mk_kubectl rollout status deployment/quay-mirror -n "$NAMESPACE" --timeout=180s

echo "Writing image-content-sources YAML to '${ICS_OUT}'..."
mkdir -p "$(dirname "$ICS_OUT")"
cat > "$ICS_OUT" <<EOF
- source: quay.io/openshift-release-dev/ocp-v5.0-art-dev
  mirrors:
    - ${MINIKUBE_IP}:${NODE_PORT}/openshift-release-dev/ocp-v5.0-art-dev
- source: quay.io/openshift-release-dev/ocp-v4.0-art-dev
  mirrors:
    - ${MINIKUBE_IP}:${NODE_PORT}/openshift-release-dev/ocp-v4.0-art-dev
- source: quay.io/openshift-release-dev/ocp-release
  mirrors:
    - ${MINIKUBE_IP}:${NODE_PORT}/openshift-release-dev/ocp-release
EOF

if command -v curl >/dev/null 2>&1; then
  echo "Verifying HTTPS endpoint https://${MINIKUBE_IP}:${NODE_PORT}/v2/ ..."
  if curl --cacert "$CA_OUT" -fsS --max-time 5 "https://${MINIKUBE_IP}:${NODE_PORT}/v2/" >/dev/null; then
    echo "HTTPS health check passed."
  else
    echo "Warning: host curl check failed (this can be normal depending on host firewall/driver; guest VMs reach NodePort directly)." >&2
  fi
fi

cat <<EOF

Registry mirror is ready!
  Endpoint:              https://${MINIKUBE_IP}:${NODE_PORT}
  CA bundle:             ${CA_OUT}
  Image content sources: ${ICS_OUT}
  Cache path (minikube): ${CACHE_DIR}

Pass these flags to 'hypershift create cluster kubevirt':
  --image-content-sources ${ICS_OUT} \\
  --additional-trust-bundle ${CA_OUT}
EOF
