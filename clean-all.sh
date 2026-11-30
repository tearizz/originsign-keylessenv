#!/usr/bin/env bash
# 删除 deploy-env.sh 创建的 KinD 集群和转发，保留清单缓存和诊断日志。
set -euo pipefail

LAB_ROOT="$(cd "$(dirname "$0")" && pwd -P)"
STATE="$(realpath -m -- "${ORIGINSIGN_STORE:-$(dirname "$LAB_ROOT")/_store}/keyless/sigstore")"
KUBECONFIG="$STATE/kubeconfig"
die() { echo "$*" >&2; exit 1; }

[[ $# == 0 ]] || die "用法: $0"
if [[ ! -d "$STATE" ]]; then
  echo "没有本地部署记录: $STATE"
  exit 0
fi
exec 9>"$STATE/operation.lock"
flock -n 9 || die "同一制品目录正被另一个安装或清理操作使用"
if [[ ! -f "$STATE/cluster-name" ]]; then
  echo "没有本地集群记录: $STATE"
  exit 0
fi
CLUSTER_NAME=$(<"$STATE/cluster-name")
[[ "$CLUSTER_NAME" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ && "$CLUSTER_NAME" != kind ]] || die "本地集群记录无效: $STATE/cluster-name"
CTX="kind-$CLUSTER_NAME"

export KIND_EXPERIMENTAL_PROVIDER=docker
clusters=$(kind get clusters) || die "无法读取 KinD 集群列表，请检查 Docker"
if grep -Fxq -- "$CLUSTER_NAME" <<< "$clusters"; then
  [[ -s "$KUBECONFIG" ]] || die "缺少部署的 kubeconfig，请人工核对 $CLUSTER_NAME"
  [[ $(kubectl --kubeconfig "$KUBECONFIG" config current-context) == "$CTX" ]] || die "集群 context 与部署记录不符"
  identity='{.clusters[0].cluster.server} {.clusters[0].cluster.certificate-authority-data}'
  saved=$(kubectl --kubeconfig "$KUBECONFIG" config view --raw --minify -o "jsonpath=$identity")
  current=$(kind get kubeconfig --name "$CLUSTER_NAME" | kubectl --kubeconfig /dev/stdin config view --raw --minify -o "jsonpath=$identity")
  [[ -n "$saved" && "$saved" != ' ' && "$saved" == "$current" ]] || die "当前集群的地址或 CA 与本地记录不符"
  echo "删除 KinD 集群 $CLUSTER_NAME"
  kind delete cluster --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG"
fi

if [[ -f "$STATE/kourier.pid" ]]; then
  pid=$(<"$STATE/kourier.pid")
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || die "端口转发 PID 无效: $STATE/kourier.pid"
  if kill -0 "$pid" 2>/dev/null; then
    args=()
    mapfile -d '' -t args 2>/dev/null < "/proc/$pid/cmdline" || true
    executable=${args[0]:-}
    if [[ "${executable##*/}" == kubectl && "${args[1]:-}" == --kubeconfig &&
          "${args[2]:-}" == "$KUBECONFIG" && "${args[4]:-}" == "$CTX" &&
          "${args[7]:-}" == port-forward && "${args[10]:-}" == svc/kourier-internal ]]; then
      kill "$pid" 2>/dev/null || true
    fi
  fi
fi
rm -f -- "$STATE"/{kourier.pid,kubeconfig,root.json,root.json.tmp,endpoints.env,endpoints.env.tmp}
rm -rf -- "$STATE/tuf-cache"
rm -f -- "$STATE/cluster-name"
echo "本地部署已清理，保留清单缓存: $STATE/manifests"
