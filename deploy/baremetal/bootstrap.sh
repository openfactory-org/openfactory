#!/bin/sh
# Prepare a k3s host for Open Factory: install k3s with Flannel disabled,
# install Calico and optionally cert-manager, and create the sandbox namespace
# with privileged Pod Security Admission labels. The script does not install
# Open Factory, create Secrets or delete resources.
#
#   sudo sh deploy/baremetal/bootstrap.sh
#
# Settings (environment variables):
#   K3S_VERSION            k3s version, for example v1.30.2+k3s1. Empty (the
#                          default) uses the installer's default.
#   CALICO_VERSION         Calico version. Default: v3.30.3.
#   CERT_MANAGER_VERSION   cert-manager version. Default: v1.16.3.
#   SANDBOX_NAMESPACE      Namespace for sandbox Pods. Default: openfactory-sandboxes.
#   CLUSTER_CIDR           Pod CIDR for k3s and Calico. Default: 192.168.0.0/16.
#   SERVICE_CIDR           Service CIDR for k3s. Default: 10.43.0.0/16.
#   INSTALL_CERT_MANAGER   1 installs cert-manager; 0 skips it. Default: 1.
#
# The script refuses to run when an existing k3s config enables Flannel or when
# an existing CNI other than Calico is present. It never deletes a cluster
# resource. A second run changes nothing and exits 0.
#
# Needs: root or sudo, curl, sha256sum, and kubectl or k3s. k3s provides kubectl.

set -eu

case ${1:-} in
-h | --help)
	sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
	exit 0
	;;
'') ;;
*)
	printf 'error: unknown argument: %s (try --help)\n' "$1" >&2
	exit 1
	;;
esac

K3S_VERSION="${K3S_VERSION:-}"
CALICO_VERSION="${CALICO_VERSION:-v3.30.3}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.16.3}"
SANDBOX_NAMESPACE="${SANDBOX_NAMESPACE:-openfactory-sandboxes}"
CLUSTER_CIDR="${CLUSTER_CIDR:-192.168.0.0/16}"
SERVICE_CIDR="${SERVICE_CIDR:-10.43.0.0/16}"
INSTALL_CERT_MANAGER="${INSTALL_CERT_MANAGER:-1}"

if [ "$(id -u)" -eq 0 ]; then
	SUDO=
elif command -v sudo >/dev/null 2>&1; then
	SUDO=sudo
else
	echo "error: run as root, or install sudo and run again" >&2
	exit 1
fi

as_root() {
	if [ -n "$SUDO" ]; then
		"$SUDO" "$@"
	else
		"$@"
	fi
}

if ! as_root true; then
	echo "error: cannot run commands as root; check sudo access" >&2
	exit 1
fi

require_cmd() {
	if ! command -v "$1" >/dev/null 2>&1; then
		echo "error: $1 is required" >&2
		exit 1
	fi
}

require_cmd curl
require_cmd sha256sum

valid_cidr() {
	case "$1" in
	'' | *[!0-9./]*) return 1 ;;
	esac
	return 0
}

if ! valid_cidr "$CLUSTER_CIDR"; then
	echo "error: CLUSTER_CIDR is not a CIDR: $CLUSTER_CIDR" >&2
	exit 1
fi
if ! valid_cidr "$SERVICE_CIDR"; then
	echo "error: SERVICE_CIDR is not a CIDR: $SERVICE_CIDR" >&2
	exit 1
fi
case "$INSTALL_CERT_MANAGER" in
0 | 1) ;;
*)
	echo "error: INSTALL_CERT_MANAGER must be 0 or 1" >&2
	exit 1
	;;
esac

# Refuse an existing k3s config that enables Flannel. A config that disables
# Flannel explicitly (flannel-backend: none) is compatible with Calico.
refuse_flannel() {
	for cfg in /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.d/*.yaml; do
		as_root test -f "$cfg" || continue
		as_root grep -Eqi '^[[:space:]]*flannel' "$cfg" || continue
		if as_root grep -Eqi "^[[:space:]]*flannel-backend:[[:space:]]*[\"']?none[\"']?[[:space:]]*$" "$cfg" &&
			! as_root grep -Eqi '^[[:space:]]*flannel-(iface|conf|external-ip):' "$cfg"; then
			continue
		fi
		echo "error: $cfg enables Flannel." >&2
		echo "error: remove the Flannel settings and run this script again." >&2
		exit 1
	done
}

# Refuse a CNI config that is not Calico. k3s writes Flannel and Calico configs
# in its agent directory; other CNIs use /etc/cni/net.d.
refuse_foreign_cni() {
	for dir in /var/lib/rancher/k3s/agent/etc/cni/net.d /etc/cni/net.d; do
		as_root test -d "$dir" || continue
		for f in "$dir"/*.conf "$dir"/*.conflist "$dir"/*.json; do
			as_root test -f "$f" || continue
			case "$f" in
			*calico*) continue ;;
			esac
			echo "error: $f is an existing CNI config that is not Calico." >&2
			echo "error: remove the other CNI before you run this script." >&2
			exit 1
		done
	done
}

refuse_flannel
refuse_foreign_cni

tmpdir=$(mktemp -d)
# shellcheck disable=SC2329 # invoked by the trap below
cleanup() {
	rm -rf "$tmpdir"
}
trap cleanup EXIT

if command -v k3s >/dev/null 2>&1 || [ -x /usr/local/bin/k3s ]; then
	echo "== k3s is already installed; skip the installer"
else
	echo "== install k3s${K3S_VERSION:+ $K3S_VERSION}"
	installer="$tmpdir/k3s-install.sh"
	curl -fsSL https://get.k3s.io -o "$installer"
	digest=$(sha256sum "$installer" | cut -d' ' -f1)
	echo "== k3s installer sha256: $digest"
	INSTALL_K3S_EXEC="server --flannel-backend=none --disable-network-policy --cluster-cidr=$CLUSTER_CIDR --service-cidr=$SERVICE_CIDR --write-kubeconfig-mode=640"
	as_root env INSTALL_K3S_EXEC="$INSTALL_K3S_EXEC" INSTALL_K3S_VERSION="$K3S_VERSION" sh "$installer"
fi

if [ -x /usr/local/bin/k3s ]; then
	K3S_BIN=/usr/local/bin/k3s
elif command -v k3s >/dev/null 2>&1; then
	K3S_BIN=$(command -v k3s)
else
	echo "error: k3s is not installed" >&2
	exit 1
fi

if [ "$(id -u)" -eq 0 ]; then
	export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

kube() {
	if [ -n "$SUDO" ]; then
		"$SUDO" "$K3S_BIN" kubectl "$@"
	elif command -v kubectl >/dev/null 2>&1; then
		kubectl "$@"
	else
		"$K3S_BIN" kubectl "$@"
	fi
}

if ! kube version --client >/dev/null 2>&1; then
	echo "error: kubectl is not available; check the k3s install" >&2
	exit 1
fi

wait_for_kubernetes() {
	echo "== wait for the Kubernetes API"
	tries=0
	while [ "$tries" -lt 60 ]; do
		if kube get --raw=/readyz >/dev/null 2>&1; then
			return 0
		fi
		tries=$((tries + 1))
		sleep 5
	done
	echo "error: the Kubernetes API did not become ready" >&2
	return 1
}

wait_for_node() {
	echo "== wait for the node to register"
	tries=0
	while [ "$tries" -lt 60 ]; do
		if kube get nodes --no-headers 2>/dev/null | grep -q .; then
			return 0
		fi
		tries=$((tries + 1))
		sleep 5
	done
	echo "error: no node registered with the cluster" >&2
	return 1
}

wait_for_node_ready() {
	echo "== wait for the node to be Ready"
	tries=0
	while [ "$tries" -lt 120 ]; do
		if kube get nodes --no-headers 2>/dev/null | grep -Eq '[[:space:]]Ready([[:space:]]|,)'; then
			return 0
		fi
		tries=$((tries + 1))
		sleep 5
	done
	echo "error: the node did not become Ready; check Calico and the kubelet" >&2
	return 1
}

wait_for_namespace() {
	ns=$1
	tries=0
	while [ "$tries" -lt 60 ]; do
		if kube get namespace "$ns" >/dev/null 2>&1; then
			return 0
		fi
		tries=$((tries + 1))
		sleep 5
	done
	echo "error: namespace $ns did not appear" >&2
	return 1
}

wait_for_deployments() {
	ns=$1
	wait_seconds=$2
	echo "== wait for deployments in $ns"
	tries=0
	while [ "$tries" -lt 60 ]; do
		if kube -n "$ns" get deployment -o name 2>/dev/null | grep -q .; then
			break
		fi
		tries=$((tries + 1))
		sleep 5
	done
	if [ "$tries" -ge 60 ]; then
		echo "error: no deployments in $ns" >&2
		return 1
	fi
	if ! kube -n "$ns" wait --for=condition=available deployment --all --timeout="${wait_seconds}s"; then
		echo "error: deployments in $ns are not available" >&2
		return 1
	fi
}

wait_for_kubernetes
if [ "$(id -u)" -eq 0 ] && [ -f "$KUBECONFIG" ]; then
	if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && id -u "$SUDO_USER" >/dev/null 2>&1; then
		chown "$SUDO_USER" "$KUBECONFIG" 2>/dev/null || true
	fi
	chmod 640 "$KUBECONFIG" 2>/dev/null || true
fi
# k3s with Flannel disabled leaves the node NotReady until a CNI is installed.
# Wait for the node to register, install Calico, then wait for Ready below.
wait_for_node

calico_manifests="https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests"

operator_present=0
if kube -n tigera-operator get deployment tigera-operator >/dev/null 2>&1; then
	operator_present=1
fi
installation_present=0
if kube get installation.operator.tigera.io default >/dev/null 2>&1; then
	installation_present=1
fi

if [ "$operator_present" -eq 0 ] && [ "$installation_present" -eq 0 ]; then
	if kube get namespace calico-system >/dev/null 2>&1 ||
		kube -n kube-system get daemonset calico-node >/dev/null 2>&1; then
		echo "error: Calico is present but the Tigera operator Installation is absent." >&2
		echo "error: this script will not change that Calico install." >&2
		exit 1
	fi
fi

apply_calico_installation() {
	curl -fsSL "$calico_manifests/custom-resources.yaml" -o "$tmpdir/custom-resources.yaml"
	sed "s|192.168.0.0/16|$CLUSTER_CIDR|" "$tmpdir/custom-resources.yaml" >"$tmpdir/calico-installation.yaml"
	kube apply -f "$tmpdir/calico-installation.yaml"
}

wait_for_calico_crd() {
	echo "== wait for the Tigera operator CRD"
	if ! kube wait --for=condition=established --timeout=180s crd/installations.operator.tigera.io; then
		echo "error: the Tigera operator CRD did not become established" >&2
		return 1
	fi
}

if [ "$operator_present" -eq 1 ]; then
	echo "== the Tigera operator is already installed; skip its manifest"
else
	echo "== install the Tigera operator $CALICO_VERSION"
	curl -fsSL "$calico_manifests/tigera-operator.yaml" -o "$tmpdir/tigera-operator.yaml"
	# Server-side apply avoids the size limit of the last-applied annotation on
	# the large operator CRDs.
	kube apply --server-side -f "$tmpdir/tigera-operator.yaml"
fi
wait_for_calico_crd
if [ "$installation_present" -eq 1 ]; then
	echo "== the Calico Installation already exists; skip it"
else
	echo "== apply the Calico Installation"
	apply_calico_installation
fi

wait_for_namespace tigera-operator
wait_for_deployments tigera-operator 300
wait_for_namespace calico-system
wait_for_deployments calico-system 600
wait_for_node_ready

if [ "$INSTALL_CERT_MANAGER" -eq 1 ]; then
	if kube get namespace cert-manager >/dev/null 2>&1 &&
		kube -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
		echo "== cert-manager is already installed; skip the manifests"
	else
		echo "== install cert-manager $CERT_MANAGER_VERSION"
		curl -fsSL "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" -o "$tmpdir/cert-manager.yaml"
		# The cert-manager CRDs are also large; use server-side apply.
		kube apply --server-side -f "$tmpdir/cert-manager.yaml"
	fi
	wait_for_namespace cert-manager
	wait_for_deployments cert-manager 300
else
	echo "== cert-manager install is disabled (INSTALL_CERT_MANAGER=0)"
fi

echo "== ensure the sandbox namespace $SANDBOX_NAMESPACE"
if ! kube get namespace "$SANDBOX_NAMESPACE" >/dev/null 2>&1; then
	kube create namespace "$SANDBOX_NAMESPACE"
fi
kube label namespace "$SANDBOX_NAMESPACE" \
	pod-security.kubernetes.io/enforce=privileged \
	pod-security.kubernetes.io/audit=privileged \
	pod-security.kubernetes.io/warn=privileged \
	--overwrite >/dev/null
echo "warning: $SANDBOX_NAMESPACE must stay dedicated to sandbox Pods."
echo "warning: the privileged Pod Security level lets those Pods use the host."

cat <<EOF

Next steps (this script did not run them):
  1. Create the release namespace if it does not exist:
       kubectl create namespace openfactory
  2. Deploy Zot and mirror the openfactory, tool and sandbox images.
     See deploy/baremetal/zot/README.md.
  3. Create the Zot pull Secret in the release namespace and in $SANDBOX_NAMESPACE:
       kubectl -n openfactory create secret docker-registry zot-pull-secret \\
         --docker-server=<zot-host> --docker-username=<user> --docker-password=<password>
       kubectl -n $SANDBOX_NAMESPACE create secret docker-registry zot-pull-secret \\
         --docker-server=<zot-host> --docker-username=<user> --docker-password=<password>
  4. Create the Open Factory Secrets in the release namespace. See
     docs/self-hosting/bare-metal.md#create-the-secrets.
  5. From the repository root, install the chart:
       helm upgrade --install openfactory deploy/helm/openfactory \\
         --namespace openfactory --create-namespace \\
         -f deploy/baremetal/values.yaml
EOF
