# Bare-metal install values

This values file installs Open Factory on a single k3s server. It is the
single-server, no-HA path: one server replica, SQLite and the `file://` object
store on one 50Gi local-path volume, with Traefik ingress. A node failure means
downtime; use the PostgreSQL and S3 path in the Kubernetes guide for HA.

`deploy/baremetal/bootstrap.sh` prepares k3s and Calico. Run it first.

Create the `openfactory` and `openfactory-sandboxes` namespaces, and the
`openfactory-env` and `openfactory-oidc` Secrets, before the install.
[Bare metal](../../docs/self-hosting/bare-metal.md) has the commands. Then
replace these placeholders in `values.yaml`:

- `registry.example.com`: the Zot registry host, in all four image names.
- `factories.example.com`: your public domain, in `server.publicURL` and `ingress`.
- `https://sso.example.com`, the OIDC client ID and the client secret: your identity provider.
- `0.1.0`: the tag of the images in your registry, matching the chart appVersion.
- `letsencrypt-prod`: your cert-manager ClusterIssuer.
- `zot-pull-secret`: the image pull Secret, in the release and sandbox namespaces.
- `openfactory-env` and `openfactory-oidc`: the Secret names, if you use others.

Allow the `egress-lock` init container to use `NET_ADMIN` on the sandbox
namespace:

```bash
kubectl label namespace openfactory-sandboxes \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged \
  --overwrite
```

Install:

```bash
helm upgrade --install openfactory deploy/helm/openfactory \
  --namespace openfactory \
  -f deploy/baremetal/values.yaml
```

Back up the `openfactory-env` Secret and the data PVC.
See [Bare metal](../../docs/self-hosting/bare-metal.md) and
[Kubernetes](../../docs/self-hosting/kubernetes.md).
