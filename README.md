# container-os-discovery

Discovers the base OS of every running container in a Kubernetes cluster — including distroless and scratch images that have no shell — and exposes the results as a CRD, a CLI query tool, and a Grafana dashboard.

Works by reading `/proc/<PID>/root/etc/os-release` from the host's proc filesystem via a privileged DaemonSet, so no `exec` into the container is ever needed.

![Grafana Dashboard](dashboard/grafana-dashboard.png)

---

## How it works

A DaemonSet pod runs on every node with `hostPID: true`. For each running container it:

1. Gets the container PID via `crictl inspect`
2. Reads `/host/proc/<PID>/root/etc/os-release` — the container's root filesystem as seen from the host, without entering it
3. Checks for shell binaries (`/bin/sh`, `/bin/bash`, etc.) to determine if the image is distroless
4. Falls back to image-name heuristics for digest-only refs (Chainguard, Google Distroless, common monitoring images)
5. Writes results into a `ContainerOSInfo` CRD — one object per node

A separate Prometheus exporter reads the CRD and exposes metrics. A Grafana dashboard visualises the fleet.

---

## Files

| File | Purpose |
|------|---------|
| `containeros-crd.yaml` | CRD definition (`ContainerOSInfo`) |
| `containeros-daemonset.yaml` | ServiceAccount, RBAC, DaemonSet |
| `containeros-configmap.yaml` | Discovery script + Python parser (mounted into the DaemonSet) |
| `containeros-exporter-deploy.yaml` | Prometheus exporter Deployment, Service, ServiceMonitor |
| `containeros-grafana-dashboard.json` | Grafana dashboard — import via UI or provisioning |
| `chainguard-test-pods.yaml` | Optional: test workloads (wolfi-base, busybox, nginx, python, hello-world) |
| `containeros-monitoring-stack.yaml` | Helm install reference notes (not required) |
| `query-container-os.sh` | CLI query script — pretty-prints CRD data from your terminal |

---

## Prerequisites

- A Kubernetes cluster (tested on kind)
- `kubectl` configured and pointing at your cluster
- Helm 3 (for the Grafana/Prometheus stack)

---

## Deploy

### 1. Install the CRD

```bash
kubectl apply -f containeros-crd.yaml
```

### 2. Deploy the discovery DaemonSet

```bash
kubectl apply -f containeros-configmap.yaml
kubectl apply -f containeros-daemonset.yaml
```

Watch it come up:

```bash
kubectl rollout status daemonset/container-os-discovery -n kube-system
kubectl logs -n kube-system -l app=container-os-discovery -f
```

You should see:

```
[...] Installing crictl...
[...] crictl installed: crictl version v1.29.0
[...] Using runtime socket: /host/run/containerd/containerd.sock
[...] Scanning containers...
[...] Updated CRD for node kind-control-plane — 14 containers
```

### 3. Query results from the CLI

```bash
chmod +x query-container-os.sh

# All containers
./query-container-os.sh

# Filter by namespace
./query-container-os.sh --namespace kube-system

# Distroless only
./query-container-os.sh --distroless-only

# Raw CRD
kubectl get cosinfo
kubectl get cosinfo node-kind-control-plane -o yaml
```

---

## Grafana dashboard

### Install Prometheus + Grafana via Helm

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm install prometheus prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --set grafana.adminPassword=admin \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false
```

### Deploy the exporter

```bash
kubectl apply -f containeros-exporter-deploy.yaml
```

> **Note:** The `ServiceMonitor` in this file has `release: prometheus`. If your Helm release name differs, patch it:
> ```bash
> helm list -n monitoring   # check the NAME column
> kubectl patch servicemonitor container-os-exporter -n monitoring \
>   --type=merge -p '{"metadata":{"labels":{"release":"YOUR-RELEASE-NAME"}}}'
> ```

### Verify metrics are flowing

```bash
kubectl port-forward -n kube-system svc/container-os-exporter 9092:9090 &
sleep 3
curl -s http://localhost:9092/metrics | grep container_os | head -20
kill %1
```

### Import the dashboard

```bash
kubectl port-forward -n monitoring svc/prometheus-grafana 3000:80 &
open http://localhost:3000   # admin / admin
```

In Grafana: **Dashboards → Import → Upload JSON file** → select `containeros-grafana-dashboard.json` → choose your Prometheus datasource → **Import**.

The dashboard includes:

- Stat row: total containers, distroless count, OS families, nodes scanned, time since last scan
- OS family donut chart
- Shell presence donut chart (distroless vs has shell)
- Containers per namespace bar gauge
- Full filterable inventory table
- Distroless-only table

Use the **Namespace** dropdown at the top to scope all panels to a single namespace.

---

## Optional: Chainguard test workloads

Deploy a set of Chainguard images to validate detection across distroless and shell-bearing variants:

```bash
kubectl apply -f chainguard-test-pods.yaml
kubectl get pods -n chainguard-test
```

| Pod | Image type | Expected OS | Distroless |
|-----|-----------|-------------|------------|
| `cg-wolfi-base` | Wolfi with shell | chainguard | no |
| `cg-busybox` | Wolfi + busybox | chainguard | no |
| `cg-nginx` | Wolfi, no shell | chainguard | yes |
| `cg-python` | Wolfi, no shell | chainguard | yes |
| `cg-hello` | Static Go binary | chainguard | yes |

---

## Update intervals

| Component | Interval | Configurable |
|-----------|----------|-------------|
| DaemonSet node scan | 120s | `INTERVAL` env var in DaemonSet |
| Exporter metric cache | 60s | `SCRAPE_INTERVAL` env var in exporter Deployment |
| Prometheus scrape | 30s | `interval` in ServiceMonitor |
| Grafana auto-refresh | 30s | Dashboard settings |

Worst-case end-to-end latency from container start to Grafana: ~3 minutes.

To tighten this, lower `INTERVAL` to `30` in the DaemonSet and `SCRAPE_INTERVAL` to `30` in the exporter.

---

## OS detection methods

| Method | How | When used |
|--------|-----|-----------|
| `os-release` | Reads `/proc/<PID>/root/etc/os-release` or `/usr/lib/os-release` | Most images including distroless |
| `image-name-heuristic` | Parses image name/tag for known base patterns | Digest-only refs, scratch images |

The `method` field on each container in the CRD and in Grafana tells you which was used. `os-release` is authoritative; `image-name-heuristic` is a best-effort guess.

---

## Security and compliance

### Why this approach is the only viable option

The fundamental problem with distroless and scratch containers is that they are intentionally built without the tools you would normally use to inspect them. There is no shell to `exec` into, no package manager to query, no `cat` binary to read files with. Standard approaches fail completely:

| Approach | Works on normal images | Works on distroless | Works on scratch |
|----------|----------------------|--------------------|--------------------|
| `kubectl exec -- cat /etc/os-release` | yes | no — no shell | no — no shell |
| `kubectl exec -- /bin/sh` | yes | no — no shell | no — no filesystem |
| Image label inspection | sometimes | only if builder set labels | no |
| OCI manifest annotations | sometimes | only if builder set them | no |
| **`/proc/<PID>/root` via hostPID** | **yes** | **yes** | **yes** |

The `/proc/<PID>/root` path is a kernel-level view of a container's root filesystem as seen from the host. It exists regardless of what is or isn't inside the container — the kernel maintains it as long as the process is running. Reading a file through it requires no cooperation from the container whatsoever. It is the only mechanism that works universally across all image types.

This is not a workaround or a hack. It is the same mechanism used by `nsenter`, `runc`, and the container runtime itself when it needs to interact with a container's filesystem during startup and teardown.

### Permissions required and why they are justified

The DaemonSet requests three elevated permissions:

**`hostPID: true`** — allows the pod to see all processes on the node, not just its own. Without this, `/proc` only contains the DaemonSet's own process tree and target container PIDs are invisible. This is the same permission used by monitoring agents like Datadog, Falco, and Sysdig.

**`privileged: true`** — required to access another container's mount namespace via `/proc/<PID>/root`. Without it the kernel returns a permission denied error when crossing namespace boundaries. This is the same permission used by CNI plugins, CSI drivers, and node-level log collectors already running in `kube-system`.

**Host `/proc` mounted read-only** — the mount is explicitly `readOnly: true`. The DaemonSet can read from `/proc` but cannot write to it. No process state on the host can be modified through this mount.

These permissions are significant and should be reviewed by your security team before production deployment. However they are not exceptional — every Kubernetes cluster already runs multiple pods in `kube-system` with equivalent or greater privileges (`kube-proxy`, CNI plugins, the container runtime shim itself). The DaemonSet fits within the established trust boundary of node-level infrastructure components.

### What the DaemonSet does and does not do

It **does**:
- Read `/etc/os-release` from container filesystems via `/proc`
- Check for the presence of shell binaries to determine distroless status
- Call `crictl` to list running containers and resolve PIDs and pod metadata
- Write discovery results to `ContainerOSInfo` CRD objects

It **does not**:
- Execute any code inside workload containers
- Modify any container filesystem or process
- Access secrets, environment variables, or application data
- Make any network connections outside the cluster
- Require any permissions on workload namespaces

### Why knowing your Chainguard coverage matters

Chainguard images are built on [Wolfi](https://wolfi.dev), a security-first Linux distribution designed specifically for containers. They ship with no shell, no package manager, minimal attack surface, and daily CVE patching. Knowing which of your workloads run on Chainguard images versus an arbitrary upstream base is directly actionable security intelligence.

**CVE exposure.** A container running a Chainguard image has a substantially smaller set of installed packages than a general-purpose Debian or Ubuntu base, which means a smaller set of potential CVEs. Understanding your fleet distribution tells you where your residual CVE risk is concentrated.

**Incident response.** When a CVE is disclosed in a base OS package (OpenSSL, glibc, zlib), you need to know within minutes which containers are affected. Without OS-level visibility you are either scanning every image manifest individually or guessing based on image names — neither of which works for digest-only references. With this tool you have a continuously updated inventory queryable in Prometheus in seconds.

**Compliance evidence.** Frameworks including SLSA, NIST SP 800-190, and CIS Kubernetes Benchmark require demonstrable knowledge of the software supply chain for running workloads. A `ContainerOSInfo` CRD per node with timestamps is auditable evidence that you are actively tracking base OS provenance, not just asserting it at deploy time.

**Migration tracking.** If you are migrating workloads from general-purpose base images to Chainguard or other hardened bases, the OS family breakdown in the Grafana dashboard gives you a live migration progress indicator — the `wolfi` slice grows as teams update their images, without any manual tracking.

**The `unknown` category is a finding, not a gap.** Containers that remain `unknown` after both `os-release` inspection and image-name heuristics are images with no detectable OS identity — opaque digest references with no labels, no `/etc/os-release`, and no recognisable name. These are the highest-risk category: you cannot assess their CVE exposure without pulling and scanning the image manifest out-of-band. The tool surfaces them explicitly so they can be prioritised for review.

### Recommended hardening before production use

1. **Restrict CRD read access.** The `ContainerOSInfo` objects contain your full container inventory including image digests and kernel versions. Add an RBAC rule so only the monitoring ServiceAccount can read them.

2. **Pin to a specific image digest.** Replace `alpine/k8s:1.29.2` in the DaemonSet with a digest-pinned reference so the discovery agent itself is a known, auditable image.

3. **Enable Pod Security Admission.** The DaemonSet runs in `kube-system` which requires `privileged` policy. Ensure all other namespaces are set to `baseline` or `restricted` so workload pods cannot request `hostPID` themselves.

4. **Audit the ServiceAccount.** The `container-os-discovery` ServiceAccount has `get/list` on `containerosinfos` and `pods`. Review this RBAC periodically to confirm no additional permissions have been added.

5. **Treat the Grafana dashboard as sensitive.** It exposes your full container inventory. Restrict dashboard access to your security and platform teams.

---

## Troubleshooting

**DaemonSet stuck in `RunContainerError`**

The most common cause in kind is a stale containerd snapshot. Clean it up:

```bash
docker exec kind-control-plane \
  ctr --namespace k8s.io snapshots rm discovery 2>/dev/null || true
kubectl delete daemonset container-os-discovery -n kube-system
kubectl apply -f containeros-daemonset.yaml
```

**Discovery fails silently (`Discovery failed, retrying`)**

Check the logs for the actual error:

```bash
POD=$(kubectl get pod -n kube-system -l app=container-os-discovery \
  -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n kube-system $POD -- bash -c '
  find /host/run -name "*.sock" -type s 2>/dev/null
  crictl --version 2>&1
'
```

**Grafana shows no data**

1. Confirm metrics are being served: `curl http://localhost:9092/metrics`
2. Confirm Prometheus has the target: open Prometheus UI → Status → Targets → look for `container-os-exporter`
3. Confirm the `ServiceMonitor` `release` label matches your Helm release name

**Many containers show `os_id="unknown"`**

These are digest-only image refs with no recognisable name. The exporter attempts OCI label inspection first, then name heuristics. Images from `quay.io/prometheus` (Alertmanager, Prometheus itself, config-reloader) should resolve to `debian` via heuristics. Truly opaque digests will remain unknown — this is itself useful security information.
