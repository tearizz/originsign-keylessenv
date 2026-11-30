#!/usr/bin/env bash
# 从访问机器检查 Keyless 端点和本地 TUF 信任根。
set -euo pipefail

[[ $# == 0 ]] || { printf '用法: bash %s\n' "$0" >&2; exit 2; }

missing=()
for name in REKOR_URL FULCIO_URL TUF_MIRROR TSA_URL CTLOG_URL ROOT_JSON; do
  [[ -n "${!name:-}" ]] || missing+=("$name")
done
GETTOKEN_URL="${GETTOKEN_URL:-${ISSUER_URL:-}}"
[[ -n "$GETTOKEN_URL" ]] || missing+=(ISSUER_URL)
if ((${#missing[@]})); then
  printf '请按 deploy-env.sh 的输出配置 /etc/hosts 并导出变量。当前缺少 %s。\n' "${missing[*]}" >&2
  exit 1
fi
[[ -s "$ROOT_JSON" && -r "$ROOT_JSON" ]] || { printf '无法读取 ROOT_JSON：%s\n' "$ROOT_JSON" >&2; exit 1; }
for tool in curl jq base64; do
  command -v "$tool" >/dev/null || { printf '缺少命令：%s\n' "$tool" >&2; exit 1; }
done

curl_svc() { # URL [curl options...]
  local url="$1"
  shift
  curl -sS --connect-timeout 3 --max-time 10 "$@" -- "$url"
}
jwt_claims() { cut -d. -f2 | tr '_-' '/+' | awk '{l=length($0)%4; if(l==2)$0=$0"=="; else if(l==3)$0=$0"="; print}' | base64 -d; }

FAILED=0
ok() { printf '  ok   %s\n' "$*"; }
bad() { printf '  FAIL %s\n' "$*" >&2; FAILED=1; }

root="$(curl_svc "${TUF_MIRROR%/}/root.json" --fail || true)"
targets="$(curl_svc "${TUF_MIRROR%/}/targets.json" --fail || true)"
if remote_root=$(jq -ceS 'select(.signed._type == "root")' <<<"$root"); then
  if local_root=$(jq -ceS 'select(.signed._type == "root")' "$ROOT_JSON"); then
    [[ "$local_root" == "$remote_root" ]] \
      && ok "root.json 与 TUF 服务一致" || bad "root.json 与 TUF 服务不一致"
  else
    bad "本地 TUF root.json 无效：$ROOT_JSON"
  fi
else
  bad "无法从 TUF 服务读取有效的 root.json"
fi
jq -e '.signed._type=="targets"' >/dev/null <<<"$targets" && ok "TUF targets.json" || bad "TUF targets.json"
for t in fulcio_v1.crt.pem ctfe.pub rekor.pub trusted_root.json; do
  jq -e --arg t "$t" '.signed.targets[$t] != null' >/dev/null <<<"$targets" \
    && ok "target $t" || bad "target $t 缺失"
done

[[ "$(curl_svc "${FULCIO_URL%/}/api/v1/rootCert" -w '%{http_code}' -o /dev/null || true)" == "200" ]] \
  && ok "Fulcio rootCert" || bad "Fulcio rootCert"
curl_svc "${FULCIO_URL%/}/healthz" --fail | jq -e '.status=="SERVING"' >/dev/null \
  && ok "Fulcio healthz" || bad "Fulcio healthz"

rekor_key=$(curl_svc "${REKOR_URL%/}/api/v1/log/publicKey" --fail || true)
[[ "$rekor_key" == *'BEGIN PUBLIC KEY'* ]] \
  && ok "Rekor v1 publicKey" || bad "Rekor v1 publicKey"
jq -e '.treeID != null and .treeSize != null' \
  <<<"$(curl_svc "${REKOR_URL%/}/api/v1/log" --fail || true)" >/dev/null \
  && ok "Rekor log tree" || bad "Rekor log tree"

curl_svc "${CTLOG_URL%/}/sigstorescaffolding/ct/v1/get-sth" --fail | jq -e '.tree_size != null' >/dev/null \
  && ok "CTLog get-sth" || bad "CTLog get-sth"

[[ "$(curl_svc "${TSA_URL%/}/api/v1/timestamp" -o /dev/null -w '%{http_code}' || true)" == "405" ]] \
  && ok "TSA 在线（405）" || bad "TSA"

tok="$(curl_svc "$GETTOKEN_URL" --fail || true)"
claims="$(printf '%s' "$tok" | jwt_claims 2>/dev/null || true)"
jq -e '.iss == "https://kubernetes.default.svc.cluster.local"
       and .sub == "system:serviceaccount:default:default"
       and (.aud | index("sigstore") != null)' >/dev/null <<<"$claims" \
  && ok "gettoken OIDC 令牌（issuer、subject、audience）" \
  || bad "gettoken 未返回预期的 OIDC 令牌"

if [[ "$FAILED" != 0 ]]; then
  echo "SMOKE TEST FAILED。连接失败时请检查访问机器的 /etc/hosts、NO_PROXY 和网关监听地址。" >&2
  exit 1
fi

echo "SMOKE TEST PASSED"
