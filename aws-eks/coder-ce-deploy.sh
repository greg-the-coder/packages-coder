#!/bin/bash
# ---------------------------------------------------------------------------
# Deploy or tear down Coder Community Edition on Amazon EKS.
#
# Run by the CodeBuild project in coder-ce-cloudformation.yaml, which
# downloads this script from the assets bucket and supplies the environment
# below. Both actions are idempotent and safe to re-run.
#
#   coder-ce-deploy.sh deploy     Create the EKS Auto Mode cluster, its Coder
#                                 node pools and workspace admission
#                                 policies, install
#                                 Coder, create the first admin, configure
#                                 the Coder Agents Bedrock providers, point
#                                 CloudFront at the internal NLB through a
#                                 CloudFront VPC origin, and signal the
#                                 stack's wait condition.
#   coder-ce-deploy.sh teardown   Remove everything created outside
#                                 CloudFormation (load balancer, volumes,
#                                 EKS cluster, CloudFront VPC origin,
#                                 leftover security groups) and
#                                 answer the stack's Delete request.
#
# Environment (set by the CodeBuild project):
#   EKS_CLUSTER_NAME, KUBERNETES_VERSION, CODER_VERSION, STACK_NAME,
#   AWS_PARTITION, VPC_ID, VPC_CIDR, PRIVATE_SUBNET_{1,2}[_AZ], KMS_KEY_ARN,
#   CODER_SERVER_ROLE_ARN, CODER_WORKSPACE_ROLE_ARN, CLUSTER_ADMIN_PRINCIPAL_ARN,
#   EKS_CLUSTER_ROLE_ARN, EKS_NODE_ROLE_ARN, LOG_RETENTION_DAYS,
#   DB_HOST, DB_PORT, DB_NAME, DB_MASTER_USERNAME*, DB_MASTER_PASSWORD*,
#   CODER_ADMIN_EMAIL, CODER_ADMIN_USERNAME, CODER_ADMIN_PASSWORD*,
#   CLOUDFRONT_DISTRIBUTION_ID, CLOUDFRONT_DOMAIN, ASSETS_VERSION,
#   PRESERVED_SECURITY_GROUP_IDS, ENABLE_BEDROCK_ANTHROPIC, ENABLE_BEDROCK_OPENAI
#   (* injected from Secrets Manager)
# Set by the buildspec, after it checked every asset's SHA-256:
#   CODER_CE_ASSETS_DIR  directory holding this script and the other assets
# Set by the trigger function per request:
#   deploy:   WAIT_HANDLE_URL (stack create), or the teardown variables below
#             (stack update)
#   teardown: CFN_RESPONSE_URL, CFN_STACK_ID, CFN_REQUEST_ID,
#             CFN_LOGICAL_RESOURCE_ID, CFN_PHYSICAL_RESOURCE_ID
# ---------------------------------------------------------------------------
set -euo pipefail

ACTION="${1:-${CODER_CE_ACTION:-}}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
CLUSTER="${EKS_CLUSTER_NAME:-}"
PARTITION="${AWS_PARTITION:-aws}"
# The Coder control plane (coderd, service account "coder") runs in
# NAMESPACE. Workspaces run in WORKSPACE_NAMESPACE as WORKSPACE_SERVICE_ACCOUNT;
# the Helm chart grants coderd permission to manage them there only.
NAMESPACE="coder"
WORKSPACE_NAMESPACE="coder-ws"
WORKSPACE_SERVICE_ACCOUNT="coder-ws"
# EKS Auto Mode node pools (see apply_node_pools). Each is tainted
# NODE_POOL_TAINT_KEY=<pool name>:NoSchedule.
CONTROL_PLANE_NODE_POOL="coder-control-plane"
WORKSPACE_NODE_POOL="coder-workspaces"
NODE_POOL_TAINT_KEY="coder.com/node-pool"
RELEASE="coder"
DB_IAM_USER="coder_iam"
SSM_PREFIX="/coder-ce/${CLUSTER}"
EKS_LOG_GROUP="/aws/eks/${CLUSTER}/cluster"
CLOUDFRONT_PREFIX_LIST_NAME="com.amazonaws.global.cloudfront.origin-facing"
# CloudFront reaches the internal NLB through this VPC origin. The
# distribution's origin starts out as PLACEHOLDER_ORIGIN (see the template)
# and goes back to it on teardown, so the VPC origin can be deleted.
VPC_ORIGIN_NAME="${CLUSTER}-${REGION}"
VPC_ORIGIN_ID=""
PLACEHOLDER_ORIGIN="placeholder.example.com"
ORIGIN_READ_TIMEOUT=120
ORIGIN_KEEPALIVE_TIMEOUT=30
BOOTSTRAP_IMAGE="public.ecr.aws/docker/library/postgres:17-alpine@sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67"
# https://docs.aws.amazon.com/eks/latest/userguide/pod-id-how-it-works.html
POD_IDENTITY_IP="169.254.170.23"
EGRESS_CHECK_POD="coder-ws-egress-check"
# Coder Agents models run in Amazon Bedrock in us-east-1: Claude through the
# bedrock-runtime US cross-Region inference profiles, and the OpenAI GPT
# models through bedrock-mantle, which serves them only in us-east-1. The
# model IDs must match CoderServerRole's Bedrock policies.
BEDROCK_REGION="us-east-1"
ANTHROPIC_PROVIDER="aws-bedrock-anthropic"
OPENAI_PROVIDER="aws-bedrock-openai"
CODER_API="http://127.0.0.1:18080"
CODER_SESSION_TOKEN=""
WORKDIR="$(mktemp -d)"
PORT_FORWARD_PID=""

log() { printf '>>> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

require_env() {
  local name
  for name in "$@"; do
    if [ -z "${!name:-}" ]; then
      echo "ERROR: ${name} is not set." >&2
      exit 1
    fi
  done
}

# Retry "$@" up to $1 times, $2 seconds apart.
retry() {
  local attempts="$1" delay="$2" i
  shift 2
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    fi
    [ "$i" -lt "$attempts" ] && sleep "$delay"
  done
  return 1
}

build_log_hint() {
  echo "See CodeBuild build ${CODEBUILD_BUILD_ID:-<unknown>} logs for details."
}

# --- CloudFormation signalling ---------------------------------------------

signal_wait_condition() {
  local status="$1" reason="$2" body
  [ -n "${WAIT_HANDLE_URL:-}" ] || return 0
  body="$(jq -cn --arg s "$status" --arg r "$reason" \
    '{Status: $s, Reason: $r, UniqueId: "coder-ce-deploy", Data: $r}')"
  curl -sS -f -X PUT -H 'Content-Type:' --data-binary "$body" "$WAIT_HANDLE_URL" > /dev/null ||
    warn "could not signal the CloudFormation wait condition"
}

send_cfn_response() {
  local status="$1" reason="$2" body
  [ -n "${CFN_RESPONSE_URL:-}" ] || return 0
  body="$(jq -cn --arg s "$status" --arg r "$reason" \
    --arg stack "${CFN_STACK_ID:-}" --arg req "${CFN_REQUEST_ID:-}" \
    --arg lid "${CFN_LOGICAL_RESOURCE_ID:-}" --arg pid "${CFN_PHYSICAL_RESOURCE_ID:-}" \
    '{Status: $s, Reason: $r, StackId: $stack, RequestId: $req,
      LogicalResourceId: $lid, PhysicalResourceId: $pid}')"
  curl -sS -f -X PUT -H 'Content-Type:' --data-binary "$body" "$CFN_RESPONSE_URL" > /dev/null ||
    warn "could not send the CloudFormation custom resource response"
}

on_exit() {
  local rc=$?
  set +e
  stop_port_forward
  case "$ACTION" in
    deploy)
      # A stack create waits on the wait condition; a stack update waits on
      # the trigger's custom resource response (CFN_RESPONSE_URL).
      if [ "$rc" -eq 0 ]; then
        signal_wait_condition SUCCESS "Coder is available at https://${CLOUDFRONT_DOMAIN}"
        send_cfn_response SUCCESS "Coder is available at https://${CLOUDFRONT_DOMAIN}"
      else
        signal_wait_condition FAILURE "Coder deployment failed. $(build_log_hint)"
        send_cfn_response FAILED "Coder deployment failed. $(build_log_hint)"
      fi
      ;;
    teardown)
      if [ "$rc" -eq 0 ]; then
        send_cfn_response SUCCESS "Coder teardown complete"
      else
        send_cfn_response FAILED "Coder teardown failed. $(build_log_hint)"
      fi
      ;;
  esac
  rm -rf "$WORKDIR"
  exit "$rc"
}

# --- Helpers ----------------------------------------------------------------

cluster_exists() {
  aws eks describe-cluster --name "$CLUSTER" --region "$REGION" > /dev/null 2>&1
}

# The cluster's IPv4 Service CIDR, which EKS chooses at creation
# (10.100.0.0/16 or 172.20.0.0/16) unless it was set explicitly.
cluster_service_cidr() {
  local cidr
  cidr="$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
    --query 'cluster.kubernetesNetworkConfig.serviceIpv4Cidr' --output text)"
  if ! [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
    echo "ERROR: could not read the Service CIDR of ${CLUSTER} (got '${cidr}')." >&2
    return 1
  fi
  echo "$cidr"
}

# cidr_host <IPv4 CIDR> <n>: the nth address of the CIDR's network.
cidr_host() {
  local addr="${1%/*}" bits="${1#*/}" a b c d ip
  IFS=. read -r a b c d <<< "$addr"
  ip=$(( ((a << 24) | (b << 16) | (c << 8) | d) & (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
  ip=$(( ip + $2 ))
  echo "$(( (ip >> 24) & 255 )).$(( (ip >> 16) & 255 )).$(( (ip >> 8) & 255 )).$(( ip & 255 ))"
}

update_kubeconfig() {
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" > /dev/null
}

# Copy an asset from the directory the buildspec verified against the
# template's SHA-256 hashes. Assets are never downloaded here.
download_asset() {
  if [ ! -f "${CODER_CE_ASSETS_DIR:-}/$1" ]; then
    echo "ERROR: $1 is not in CODER_CE_ASSETS_DIR (${CODER_CE_ASSETS_DIR:-unset})." >&2
    return 1
  fi
  cp "${CODER_CE_ASSETS_DIR}/$1" "${WORKDIR}/$1"
}

# Starts a port-forward to Coder and waits until Coder answers on it. A node
# that EKS Auto Mode has just launched (the rollout of a new coderd pod often
# needs one) refuses kubelet connections with "tls: internal error" until its
# kubelet serving certificate is issued, so kubectl port-forward exits at
# once. It is restarted until Coder answers, for up to 5 minutes.
start_port_forward() {
  local i
  for ((i = 1; i <= 30; i++)); do
    if [ -z "$PORT_FORWARD_PID" ] || ! kill -0 "$PORT_FORWARD_PID" 2> /dev/null; then
      if [ -n "$PORT_FORWARD_PID" ]; then
        wait "$PORT_FORWARD_PID" 2> /dev/null || true
        log "kubectl port-forward exited ($(tail -n 1 "${WORKDIR}/port-forward.log")); retrying"
      fi
      kubectl -n "$NAMESPACE" port-forward "svc/${RELEASE}" 18080:80 > "${WORKDIR}/port-forward.log" 2>&1 &
      PORT_FORWARD_PID=$!
      sleep 2
    fi
    curl -fs -o /dev/null http://127.0.0.1:18080/healthz && return 0
    sleep 8
  done
  cat "${WORKDIR}/port-forward.log" >&2
  echo "ERROR: Coder did not answer on the port-forward." >&2
  return 1
}

stop_port_forward() {
  if [ -n "$PORT_FORWARD_PID" ]; then
    kill "$PORT_FORWARD_PID" 2> /dev/null || true
    wait "$PORT_FORWARD_PID" 2> /dev/null || true
    PORT_FORWARD_PID=""
  fi
}

# --- Deploy -----------------------------------------------------------------

# A new major asset release can't update a stack created by an older one (see
# Versioning in RELEASING.md). Failing here rolls the stack update back.
check_assets_major_version() {
  local created
  created="$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
    --query 'cluster.tags."coder:assets-version"' --output text)"
  case "$created" in
    [0-9]*.*) ;;
    *) return 0 ;;
  esac
  if [ "${created%%.*}" != "${ASSETS_VERSION%%.*}" ]; then
    echo "ERROR: this stack was created with asset release ${created}, which asset release ${ASSETS_VERSION} can't update. Delete the stack and create a new one." >&2
    return 1
  fi
}

# EKS Auto Mode's built-in "default" NodeClass, which the built-in system and
# general-purpose pools and both Coder pools use, launches nodes in the
# cluster's subnets. The cluster therefore gets only the private subnets:
# nodes have no public IPs and reach the internet through the regional NAT
# gateway. A cluster with any other subnets is moved to these two. The
# security groups are passed unchanged.
use_private_subnets_only() {
  local current want config update_id status i
  want="$(printf '%s\n' "$PRIVATE_SUBNET_1" "$PRIVATE_SUBNET_2" | sort | paste -sd, -)"
  current="$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
    --query 'cluster.resourcesVpcConfig.subnetIds' --output json | jq -r 'sort | join(",")')"
  [ "$current" = "$want" ] && return 0

  log "Moving EKS cluster ${CLUSTER} to the private subnets ${want} (was ${current})"
  config="$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
    --query 'cluster.resourcesVpcConfig.securityGroupIds' --output json |
    jq -c --arg s1 "$PRIVATE_SUBNET_1" --arg s2 "$PRIVATE_SUBNET_2" \
      '{subnetIds: [$s1, $s2], securityGroupIds: .}')"
  update_id="$(aws eks update-cluster-config --name "$CLUSTER" --region "$REGION" \
    --resources-vpc-config "$config" --query 'update.id' --output text)"
  for ((i = 1; i <= 90; i++)); do
    status="$(aws eks describe-update --name "$CLUSTER" --region "$REGION" \
      --update-id "$update_id" --query 'update.status' --output text)"
    case "$status" in
      Successful) return 0 ;;
      Failed | Cancelled)
        echo "ERROR: EKS cluster update ${update_id} (private subnets only) ended ${status}." >&2
        return 1
        ;;
    esac
    sleep 20
  done
  echo "ERROR: EKS cluster update ${update_id} (private subnets only) did not finish in 30 minutes." >&2
  return 1
}

# Logs a warning if the default NodeClass selects a subnet other than the
# stack's private subnets or a node has a public IP, for example a node
# launched before use_private_subnets_only moved the cluster. Auto Mode
# replaces those nodes when they expire (see apply_node_pools).
check_node_subnets() {
  local subnets subnet public_nodes
  subnets="$(kubectl get nodeclasses.eks.amazonaws.com default -o json 2> /dev/null |
    jq -r '[.spec.subnetSelectorTerms[]?.id, .status.subnets[]?.id] | map(select(. != null)) | unique | join(" ")')" || true
  for subnet in $subnets; do
    case "$subnet" in
      "$PRIVATE_SUBNET_1" | "$PRIVATE_SUBNET_2") ;;
      *) warn "the default NodeClass still selects subnet ${subnet}, which isn't one of the stack's private subnets." ;;
    esac
  done
  public_nodes="$(kubectl get nodes -o json |
    jq -r '[.items[] | select(any(.status.addresses[]?; .type == "ExternalIP")) | .metadata.name] | join(" ")')" || true
  [ -z "$public_nodes" ] ||
    warn "these nodes have public IP addresses: ${public_nodes}. Delete them (kubectl delete node) to have Auto Mode replace them in the private subnets."
}

create_cluster() {
  if cluster_exists; then
    check_assets_major_version
    log "EKS cluster ${CLUSTER} already exists; skipping creation."
    use_private_subnets_only
    return 0
  fi

  log "Creating EKS Auto Mode cluster ${CLUSTER} (Kubernetes ${KUBERNETES_VERSION}) in ${REGION}"
  cat > "${WORKDIR}/cluster-config.yaml" << EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: ${CLUSTER}
  region: ${REGION}
  version: "${KUBERNETES_VERSION}"
  tags:
    coder:edition: community
    coder:stack: ${STACK_NAME}
    coder:assets-version: "${ASSETS_VERSION:-unknown}"
iam:
  serviceRoleARN: ${EKS_CLUSTER_ROLE_ARN}
autoModeConfig:
  enabled: true
  nodeRoleARN: ${EKS_NODE_ROLE_ARN}
vpc:
  id: ${VPC_ID}
  subnets:
    private:
      ${PRIVATE_SUBNET_1_AZ}:
        id: ${PRIVATE_SUBNET_1}
      ${PRIVATE_SUBNET_2_AZ}:
        id: ${PRIVATE_SUBNET_2}
cloudWatch:
  clusterLogging:
    enableTypes: ["*"]
    logRetentionInDays: ${LOG_RETENTION_DAYS}
secretsEncryption:
  keyARN: ${KMS_KEY_ARN}
EOF
  cat "${WORKDIR}/cluster-config.yaml"
  eksctl create cluster -f "${WORKDIR}/cluster-config.yaml"
}

# Applied on every run, so a stack update that changes LogRetentionInDays
# also reaches the control plane log group eksctl created.
set_log_retention() {
  log "Setting ${LOG_RETENTION_DAYS}-day retention on ${EKS_LOG_GROUP}"
  aws logs put-retention-policy --region "$REGION" --log-group-name "$EKS_LOG_GROUP" \
    --retention-in-days "$LOG_RETENTION_DAYS" ||
    warn "Could not set the retention of ${EKS_LOG_GROUP}."
}

grant_cluster_admin() {
  local principal="${CLUSTER_ADMIN_PRINCIPAL_ARN:-}"
  [ -n "$principal" ] || return 0

  log "Granting EKS cluster admin access to ${principal}"
  if ! aws eks describe-access-entry --cluster-name "$CLUSTER" --region "$REGION" \
    --principal-arn "$principal" > /dev/null 2>&1; then
    aws eks create-access-entry --cluster-name "$CLUSTER" --region "$REGION" \
      --principal-arn "$principal" > /dev/null
  fi
  aws eks associate-access-policy --cluster-name "$CLUSTER" --region "$REGION" \
    --principal-arn "$principal" \
    --policy-arn "arn:${PARTITION}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy" \
    --access-scope type=cluster > /dev/null
}

prepare_namespaces() {
  local ns
  download_asset coder-ce-storageclass.yaml
  kubectl apply -f "${WORKDIR}/coder-ce-storageclass.yaml"
  for ns in "$NAMESPACE" "$WORKSPACE_NAMESPACE"; do
    kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
  done

  # Workspace pods don't talk to the Kubernetes API, so they get no token.
  # EKS Pod Identity credentials are injected separately. The namespace's
  # default service account gets no token either, in case the admission
  # policies below are removed.
  kubectl apply -f - << EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${WORKSPACE_SERVICE_ACCOUNT}
  namespace: ${WORKSPACE_NAMESPACE}
  labels:
    app.kubernetes.io/part-of: coder
    app.kubernetes.io/component: workspace
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: default
  namespace: ${WORKSPACE_NAMESPACE}
automountServiceAccountToken: false
EOF
}

# Mutating admission policies for pods created in WORKSPACE_NAMESPACE, so
# every template's workspaces get the same identity and nodes:
#   coder-ws-service-account  Pods that ask for the "default" service account
#                             (or leave it blank) run as
#                             WORKSPACE_SERVICE_ACCOUNT, with no API token.
#   coder-ws-node-pool        Pods that don't select a node pool themselves
#                             (karpenter.sh/nodepool) run on WORKSPACE_NODE_POOL.
# The built-in ServiceAccount admission plugin runs before admission
# policies: by the time these run, a blank service account reads "default"
# and its token may be mounted as a kube-api-access-* volume, which the first
# policy removes. EKS Pod Identity's webhook runs after them, so it sees the
# final service account. Needs Kubernetes 1.36 or later.
apply_workspace_policies() {
  log "Applying the ${WORKSPACE_NAMESPACE} admission policies"
  kubectl apply -f - << EOF
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata:
  name: coder-ws-service-account
  labels:
    app.kubernetes.io/part-of: coder
spec:
  failurePolicy: Fail
  reinvocationPolicy: Never
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
  matchConditions:
    - name: default-service-account
      expression: >-
        !has(object.spec.serviceAccountName) ||
        object.spec.serviceAccountName in ["", "default"]
  variables:
    # JSON Pointer paths of the token volume and its mounts, highest index
    # first so they can be removed in order.
    - name: removeVolumes
      expression: >-
        !has(object.spec.volumes) ? [] :
        lists.range(size(object.spec.volumes))
          .map(k, size(object.spec.volumes) - 1 - k)
          .filter(i, object.spec.volumes[i].name.startsWith("kube-api-access-"))
          .map(i, "/spec/volumes/" + string(i))
    - name: removeMounts
      expression: >-
        object.spec.containers.transformList(c, container, has(container.volumeMounts),
          lists.range(size(container.volumeMounts))
            .map(k, size(container.volumeMounts) - 1 - k)
            .filter(m, container.volumeMounts[m].name.startsWith("kube-api-access-"))
            .map(m, "/spec/containers/" + string(c) + "/volumeMounts/" + string(m))
        ).flatten()
    - name: removeInitMounts
      expression: >-
        !has(object.spec.initContainers) ? [] :
        object.spec.initContainers.transformList(c, container, has(container.volumeMounts),
          lists.range(size(container.volumeMounts))
            .map(k, size(container.volumeMounts) - 1 - k)
            .filter(m, container.volumeMounts[m].name.startsWith("kube-api-access-"))
            .map(m, "/spec/initContainers/" + string(c) + "/volumeMounts/" + string(m))
        ).flatten()
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        expression: >-
          [
            JSONPatch{op: "add", path: "/spec/serviceAccountName", value: "${WORKSPACE_SERVICE_ACCOUNT}"},
            JSONPatch{op: "add", path: "/spec/serviceAccount", value: "${WORKSPACE_SERVICE_ACCOUNT}"},
            JSONPatch{op: "add", path: "/spec/automountServiceAccountToken", value: false}
          ] +
          (variables.removeVolumes + variables.removeMounts + variables.removeInitMounts)
            .map(path, JSONPatch{op: "remove", path: path})
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata:
  name: coder-ws-service-account
  labels:
    app.kubernetes.io/part-of: coder
spec:
  policyName: coder-ws-service-account
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: ${WORKSPACE_NAMESPACE}
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata:
  name: coder-ws-node-pool
  labels:
    app.kubernetes.io/part-of: coder
spec:
  failurePolicy: Fail
  reinvocationPolicy: Never
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
  matchConditions:
    - name: no-node-pool-selected
      expression: >-
        !has(object.spec.nodeSelector) ||
        !("karpenter.sh/nodepool" in object.spec.nodeSelector)
  variables:
    - name: toleration
      expression: >-
        {"key": "${NODE_POOL_TAINT_KEY}", "operator": "Equal",
         "value": "${WORKSPACE_NODE_POOL}", "effect": "NoSchedule"}
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        # nodeSelector and tolerations are atomic, so they are patched with
        # JSON Patch rather than an apply configuration.
        expression: >-
          (!has(object.spec.nodeSelector)
            ? [JSONPatch{op: "add", path: "/spec/nodeSelector",
                value: {"karpenter.sh/nodepool": "${WORKSPACE_NODE_POOL}"}}]
            : [JSONPatch{op: "add",
                path: "/spec/nodeSelector/" + jsonpatch.escapeKey("karpenter.sh/nodepool"),
                value: "${WORKSPACE_NODE_POOL}"}]) +
          (!has(object.spec.tolerations)
            ? [JSONPatch{op: "add", path: "/spec/tolerations", value: [variables.toleration]}]
            : object.spec.tolerations.exists(t, has(t.key) && t.key == "${NODE_POOL_TAINT_KEY}")
              ? []
              : [JSONPatch{op: "add", path: "/spec/tolerations/-", value: variables.toleration}])
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata:
  name: coder-ws-node-pool
  labels:
    app.kubernetes.io/part-of: coder
spec:
  policyName: coder-ws-node-pool
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: ${WORKSPACE_NAMESPACE}
EOF
}

# Base egress policy for workspaces: pods in WORKSPACE_NAMESPACE can reach
# the internet (the CloudFront access URL, AWS APIs and everything else
# through the NAT gateways), DNS and EKS Pod Identity, and nothing else: not
# the VPC (coderd's pod, the internal NLB, Aurora, nodes, other workspaces),
# not the Service range (Service ClusterIPs such as coder.coder.svc, which
# excluding the VPC alone doesn't block) and no other link-local address
# (instance metadata). Auto Mode runs CoreDNS on each node at the Service
# CIDR's .10 address. Adopters can add NetworkPolicies of their own:
# Kubernetes allows the union of all policies that select a pod, so an extra
# policy can open a destination, and editing this one can narrow the
# internet rule. NetworkPolicies don't apply to host-network pods, so a
# validating policy rejects those in WORKSPACE_NAMESPACE.
apply_workspace_network_policy() {
  local service_cidr dns_ip
  service_cidr="$(cluster_service_cidr)" || return 1
  dns_ip="$(cidr_host "$service_cidr" 10)"
  log "Applying the ${WORKSPACE_NAMESPACE} network policy (Service CIDR ${service_cidr}, DNS ${dns_ip})"
  # EKS Auto Mode enforces NetworkPolicies only once this is set. The
  # built-in NodeClass's networkPolicy default stays DefaultAllow, so only
  # pods selected by a policy are restricted.
  kubectl apply -f - << EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: amazon-vpc-cni
  namespace: kube-system
data:
  enable-network-policy-controller: "true"
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: coder-ws-egress
  namespace: ${WORKSPACE_NAMESPACE}
  labels:
    app.kubernetes.io/part-of: coder
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except:
              - ${VPC_CIDR}
              - ${service_cidr}
              - 169.254.0.0/16
    - to:
        - ipBlock:
            cidr: ${dns_ip}/32
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
    # EKS Pod Identity's credential endpoint, a fixed address on every node
    # and inside Nitro Sandboxes.
    - to:
        - ipBlock:
            cidr: ${POD_IDENTITY_IP}/32
      ports:
        - { protocol: TCP, port: 80 }
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: coder-ws-no-host-network
  labels:
    app.kubernetes.io/part-of: coder
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  validations:
    - expression: "!has(object.spec.hostNetwork) || !object.spec.hostNetwork"
      message: >-
        Pods in ${WORKSPACE_NAMESPACE} can't use hostNetwork: it bypasses the
        coder-ws-egress network policy.
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: coder-ws-no-host-network
  labels:
    app.kubernetes.io/part-of: coder
spec:
  policyName: coder-ws-no-host-network
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: ${WORKSPACE_NAMESPACE}
EOF
}

# EKS Auto Mode node pools on the built-in "default" NodeClass: one for the
# Coder control plane and one for workspaces. Both are tainted, so only
# coderd (Helm values) and workspace pods (coder-ws-node-pool policy) run on
# them; everything else stays on Auto Mode's general-purpose pool. Instance
# types are AMD-based, non-burstable M-family instances: coderd is fixed at 1
# vCPU and 2 GiB, which fits on a large. Workspace nodes start at xlarge,
# because EC2 Nitro Sandboxes (runtimeClassName: isolated-sandbox) don't
# support m7a.large or m6a.large; every listed workspace type supports them.
apply_node_pools() {
  log "Applying the ${CONTROL_PLANE_NODE_POOL} and ${WORKSPACE_NODE_POOL} node pools"
  kubectl apply -f - << EOF
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: ${CONTROL_PLANE_NODE_POOL}
  labels:
    app.kubernetes.io/part-of: coder
spec:
  template:
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: default
      taints:
        - key: ${NODE_POOL_TAINT_KEY}
          value: ${CONTROL_PLANE_NODE_POOL}
          effect: NoSchedule
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
        - key: node.kubernetes.io/instance-type
          operator: In
          values: ["m7a.large", "m6a.large"]
      expireAfter: 336h
  limits:
    cpu: "16"
    memory: 64Gi
  disruption:
    consolidationPolicy: WhenEmpty
    consolidateAfter: 5m
---
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: ${WORKSPACE_NODE_POOL}
  labels:
    app.kubernetes.io/part-of: coder
spec:
  template:
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: default
      taints:
        - key: ${NODE_POOL_TAINT_KEY}
          value: ${WORKSPACE_NODE_POOL}
          effect: NoSchedule
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
        - key: node.kubernetes.io/instance-type
          operator: In
          values:
            - m7a.xlarge
            - m7a.2xlarge
            - m7a.4xlarge
            - m6a.xlarge
            - m6a.2xlarge
            - m6a.4xlarge
      expireAfter: 336h
      terminationGracePeriod: 24h
  limits:
    cpu: "256"
    memory: 1024Gi
  # Only empty nodes are consolidated, so running workspaces aren't moved.
  disruption:
    consolidationPolicy: WhenEmpty
    consolidateAfter: 5m
EOF
}

# associate_pod_identity <namespace> <service account> <role ARN>
associate_pod_identity() {
  local namespace="$1" service_account="$2" role_arn="$3" association_id
  association_id="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --region "$REGION" \
    --namespace "$namespace" --service-account "$service_account" \
    --query 'associations[0].associationId' --output text)"
  if [ -z "$association_id" ] || [ "$association_id" = "None" ]; then
    log "Associating ${role_arn} with ${namespace}/${service_account} (EKS Pod Identity)"
    aws eks create-pod-identity-association --cluster-name "$CLUSTER" --region "$REGION" \
      --namespace "$namespace" --service-account "$service_account" \
      --role-arn "$role_arn" > /dev/null
  else
    aws eks update-pod-identity-association --cluster-name "$CLUSTER" --region "$REGION" \
      --association-id "$association_id" --role-arn "$role_arn" > /dev/null
  fi
}

associate_pod_roles() {
  associate_pod_identity "$NAMESPACE" "$RELEASE" "$CODER_SERVER_ROLE_ARN"
  associate_pod_identity "$WORKSPACE_NAMESPACE" "$WORKSPACE_SERVICE_ACCOUNT" "$CODER_WORKSPACE_ROLE_ARN"
}

# Create the passwordless coder_iam database role for coderd and make it the
# owner of the Coder database, so coderd never holds the master's privileges.
# PostgreSQL 16 only lets the master hand the database over to a role it can
# SET ROLE to, so the master is a member of coder_iam for that one
# transaction, and never inherits from it. That matters because coder_iam
# holds rds_iam: a master that inherited rds_iam would have to use IAM
# authentication, and its password, which this Job uses, would stop working.
# CONNECT on the postgres and template1 databases is revoked from PUBLIC, so
# coder_iam can only reach its own database; on Aurora template1 may belong
# to rdsadmin, so that step only warns. CodeBuild runs outside the VPC and
# cannot reach Aurora, so an in-cluster Job runs psql with the RDS-managed
# master credential, which is removed again afterwards.
#
# If the Job fails but the database was bootstrapped before (the
# coder-db-url secret exists), that failure only warns, so an update isn't
# blocked by a master password that no longer works.
bootstrap_database() {
  local job="coder-db-bootstrap" i succeeded failed

  log "Bootstrapping RDS IAM authentication for ${DB_IAM_USER}"
  kubectl -n "$NAMESPACE" create secret generic "$job" \
    --from-literal=PGHOST="$DB_HOST" \
    --from-literal=PGPORT="$DB_PORT" \
    --from-literal=PGDATABASE="$DB_NAME" \
    --from-literal=PGUSER="$DB_MASTER_USERNAME" \
    --from-literal=PGPASSWORD="$DB_MASTER_PASSWORD" \
    --from-literal=PGSSLMODE=require \
    --from-literal=IAM_USER="$DB_IAM_USER" \
    --dry-run=client -o yaml | kubectl apply -f - > /dev/null

  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found --wait=true > /dev/null
  kubectl apply -f - << EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${job}
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 3
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: psql
          image: ${BOOTSTRAP_IMAGE}
          envFrom:
            - secretRef:
                name: ${job}
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          command:
            - /bin/sh
            - -c
            - |
              set -eu
              if [ "\$(psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '\${IAM_USER}'")" != "1" ]; then
                psql -v ON_ERROR_STOP=1 -c "CREATE ROLE \"\${IAM_USER}\" WITH LOGIN;"
              fi
              psql -v ON_ERROR_STOP=1 --single-transaction \\
                -c "GRANT \"\${IAM_USER}\" TO \"\${PGUSER}\" WITH INHERIT FALSE, SET TRUE;" \\
                -c "ALTER DATABASE \"\${PGDATABASE}\" OWNER TO \"\${IAM_USER}\";" \\
                -c "REVOKE \"\${IAM_USER}\" FROM \"\${PGUSER}\";" \\
                -c "GRANT rds_iam TO \"\${IAM_USER}\";"
              for db in postgres template1; do
                if [ "\$db" = "\$PGDATABASE" ]; then continue; fi
                psql -v ON_ERROR_STOP=1 \\
                  -c "GRANT CONNECT ON DATABASE \"\$db\" TO \"\${PGUSER}\";" \\
                  -c "REVOKE CONNECT ON DATABASE \"\$db\" FROM PUBLIC;" \\
                  || echo "WARNING: could not revoke CONNECT on database \$db from PUBLIC."
              done
              echo "RDS IAM bootstrap complete for \${IAM_USER}."
EOF

  succeeded=""
  for ((i = 1; i <= 60; i++)); do
    succeeded="$(kubectl -n "$NAMESPACE" get job "$job" -o jsonpath='{.status.succeeded}')"
    failed="$(kubectl -n "$NAMESPACE" get job "$job" -o jsonpath='{.status.failed}')"
    [ "${succeeded:-0}" -ge 1 ] && break
    [ "${failed:-0}" -gt 3 ] && break
    sleep 10
  done
  # Retried for the same new-node kubelet certificate delay as port-forward.
  for ((i = 1; i <= 6; i++)); do
    kubectl -n "$NAMESPACE" logs "job/${job}" && break
    sleep 10
  done
  kubectl -n "$NAMESPACE" delete secret "$job" --ignore-not-found > /dev/null
  if [ "${succeeded:-0}" -lt 1 ]; then
    if kubectl -n "$NAMESPACE" get secret coder-db-url > /dev/null 2>&1; then
      warn "the database bootstrap Job did not succeed. The database was bootstrapped before, so the deployment continues with that setup."
      kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found > /dev/null
      return 0
    fi
    echo "ERROR: the database bootstrap Job did not succeed." >&2
    return 1
  fi
  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found > /dev/null

  kubectl -n "$NAMESPACE" create secret generic coder-db-url \
    --from-literal=url="postgresql://${DB_IAM_USER}@${DB_HOST}:${DB_PORT}/${DB_NAME}?sslmode=require" \
    --dry-run=client -o yaml | kubectl apply -f - > /dev/null
}

# Coder doesn't support downgrades: its database may already have the newer
# version's migrations. A stack update that failed after Helm upgraded Coder
# rolls CoderVersion back while the newer Coder keeps running, so the next
# update must not install the older version.
check_no_downgrade() {
  local installed
  installed="$(helm list --namespace "$NAMESPACE" --filter "^${RELEASE}\$" --output json |
    jq -r '.[0].chart // empty')"
  installed="${installed#coder-}"
  if [ -z "$installed" ] || [ "$installed" = "$CODER_VERSION" ]; then
    return 0
  fi
  if [ "$(printf '%s\n' "$installed" "$CODER_VERSION" | sort -V | tail -n 1)" = "$installed" ]; then
    echo "ERROR: Coder ${installed} is installed, and this stack's CoderVersion is ${CODER_VERSION}. Coder can't be downgraded: update the stack with CoderVersion ${installed} or later." >&2
    return 1
  fi
}

install_coder() {
  local values="${WORKDIR}/coder-ce-helm-values.yaml"

  download_asset coder-ce-helm-values.yaml
  sed -i \
    -e "s|CODER_CE_WILDCARD_ACCESS_URL|*.${CLOUDFRONT_DOMAIN}|g" \
    -e "s|CODER_CE_ACCESS_URL|https://${CLOUDFRONT_DOMAIN}|g" \
    -e "s|CODER_CE_AWS_REGION|${REGION}|g" \
    -e "s|CODER_CE_CLUSTER_NAME|${CLUSTER}|g" \
    -e "s|CODER_CE_WORKSPACE_NAMESPACE|${WORKSPACE_NAMESPACE}|g" \
    -e "s|CODER_CE_LB_SUBNETS|${PRIVATE_SUBNET_1},${PRIVATE_SUBNET_2}|g" \
    -e "s|CODER_CE_VPC_CIDR|${VPC_CIDR}|g" \
    "$values"

  log "Installing Coder ${CODER_VERSION} with Helm"
  helm repo add coder-v2 https://helm.coder.com/v2 --force-update > /dev/null
  check_no_downgrade
  helm upgrade --install "$RELEASE" coder-v2/coder --namespace "$NAMESPACE" \
    --version "$CODER_VERSION" --values "$values"

  # Lock the NLB down to CloudFront before it is provisioned.
  restrict_load_balancer

  # Restart so a re-run picks up a recreated coder-db-url secret.
  kubectl -n "$NAMESPACE" rollout restart "deployment/${RELEASE}" > /dev/null
  kubectl -n "$NAMESPACE" rollout status "deployment/${RELEASE}" --timeout=15m
}

restrict_load_balancer() {
  local prefix_list_id cidrs
  prefix_list_id="$(aws ec2 describe-managed-prefix-lists --region "$REGION" \
    --filters "Name=prefix-list-name,Values=${CLOUDFRONT_PREFIX_LIST_NAME}" \
    --query 'PrefixLists[0].PrefixListId' --output text)"
  if [ -z "$prefix_list_id" ] || [ "$prefix_list_id" = "None" ]; then
    echo "ERROR: managed prefix list ${CLOUDFRONT_PREFIX_LIST_NAME} not found in ${REGION}." >&2
    return 1
  fi
  cidrs="$(aws ec2 get-managed-prefix-list-entries --region "$REGION" \
    --prefix-list-id "$prefix_list_id" --query 'Entries[].Cidr' --output json)"
  log "Restricting the Coder load balancer to $(jq length <<< "$cidrs") CloudFront origin-facing ranges (${prefix_list_id})"
  kubectl -n "$NAMESPACE" patch service "$RELEASE" --type merge \
    -p "$(jq -cn --argjson c "$cidrs" '{spec: {loadBalancerSourceRanges: $c}}')" > /dev/null
}

# Create the first Owner account over a port-forward, before the deployment is
# reachable through CloudFront, so nobody else can claim it.
create_first_admin() {
  local base="http://127.0.0.1:18080" status body

  start_port_forward
  status="$(curl -s -o /dev/null -w '%{http_code}' "${base}/api/v2/users/first")"
  case "$status" in
    200)
      log "The first Coder user already exists; skipping admin creation."
      ;;
    404)
      log "Creating the first Coder admin ${CODER_ADMIN_USERNAME} <${CODER_ADMIN_EMAIL}>"
      body="$(jq -cn --arg e "$CODER_ADMIN_EMAIL" --arg u "$CODER_ADMIN_USERNAME" \
        --arg p "$CODER_ADMIN_PASSWORD" \
        '{email: $e, username: $u, name: "Coder Admin", password: $p, trial: false}')"
      status="$(curl -s -o "${WORKDIR}/first-user.json" -w '%{http_code}' \
        -X POST -H 'Content-Type: application/json' --data-binary "$body" \
        "${base}/api/v2/users/first")"
      if [ "$status" != "201" ]; then
        echo "ERROR: creating the first user returned HTTP ${status}:" >&2
        cat "${WORKDIR}/first-user.json" >&2
        return 1
      fi
      ;;
    *)
      echo "ERROR: GET /api/v2/users/first returned HTTP ${status}." >&2
      return 1
      ;;
  esac
  stop_port_forward
}

# --- Coder Agents (Amazon Bedrock) ------------------------------------------

# coder_api <method> <path> [body]: call the Coder API over the port-forward
# as the first admin and print the response body. Fails on non-2xx.
coder_api() {
  local method="$1" path="$2" body="${3:-}" status out="${WORKDIR}/coder-api.json"
  local args=(-s -o "$out" -w '%{http_code}' -X "$method" -H "Coder-Session-Token: ${CODER_SESSION_TOKEN}")
  [ -n "$body" ] && args+=(-H 'Content-Type: application/json' --data-binary "$body")
  status="$(curl "${args[@]}" "${CODER_API}${path}")"
  if [ "${status:0:1}" != "2" ]; then
    echo "ERROR: ${method} ${path} returned HTTP ${status}:" >&2
    cat "$out" >&2
    return 1
  fi
  cat "$out"
}

# upsert_ai_provider <name> <enabled> <create request JSON>: create the
# provider, or update it when it exists, and print its ID. A disabled provider
# that doesn't exist is not created.
upsert_ai_provider() {
  local name="$1" enabled="$2" request="$3" id
  # Runs in a command substitution, where set -e doesn't apply: check each
  # call, and keep log output off stdout.
  id="$(coder_api GET /api/v2/ai/providers | jq -r --arg n "$name" '.[] | select(.name == $n) | .id')" || return 1
  if [ -z "$id" ]; then
    [ "$enabled" = "true" ] || return 0
    log "Creating the ${name} Coder Agents provider" >&2
    id="$(coder_api POST /api/v2/ai/providers "$request" | jq -r '.id')" || return 1
  else
    log "Updating the ${name} Coder Agents provider (enabled=${enabled})" >&2
    coder_api PATCH "/api/v2/ai/providers/${id}" \
      "$(jq -c '{display_name, icon, enabled, base_url, settings}' <<< "$request")" > /dev/null || return 1
  fi
  echo "$id"
}

# upsert_chat_model <org ID> <provider ID> <model> <display name>
#   <context limit> <model config JSON> <default when created: true|false>
upsert_chat_model() {
  local org="$1" provider="$2" model="$3" name="$4" context="$5" config="$6" default="$7"
  local path="/api/v2/organizations/${org}/chats/models" id request
  id="$(coder_api GET "$path" | jq -r --arg p "$provider" --arg m "$model" \
    '.models[] | select(.ai_provider_id == $p and .model == $m) | .id')"
  request="$(jq -cn --arg p "$provider" --arg m "$model" --arg n "$name" \
    --argjson c "$context" --argjson cfg "$config" \
    '{ai_provider_id: $p, model: $m, display_name: $n, enabled: true, context_limit: $c, model_config: $cfg}')"
  if [ -z "$id" ]; then
    log "Adding the ${name} model"
    coder_api POST "$path" "$(jq -c --argjson d "$default" '. + {is_default: $d}' <<< "$request")" > /dev/null
  else
    log "Updating the ${name} model"
    coder_api PATCH "${path}/${id}" "$request" > /dev/null
  fi
}

# Add the Amazon Bedrock providers and models that the stack parameters
# enable, and disable the ones they turn off. coderd signs Bedrock requests
# with CoderServerRole through EKS Pod Identity, so no AWS keys are stored in
# Coder.
configure_coder_agents() {
  local anthropic="${ENABLE_BEDROCK_ANTHROPIC:-false}" openai="${ENABLE_BEDROCK_OPENAI:-false}"
  local status org provider settings

  start_port_forward
  status="$(curl -s -o "${WORKDIR}/login.json" -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    --data-binary "$(jq -cn --arg e "$CODER_ADMIN_EMAIL" --arg p "$CODER_ADMIN_PASSWORD" '{email: $e, password: $p}')" \
    "${CODER_API}/api/v2/users/login")"
  if [ "$status" != "201" ]; then
    # The first admin's password was changed after the first deployment.
    warn "could not sign in as ${CODER_ADMIN_EMAIL} (HTTP ${status}); skipping Coder Agents provider configuration. Configure the Amazon Bedrock providers in Coder instead."
    stop_port_forward
    return 0
  fi
  CODER_SESSION_TOKEN="$(jq -r '.session_token' "${WORKDIR}/login.json")"
  rm -f "${WORKDIR}/login.json"
  org="$(coder_api GET /api/v2/organizations | jq -r '.[] | select(.is_default) | .id')"
  [ -n "$org" ] || { echo "ERROR: no default Coder organization found." >&2; return 1; }

  settings="$(jq -cn --arg r "$BEDROCK_REGION" \
    '{_type: "bedrock", _version: 1, protocol: "invoke-model", region: $r,
      model: "us.anthropic.claude-sonnet-5-5", small_fast_model: "us.anthropic.claude-haiku-5-5"}')"
  provider="$(upsert_ai_provider "$ANTHROPIC_PROVIDER" "$anthropic" "$(jq -cn \
    --arg n "$ANTHROPIC_PROVIDER" --arg u "https://bedrock-runtime.${BEDROCK_REGION}.amazonaws.com" \
    --argjson e "$anthropic" --argjson s "$settings" \
    '{type: "bedrock", name: $n, display_name: "AWS Bedrock (Anthropic)", icon: "/icon/anthropic.svg",
      enabled: $e, base_url: $u, settings: $s}')")"
  if [ "$anthropic" = "true" ]; then
    upsert_chat_model "$org" "$provider" us.anthropic.claude-sonnet-5-5 "Claude Sonnet 5.5" \
      1000000 '{"max_output_tokens": 128000}' true
    upsert_chat_model "$org" "$provider" us.anthropic.claude-haiku-5-5 "Claude Haiku 5.5" \
      1000000 '{"max_output_tokens": 128000}' false
  fi

  # The mantle protocol forwards the model chosen per request, so it needs
  # no model settings; coderd sends "openai." models to the Responses API.
  settings="$(jq -cn --arg r "$BEDROCK_REGION" '{_type: "bedrock", _version: 1, protocol: "mantle", region: $r}')"
  provider="$(upsert_ai_provider "$OPENAI_PROVIDER" "$openai" "$(jq -cn \
    --arg n "$OPENAI_PROVIDER" --arg u "https://bedrock-mantle.${BEDROCK_REGION}.api.aws" \
    --argjson e "$openai" --argjson s "$settings" \
    '{type: "bedrock", name: $n, display_name: "AWS Bedrock (OpenAI)", icon: "/icon/openai.svg",
      enabled: $e, base_url: $u, settings: $s}')")"
  if [ "$openai" = "true" ]; then
    # Without Claude, GPT-6.2 Sol becomes the default model.
    upsert_chat_model "$org" "$provider" openai.gpt-6.2-sol "GPT-6.2 Sol" \
      1050000 '{"max_output_tokens": 128000, "openai_config": {"reasoning_model": true}}' \
      "$([ "$anthropic" = "true" ] && echo false || echo true)"
    upsert_chat_model "$org" "$provider" openai.gpt-6-luna "GPT-6 Luna" \
      1050000 '{"max_output_tokens": 128000, "openai_config": {"reasoning_model": true}}' false
  fi

  coder_api POST /api/v2/users/logout '{}' > /dev/null || true
  CODER_SESSION_TOKEN=""
  stop_port_forward
}

load_balancer_hostname() {
  kubectl -n "$NAMESPACE" get service "$RELEASE" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2> /dev/null
}

# Prints the ID of this stack's CloudFront VPC origin, if it exists.
find_vpc_origin() {
  local marker="" page id
  while :; do
    page="$(aws cloudfront list-vpc-origins ${marker:+--marker "$marker"} --output json)"
    id="$(jq -r --arg n "$VPC_ORIGIN_NAME" \
      '[.VpcOriginList.Items // [] | .[] | select(.Name == $n)][0].Id // empty' <<< "$page")"
    if [ -n "$id" ]; then
      echo "$id"
      return 0
    fi
    marker="$(jq -r '.VpcOriginList.NextMarker // empty' <<< "$page")"
    [ -n "$marker" ] || return 0
  done
}

vpc_origin_status() {
  aws cloudfront get-vpc-origin --id "$1" --query 'VpcOrigin.Status' --output text
}

wait_vpc_origin_deployed() {
  local id="$1" status="" i
  for ((i = 1; i <= 60; i++)); do
    status="$(vpc_origin_status "$id")"
    [ "$status" = "Deployed" ] && return 0
    log "Waiting for CloudFront VPC origin ${id} to deploy (${status}, ${i}/60)"
    sleep 30
  done
  echo "ERROR: CloudFront VPC origin ${id} is ${status}, not Deployed." >&2
  return 1
}

# Create (or repoint) the CloudFront VPC origin for the internal NLB and set
# VPC_ORIGIN_ID.
ensure_vpc_origin() {
  local lb_arn="$1" config tags current

  config="$(jq -cn --arg n "$VPC_ORIGIN_NAME" --arg a "$lb_arn" \
    '{Name: $n, Arn: $a, HTTPPort: 80, HTTPSPort: 443, OriginProtocolPolicy: "http-only"}')"
  VPC_ORIGIN_ID="$(find_vpc_origin)"
  if [ -z "$VPC_ORIGIN_ID" ]; then
    log "Creating CloudFront VPC origin ${VPC_ORIGIN_NAME}"
    tags="$(jq -cn --arg s "$STACK_NAME" \
      '{Items: [{Key: "coder:stack", Value: $s}, {Key: "coder:edition", Value: "community"}]}')"
    VPC_ORIGIN_ID="$(aws cloudfront create-vpc-origin --vpc-origin-endpoint-config "$config" \
      --tags "$tags" --query 'VpcOrigin.Id' --output text)"
  else
    current="$(aws cloudfront get-vpc-origin --id "$VPC_ORIGIN_ID" --output json)"
    if [ "$(jq -r '.VpcOrigin.VpcOriginEndpointConfig.Arn' <<< "$current")" != "$lb_arn" ]; then
      wait_vpc_origin_deployed "$VPC_ORIGIN_ID"
      current="$(aws cloudfront get-vpc-origin --id "$VPC_ORIGIN_ID" --output json)"
      log "Pointing CloudFront VPC origin ${VPC_ORIGIN_ID} at ${lb_arn}"
      aws cloudfront update-vpc-origin --id "$VPC_ORIGIN_ID" \
        --if-match "$(jq -r '.ETag' <<< "$current")" \
        --vpc-origin-endpoint-config "$config" > /dev/null
    fi
  fi
  wait_vpc_origin_deployed "$VPC_ORIGIN_ID"
  log "CloudFront VPC origin ${VPC_ORIGIN_ID} is deployed"
}

connect_cloudfront() {
  local hostname="" i lb_arn config etag

  for ((i = 1; i <= 40; i++)); do
    hostname="$(load_balancer_hostname || true)"
    [ -n "$hostname" ] && break
    log "Waiting for the load balancer hostname (${i}/40)"
    sleep 30
  done
  if [ -z "$hostname" ]; then
    echo "ERROR: the Coder load balancer never got a hostname." >&2
    kubectl -n "$NAMESPACE" describe service "$RELEASE" >&2 || true
    return 1
  fi
  log "Load balancer: ${hostname}"

  lb_arn="$(aws elbv2 describe-load-balancers --region "$REGION" \
    --query "LoadBalancers[?DNSName=='${hostname}'].LoadBalancerArn | [0]" --output text)"
  if [ -z "$lb_arn" ] || [ "$lb_arn" = "None" ]; then
    echo "ERROR: no load balancer has the DNS name ${hostname}." >&2
    return 1
  fi
  log "Waiting for load balancer ${lb_arn} to become active"
  aws elbv2 wait load-balancer-available --region "$REGION" --load-balancer-arns "$lb_arn"
  ensure_vpc_origin "$lb_arn"

  config="$(aws cloudfront get-distribution-config --id "$CLOUDFRONT_DISTRIBUTION_ID")"
  if jq -e --arg h "$hostname" --arg id "$VPC_ORIGIN_ID" \
    '.DistributionConfig.Origins.Items[0] | .DomainName == $h and .VpcOriginConfig.VpcOriginId == $id' \
    <<< "$config" > /dev/null; then
    log "CloudFront already uses the VPC origin."
  else
    log "Pointing CloudFront ${CLOUDFRONT_DISTRIBUTION_ID} at VPC origin ${VPC_ORIGIN_ID} (${hostname})"
    etag="$(jq -r '.ETag' <<< "$config")"
    jq --arg h "$hostname" --arg id "$VPC_ORIGIN_ID" \
      --argjson r "$ORIGIN_READ_TIMEOUT" --argjson k "$ORIGIN_KEEPALIVE_TIMEOUT" \
      '.DistributionConfig | .Origins.Items[0] |= (del(.CustomOriginConfig) | .DomainName = $h
        | .VpcOriginConfig = {VpcOriginId: $id, OriginReadTimeout: $r, OriginKeepaliveTimeout: $k})' \
      <<< "$config" > "${WORKDIR}/distribution-config.json"
    aws cloudfront update-distribution --id "$CLOUDFRONT_DISTRIBUTION_ID" \
      --distribution-config "file://${WORKDIR}/distribution-config.json" \
      --if-match "$etag" > /dev/null
  fi
  log "Waiting for CloudFront to finish deploying"
  aws cloudfront wait distribution-deployed --id "$CLOUDFRONT_DISTRIBUTION_ID"
}

check_health() {
  local url="https://${CLOUDFRONT_DOMAIN}/api/v2/buildinfo" i status=""
  for ((i = 1; i <= 30; i++)); do
    status="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$url" || true)"
    if [ "$status" = "200" ]; then
      log "Coder is healthy at https://${CLOUDFRONT_DOMAIN}"
      return 0
    fi
    log "Waiting for ${url} (HTTP ${status:-none}, ${i}/30)"
    sleep 20
  done
  echo "ERROR: ${url} did not return HTTP 200." >&2
  kubectl -n "$NAMESPACE" get pods -o wide >&2 || true
  return 1
}

# Regression check for the coder-ws-egress policy: a pod in
# WORKSPACE_NAMESPACE must resolve DNS but not reach coderd, through its
# Service or its pod IP. The pod runs on the control-plane node pool, whose
# node is already up, so the check doesn't launch a workspace node; the
# network policy applies to every pod in the namespace. A new pod's traffic
# is allowed until its policy is programmed, so the probe retries for a
# minute. Only a pod that still reaches coderd fails the deployment; a check
# that can't run is a warning.
check_workspace_egress() {
  local svc="${RELEASE}.${NAMESPACE}.svc.cluster.local" pod_ip phase="" result i
  pod_ip="$(kubectl -n "$NAMESPACE" get pods -l app.kubernetes.io/name=coder \
    -o jsonpath='{.items[0].status.podIP}' 2> /dev/null || true)"
  log "Checking that ${WORKSPACE_NAMESPACE} pods can't reach coderd"
  kubectl -n "$WORKSPACE_NAMESPACE" delete pod "$EGRESS_CHECK_POD" --ignore-not-found --wait=true > /dev/null
  kubectl apply -f - << EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${EGRESS_CHECK_POD}
  namespace: ${WORKSPACE_NAMESPACE}
  labels:
    app.kubernetes.io/part-of: coder
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 240
  automountServiceAccountToken: false
  nodeSelector:
    karpenter.sh/nodepool: ${CONTROL_PLANE_NODE_POOL}
  tolerations:
    - key: ${NODE_POOL_TAINT_KEY}
      operator: Equal
      value: ${CONTROL_PLANE_NODE_POOL}
      effect: NoSchedule
  securityContext:
    runAsNonRoot: true
    runAsUser: 70
    runAsGroup: 70
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: ${BOOTSTRAP_IMAGE}
      env:
        - { name: SVC, value: "${svc}" }
        - { name: POD_IP, value: "${pod_ip}" }
      resources:
        requests: { cpu: 10m, memory: 32Mi }
        limits: { memory: 64Mi }
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      command:
        - /bin/sh
        - -c
        - |
          for i in 1 2 3 4 5 6; do
            nslookup "\$SVC" > /dev/null 2>&1 && break
            [ "\$i" = 6 ] && { echo "EGRESS-CHECK: DNS-FAILED"; exit 0; }
            sleep 5
          done
          for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
            open=""
            wget -q -T 5 -O /dev/null "http://\$SVC/healthz" 2> /dev/null && open="\$SVC"
            if [ -n "\$POD_IP" ] && wget -q -T 5 -O /dev/null "http://\$POD_IP:8080/healthz" 2> /dev/null; then
              open="\$open \$POD_IP:8080"
            fi
            [ -z "\$open" ] && { echo "EGRESS-CHECK: BLOCKED"; exit 0; }
            sleep 5
          done
          echo "EGRESS-CHECK: REACHABLE \$open"
EOF

  for ((i = 1; i <= 30; i++)); do
    phase="$(kubectl -n "$WORKSPACE_NAMESPACE" get pod "$EGRESS_CHECK_POD" -o jsonpath='{.status.phase}' 2> /dev/null || true)"
    case "$phase" in Succeeded | Failed) break ;; esac
    sleep 10
  done
  result="$(kubectl -n "$WORKSPACE_NAMESPACE" logs "$EGRESS_CHECK_POD" 2> /dev/null |
    grep '^EGRESS-CHECK:' | tail -n 1 || true)"
  kubectl -n "$WORKSPACE_NAMESPACE" delete pod "$EGRESS_CHECK_POD" --ignore-not-found --wait=false > /dev/null || true

  case "$result" in
    "EGRESS-CHECK: BLOCKED")
      log "${WORKSPACE_NAMESPACE} pods can't reach coderd"
      ;;
    "EGRESS-CHECK: REACHABLE"*)
      echo "ERROR: a pod in ${WORKSPACE_NAMESPACE} reached coderd (${result#EGRESS-CHECK: REACHABLE }): the coder-ws-egress network policy isn't enforced." >&2
      return 1
      ;;
    "EGRESS-CHECK: DNS-FAILED")
      warn "a pod in ${WORKSPACE_NAMESPACE} could not resolve ${svc}: workspaces may have no DNS. Check the coder-ws-egress network policy."
      ;;
    *)
      warn "the ${WORKSPACE_NAMESPACE} egress check did not finish (pod phase: ${phase:-unknown}); the network policy was not verified."
      ;;
  esac
}

publish_parameters() {
  aws ssm put-parameter --region "$REGION" --overwrite --type String \
    --name "${SSM_PREFIX}/cluster-name" --value "$CLUSTER" > /dev/null
  aws ssm put-parameter --region "$REGION" --overwrite --type String \
    --name "${SSM_PREFIX}/region" --value "$REGION" > /dev/null
  aws ssm put-parameter --region "$REGION" --overwrite --type String \
    --name "${SSM_PREFIX}/coder-url" --value "https://${CLOUDFRONT_DOMAIN}" > /dev/null
}

deploy() {
  require_env REGION CLUSTER KUBERNETES_VERSION CODER_VERSION STACK_NAME VPC_ID VPC_CIDR \
    PRIVATE_SUBNET_1 PRIVATE_SUBNET_1_AZ PRIVATE_SUBNET_2 PRIVATE_SUBNET_2_AZ \
    KMS_KEY_ARN CODER_SERVER_ROLE_ARN CODER_WORKSPACE_ROLE_ARN EKS_CLUSTER_ROLE_ARN \
    EKS_NODE_ROLE_ARN LOG_RETENTION_DAYS DB_HOST DB_PORT DB_NAME \
    DB_MASTER_USERNAME DB_MASTER_PASSWORD CODER_ADMIN_EMAIL CODER_ADMIN_USERNAME \
    CODER_ADMIN_PASSWORD CLOUDFRONT_DISTRIBUTION_ID CLOUDFRONT_DOMAIN CODER_CE_ASSETS_DIR \
    ASSETS_VERSION

  create_cluster
  set_log_retention
  update_kubeconfig
  grant_cluster_admin
  prepare_namespaces
  apply_workspace_policies
  apply_workspace_network_policy
  apply_node_pools
  check_node_subnets
  associate_pod_roles
  bootstrap_database
  install_coder
  check_workspace_egress
  create_first_admin
  configure_coder_agents
  connect_cloudfront
  check_health
  publish_parameters
}

# --- Teardown ---------------------------------------------------------------

load_balancers_in_vpc() {
  aws elbv2 describe-load-balancers --region "$REGION" \
    --query "length(LoadBalancers[?VpcId=='${VPC_ID}'])" --output text
}

remove_kubernetes_resources() {
  local ns name i

  update_kubeconfig
  if helm status "$RELEASE" --namespace "$NAMESPACE" > /dev/null 2>&1; then
    log "Uninstalling Coder"
    helm uninstall "$RELEASE" --namespace "$NAMESPACE" --wait --timeout 10m || warn "helm uninstall failed"
  fi

  log "Deleting LoadBalancer services"
  kubectl get services --all-namespaces -o json |
    jq -r '.items[] | select(.spec.type == "LoadBalancer") | "\(.metadata.namespace) \(.metadata.name)"' |
    while read -r ns name; do
      kubectl -n "$ns" delete service "$name" --wait=false || true
    done

  log "Deleting the ${WORKSPACE_NAMESPACE} and ${NAMESPACE} namespaces (workspaces and their volumes)"
  kubectl delete namespace "$WORKSPACE_NAMESPACE" "$NAMESPACE" --ignore-not-found --timeout=15m ||
    warn "namespace deletion timed out"
  kubectl delete pvc --all --all-namespaces --wait=false || true

  for ((i = 1; i <= 30; i++)); do
    [ "$(kubectl get pv -o name | wc -l)" -eq 0 ] && break
    log "Waiting for persistent volumes to be released (${i}/30)"
    sleep 20
  done
  [ "$(kubectl get pv -o name | wc -l)" -eq 0 ] || warn "some persistent volumes remain; their EBS volumes may need manual cleanup"

  log "Deleting the Coder node pools"
  kubectl delete nodepools.karpenter.sh "$CONTROL_PLANE_NODE_POOL" "$WORKSPACE_NODE_POOL" \
    --ignore-not-found --wait=false || true

  for ((i = 1; i <= 45; i++)); do
    [ "$(load_balancers_in_vpc)" = "0" ] && return 0
    log "Waiting for load balancers in ${VPC_ID} to be deleted (${i}/45)"
    sleep 20
  done
  warn "load balancers still exist in ${VPC_ID}"
}

# Delete security groups and detached ENIs that EKS Auto Mode left in the
# stack's VPC, so CloudFormation can delete the VPC afterwards.
remove_leftover_network_resources() {
  local sg sgs eni preserved=" ${PRESERVED_SECURITY_GROUP_IDS:-} " permissions

  sgs="$(aws ec2 describe-security-groups --region "$REGION" \
    --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query "SecurityGroups[?GroupName!='default'].GroupId" --output text)"
  for sg in $sgs; do
    [[ "$preserved" == *" ${sg} "* ]] && continue
    # Revoke rules first: security groups that reference each other cannot be
    # deleted until those references are gone.
    permissions="$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$sg" \
      --query 'SecurityGroups[0].IpPermissions' --output json)"
    if [ "$permissions" != "[]" ]; then
      aws ec2 revoke-security-group-ingress --region "$REGION" --group-id "$sg" \
        --ip-permissions "$permissions" > /dev/null || true
    fi
    permissions="$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$sg" \
      --query 'SecurityGroups[0].IpPermissionsEgress' --output json)"
    if [ "$permissions" != "[]" ]; then
      aws ec2 revoke-security-group-egress --region "$REGION" --group-id "$sg" \
        --ip-permissions "$permissions" > /dev/null || true
    fi
  done

  for eni in $(aws ec2 describe-network-interfaces --region "$REGION" \
    --filters "Name=vpc-id,Values=${VPC_ID}" "Name=status,Values=available" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text); do
    log "Deleting detached network interface ${eni}"
    aws ec2 delete-network-interface --region "$REGION" --network-interface-id "$eni" || true
  done

  for sg in $sgs; do
    [[ "$preserved" == *" ${sg} "* ]] && continue
    log "Deleting leftover security group ${sg}"
    retry 10 30 aws ec2 delete-security-group --region "$REGION" --group-id "$sg" ||
      warn "could not delete security group ${sg}"
  done
}

# Point the distribution back at the placeholder origin so the VPC origin is
# no longer in use. CloudFront deploys the change while the cluster is
# deleted; delete_vpc_origin waits for it.
detach_cloudfront_origin() {
  local config etag
  [ -n "${CLOUDFRONT_DISTRIBUTION_ID:-}" ] || return 0
  config="$(aws cloudfront get-distribution-config --id "$CLOUDFRONT_DISTRIBUTION_ID")"
  if ! jq -e '.DistributionConfig.Origins.Items[0].VpcOriginConfig' <<< "$config" > /dev/null; then
    return 0
  fi
  log "Pointing CloudFront ${CLOUDFRONT_DISTRIBUTION_ID} back at ${PLACEHOLDER_ORIGIN}"
  etag="$(jq -r '.ETag' <<< "$config")"
  jq --arg h "$PLACEHOLDER_ORIGIN" \
    --argjson r "$ORIGIN_READ_TIMEOUT" --argjson k "$ORIGIN_KEEPALIVE_TIMEOUT" \
    '.DistributionConfig | .Origins.Items[0] |= (del(.VpcOriginConfig) | .DomainName = $h
      | .CustomOriginConfig = {HTTPPort: 80, HTTPSPort: 443, OriginProtocolPolicy: "http-only",
          OriginSslProtocols: {Quantity: 1, Items: ["TLSv1.2"]},
          OriginReadTimeout: $r, OriginKeepaliveTimeout: $k})' \
    <<< "$config" > "${WORKDIR}/distribution-config.json"
  aws cloudfront update-distribution --id "$CLOUDFRONT_DISTRIBUTION_ID" \
    --distribution-config "file://${WORKDIR}/distribution-config.json" \
    --if-match "$etag" > /dev/null
}

delete_vpc_origin_once() {
  local id="$1" etag
  etag="$(aws cloudfront get-vpc-origin --id "$id" --query 'ETag' --output text)" || return 1
  aws cloudfront delete-vpc-origin --id "$id" --if-match "$etag" > /dev/null
}

# Delete the VPC origin and wait until it is gone, so CloudFront releases its
# network interfaces in the private subnets before the VPC is deleted.
delete_vpc_origin() {
  local id i
  id="$(find_vpc_origin)"
  [ -n "$id" ] || return 0

  if [ -n "${CLOUDFRONT_DISTRIBUTION_ID:-}" ]; then
    log "Waiting for CloudFront to finish deploying"
    aws cloudfront wait distribution-deployed --id "$CLOUDFRONT_DISTRIBUTION_ID"
  fi
  if [ "$(vpc_origin_status "$id")" != "Deleting" ]; then
    log "Deleting CloudFront VPC origin ${id}"
    # Fails while the VPC origin is still deploying or in use; retry.
    retry 20 30 delete_vpc_origin_once "$id"
  fi
  for ((i = 1; i <= 60; i++)); do
    aws cloudfront get-vpc-origin --id "$id" > /dev/null 2>&1 || return 0
    log "Waiting for CloudFront VPC origin ${id} to be deleted (${i}/60)"
    sleep 30
  done
  echo "ERROR: CloudFront VPC origin ${id} was not deleted." >&2
  return 1
}

# EKS doesn't delete its control plane log group with the cluster.
delete_eks_log_group() {
  local output
  if output="$(aws logs delete-log-group --region "$REGION" --log-group-name "$EKS_LOG_GROUP" 2>&1)"; then
    log "Deleted log group ${EKS_LOG_GROUP}"
  elif ! grep -q ResourceNotFoundException <<< "$output"; then
    warn "Could not delete log group ${EKS_LOG_GROUP}: ${output}"
  fi
}

teardown() {
  require_env REGION CLUSTER VPC_ID

  detach_cloudfront_origin
  if cluster_exists; then
    remove_kubernetes_resources
    log "Deleting EKS cluster ${CLUSTER}"
    eksctl delete cluster --name "$CLUSTER" --region "$REGION" --wait
  else
    log "EKS cluster ${CLUSTER} does not exist; nothing to delete in EKS."
  fi
  delete_eks_log_group
  delete_vpc_origin
  remove_leftover_network_resources
  aws ssm delete-parameters --region "$REGION" \
    --names "${SSM_PREFIX}/cluster-name" "${SSM_PREFIX}/region" "${SSM_PREFIX}/coder-url" > /dev/null || true
}

# --- Main -------------------------------------------------------------------

case "$ACTION" in
  deploy | teardown) ;;
  *)
    echo "Usage: $0 deploy|teardown" >&2
    exit 2
    ;;
esac

trap on_exit EXIT
"$ACTION"
