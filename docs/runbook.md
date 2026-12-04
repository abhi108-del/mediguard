# MediGuard — Runbook

How to start, check, operate and repair the MediGuard stack on the team laptop
(Windows 11 + WSL2 Ubuntu, Docker Engine inside WSL, minikube with the Docker driver).

## Minimum specs

| Resource | Used by | Setting |
|---|---|---|
| RAM | WSL2 total | 10 GB (`C:\Users\<you>\.wslconfig` → `[wsl2] memory=10GB`) |
| | minikube node | 6 GB (`minikube start --memory=6g`) |
| | Jenkins container | ~1–1.5 GB |
| CPU | minikube | 4 cores |
| Disk | images + volumes | ~15 GB free |

The laptop used for development has 16 GB RAM and 12 cores.

## Start everything (after a reboot)

Run in any WSL folder, in this order:

```bash
sudo service docker start          # Docker Engine
minikube start                     # Kubernetes node (keeps all pods, volumes, data)
docker start jenkins               # Jenkins (fixed IP 192.168.49.100 on minikube's network)
kubectl get pods -A                # wait until all pods are 1/1 Running
cd ansible && ansible-playbook vault.yml && cd ..   # unseal Vault (it starts sealed after a reboot)
```

Elasticsearch and Kibana need 1–2 minutes after a restart. Until Vault is
unsealed, deploys fail at *Read the database credentials from Vault*; running
pods are not affected. The webhook relay
container (`webhook-relay`) restarts by itself with Docker.

**Never run `minikube delete`** — it destroys the cluster, all data, and the
Jenkins ↔ cluster network link.

## Open the tools

| Tool | How |
|---|---|
| Jenkins | http://localhost:8080 |
| MediGuard app | `kubectl port-forward -n mediguard svc/mediguard-api 9000:80` → http://localhost:9000 (Ingress replaces this in Phase 6) |
| Kibana | `kubectl port-forward -n logging svc/kibana 5601:5601` → http://localhost:5601 → Dashboards → *MediGuard — API observability* |
| Docker Hub | https://hub.docker.com/r/2023108/mediguard |

## Jenkins credentials (IDs the Jenkinsfile depends on)

| ID | Kind | Used for |
|---|---|---|
| `github-creds` | Username + token | Checking out the private repo |
| `dockerhub-creds` | Username + token | Pushing images |
| `kubeconfig-minikube` | Secret file | Ansible/kubectl access to the cluster |
| `cosign-key` | Secret file | Private key for image signing |
| `cosign-password` | Secret text | Password of the Cosign key |
| `github-webhook-secret` | Secret text | Verifying GitHub webhook payloads (HMAC) |
| `vault-deploy-token` | Secret text | Read-only Vault token for the DB credentials |

Private material is never stored in Git. Offline backups live in `~/.mediguard/` (mode 700).

## Re-installing tools inside Jenkins

If the Jenkins container is ever recreated, reinstall kubectl, Ansible and Cosign:

```bash
docker exec -i -u root jenkins bash -s < ci/install-jenkins-tools.sh
```

## Secrets (Vault)

```bash
cd ansible && ansible-playbook vault.yml                          # set up / unseal / self-test
cd ansible && ansible-playbook vault.yml -e rotate_db_password=true  # rotate the DB password
kubectl port-forward -n vault svc/vault 8200:8200                 # UI: http://localhost:8200/ui
```

Bootstrap material in `~/.mediguard/` (never commit, never share):
`vault-init.json` (unseal key + root token) and `vault-deploy-token` (read-only
deploy token, also stored in Jenkins as `vault-deploy-token`). If the deploy
token expires (30 days), re-running `vault.yml` creates a new one and says so;
update the Jenkins credential with the new value.

## Admission policies (Kyverno)

```bash
cd ansible && ansible-playbook kyverno.yml     # install/update Kyverno + policies, then self-test
kubectl get validatingpolicies,imagevalidatingpolicies   # policies in force
kubectl get policyreports -n mediguard          # compliance of existing workloads
```

When a deploy is refused, the reason is printed by `kubectl`/Ansible. For pods
created by a controller, look at the events:
`kubectl get events -n mediguard --sort-by=.lastTimestamp | tail`.

## Common problems

| Symptom | Cause | Fix |
|---|---|---|
| `minikube start` → *Address already in use* | Another container took minikube's IP `192.168.49.2` | `docker network disconnect minikube jenkins` → `minikube start` → `docker network connect --ip 192.168.49.100 minikube jenkins` |
| Deploy stage can't reach the cluster | Jenkins not on minikube's network | `docker network connect --ip 192.168.49.100 minikube jenkins`, then check `docker exec jenkins curl -sk https://192.168.49.2:8443/version` |
| `git push` → *Invalid username or token* (Abhiram's folder) | `gh` CLI token expired | `read -s TOKEN` → `echo "$TOKEN" \| gh auth login --git-protocol https --with-token` → `unset TOKEN` (token needs `repo` + `read:org`) |
| Builds don't start after a push | Webhook relay down | `docker logs webhook-relay`; restart with `ci/webhook-relay.sh "$(cat ~/.mediguard/smee-url)"`. Polling still picks the commit up within 15 min |
| Pods stuck `0/1` right after boot | Still starting / waiting for Postgres | Wait 1–2 min; then `kubectl logs -n mediguard deploy/mediguard-api --tail=20` |
| Deploy refused: *not signed by the MediGuard pipeline* | Image wasn't built and signed by Jenkins (e.g. an old or hand-pushed tag) | Deploy a tag produced by a green pipeline run; check with `cosign verify --key cosign/cosign.pub --insecure-ignore-tlog=true 2023108/mediguard:<tag>` |
| Build red at *Image scan: Trivy* | A new HIGH/CRITICAL CVE with a fix exists | Read the table in the console / `trivy.txt` artifact; upgrade the package (see record 9 in `design-decisions.md`) |
