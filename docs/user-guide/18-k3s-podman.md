# 18. Tutorial: k3s in a Podman pod on SLES 16 or SL Micro 6.2

This chapter builds a one-node Kubernetes cluster for the gateway on a
single SLES 16.0 or SUSE Linux Micro 6.2 host: k3s runs in a Podman
pod, started by systemd with Quadlet, and the gateway is deployed into
it with the Helm chart ([chapter 16](16-kubernetes.md)). At the end an agent's
ServiceAccount token calls an MCP server in the cluster through the
gateway, from the host and from outside it.

It suits a lab, a demo or an edge host that should run the cluster's
layout (the Kubernetes launcher, ServiceAccount tokens, the manifests
you will use in production) without a cluster of its own. For one host
without Kubernetes, [chapter 17](17-containers.md) runs the gateway's
pod directly; for a production cluster, chapter 16.

*Status: the k3s part of this tutorial (the pod, the node becoming
ready, the cluster's issuer, importing images) was tried with the plain
`podman` commands of step 2. The Quadlet files and the gateway on k3s
have not yet been run end to end on SLES 16 or SL Micro 6.2. The chart's
values render, and the configuration they give passes
`mcp-gateway --check`. Tell us what differs on your host.*

## What you build

```
host (SLES 16 / SL Micro 6.2)
└── Podman pod "k3s"          10.89.10.10 on the network "k3s"
    ├── publishes 6443  → k3s's API server   (kubectl, helm)
    ├── publishes 9443  → 443 of the node     (the gateway, via ServiceLB)
    └── container "k3s-server"   rancher/k3s, privileged, data on the volume k3s-data
        └── Kubernetes
            ├── mcp-gateway     the gateway's pod (gateway, OPA, policy-render)
            ├── mcp-instances   stdio servers' instances (the Kubernetes launcher)
            ├── mcp-servers     echo, an MCP server that speaks HTTP
            └── agents          the ServiceAccount demo-agent
```

- **k3s** runs as one privileged container in a pod of its own. It
  brings what the gateway needs from a cluster: Kubernetes 1.29 or later
  (the pod's sidecars), a network plugin with an embedded network policy
  controller (the NetworkPolicies of chapter 16 are enforced), a default
  StorageClass (`local-path`, for the state's volume) and ServiceLB,
  which exposes a Service of type `LoadBalancer` on the node.
- **Traefik**, k3s's ingress, is turned off. The gateway's listener
  serves TLS itself, and ServiceLB puts its Service on port 443 of the
  node, which the pod publishes as 9443 on the host. Your certificate
  reaches the agents unchanged. Not 8443: that is the port a gateway
  installed from the packages usually listens on (`http.listen`,
  chapter 3), and a pod whose port is taken does not start.
- **No identity provider** for people at first. Agents authenticate
  with the cluster's ServiceAccount tokens. For people, approvals and
  the console, add Keycloak afterwards ("People, approvals and the
  console", below).

Names used below; replace them with yours:

| Name | Here |
|---|---|
| The host's name, as agents reach it | `k3s-host.example.com` |
| The host's address | `192.0.2.10` |
| k3s | `docker.io/rancher/k3s:v1.36.6-k3s1` |
| The gateway's release | `2.1.0` (chart `deploy/helm/mcp-gateway` of the tag `v2.1.0`) |

Run everything as root: rootful Podman. k3s does not run in a rootless
pod this way.

## 1. Prepare the host

**Packages.** SLES 16, registered:

```bash
zypper install podman openssl curl tar
```

SL Micro 6.2 comes with Podman. Install what is missing with
`transactional-update`, then reboot:

```bash
transactional-update pkg install openssl curl tar
reboot
```

Check the version: Quadlet `.pod` files need Podman 5.0 or later.

```bash
podman --version
```

**cgroup v2.** k3s 1.36's kubelet refuses cgroup v1. SLES 16 and SL Micro 6.2 use v2.
Check:

```bash
stat -fc %T /sys/fs/cgroup     # cgroup2fs
```

**Kernel modules and limits.** The container cannot load modules. Load
the bridge's netfilter and overlay on the host, now and at each boot, and
raise the inotify limits, which the kubelet and the pods share with the
host. On SL Micro, `/etc` is writable outside a transaction.

```bash
cat >/etc/modules-load.d/k3s.conf <<'EOF'
br_netfilter
overlay
EOF
systemctl restart systemd-modules-load.service

cat >/etc/sysctl.d/90-k3s.conf <<'EOF'
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288
EOF
sysctl --system >/dev/null
```

**Firewall.** Where firewalld runs (SLES 16 has it by default), open
the gateway's port to agents on other hosts. Open the API server's
port only if you run `kubectl` from another host:

```bash
firewall-cmd --permanent --add-port=9443/tcp
firewall-cmd --permanent --add-port=6443/tcp       # optional
firewall-cmd --reload
```

**SELinux** stays enforcing on the host. The k3s container is
privileged, so SELinux does not separate it from the host, and the
chart's `kubernetesLauncher.selinux` stays `off`: what separates the
cluster's pods here is Kubernetes's own sandbox (chapter 16).

## 2. k3s in a Podman pod

Four Quadlet files in `/etc/containers/systemd`: a network with a fixed
address for the pod (k3s keeps its node's address across restarts),
the pod with its published ports, the volume for k3s's data, and the k3s
container.

```ini
# /etc/containers/systemd/k3s.network
[Network]
NetworkName=k3s
Subnet=10.89.10.0/24
```

```ini
# /etc/containers/systemd/k3s.pod
[Pod]
PodName=k3s
Network=k3s.network
# The API server, and the node's 443 (ServiceLB) as the host's 9443.
PublishPort=6443:6443
PublishPort=9443:443
PodmanArgs=--hostname=k3s --ip=10.89.10.10
```

```ini
# /etc/containers/systemd/k3s-data.volume
[Volume]
VolumeName=k3s-data
```

```ini
# /etc/containers/systemd/k3s-server.container
[Unit]
Description=k3s server in the Podman pod k3s

[Container]
ContainerName=k3s-server
Pod=k3s.pod
Image=docker.io/rancher/k3s:v1.36.6-k3s1
# Traefik off: ServiceLB exposes the gateway's own TLS listener.
# --tls-san: the API server's certificate names the host too.
# conntrack-max-per-core=0: kube-proxy cannot set the host's conntrack
# limit from the pod's network namespace.
Exec=server --disable=traefik --tls-san=k3s-host.example.com --tls-san=192.0.2.10 --kube-proxy-arg=conntrack-max-per-core=0
PodmanArgs=--privileged
Tmpfs=/run
Tmpfs=/var/run
Ulimit=nofile=65535:65535
Volume=k3s-data.volume:/var/lib/rancher/k3s

[Service]
Restart=always
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
```

Check what Quadlet makes of them, then start it:

```bash
/usr/lib/systemd/system-generators/podman-system-generator --dryrun | grep -E '^(ExecStart|---)'
systemctl daemon-reload
systemctl start k3s-server.service       # starts the network, the volume and the pod first
podman ps --pod
```

<details>
<summary>The same without systemd, to try it out</summary>

```bash
podman network create --subnet 10.89.10.0/24 k3s
podman pod create --name k3s --hostname k3s --network k3s --ip 10.89.10.10 \
    --publish 6443:6443 --publish 9443:443
podman volume create k3s-data
podman run -d --name k3s-server --pod k3s --privileged \
    --tmpfs /run --tmpfs /var/run --ulimit nofile=65535:65535 \
    -v k3s-data:/var/lib/rancher/k3s \
    docker.io/rancher/k3s:v1.36.6-k3s1 \
    server --disable=traefik --tls-san=k3s-host.example.com --tls-san=192.0.2.10 \
    --kube-proxy-arg=conntrack-max-per-core=0
```

Before switching to the Quadlet files, remove the pod and the network
(`podman pod rm -f k3s; podman network rm k3s`). Keep the volume: the
Quadlet volume of the same name takes it over.

</details>

The first start pulls the images and takes a minute or two. The node is
ready when:

```bash
podman exec k3s-server kubectl get nodes
# NAME   STATUS   ROLES           AGE   VERSION
# k3s    Ready    control-plane   1m    v1.36.6+k3s1
podman exec k3s-server kubectl get pods -A      # coredns, local-path-provisioner, metrics-server: Running
```

## 3. kubectl and helm on the host

`kubectl` is the k3s binary from the image: it is static, and named
`kubectl` it acts as kubectl. On SL Micro, `/usr/local` is writable
outside a transaction.

```bash
podman cp k3s-server:/bin/k3s /usr/local/bin/k3s
ln -sf k3s /usr/local/bin/kubectl
mkdir -p ~/.kube
podman exec k3s-server cat /etc/rancher/k3s/k3s.yaml >~/.kube/config
chmod 600 ~/.kube/config
export KUBECONFIG=~/.kube/config
kubectl get nodes
```

The kubeconfig names `https://127.0.0.1:6443`, the pod's published
port. For another host, copy it there and change the server to
`https://k3s-host.example.com:6443` (the `--tls-san` above).

Helm 3, from its release (`linux-arm64` on aarch64):

```bash
curl -fsSL https://get.helm.sh/helm-v3.22.1-linux-amd64.tar.gz | tar -xz -C /tmp
install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm
helm version --short
```

Check the cluster's ServiceAccount issuer. The chart's
`clusterIssuer.issuer` expects k3s's default:

```bash
kubectl get --raw /.well-known/openid-configuration; echo
# {"issuer":"https://kubernetes.default.svc.cluster.local", ...
```

## 4. The sources and the images

The chart and the test server come from the release's sources. Keep the
chart and the image of one release together:

```bash
mkdir -p ~/mcp && cd ~/mcp
curl -fsSL https://github.com/sdrahn/mcp-gateway/archive/refs/tags/v2.1.0.tar.gz | tar -xz
cd mcp-gateway-2.1.0
```

**The gateway's image.** Either way works:

- **From a registry.** An image you published (chapter 16, "The image"),
  or the one OBS builds from the packages (`packaging/container`,
  "Building in OBS"), such as
  `registry.opensuse.org/<project>/containerfile/sdrahn/mcp-gateway:2.1.0`.
  k3s pulls it; name it in the values (step 6). A private registry
  needs its credentials in k3s's `registries.yaml` or an
  `imagePullSecrets` of the chart.
- **Built and imported.** On a machine with Go, make and Podman
  (`packaging/container/README.md`), build it, then import it into
  k3s's containerd. It is never pulled:

  ```bash
  make image IMAGE=localhost/mcp-gateway:2.1.0 CONTAINER=podman VERSION=2.1.0
  podman save localhost/mcp-gateway:2.1.0 | podman exec -i k3s-server ctr images import -
  ```

  Built on another machine, send it over:
  `podman save localhost/mcp-gateway:2.1.0 | ssh root@k3s-host.example.com podman exec -i k3s-server ctr images import -`.

**The echo server**, the test server of `test/kind`, stands in for your
own MCP server that speaks HTTP. It has a tool `echo` that answers with
its text. Build it in SUSE's Go container, which needs no Go on the
host, and import it:

```bash
mkdir -p build
podman run --rm -v "$PWD":/src:Z -w /src -e CGO_ENABLED=0 -e GOTOOLCHAIN=local \
    registry.suse.com/bci/golang:1.26 go build -o build/echo ./test/kind/echo
podman build -f test/kind/echo/Containerfile --build-arg BASE=registry.suse.com/bci/bci-micro:16.0 \
    -t localhost/mcp-echo:1 build
podman save localhost/mcp-echo:1 | podman exec -i k3s-server ctr images import -
```

```bash
podman exec k3s-server crictl images | grep -E 'mcp-gateway|mcp-echo'
```

## 5. The server and the agent's account

The echo server in `mcp-servers`, reachable from the gateway's pods
only, and a ServiceAccount for the agent:

```yaml
# ~/mcp/cluster.yaml
apiVersion: v1
kind: Namespace
metadata: {name: mcp-servers}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: echo, namespace: mcp-servers}
spec:
  replicas: 1
  selector: {matchLabels: {app: echo}}
  template:
    metadata: {labels: {app: echo}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: echo
          image: localhost/mcp-echo:1
          imagePullPolicy: Never      # imported in step 4
          ports: [{name: http, containerPort: 8080}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
---
apiVersion: v1
kind: Service
metadata: {name: echo, namespace: mcp-servers}
spec:
  selector: {app: echo}
  ports: [{name: http, port: 8080, targetPort: http}]
---
# Only the gateway's pods reach the servers: no agent bypasses the policy.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: only-the-gateway, namespace: mcp-servers}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: mcp-gateway}}
          podSelector: {matchLabels: {app.kubernetes.io/name: mcp-gateway}}
---
apiVersion: v1
kind: Namespace
metadata: {name: agents}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: demo-agent, namespace: agents}
```

```bash
kubectl apply -f ~/mcp/cluster.yaml
kubectl -n mcp-servers rollout status deploy/echo
```

## 6. The gateway

**The listener's certificate**, for every name agents use: the host's
name and address from outside, the Service's name inside the cluster.
A self-signed one for the tutorial; use your CA's in production:

```bash
cd ~/mcp
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 \
    -subj /CN=k3s-host.example.com \
    -addext "subjectAltName=DNS:k3s-host.example.com,IP:192.0.2.10,DNS:mcp-gateway.mcp-gateway.svc" \
    -keyout tls.key -out tls.crt
kubectl create namespace mcp-gateway
kubectl -n mcp-gateway create secret tls mcp-gateway-tls --cert tls.crt --key tls.key
```

**The values**: the image, no identity provider for people yet, the
Service on the node's 443, the server, and the role data that lets the
agent call `echo` and nothing else:

```yaml
# ~/mcp/values-k3s.yaml
image:
  repository: localhost/mcp-gateway     # or your registry's, step 4
  tag: 2.1.0
config:
  http:
    # The cluster's ServiceAccount tokens only, for now: no identity
    # provider for people (null removes the chart's defaults).
    issuer: null
    scopes: null
    # The URL agents outside the cluster use, ending in /mcp.
    audience: https://k3s-host.example.com:9443/mcp
service:
  # ServiceLB puts it on the node's 443, which the pod publishes as 9443.
  type: LoadBalancer
  port: 443
servers:
  echo:
    name: echo
    url: http://echo.mcp-servers.svc:8080/mcp
rbac:
  version: 1
  roles:
    echoer:
      permissions:
        - {server: echo, tool: echo}
  bindings:
    users:
      "k8s:system:serviceaccount:agents:demo-agent": [echoer]
    groups: {}
```

The chart takes the launcher's `bridge_image` from `image`, and its
default pull policy `IfNotPresent` uses an imported image.

```bash
helm -n mcp-gateway upgrade --install mcp-gateway \
    ~/mcp/mcp-gateway-2.1.0/deploy/helm/mcp-gateway -f ~/mcp/values-k3s.yaml
kubectl -n mcp-gateway rollout status deploy/mcp-gateway --timeout=5m
```

**Check it.** The pod has three containers ready, and the Service has
the node's address:

```bash
kubectl -n mcp-gateway get pods,svc
# pod/mcp-gateway-…   Running, every container ready
# service/mcp-gateway   LoadBalancer   10.43.…   10.89.10.10   443:…/TCP,9464:…/TCP
kubectl -n mcp-gateway exec deploy/mcp-gateway -c gateway -- \
    mcp-gateway-admin doctor --config /etc/mcp-gateway/config/gateway.yaml
```

The doctor fails nothing. It checks the policy engine, the listener's
certificate, the cluster's issuer and its key set, the server's
address, the state volume and the instances' namespace. It may warn
that the cluster's issuer is the one people would sign in with. That
is expected while there is no identity provider for people (step 9).

## 7. An agent's first call

A token of `demo-agent` for the gateway's audience, and the MCP
handshake by hand, from the host or any machine that reaches port 9443.
Without DNS for the name, `--resolve` points it at the address:

```bash
cd ~/mcp
token=$(kubectl -n agents create token demo-agent --audience mcp-gateway --duration 10m)
url=https://k3s-host.example.com:9443/mcp/echo
mcp() {   # mcp BODY [SESSION]: one request, the answer on stdout
    curl -sS --cacert tls.crt --resolve k3s-host.example.com:9443:192.0.2.10 \
        -D headers -H "Authorization: Bearer $token" \
        -H 'Content-Type: application/json' -H 'Accept: application/json' \
        ${2:+-H "Mcp-Session-Id: $2" -H "MCP-Protocol-Version: 2025-06-18"} \
        -d "$1" "$url"
    echo
}
mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"try"}}}'
session=$(tr -d '\r' <headers | sed -n 's/^[Mm]cp-[Ss]ession-[Ii]d: //p')
mcp '{"jsonrpc":"2.0","method":"notifications/initialized"}' "$session"
mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' "$session"
mcp '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hello"}}}' "$session"
```

- `initialize` answers with `serverInfo`: the token was taken.
- `tools/list` lists `echo`.
- `tools/call` answers with `hello` in its `content`.
- The audit record names the principal and the decision:

  ```bash
  kubectl -n mcp-gateway logs deploy/mcp-gateway -c gateway | grep demo-agent
  ```

  It shows `"sub":"k8s:system:serviceaccount:agents:demo-agent"` and
  `"effect":"allow"`.

Then try what it may not do. A token without `--audience mcp-gateway`
gets 401. A ServiceAccount the role data does not bind sees no tools.
A call straight to `echo.mcp-servers.svc` from a pod in `agents` times
out, because of the NetworkPolicy.

**An agent in a pod** uses a projected token and the Service's name,
`https://mcp-gateway.mcp-gateway.svc/mcp/echo`, which the certificate
names. Chapter 16, step 5, has the pod spec. Its client must trust
`tls.crt`: mount it from a ConfigMap
(`kubectl -n agents create configmap mcp-gateway-ca --from-file=ca.crt=tls.crt`).

## 8. Stdio servers in pods of their own

The chart turns on the Kubernetes launcher (chapter 16, "Stdio servers
in pods of their own"). A server that speaks stdio names its image. The
gateway starts each instance as a pod in `mcp-instances`, with
`mcp-stdio-bridge` copied from the gateway's image. The echo server
speaks stdio too, so it can show this:

```yaml
# added to ~/mcp/values-k3s.yaml
servers:
  echo:
    name: echo
    url: http://echo.mcp-servers.svc:8080/mcp
  echo-stdio:
    name: echo-stdio
    command: [/usr/bin/echo-server, -stdio]
    image: localhost/mcp-echo:1
rbac:
  # ... as above, with one more permission for echoer:
  #   - {server: echo-stdio, tool: echo}
```

```bash
helm -n mcp-gateway upgrade mcp-gateway ~/mcp/mcp-gateway-2.1.0/deploy/helm/mcp-gateway -f ~/mcp/values-k3s.yaml
```

With `url=https://k3s-host.example.com:9443/mcp/echo-stdio`, step 7's
calls go to a new pod:

```bash
kubectl -n mcp-instances get pods,networkpolicies
```

It is gone after the idle timeout.

## 9. People, approvals and the console

For people's agents, approvals and the console, the gateway needs an
identity provider for people. This step assumes Keycloak is already
running, set up as [chapter 15](15-keycloak.md) describes: on this host
in a Podman container of its own, or on another host. Below,
`idp.example.com` and the realm `mcp` stand for yours: replace them. With
the placeholder left in, or a name the cluster cannot resolve, agents
with ServiceAccount tokens still work, but people cannot sign in, and
the console says that the gateway cannot reach its identity provider.

**The cluster must resolve and reach its name.** The gateway's pod
resolves names with the cluster's DNS (CoreDNS, `10.43.0.10`), which
asks the host's resolvers, not the host's `/etc/hosts`. A name your DNS
serves works as it is. A name that only `/etc/hosts` knows, or Keycloak
on this host under a name of its own, needs an entry in CoreDNS. k3s
reads it from the ConfigMap `coredns-custom`:

```yaml
# ~/mcp/coredns-custom.yaml: kubectl apply -f ~/mcp/coredns-custom.yaml
apiVersion: v1
kind: ConfigMap
metadata: {name: coredns-custom, namespace: kube-system}
data:
  # A server block of its own for the name: the host's address.
  idp.server: |
    idp.example.com:53 {
        hosts {
            192.0.2.10 idp.example.com
        }
    }
```

```bash
kubectl apply -f ~/mcp/coredns-custom.yaml
kubectl -n kube-system rollout restart deploy/coredns
```

From the pods, the host's address leads to the ports it publishes:
Keycloak's 443 from chapter 15.

**The certificate.** The gateway checks Keycloak's certificate
(chapter 15, `/etc/keycloak/tls/cert.pem` on the Keycloak host) against
the CAs its image trusts. What signed it decides whether it needs more:

| Keycloak's certificate | `ca.pem` below |
|---|---|
| From a public CA (Let's Encrypt and the like) | none: skip the Secret and `ca_file` |
| From your company's or your own CA | that CA's certificate, the file you install in `/etc/pki/trust/anchors` on hosts that trust it |
| Self-signed | the certificate itself: `cp /etc/keycloak/tls/cert.pem ca.pem` |

To see which it is, and to check a `ca.pem` before giving it to the
gateway, run this from the host:

```bash
openssl s_client -connect idp.example.com:443 -servername idp.example.com </dev/null 2>/dev/null |
    openssl x509 -noout -subject -issuer      # subject = issuer: self-signed
curl -sS --cacert ca.pem https://idp.example.com/realms/mcp/.well-known/openid-configuration >/dev/null && echo trusted
```

Then put the CA in a Secret, and name it for this issuer with
`ca_file` (below):

```bash
kubectl -n mcp-gateway create secret generic keycloak-ca --from-file=ca.crt=ca.pem
```

**The values.** Add them to `values-k3s.yaml`. The issuer people sign
in with is listed first, and the chart adds the cluster's ServiceAccount
issuer after it, so agents keep their tokens:

```yaml
secrets:
  - name: keycloak-ca            # with a private CA only
config:
  http:
    issuer: null
    scopes: null
    audience: https://k3s-host.example.com:9443/mcp
    issuers:
      - issuer: https://idp.example.com/realms/mcp
        ca_file: /etc/mcp-gateway/secrets/keycloak-ca/ca.crt   # with a private CA only
        scopes: [mcp]
  approvals:
    page:
      client_id: mcp-gateway-console
rbac:
  # ... as above, and who decides:
  approvers:
    default: ["remote-group:ops"]
```

With a certificate from a public CA, `http.issuer:
https://idp.example.com/realms/mcp` and `scopes: [mcp]` do the same
without `issuers`, `ca_file` or the Secret.

```bash
helm -n mcp-gateway upgrade mcp-gateway ~/mcp/mcp-gateway-2.1.0/deploy/helm/mcp-gateway -f ~/mcp/values-k3s.yaml
kubectl -n mcp-gateway rollout status deploy/mcp-gateway
kubectl -n mcp-gateway exec deploy/mcp-gateway -c gateway -- \
    mcp-gateway-admin doctor --config /etc/mcp-gateway/config/gateway.yaml
```

The doctor's identity provider checks pass for both issuers. A
`no such host` names a name CoreDNS does not know (above). `certificate
signed by unknown authority` means the CA is missing.

**Then:**

- In Keycloak, register the console's client with the redirect URI
  `https://k3s-host.example.com:9443/approvals/callback` (chapter 15).
- A permission with `require_approval: true` makes the agent's call
  wait.
- Operators decide on `https://k3s-host.example.com:9443/approvals/`
  and see the gateway on `/console/` (chapter 16, step 6; chapter 7).

## Day to day

| Task | How |
|---|---|
| Change servers or role data | Edit the values, `helm upgrade`: reloaded in place. A change to `config` rolls the pod |
| Upgrade the gateway | The new release's sources (step 4) and image, `image.tag`, `helm upgrade` with the new release's chart |
| Upgrade k3s | A newer `Image=` in `k3s-server.container` (one minor version at a time), `systemctl daemon-reload`, `systemctl restart k3s-server.service`. The cluster's state is on the volume; then copy `/bin/k3s` to the host again (step 3) |
| Logs and audit | `kubectl -n mcp-gateway logs deploy/mcp-gateway -c gateway` (`-c opa`: OPA's decisions); k3s itself: `journalctl -u k3s-server.service` |
| Back up | `systemctl stop k3s-server.service`, then `podman volume export k3s-data -o k3s-data.tar` and start it again. The volume holds the cluster's database (SQLite), its certificates, and the volumes of `local-path`, the gateway's state among them. Keep the Quadlet files, `values-k3s.yaml`, `cluster.yaml` and the certificate in Git |
| Stop and start | `systemctl stop k3s-server.service`, `systemctl start k3s-server.service`; it starts at boot (`WantedBy=multi-user.target`) |
| Remove all | `helm -n mcp-gateway uninstall mcp-gateway`; `systemctl stop k3s-server.service k3s-pod.service`; remove the four files and `podman volume rm k3s-data` |

On SL Micro, the cluster comes back with the host after the reboot that
applies a `transactional-update`. The volume is below `/var`, outside
the snapshots, so rolling back a snapshot does not roll back the
cluster.

## When something does not work

| You see | Look at |
|---|---|
| `A dependency job for k3s-server.service failed` | `systemctl status k3s-pod.service`, `journalctl -u k3s-pod.service`: `podman pod start` fails (status 125) when a published port is taken. `ss -ltnp \| grep -E ':(6443\|9443)\b'` names the program that holds it; publish another host port in `k3s.pod` (and use it in steps 6 to 9) |
| `k3s-server.service` fails at once | `journalctl -u k3s-server.service`. `kubelet is configured to not run on a host using cgroup v1`: cgroup v2 (step 1). `operation not permitted` on rlimits: the `Ulimit=` line on a host that forbids it |
| The node stays `NotReady`, pods stay `ContainerCreating` | `kubectl describe pod -n kube-system <pod>`. An image that does not pull (the host's proxy or registry access: Podman's proxy variables reach the container, containerd uses them). A missing kernel module named in `podman logs k3s-server`: add it to `/etc/modules-load.d/k3s.conf` |
| `kubectl` from the host: connection refused | `podman ps --pod`: the pod publishes 6443. The kubeconfig names `127.0.0.1:6443` |
| The gateway's pod `ErrImageNeverPull` or `ImagePullBackOff` | `podman exec k3s-server crictl images`: the imported name must equal `image.repository:image.tag` (`localhost/mcp-gateway:2.1.0`) |
| The pod is not ready | chapter 16, "When something does not work": `-c policy-render`, `-c opa`, `-c gateway` |
| `EXTERNAL-IP` of the Service stays `<pending>` | `kubectl -n kube-system get pods \| grep svclb`: ServiceLB's pod. Another Service holds the node's 443 (Traefik, if `--disable=traefik` was left out) |
| The console: `The gateway cannot reach its identity provider` | the issuer's URL in the values (not the placeholder `idp.example.com`). `lookup … on 10.43.0.10:53: no such host`: the cluster's DNS does not know the name (step 9, `coredns-custom`). `x509` errors: the CA (step 9, `ca_file`) |
| Port 9443 unreachable from other hosts | firewalld (step 1). After `firewall-cmd --reload`, Podman's port rules may be gone: `systemctl restart k3s-pod.service` |
| 401 for the agent | the token's audience (`--audience mcp-gateway`); the issuer (step 3) matches the chart's `clusterIssuer.issuer` |
| The call is denied, the tool is not listed | the binding's name, `k8s:system:serviceaccount:<namespace>:<name>`; the audit record's reason |
| A stdio server's instance does not start | `kubectl -n mcp-instances get pods`, `describe pod`: its image imported or pullable, the restricted Pod Security of the namespace |
