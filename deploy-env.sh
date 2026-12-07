#!/usr/bin/env bash
# 一键从 0 到 1：KinD + Knative/Kourier + Sigstore v1 后端（TUF/Fulcio/CTLog/Rekor/TSA/gettoken）。
#
set -euo pipefail
umask 077

[[ $# == 0 ]] || { printf '用法: bash %s\n' "$0" >&2; exit 2; }

LAB_ROOT="$(cd "$(dirname "$0")" && pwd -P)"
PROJECT_ROOT="$(dirname "$LAB_ROOT")"
STATE="$(realpath -m -- "${ORIGINSIGN_STORE:-$PROJECT_ROOT/_store}/keyless/sigstore")"
KUBECONFIG="$STATE/kubeconfig"
CLUSTER_NAME="${CLUSTER_NAME:-sigstore-boot-lab}"
CTX="kind-$CLUSTER_NAME"
bind_ip="${GATEWAY_BIND_IP:-127.0.0.1}"
port="${GATEWAY_PORT:-18080}"
KIND_CPUS="${KIND_CPUS:-2}"
MAN="$STATE/manifests"
SCAFFOLDING_URL="https://github.com/sigstore/scaffolding/releases/download/v0.7.33"
KNATIVE_URL="https://github.com/knative/serving/releases/download/knative-v1.18.0"
KOURIER_URL="https://github.com/knative/net-kourier/releases/download/knative-v1.18.0"

log()  { printf '\033[1;34m[install]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"; }
port_open() { timeout 1 bash -c 'exec 3<>/dev/tcp/$1/$2' _ "$1" "$2" >/dev/null 2>&1; }

kube() {
  kubectl --kubeconfig "$KUBECONFIG" --context "$CTX" "$@"
}

wait_job() { local ns="$1" name="$2" t="${3:-600}"; log "等待 Job $ns/$name"; kube -n "$ns" wait --for=condition=Complete "job/$name" --timeout="${t}s"; }
wait_ksvc() { local ns="$1" name="$2" t="${3:-300}"; log "等待 ksvc $ns/$name"; kube -n "$ns" wait --for=condition=Ready "ksvc/$name" --timeout="${t}s"; }
wait_secret() { local ns="$1" name="$2" t="${3:-180}" i; for ((i=0;i<t;i++)); do kube -n "$ns" get secret "$name" >/dev/null 2>&1 && return; sleep 1; done; die "Secret $ns/$name 未出现"; }

retry() { local n="$1"; shift; local i; for ((i=0;i<n;i++)); do "$@" && return; sleep 2; done; return 1; }
wait_deployments() {
  local namespace="$1" deployments deployment
  deployments=$(kube -n "$namespace" get deployment -o name)
  [[ -n "$deployments" ]] || die "$namespace 没有找到 Deployment"
  while read -r deployment; do
    kube -n "$namespace" rollout status "$deployment" --timeout=300s
  done <<< "$deployments"
}

download_checked() {
  local url="$1" digest="$2" output="$3" tmp="$3.tmp"
  mkdir -p "$(dirname "$output")"
  if [[ -s "$output" ]] && printf '%s  %s\n' "$digest" "$output" | sha256sum -c --status; then
    return
  fi
  rm -f "$tmp"
  curl -fsSL --connect-timeout 10 --max-time 60 --retry 3 --retry-delay 2 "$url" -o "$tmp"
  printf '%s  %s\n' "$digest" "$tmp" | sha256sum -c -
  mv "$tmp" "$output"
}

prepare_manifests() {
  local release="$MAN/release-v0.7.33" knative="$MAN/knative-v1.18.0"
  download_checked "$SCAFFOLDING_URL/release-trillian.yaml" d6bc73536ac33e0b04160c8c6e643191999741e2400df06c13c586547fc50afb "$release/release-trillian.yaml"
  download_checked "$SCAFFOLDING_URL/release-rekor.yaml" 221cc7ba21bb16d75f9e391fba9a644760d708caa152d905fabb57e8c97d085e "$release/release-rekor.yaml"
  download_checked "$SCAFFOLDING_URL/release-fulcio.yaml" 0a7ecda1e8dbd97a29024e052d0bfd934342e9a9cdb567ae45383a53342cf8c5 "$release/release-fulcio.yaml"
  download_checked "$SCAFFOLDING_URL/release-ctlog.yaml" ce21875ddc5d5d384424e455259331f3e8db877ccd0309952d1239ebeb471cc2 "$release/release-ctlog.yaml"
  download_checked "$SCAFFOLDING_URL/release-tsa.yaml" cb31f4085186418b9ba3a413ff489997b2e90aa2f2abe47bb4a6329b7ecd2b12 "$release/release-tsa.yaml"
  download_checked "$SCAFFOLDING_URL/release-tuf.yaml" bf36e7cf035336580fc8151248bef72ee3d47571e0ee917c2cca1e9011b94eff "$release/release-tuf.yaml"
  download_checked "$SCAFFOLDING_URL/testrelease.yaml" 77a78ded29b2ed7b854fe2fca2023806cdaac8dc9b7eea607d8285c1e0194a5a "$release/testrelease.yaml"
  yq e --exit-status 'select(.apiVersion == "serving.knative.dev/v1" and .kind == "Service" and .metadata.name == "gettoken") | .metadata.namespace = "default"' \
    "$release/testrelease.yaml" > "$release/gettoken.yaml"
  download_checked "$KNATIVE_URL/serving-crds.yaml" 11ab6420f5999700407645403805f72622e204fedf543ce4c2b5069d1df2a09b "$knative/serving-crds.yaml"
  download_checked "$KNATIVE_URL/serving-core.yaml" 31efc2679ae8d59f3f76fc88e63b741080fed73cb749bb717a1a1f0023dfd26a "$knative/serving-core.yaml"
  download_checked "$KOURIER_URL/kourier.yaml" 88c3e1bd121d72bb0b48b8af84823d19a7264dd452add250decb779eac904eae "$knative/kourier.yaml"

  yq e 'select(.kind != null) | del(.spec.template.spec.containers[]?.resources)' \
    "$knative/serving-core.yaml" > "$knative/serving-core-lab.yaml"
  yq e 'select(.kind != null) | del(.spec.template.spec.containers[]?.resources)' \
    "$knative/kourier.yaml" > "$knative/kourier-lab.yaml"
  # Knative uses the port name to select HTTP/2 from the queue proxy to Fulcio.
  yq e '(select(.kind == "Service" and .metadata.name == "fulcio-grpc") |
    .spec.template.spec.containers[0].ports[0].name) = "h2c"' \
    "$release/release-fulcio.yaml" > "$release/fulcio-lab.yaml"
  yq e '
    (select(.kind == "Pod" and .metadata.name == "mysql-trillian") | .spec.volumes) +=
      [{"name": "data", "persistentVolumeClaim": {"claimName": "trillian-mysql"}}] |
    (select(.kind == "Pod" and .metadata.name == "mysql-trillian") | .spec.containers[] |
      select(.name == "mysql") | .volumeMounts) += [{"name": "data", "mountPath": "/var/lib/mysql"}]
  ' "$release/release-trillian.yaml" > "$release/trillian-lab.yaml"
}

print_client_config() {
  local tuf=tuf.tuf-system.svc fulcio=fulcio.fulcio-system.svc grpc=fulcio-grpc.fulcio-system.svc
  local rekor=rekor.rekor-system.svc ctlog=ctlog.ctlog-system.svc tsa=tsa.tsa-system.svc issuer=gettoken.default.svc
  local digest host
  local -a endpoints=(
    REKOR_URL "http://$rekor:$port"
    FULCIO_URL "http://$fulcio:$port"
    FULCIO_GRPC_URL "$grpc:$port"
    ISSUER_URL "http://$issuer:$port"
    TUF_MIRROR "http://$tuf:$port"
    TSA_URL "http://$tsa:$port"
    CTLOG_URL "http://$ctlog:$port"
  )
  digest=$(sha256sum < "$STATE/root.json")
  {
    printf 'export %s=%q\n' "${endpoints[@]}" ROOT_JSON "$STATE/root.json"
    printf 'export TUF_ROOT="${HOME}/.originsign/%s/tuf-cache-%s"\n' "$CLUSTER_NAME" "${digest:0:12}"
    printf '%s\n' 'export NO_PROXY="${NO_PROXY:+$NO_PROXY,}.svc"' \
      'export no_proxy="${no_proxy:+$no_proxy,}.svc"'
  } > "$STATE/endpoints.env.tmp"
  mv -fT "$STATE/endpoints.env.tmp" "$STATE/endpoints.env"
  log "Keyless 网关正在监听 $bind_ip:$port"
  if [[ "$bind_ip" == 127.* ]]; then
    printf '当前入口仅供本机使用。需要跨机访问时，先运行 clean-all.sh，再以 GATEWAY_BIND_IP 为宿主机内网 IPv4 重新安装。\n'
  else
    printf '请确认访问机器可以连接 %s:%s。实验 gettoken 无需登录，请仅向受控内网开放。\n' "$bind_ip" "$port"
  fi
  printf '\n下列步骤在直接访问 Keyless 的机器上执行，例如 CLI 签名机、OriginSign Server 所在机器或运行冒烟测试的机器。仅部署 Keyless 的宿主机和只调用 HTTPS 验签的客机可跳过。\n'
  printf '\n1. 用 sudoedit /etc/hosts 编辑访问机器的文件。更新同名旧记录，每行只写 IP 和域名。\n'
  printf '   下列 IP 适用于直连。通过转发访问时，请填写访问机器可达的入口 IP。\n\n'
  for host in "$tuf" "$fulcio" "$grpc" "$rekor" "$ctlog" "$tsa" "$issuer"; do
    printf '%s %s\n' "$bind_ip" "$host"
  done
  printf '\n用 getent hosts %s 确认解析结果。使用 HTTP 代理时，请将 .svc 加入 NO_PROXY 和 no_proxy。\n' "$issuer"

  printf '\n2. 同机可以直接在 Bash 中运行 source %q 。跨机请手动设置以下变量。\n' "$STATE/endpoints.env"
  printf 'export %s=%q\n' "${endpoints[@]}"
  printf '\n3. 使用本次部署导出的 TUF 根。\n'
  printf 'root.json: %s\nSHA-256: %s\n' "$STATE/root.json" "${digest%% *}"
  printf '同机且文件可读时可直接使用下面的路径。跨机时通过可信渠道复制 root.json，核对 SHA-256，并将 ROOT_JSON 改为访问机器上的文件路径。\n'
  printf 'export ROOT_JSON=%q\n' "$STATE/root.json"
  printf 'export TUF_ROOT="$HOME/.originsign/%s/tuf-cache-%s"\n' "$CLUSTER_NAME" "${digest:0:12}"
  printf 'TUF_ROOT 是供 CLI 和 Server 使用的本地可写缓存目录。冒烟测试读取 ROOT_JSON 和服务地址，可省略 TUF_ROOT。\n'
  printf '\n4. 在已配置的访问机器上，从 Boot Lab 根目录运行 bash originsign-keylessenv/check-health.sh。\n'
}

# ---------- 0. 预检 ----------
log "预检"
for tool in flock docker kind kubectl curl yq jq base64 timeout sha256sum; do
  need "$tool"
done
mkdir -p "$STATE"
exec 9>"$STATE/operation.lock"
flock -n 9 || die "同一制品目录正被另一个安装或清理操作使用"
[[ ! -e "$STATE/cluster-name" && ! -e "$KUBECONFIG" && ! -e "$STATE/root.json" && ! -e "$STATE/kourier.pid" ]] ||
  die "已有本地部署记录 ($STATE)。重装前请先运行 bash $LAB_ROOT/clean-all.sh"

[[ "$bind_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$bind_ip" != 0.0.0.0 ]] ||
  die "GATEWAY_BIND_IP 必须是宿主机上的一个具体 IPv4 地址"
[[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || die "无效的 GATEWAY_PORT"
export KIND_EXPERIMENTAL_PROVIDER=docker
docker info >/dev/null 2>&1 || die "docker daemon 不可用"
[[ "$(uname -m)" == "x86_64" || "$(uname -m)" == "amd64" ]] || die "kind 节点镜像固定 linux/amd64"
[[ "$CLUSTER_NAME" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ && "$CLUSTER_NAME" != kind ]] || die "无效或保留的 CLUSTER_NAME: $CLUSTER_NAME"
[[ "$KIND_CPUS" =~ ^[1-9][0-9]*([.][0-9]+)?$ ]] || die "KIND_CPUS 必须至少为 1"
clusters=$(kind get clusters)
if grep -Fxq -- "$CLUSTER_NAME" <<< "$clusters"; then
  die "集群 $CLUSTER_NAME 已存在；请用单独的 CLUSTER_NAME"
fi
if port_open "$bind_ip" "$port"; then
  die "端口 $bind_ip:$port 已被占用；请换 GATEWAY_PORT"
fi

# ---------- 1. 集群 ----------
log "下载并校验部署清单"
prepare_manifests
log "创建 KinD 集群 $CLUSTER_NAME（K8s 1.32.8）"
printf '%s\n' "$CLUSTER_NAME" > "$STATE/cluster-name"
if ! kind create cluster --name "$CLUSTER_NAME" --retain \
  --config "$LAB_ROOT/kind-config.yaml" --kubeconfig "$KUBECONFIG" --wait 5m; then
  node_log="$STATE/kind-node.log"
  docker logs "${CLUSTER_NAME}-control-plane" > "$node_log" 2>&1 || true
  if grep -Fq 'Failed to create control group inotify object: Too many open files' "$node_log"; then
    log "节点耗尽 inotify 实例。检查 sysctl fs.inotify.max_user_instances，管理员可临时运行 sudo sysctl -w fs.inotify.max_user_instances=512"
  fi
  if kind delete cluster --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG"; then
    rm -f -- "$STATE/cluster-name" "$KUBECONFIG"
  fi
  die "KinD 集群创建失败。节点日志：$node_log"
fi
log "限制 KinD 节点 CPU 为 $KIND_CPUS 核"
docker update --cpus "$KIND_CPUS" "${CLUSTER_NAME}-control-plane" >/dev/null

log "创建 OIDC 匿名发现权限（Fulcio 校验 JWT 需要）"
kube create clusterrolebinding oidc-reviewer \
  --clusterrole=system:service-account-issuer-discovery \
  --group=system:unauthenticated

# ---------- 2. Knative + Kourier ----------
log "安装 Knative Serving CRDs"
kube apply -f "$MAN/knative-v1.18.0/serving-crds.yaml"
kube wait --for=condition=Established --timeout=120s \
  crd/services.serving.knative.dev crd/routes.serving.knative.dev \
  crd/revisions.serving.knative.dev crd/configurations.serving.knative.dev
sleep 8
log "安装 Knative Serving core 与 Kourier"
kube apply -f "$MAN/knative-v1.18.0/serving-core-lab.yaml"
kube apply -f "$MAN/knative-v1.18.0/kourier-lab.yaml"
retry 30 kube patch configmap/config-network -n knative-serving --type merge \
  --patch '{"data":{"ingress.class":"kourier.ingress.networking.knative.dev"}}'
retry 30 kube patch configmap/config-features -n knative-serving --type merge \
  --patch '{"data":{"kubernetes.podspec-fieldref":"enabled","kubernetes.podspec-volumes-emptydir":"enabled","multicontainer":"enabled"}}'
retry 30 kube patch configmap/config-defaults -n knative-serving --type merge \
  --patch '{"data":{"revision-timeout-seconds":"30","container-concurrency":"100"}}'
retry 30 kube patch configmap/config-autoscaler -n knative-serving --type merge \
  --patch '{"data":{"min-scale":"1","max-scale":"1"}}'
wait_deployments knative-serving
wait_deployments kourier-system

# ---------- 3. Sigstore 后端 ----------
log "Trillian"
kube create namespace trillian-system --dry-run=client -o yaml | kube apply -f -
kube apply -f "$LAB_ROOT/trillian-storage.yaml"
kube apply -f "$MAN/release-v0.7.33/trillian-lab.yaml"
wait_job trillian-system createdb
wait_ksvc trillian-system log-server
wait_ksvc trillian-system log-signer

log "Rekor v1"
kube apply -f "$MAN/release-v0.7.33/release-rekor.yaml"
wait_job rekor-system createsecret 300
wait_job rekor-system createtree
wait_ksvc rekor-system rekor

log "Fulcio"
kube apply -f "$MAN/release-v0.7.33/fulcio-lab.yaml"
wait_job fulcio-system createcerts 300
wait_ksvc fulcio-system fulcio
wait_ksvc fulcio-system fulcio-grpc

log "CTLog"
kube apply -f "$MAN/release-v0.7.33/release-ctlog.yaml"
wait_job ctlog-system createtree 300
wait_job ctlog-system createctconfig 300
wait_ksvc ctlog-system ctlog

log "TSA"
kube apply -f "$MAN/release-v0.7.33/release-tsa.yaml"
wait_job tsa-system createcertchain 300
wait_ksvc tsa-system tsa

log "TUF"
kube create namespace tuf-system --dry-run=client -o yaml | kube apply -f -
while read -r ns name; do
  kube -n "$ns" get secret "$name" -o json \
    | jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name, namespace: "tuf-system"}}' \
    | kube apply -f -
done <<'SECRETS'
ctlog-system ctlog-public-key
fulcio-system fulcio-pub-key
rekor-system rekor-pub-key
tsa-system tsa-cert-chain
SECRETS
kube apply -f "$MAN/release-v0.7.33/release-tuf.yaml"
wait_job tuf-system createsecret 300
wait_ksvc tuf-system tuf

log "gettoken"
kube apply -f "$MAN/release-v0.7.33/gettoken.yaml"
wait_ksvc default gettoken

# ---------- 4. 信任根与网关 ----------
log "导出 TUF 信任根"
wait_secret tuf-system tuf-root
kube -n tuf-system get secret tuf-root -o jsonpath='{.data.root}' | base64 -d > "$STATE/root.json.tmp"
jq -e '.signed._type == "root"' "$STATE/root.json.tmp" >/dev/null
mv -fT "$STATE/root.json.tmp" "$STATE/root.json"

log "启动 Kourier 端口转发 $bind_ip:$port"
nohup kubectl --kubeconfig "$KUBECONFIG" --context "$CTX" \
  -n kourier-system port-forward --address "$bind_ip" \
  svc/kourier-internal "${port}:80" </dev/null >"$STATE/kourier.log" 2>&1 9>&- &
forward_pid=$!
trap 'kill "$forward_pid" 2>/dev/null || true; rm -f -- "$STATE/kourier.pid"' EXIT
echo "$forward_pid" > "$STATE/kourier.pid"

for ((i=0;i<60;i++)); do
  kill -0 "$forward_pid" 2>/dev/null || break
  if grep -Fq "Forwarding from $bind_ip:$port ->" "$STATE/kourier.log" &&
     port_open "$bind_ip" "$port"; then
    break
  fi
  sleep 0.5
done
if (( i == 60 )) || ! kill -0 "$forward_pid" 2>/dev/null; then
  tail -n 20 "$STATE/kourier.log" >&2
  die "Kourier 端口转发未就绪"
fi

print_client_config
trap - EXIT
