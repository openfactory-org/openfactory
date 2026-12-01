# Bare-metal install on k3s

Use this runbook for one Open Factory install on one Linux machine that you control. It covers a single k3s server, one Open Factory replica, SQLite, the local `file://` object store, Calico network policy and a private Zot registry. Choose it for a small team, a lab or an isolated network.

Do not use it for high availability, more than one replica, an S3-compatible API or tenants that need separate failure domains. Use [Kubernetes](kubernetes.md) with PostgreSQL and S3 for those. There is no failover here: if the machine stops, the control plane stops.

## What you need

| Item | Requirement |
|---|---|
| Server node | One Linux node, 4 vCPU, 8 GiB RAM, 250 GiB free disk. The Open Factory claim takes 50 GiB and the Zot claim 100 GiB. |
| Sandbox nodes | Optional. Linux, same architecture as the server, tainted `openfactory.dev/sandbox=true:NoSchedule`. |
| Address | A static public IPv4 address. A records for `factories.example.com` and `registry.example.com`. |
| Ports | Inbound TCP 80 and 443. Outbound TCP 443 to forges, registries and model providers. |
| Time | NTP through `chrony` or `systemd-timesyncd`. Keep the clock within one second. |
| Pod network | `192.168.0.0/16`, which must not overlap the node network, a VPN or a router. |
| Service network | `10.43.0.0/16`, which must not overlap the node network either. |
| CNI | Calico with NetworkPolicy enforcement. |
| Registry | Zot at `registry.example.com`, with TLS and a pull secret. |
| Certificates | cert-manager with an ACME issuer for the two DNS names. |
| Images | The four Open Factory images, tag `0.1.0`. |

The node needs `iptables`, `ip6tables` and the `owner` match, because the sandbox egress lock uses them. Keep the kernel and the container runtime at the versions that your distribution supports.

## Prepare k3s

Install k3s with flannel and the k3s network policy controller disabled. Calico replaces both. Keep the packaged Traefik and ServiceLB: this install uses them for ingress and for the node IP.

```bash
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_EXEC="server \
    --flannel-backend=none \
    --disable-network-policy \
    --cluster-cidr=192.168.0.0/16 \
    --service-cidr=10.43.0.0/16 \
    --tls-san=factories.example.com \
    --write-kubeconfig-mode=640" sh -
```

Check the node with `sudo k3s kubectl get nodes` and the server flags with `sudo systemctl cat k3s`.

The CIDRs must not overlap the node network, a VPN range or each other. A later change needs a rebuild, so pick the ranges before the first start. Keep `--flannel-backend=none` and `--disable-network-policy` for the life of the cluster.

k3s keeps its own cluster state in `/var/lib/rancher/k3s/server/db`. Open Factory keeps its SQLite database and objects in `/var/lib/openfactory` on a PersistentVolumeClaim. These are two separate stores. Back up both, and do not treat a k3s snapshot as an Open Factory backup.

To add a sandbox node, join it with the k3s token, label it `openfactory.dev/sandbox=true`, and taint it with `openfactory.dev/sandbox=true:NoSchedule`. Then uncomment the matching `nodeSelector` and `tolerations` in the `sandbox.podTemplate` of the values file. Without a separate node, sandboxes run next to the server.

## Install Calico

Install the Tigera operator at a pinned release. The example uses `v3.30.3`; check the Calico release notes and pin the version that you verified.

```bash
export CALICO_VERSION=v3.30.3
kubectl create -f "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/tigera-operator.yaml"
```

Create the installation from the pinned manifests. They use the pool `192.168.0.0/16`; confirm that this equals `--cluster-cidr` before you apply them.

```bash
kubectl create -f "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/custom-resources.yaml"
kubectl get tigerastatus
```

`kubectl get tigerastatus` must show `Available` for `calico` and `ippool`. Do not continue while a component is degraded: the NetworkPolicy probe fails, and restricted runs cannot start safely.

## Sandbox namespace and Pod Security

Create the sandbox namespace and allow the privileged profile. The `egress-lock` init container needs `NET_ADMIN` to install the iptables rule.

```bash
kubectl create namespace openfactory-sandboxes
kubectl label namespace openfactory-sandboxes \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
```

Keep this namespace dedicated to Open Factory sandboxes. Do not run other workloads there, and do not give users permission to create Pods in it. The chart's Role limits the server to Jobs, Pods, their logs and events, and NetworkPolicies in this namespace. The privileged label applies to every Pod in the namespace, so a wider Role would let a tenant escape the sandbox boundary.

The values file sets `sandbox.createNamespace: false`, so create the namespace before the install. You then own the labels, and a chart upgrade cannot replace them.

## Install Zot

Follow [the Zot install for bare metal](../../deploy/baremetal/zot/README.md). It creates the registry, its TLS certificate and its credentials. Then complete these steps.

1. Make `registry.example.com` resolve to the registry and serve a certificate that the nodes trust. If Zot uses a private CA, set `configs.registry.example.com.tls.ca_file` in `/etc/rancher/k3s/registries.yaml`, then restart k3s.

2. Create the pull secret in both namespaces. Both are required: the server pulls its own image, and the kubelet pulls sandbox and tool images in the sandbox namespace.

   ```bash
   kubectl create namespace openfactory --dry-run=client -o yaml | kubectl apply -f -
   for ns in openfactory openfactory-sandboxes; do
     kubectl -n "$ns" create secret docker-registry zot-pull-secret \
       --docker-server=registry.example.com \
       --docker-username='<zot-user>' \
       --docker-password='<zot-password>'
   done
   ```

3. Mirror the four images with the same tag:

   ```bash
   for name in openfactory sandbox tool-claude tool-codex; do
     skopeo copy --all \
       --dest-creds "<zot-user>:<zot-password>" \
       "docker://ghcr.io/openfactory-org/${name}:0.1.0" \
       "docker://registry.example.com/openfactory/${name}:0.1.0"
   done
   ```

4. Reference the secret as `imagePullSecrets: [zot-pull-secret]` at the top level and in `sandbox.podTemplate`. Set every image in the values file to the mirrored name and tag `0.1.0`. If your Zot project uses another path, change it there too.

## Install cert-manager and expose the server

Install cert-manager at a pinned release. Check the release page and pin the version that you verified.

```bash
export CERT_MANAGER_VERSION=v1.16.3
kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
```

Create a `ClusterIssuer`. Replace the address with one that you monitor.

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ops@example.com
    privateKeySecretRef:
      name: letsencrypt-prod-account-key
    solvers:
      - http01:
          ingress:
            class: traefik
EOF
```

The chart creates the Ingress. k3s serves it through the packaged Traefik and ServiceLB. In `deploy/baremetal/values.yaml`, set `ingress.enabled: true`, `ingress.className: traefik`, and the annotation `cert-manager.io/cluster-issuer: letsencrypt-prod`. Set `ingress.hosts` to `factories.example.com` with path `/`, and `ingress.tls` to `secretName: openfactory-tls` for the same host.

Traefik forwards WebSocket upgrades, so do not strip the `Upgrade` and `Connection` headers on the ingress path. `/api/v1/workers/connect` holds a long-lived WebSocket, and MCP sessions can stay idle for minutes. Raise the Traefik entrypoint read and idle timeouts above the worker heartbeat and the idle MCP time (for example to 300s) with a `HelmChartConfig` for the packaged Traefik chart in `kube-system`. The default 60s read timeout is too short for some idle connections.

Set `server.publicURL: https://factories.example.com`. Leave `server.internalURL` empty: sandboxes then use the in-cluster Service, and the chart's control-plane NetworkPolicy selector matches the server Pods.

## Create the secrets

The `openfactory` namespace exists from the Zot step. The secrets must exist before the first start.

Create the master key and the object-store signing key in one Secret. The chart loads every `OF_*` key from `existingSecret`.

```bash
OF_SECRET_KEY="$(openssl rand -base64 32)"
OF_OBJECT_STORE_SIGNING_KEY="$(openssl rand -hex 32)"
kubectl -n openfactory create secret generic openfactory-env \
  --from-literal=OF_SECRET_KEY="$OF_SECRET_KEY" \
  --from-literal=OF_OBJECT_STORE_SIGNING_KEY="$OF_OBJECT_STORE_SIGNING_KEY"
```

`OF_SECRET_KEY` encrypts stored secrets and signs sessions. If you lose it, the stored secrets cannot be recovered. The signing key must stay stable, or presigned links to local objects stop working. Back up this Secret, and keep it out of the repository.

The chart reads these Secrets but does not watch them. After you change one, restart the server:

```bash
kubectl -n openfactory rollout restart statefulset/openfactory
```

Create the OIDC client secret. Register `https://factories.example.com/auth/oidc/callback` with the identity provider. Set `oidc.enabled: true`, `oidc.issuer` and `oidc.clientID` in the values file.

```bash
kubectl -n openfactory create secret generic openfactory-oidc \
  --from-literal=client-secret='<oidc-client-secret>'
```

Store the model credential as a team secret, not as a Kubernetes Secret. It belongs to the team and is encrypted with the master key. Use `OPENAI_API_KEY` with `--type openai_api_key` for Codex, and see [Harnesses](../harnesses.md) for the credential types.

```bash
export OF_SERVER=https://factories.example.com
export OF_API_KEY='<admin-api-key>'
printf '%s' '<model-api-key>' | openfactory secret set ANTHROPIC_API_KEY --type anthropic_api_key
```

## Install Open Factory

Install the chart with [the bare-metal values file](../../deploy/baremetal/values.yaml). It sets SQLite on the `local-path` class with a 50Gi claim, the `file://` object store on the same volume, one replica, Calico-backed network policy and the sandbox pod template. Confirm `database.sqlite.persistence.size: 50Gi`, `database.sqlite.persistence.storageClass: local-path`, and an empty `objectStore.url`. Keep `sandbox.k8s.egressProxy.lock: iptables` and `sandbox.k8s.networkPolicy.enforcement: require`, and leave `sandbox.k8s.runAsUser` empty so the default numeric user applies.

```bash
helm upgrade --install openfactory deploy/helm/openfactory \
  --namespace openfactory \
  -f deploy/baremetal/values.yaml
```

The values file names the two Secrets. `helm upgrade --install` makes the command safe to run again.

Wait for the server, then create the first team, admin and API key. The bootstrap endpoint works once and is unauthenticated:

```bash
kubectl -n openfactory rollout status statefulset/openfactory --timeout=10m
kubectl -n openfactory port-forward svc/openfactory 8080:80
curl -sS -X POST http://localhost:8080/api/v1/bootstrap \
  -H 'Content-Type: application/json' \
  -d '{"team_name":"Acme","admin_email":"admin@example.com","admin_name":"Admin"}'
```

Run the bootstrap immediately, before you expose the host. Store the API key from the response: it is shown once. Follow [Bootstrap the first admin](../security.md#bootstrap-the-first-admin).

## Verify the install

1. Check the Pod and the startup log. The preflight checks RBAC, lists Jobs and Pods in the sandbox namespace, and runs the probe. The probe must log `enforced` at info level.

   ```bash
   kubectl -n openfactory get pods
   kubectl -n openfactory logs statefulset/openfactory --tail=300 | grep -Ei 'preflight|network policy|sandbox|enforced'
   ```

   `not_enforced` means that the policy objects exist but have no effect. Do not start restricted runs until the probe passes.

2. Run one restricted policy end to end. Apply a factory whose factory or agent scope has `networkPolicy.extends: [builtin/package-registries@^1]`, start a work item, and check the run:

   ```bash
   openfactory run get <run-id>
   curl -fsS -H "Authorization: Bearer $OF_API_KEY" \
     "$OF_SERVER/api/v1/runs/<run-id>/diagnostics"
   ```

   The run must reach a completed stage. A host outside the policy must return `Open Factory network policy blocked access to <host>`, and the diagnostics must show `network/egress_blocked` for it.

3. Check an artifact end to end. List the artifacts, take one presigned URL, and download it with `curl`. The bytes must match what the sandbox uploaded:

   ```bash
   curl -fsS -H "Authorization: Bearer $OF_API_KEY" \
     "$OF_SERVER/api/v1/runs/<run-id>/artifacts"
   curl -fsS -o artifact.bin '<presigned-url>'
   ```

4. Restart the server and follow up on a run. A restart must not lose the database, the objects or the master key. A succeeded run continues in a live session, or the server restores it from its snapshot; an error about a missing snapshot is not correct.

   ```bash
   kubectl -n openfactory rollout restart statefulset/openfactory
   kubectl -n openfactory rollout status statefulset/openfactory --timeout=10m
   openfactory run followup <run-id> "Report the current status."
   ```

## Back up and restore

A consistent backup needs a stopped server. SQLite and the `file://` objects share one volume, so a copy while the server writes can mix an old database with new objects. Plan a maintenance window: expect 15 to 45 minutes of downtime for a small install, mostly copy time.

1. Stop the server. The k3s local-path provisioner stores the volume on the node, so read it from there.

   ```bash
   kubectl -n openfactory scale statefulset/openfactory --replicas=0
   kubectl -n openfactory wait --for=delete pod/openfactory-0 --timeout=180s
   PV=$(kubectl -n openfactory get pvc data-openfactory-0 -o jsonpath='{.spec.volumeName}')
   sudo tar czf openfactory-data.tgz -C "/var/lib/rancher/k3s/storage/${PV}_openfactory_data-openfactory-0" .
   ```

2. Back up both Secrets and the k3s datastore:

   ```bash
   kubectl -n openfactory get secret openfactory-env -o yaml > openfactory-env.secret.yaml
   kubectl -n openfactory get secret openfactory-oidc -o yaml > openfactory-oidc.secret.yaml

   sudo systemctl stop k3s
   sudo tar czf k3s-server.tgz -C /var/lib/rancher/k3s server/db server/token
   sudo systemctl start k3s
   ```

Copy the two archives and the two Secret files off the machine. A backup on the same disk does not survive a disk or node failure. Treat the Secret files as credentials: encrypt them and restrict access.

Restore into the same release and the same image tag. A newer binary can migrate an older schema; an older binary cannot open a newer one.

1. If the cluster is lost, restore k3s first: stop k3s, unpack `k3s-server.tgz` into `/var/lib/rancher/k3s`, start k3s, and wait for the node.
2. Scale the server to zero and unpack the volume into the same directory:

   ```bash
   kubectl -n openfactory scale statefulset/openfactory --replicas=0
   kubectl -n openfactory wait --for=delete pod/openfactory-0 --timeout=180s
   PV=$(kubectl -n openfactory get pvc data-openfactory-0 -o jsonpath='{.spec.volumeName}')
   sudo tar xzf openfactory-data.tgz -C "/var/lib/rancher/k3s/storage/${PV}_openfactory_data-openfactory-0"
   ```

3. Apply the two Secrets, then scale the StatefulSet back to one:

   ```bash
   kubectl apply -f openfactory-env.secret.yaml
   kubectl apply -f openfactory-oidc.secret.yaml
   kubectl -n openfactory scale statefulset/openfactory --replicas=1
   kubectl -n openfactory rollout status statefulset/openfactory --timeout=10m
   ```

4. Check the restore: `/readyz` returns 200, you can sign in, an old run shows its artifacts, `openfactory secret list` shows the expected names, and a follow-up on an old run continues it.

## Upgrade

An upgrade restarts the only server Pod, so the API and dashboard are unavailable for a short time. Sandboxes keep running, and their runners reconnect after the restart. Expect one to three minutes plus migration time. This install has no rolling upgrade and no fallback replica.

1. Read the release notes for the target version.
2. Back up the volume, both Secrets and the k3s datastore as described above.
3. Pin all four images to the same tag in `deploy/baremetal/values.yaml`. Set `image.tag` and the sandbox, runner and tool images together. Do not mix tags.
4. Upgrade:

   ```bash
   helm upgrade --install openfactory deploy/helm/openfactory \
     --namespace openfactory \
     -f deploy/baremetal/values.yaml
   kubectl -n openfactory rollout status statefulset/openfactory --timeout=10m
   ```

5. Check the server log for migration errors, then follow up on a run that was active before the upgrade. See [Upgrading](upgrading.md).

## Limits of this install

| Limit | Effect | Mitigation |
|---|---|---|
| No high availability | The node or the server Pod is a single point of failure. | Keep a tested backup and a rebuild procedure. Move to PostgreSQL and multiple nodes for HA. |
| Local volume node affinity | The 50Gi claim is bound to one node. The server Pod cannot move to another node. | Pin the server with `nodeSelector`, or use a single node. |
| No S3 API | Clients and sandboxes use presigned `file://` URLs from the server. There is no bucket endpoint. | Use S3 or another object store if other systems must read run data directly. |
| Single writer | SQLite allows exactly one server replica. The chart refuses more. | Use PostgreSQL mode for more replicas. |
| Privileged sandbox namespace | Any Pod in `openfactory-sandboxes` can request `NET_ADMIN`. | Keep the namespace dedicated and its RBAC narrow. |
| ServiceLB node IP | Ingress is reachable on the node IP, not on a floating address. | Use a static IP and DNS. Add a real load balancer for failover. |

## Troubleshooting

### Image pull fails

The Pod shows `ErrImagePull` or `ImagePullBackOff`, and the run ends with `image_pull`.

```bash
kubectl -n openfactory-sandboxes describe pod <pod> | sed -n '/Events/,$p'
```

Check that the secret exists in both namespaces, that `sandbox.podTemplate` lists `imagePullSecrets: [zot-pull-secret]`, and that the node trusts the Zot certificate. Test the registry from the node with `curl https://registry.example.com/v2/`. A missing trust anchor gives `x509: certificate signed by unknown authority` in the Pod events.

### The probe logs `not_enforced`

Calico is not enforcing policy, or the cluster still runs the k3s controller.

```bash
kubectl get tigerastatus
sudo systemctl cat k3s | grep ExecStart
```

The k3s server flags must contain `--flannel-backend=none` and `--disable-network-policy`. The Calico `Installation` pool CIDR must equal `--cluster-cidr`. If you changed either, rebuild the cluster; a live edit does not move existing Pod IPs. After Calico is healthy, restart the server so the probe runs again. Do not set `sandbox.k8s.allowUnenforcedNetworkPolicy: true` to get past this error.

### `egress-lock` fails with a permission error

The init container cannot change iptables. Read its log:

```bash
kubectl -n openfactory-sandboxes logs <pod> -c egress-lock
```

The namespace must have `pod-security.kubernetes.io/enforce=privileged`, and the sidecar image must contain `sh`, `grep`, `iptables` and `ip6tables`. Do not set `sandbox.k8s.egressProxy.lock: none` to silence the error: that reopens direct connections to ports 80 and 443.

### 502 or repeated WebSocket disconnects

A 502 from Traefik means that the server is not ready or the Service has no endpoints.

```bash
kubectl -n openfactory get endpoints openfactory
kubectl -n openfactory logs statefulset/openfactory --tail=100
```

A worker that logs `worker connection lost; reconnecting` cannot keep the WebSocket open. Confirm that `OF_PUBLIC_URL` is the external HTTPS URL, that Traefik forwards `Upgrade` and `Connection`, and that its read and idle timeouts exceed the heartbeat interval. A proxy that rewrites the connect request also fails; see [Worker does not connect](../troubleshooting.md#worker-does-not-connect).

### The SQLite volume cannot be scheduled

The server Pod stays `Pending`, and the PVC event says that the volume is bound to another node.

```bash
kubectl -n openfactory describe pvc data-openfactory-0
```

The `local-path` provisioner creates a node-local volume. Pin the server to that node with `server.nodeSelector`, or run a single node. Do not delete the PVC to force a reschedule: that deletes the database and the objects. Restore from backup instead.

## Related pages

- [Self-hosting overview](README.md)
- [Kubernetes](kubernetes.md)
- [Network policy](network-policy.md)
- [Object storage](object-storage.md)
- [Upgrading](upgrading.md)
- [Troubleshooting](../troubleshooting.md)
