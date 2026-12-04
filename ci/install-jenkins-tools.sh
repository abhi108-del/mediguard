#!/usr/bin/env bash
# Installs the deploy tools into the running Jenkins container (Debian-based
# jenkins/jenkins:lts image). Run from the repo root on the host:
#
#   docker exec -i -u root jenkins bash -s < ci/install-jenkins-tools.sh
#
# Re-run it if the Jenkins container is ever recreated.
set -euo pipefail

echo ">> Installing Ansible + Kubernetes Python client"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ansible python3-kubernetes curl >/dev/null

echo ">> Ensuring the kubernetes.core Ansible collection is present"
if ! ansible-galaxy collection list kubernetes.core 2>/dev/null | grep -q kubernetes.core; then
    ansible-galaxy collection install kubernetes.core -p /usr/share/ansible/collections
fi

echo ">> Installing kubectl"
KVER="$(curl -Ls https://dl.k8s.io/release/stable.txt)"
curl -sSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KVER}/bin/linux/amd64/kubectl"
chmod 0755 /usr/local/bin/kubectl

echo ">> Installing cosign (image signing), checksum-verified"
COSIGN_VERSION="v2.4.1"
COSIGN_URL="https://github.com/sigstore/cosign/releases/download/${COSIGN_VERSION}"
curl -sSLo /tmp/cosign-linux-amd64 "${COSIGN_URL}/cosign-linux-amd64"
curl -sSLo /tmp/cosign_checksums.txt "${COSIGN_URL}/cosign_checksums.txt"
(cd /tmp && grep ' cosign-linux-amd64$' cosign_checksums.txt | sha256sum -c -)
install -m 0755 /tmp/cosign-linux-amd64 /usr/local/bin/cosign
rm -f /tmp/cosign-linux-amd64 /tmp/cosign_checksums.txt

echo ">> Versions"
ansible --version | head -1
ansible-galaxy collection list kubernetes.core 2>/dev/null | grep kubernetes.core
python3 -c "import kubernetes; print('python kubernetes client', kubernetes.__version__)"
kubectl version --client | head -1
cosign version 2>/dev/null | grep -i '^GitVersion' 
