# Zot registry

Minimal single-node Zot registry for a bare-metal Open Factory install. It serves the four Open Factory images at `registry.example.com` from a `local-path` volume. This is not a highly available setup.

## Prerequisites

- Point the DNS name `registry.example.com` at the node. cert-manager needs it to solve the ACME challenge.
- Install cert-manager and a `ClusterIssuer` named `letsencrypt-prod`.
- Install Traefik with the `traefik` ingress class.
- Replace the pinned Zot tag in `zot.yaml` with the release you verified.

## Deploy

1. Create the namespace and the htpasswd Secret. Do not commit the htpasswd file.

   ```bash
   kubectl create namespace zot    # skip if it already exists
   htpasswd -Bbn factory-bot "$REGISTRY_PASSWORD" > htpasswd
   kubectl -n zot create secret generic zot-htpasswd --from-file=htpasswd=./htpasswd
   kubectl apply -f zot.yaml
   ```

2. Wait for the rollout and check the API. `/v2/` requires authentication, so the manifests probe `/livez` and `/readyz` instead.

   ```bash
   kubectl -n zot rollout status deployment/zot
   curl -fsS -u factory-bot:"$REGISTRY_PASSWORD" https://registry.example.com/v2/
   ```

3. Create the pull secret in both namespaces. Reference `zot-pull-secret` in `imagePullSecrets`.

   ```bash
   for ns in openfactory openfactory-sandboxes; do
     kubectl -n "$ns" create secret docker-registry zot-pull-secret \
       --docker-server=registry.example.com \
       --docker-username=factory-bot \
       --docker-password="$REGISTRY_PASSWORD"
   done
   ```

## Mirror the images

Copy all four images, including their multi-arch indexes:

```bash
for name in openfactory sandbox tool-claude tool-codex; do
  skopeo copy --all \
    --dest-creds factory-bot:"$REGISTRY_PASSWORD" \
    "docker://ghcr.io/openfactory-org/$name:0.1.0" \
    "docker://registry.example.com/openfactory/$name:0.1.0"
done
```

Pin the digests in the Open Factory values after the first copy, and use the digest instead of the tag where the setting allows it. Run Zot garbage collection after you delete tags; see [Zot's documentation](https://zotregistry.dev/) for the command and schedule. This setup does not scan images. Every htpasswd user can push unless you add a Zot access-control policy, so keep the htpasswd file small.

## Related

- [Bare-metal install](../../../docs/self-hosting/bare-metal.md)
- [Private registries](../../../docs/self-hosting/private-registries.md)
