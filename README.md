# OriginSign Keyless 后端

本目录负责部署和检查实验用的 Sigstore v1。`gettoken` 提供实验身份令牌，Fulcio 签发短期签名证书，Rekor 记录签名，CTLog 记录证书，Trillian 存储日志树，TUF 分发信任材料，TSA 提供时间戳。

## 目录结构

```text
originsign-keylessenv/
├── README.md              部署与接入教程
├── deploy-env.sh          下载清单、部署后端、启动网关、导出 TUF 根
├── check-health.sh        从当前机器检查后端端点和 TUF 信任根
├── clean-all.sh           删除集群和本次部署的转发
├── kind-config.yaml       单节点 KinD 和 OIDC 配置
└── trillian-storage.yaml  Trillian 数据卷
```

安装产物保存在 `_store/keyless/sigstore/`，包括下载的清单、`kubeconfig`、`root.json`、`endpoints.env` 和转发日志。可用 `ORIGINSIGN_STORE` 指定其他产物目录。OriginSign CLI 和 Server 的构建、启动脚本在 `originsign-client/scripts/`。

## 确认机器角色

一台机器可以承担多个角色。把下表中对应角色的配置合并即可。

| 机器角色 | 需要配置什么 |
| --- | --- |
| Keyless 宿主机，运行 Sigstore | 执行 `deploy-env.sh`，跨机时监听宿主机的内网 IP，并让访问机器能连到网关端口 |
| 直接访问 Keyless 的机器，运行 CLI 签名、镜像构建、冒烟测试或 OriginSign Server | 配置这台机器的 `/etc/hosts`，在运行程序的 Shell 中导出相应的 Keyless 变量，并配置本地 `root.json` |
| 只通过 HTTPS 请求验签的机器或 Secure Boot 客机 | 配置 OriginSign Server 的 HTTPS 地址及对应的 HTTPS CA。Keyless 变量由 OriginSign Server 所在机器配置 |

OriginSign Server 在 HTTPS 链路中接收验签请求，同时会访问 Keyless 后端，因此它所在的机器也要按第二行配置。Secure Boot 客机只连接 OriginSign Server。详细的 HTTPS 地址和证书设置见 [启动 HTTPS 验签](../README.md#启动-https-验签)。

例如，A 机运行 Keyless 和 OriginSign Server，B 机运行 CLI 和 QEMU。A 机把网关绑定到自己的内网 IP，A 上的 Server 和 B 上的 CLI 都用这个 IP 完成第 2 步。B 上的 Secure Boot 客机使用 A 上的 OriginSign Server 所提供的 HTTPS 验签服务。

## 1. 部署 Keyless

在 Keyless 宿主机的 Boot Lab 根目录操作。宿主机需要 x86_64 Linux、Docker、`kind`、`kubectl`、`curl`、`jq`、Mike Farah `yq` v4、`sha256sum` 和 `flock`。首次部署需要访问 GitHub Releases 和镜像仓库。

运行 `deploy-env.sh` 时，可以通过以下环境变量设置宿主机上的 Keyless 入口。

| 变量 | 默认值 | 作用 |
| --- | --- | --- |
| `GATEWAY_BIND_IP` | `127.0.0.1` | 网关在宿主机上监听的 IPv4 地址。默认仅本机可访问，跨机访问时填写宿主机的内网 IPv4。 |
| `GATEWAY_PORT` | `18080` | 网关在宿主机上监听的 TCP 端口。安装器会用这个端口生成 `REKOR_URL`、`FULCIO_URL`、`ISSUER_URL` 等接入配置。 |

`deploy-env.sh` 用 `kubectl port-forward` 将这个入口转发到集群内 Kourier 网关的 `80` 端口。所有 Keyless 服务共用同一个宿主机入口，Kourier 根据请求的域名选择服务。

如果 CLI、Server 和测试都在这台机器运行，使用默认入口 `127.0.0.1:18080`。

```bash
bash originsign-keylessenv/deploy-env.sh
```

如果另一台机器要直接访问 Keyless，先在宿主机用 `ip -br -4 addr` 找到它的内网 IPv4。下例使用 `192.168.50.10` 和自定义端口 `18082`。沿用默认端口时可省略 `GATEWAY_PORT`。

```bash
GATEWAY_BIND_IP=192.168.50.10 GATEWAY_PORT=18082 bash originsign-keylessenv/deploy-env.sh
```

若宿主机启用了防火墙，只向受信的访问机器放行所选 TCP 端口。实验 `gettoken` 无需登录，网关仅限受控内网访问。按第 2 步在访问机器的 `/etc/hosts` 中把服务域名指向宿主机 IP，并使用安装器打印的 URL，例如 `http://gettoken.default.svc:18082`。

默认集群名是 `sigstore-boot-lab`，节点就绪后默认限制为 2 核，可用 `KIND_CPUS` 调整。安装器每次执行完整部署。安装失败或需要换入口时，按下文清理后再安装。

## 2. 配置访问机器

**主机名**。在每台直接**访问 Keyless Environment** 的机器上运行 `sudoedit /etc/hosts`，添加安装器打印的记录。更新同名旧记录，以免继续解析到旧地址。每行只写 IP 和域名，用空格分隔。
以下示例假设网关在 `192.168.50.10`。同机默认入口则使用 `127.0.0.1`。

```text
192.168.50.10 tuf.tuf-system.svc
192.168.50.10 fulcio.fulcio-system.svc
192.168.50.10 fulcio-grpc.fulcio-system.svc
192.168.50.10 rekor.rekor-system.svc
192.168.50.10 ctlog.ctlog-system.svc
192.168.50.10 tsa.tsa-system.svc
192.168.50.10 gettoken.default.svc
```

保存后运行 `getent hosts gettoken.default.svc`，确认第一列是预期的网关 IP。所有域名都指向同一个入口。URL 仍使用各自的域名，Kourier 根据域名转发请求。

使用 HTTP 代理时，在运行程序的终端执行下面两行，让这些域名直连。

```bash
export NO_PROXY="${NO_PROXY:+$NO_PROXY,}.svc"
export no_proxy="${no_proxy:+$no_proxy,}.svc"
```

**服务变量**。用部署账号在 Boot Lab 根目录的 Bash 终端执行 `source "${ORIGINSIGN_STORE:-$PWD/_store}/keyless/sigstore/endpoints.env"`，加载端点、TUF 路径和代理例外。`endpoints.env` 和 `root.json` 默认只允许部署账号读写。若 CLI 或 Server 由其他账号运行，按下文配置其可读的信任根和本地环境。默认端口的完整示例如下。

```bash
export REKOR_URL=http://rekor.rekor-system.svc:18080
export FULCIO_URL=http://fulcio.fulcio-system.svc:18080
export FULCIO_GRPC_URL=fulcio-grpc.fulcio-system.svc:18080
export ISSUER_URL=http://gettoken.default.svc:18080
export TUF_MIRROR=http://tuf.tuf-system.svc:18080
export TSA_URL=http://tsa.tsa-system.svc:18080
export CTLOG_URL=http://ctlog.ctlog-system.svc:18080
```

首次配置可全量导出。HTTPS 验签启动脚本需要 `FULCIO_URL`、`REKOR_URL`、`TUF_MIRROR` 和下面的 `ROOT_JSON`、`TUF_ROOT`。镜像签名用 `ISSUER_URL` 获取令牌，`TSA_URL` 和 `CTLOG_URL` 用于冒烟测试。`FULCIO_GRPC_URL` 供独立 gRPC 工具使用，当前 OriginSign 使用 Fulcio HTTP。

**TUF 信任根**。同机运行且文件可读时，直接使用安装器输出的 `ROOT_JSON` 路径。跨机时，通过可信渠道把宿主机导出的 `root.json` 复制到访问机器上。

例如，在 *访问机器* 执行下列命令。将 SSH 账号、地址和远端文件路径替换成实际值，SSH 账号需能读取导出的文件。

```bash
mkdir -p "$HOME/.originsign/keyless"
scp user@192.168.50.10:/path/to/_store/keyless/sigstore/root.json "$HOME/.originsign/keyless/root.json"
export ROOT_JSON="$HOME/.originsign/keyless/root.json"
```

`ROOT_JSON` 指向初始信任根文件。`originsign init` 要求显式传入 `--root "$ROOT_JSON"` 和 `--mirror "$TUF_MIRROR"`。

`TUF_ROOT` 指向运行账号可读写的 TUF 缓存目录，存放 TUF 镜像地址、元数据和信任材料。`endpoints.env` 根据加载它的 Bash 终端的 `$HOME` 和信任根指纹设置路径。普通用户运行 CLI 时，先用 `originsign init --mirror "$TUF_MIRROR" --root "$ROOT_JSON" --root-cache-dir "$TUF_ROOT"` 初始化，此后的签名和验签沿用同一个 `TUF_ROOT`。以 `sudo` 构建镜像时，用同一组信任根和镜像地址，为 root 初始化独立缓存。[镜像签名命令](../RISC-V-KEYLESS.md#4-构建-openeuler-镜像并签名)

省略 `--root-cache-dir` 时，`originsign init` 默认写入 `$HOME/.originsign/root`，即使 Shell 已导出 `TUF_ROOT`。后续 CLI 进程若未导出 `TUF_ROOT`，Sigstore 库会读取 `$HOME/.sigstore/root` 并可能使用公共 Sigstore 镜像。Boot Lab 的 Server 启动脚本要求设置 `TUF_MIRROR`、`ROOT_JSON` 和 `TUF_ROOT`。支持这些变量的 Server 在开启监听前自行初始化，无须提前运行 `originsign init`。从当前 Boot Lab 的 Client 源码重新构建 Server，以获得此支持。[Server 启动命令](../README.md#启动-https-验签)

Secure Boot 客机使用单独分发的 HTTPS CA。

## 3. 从访问机器测试

在配置好的访问机器上运行冒烟测试。需要 `bash`、`curl`、`jq`、`base64`、服务地址和本次部署的 `ROOT_JSON`，可以省略 `TUF_ROOT`。脚本可以单独复制运行。

```bash
bash originsign-keylessenv/check-health.sh
```

成功时输出 `SMOKE TEST PASSED`。测试会现场获取令牌并检查其声明，同时检查 HTTP 服务、TUF 根和发布的目标元数据。新部署的 Rekor 和 CTLog 可以是空树。实际签名或验签用例可直接通过 OriginSign CLI 或 Server 接口测试。

若 `getent` 查不到或查到旧 IP，检查访问机器的 `/etc/hosts`。若解析正确但连接超时或被拒绝，检查 Keyless 宿主机的监听地址、端口和防火墙。若返回 404，核对 URL 中的域名和端口。

## 状态与清理

重装时在 Keyless 宿主机执行以下命令。若要换入口，在第二条命令前指定 `GATEWAY_BIND_IP` 或 `GATEWAY_PORT`。

```bash
bash originsign-keylessenv/clean-all.sh
bash originsign-keylessenv/deploy-env.sh
```

`clean-all.sh` 会删除集群、集群内的日志数据和本次转发，保留已下载的清单和诊断日志。重装后使用新输出的 `root.json` 和缓存路径，并在访问机器上更新有变化的主机名映射和变量。

清除 `_store/` 前，用相同的 `ORIGINSIGN_STORE` 运行 `clean-all.sh`。各访问机器上手动配置的文件和缓存由当地运行账号管理。

KinD 创建失败时，节点日志保存在状态目录的 `kind-node.log`。若 `Preparing nodes` 报缺少 `Multi-User System`，且节点日志里 systemd 创建 inotify 对象时报 `Too many open files`，先检查 Docker 宿主机上有哪些旧 KinD 集群或其他进程在占用实例。用 `kind get clusters` 列出集群，确认不再使用的集群可以用 `kind delete cluster --name <集群名>` 删除。进程退出后，内核会回收它持有的 inotify 实例。
