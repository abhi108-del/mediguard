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
pods are not affected. The webhook relay (`webhook-relay`) and the edge proxy
(`mediguard-edge`) containers restart by themselves with Docker.

One-time setup on a new cluster (already done on the team laptop):
`cd ansible && ansible-playbook platform.yml` (metrics-server, Envoy Gateway,
edge proxy), then `elk.yml`, `kyverno.yml`, `vault.yml`, `deploy.yml`.

**Never run `minikube delete`** — it destroys the cluster, all data, and the
Jenkins ↔ cluster network link.

## Open the tools

Add this line to the Windows hosts file (`C:\Windows\System32\drivers\etc\hosts`,
edit Notepad *as administrator*) and to `/etc/hosts` in WSL:

```
127.0.0.1 mediguard.local kibana.local
```

| Tool | How |
|---|---|
| Jenkins | http://localhost:8080 |
| MediGuard app | http://mediguard.local |
| Kibana | http://kibana.local → Dashboards → *MediGuard — API observability* |
| Docker Hub | https://hub.docker.com/r/2023108/mediguard |

Fallback without the Gateway: `kubectl port-forward -n mediguard svc/mediguard-api 9000:80`
→ http://localhost:9000, and `kubectl port-forward -n logging svc/kibana 5601:5601`.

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

## Front door, autoscaling and network isolation

Path of a request: browser → `mediguard-edge` (nginx on the laptop's :80) →
Envoy Gateway NodePort on `192.168.49.2` → Envoy proxy → `HTTPRoute` → API pods.

```bash
kubectl get gateway -n envoy-gateway-system           # PROGRAMMED=True
kubectl get httproute -A                              # mediguard, kibana
kubectl get hpa -n mediguard                          # current/target CPU, replicas
kubectl get networkpolicy -n mediguard                # 3 policies
loadtest/run-loadtest.sh                              # 60 clinicians for 4 min
watch -n 2 kubectl get hpa,pods -n mediguard                  # watch it scale (2nd terminal)
```

Every deploy ends with self-tests: version live, API → database works,
front door serves the new version, and a non-API pod is blocked from PostgreSQL.

## Alerts and notifications

* **Kibana alerts**: Stack Management → Rules shows the two MediGuard rules and
  whether they are active; Discover → *MediGuard alerts* lists every alert
  fired. `cd ansible && ansible-playbook elk.yml` re-creates them and self-tests
  the enumeration alert (about 1–2 minutes).
* **Demo, record enumeration**: `for i in $(seq 1 30); do curl -s -o /dev/null http://mediguard.local/patients/99999$i; done`
  → an alert within about a minute.
* **Demo, server errors**: `kubectl scale deploy/postgres -n mediguard --replicas=0`,
  open a patient in the app (HTTP 500), wait a minute for the alert, then
  `kubectl scale deploy/postgres -n mediguard --replicas=1`.
* **Failure email**: Jenkins → mediguard → *Build with Parameters* → tick
  `SIMULATE_FAILURE` → Build. The next normal build sends "back to normal".
  Set up once in Manage Jenkins → System → *Extended E-mail Notification*:
  SMTP server `smtp.gmail.com`, port 465, *Use SSL*, credentials `gmail-smtp`,
  *Default Recipients* = the team's addresses.

## Common problems

| Symptom | Cause | Fix |
|---|---|---|
| `minikube start` → *Address already in use* | Another container on the `minikube` network took the node's IP `192.168.49.2` | Find it: `docker network inspect minikube --format '{{range .Containers}}{{.Name}} {{.IPv4Address}} {{end}}'`, then `docker network disconnect minikube <name>` → `minikube start` → reconnect it with its fixed IP (jenkins `.100`, webhook-relay `.101`, mediguard-edge `.102`) |
| Deploy stage can't reach the cluster | Jenkins not on minikube's network | `docker network connect --ip 192.168.49.100 minikube jenkins`, then check `docker exec jenkins curl -sk https://192.168.49.2:8443/version` |
| `git push` → *Invalid username or token* (Abhiram's folder) | `gh` CLI token expired | `read -s TOKEN` → `echo "$TOKEN" \| gh auth login --git-protocol https --with-token` → `unset TOKEN` (token needs `repo` + `read:org`) |
| Builds don't start after a push | Webhook relay down | `docker logs webhook-relay`; restart with `ci/webhook-relay.sh "$(cat ~/.mediguard/smee-url)"`. Hourly polling still picks the commit up |
| Pods stuck `0/1` right after boot | Still starting / waiting for Postgres | Wait 1–2 min; then `kubectl logs -n mediguard deploy/mediguard-api --tail=20` |
| Deploy refused: *not signed by the MediGuard pipeline* | Image wasn't built and signed by Jenkins (e.g. an old or hand-pushed tag) | Deploy a tag produced by a green pipeline run; check with `cosign verify --key cosign/cosign.pub --insecure-ignore-tlog=true 2023108/mediguard:<tag>` |
| http://mediguard.local doesn't load | Hosts entry missing, or edge proxy down | Check the hosts line above; `docker ps --filter name=mediguard-edge`; re-run `ansible-playbook platform.yml` (it rewrites the edge config if the Gateway's NodePort changed) |
| `elk.yml` fails at *wait for the enumeration alert* | Kibana alerting not running (no encryption key, or Kibana still starting) | Stack Management → Rules shows the rule's error; `kubectl logs -n logging deploy/kibana --tail=50`; re-run `elk.yml` |
| No failure email | Email settings missing, or the Gmail app password is wrong | The build log shows `Email not sent: …`; check *Extended E-mail Notification* |
| Kibana shows *No results* although Elasticsearch has the logs | The Windows clock is wrong; Kibana computes "Last N minutes" from the browser's clock | Panel ⋯ → Inspect → Requests: compare *Request timestamp* with `date -u` in WSL. Fix: Windows Settings → Time & language → Set time automatically, time zone UTC+05:30, Sync now |
| HPA shows `<unknown>/60%` | metrics-server still starting (first ~60 s) | Wait a minute; `kubectl top pods -n mediguard` should show numbers |
| Deploy fails at *Self-test: network isolation* with `postgres=REACHABLE` | The network plugin is not enforcing NetworkPolicy | `kubectl get networkpolicy -n mediguard`; see record 16 in `design-decisions.md` |
| Build red at *Image scan: Trivy* | A new HIGH/CRITICAL CVE with a fix exists | Read the table in the console / `trivy.txt` artifact; upgrade the package (see record 9 in `design-decisions.md`) |
| Build red at *IaC + secret scan* | A manifest or Dockerfile change introduced a HIGH/CRITICAL misconfiguration, or a secret was committed | Read `iac.txt` / `secrets.txt` in the build artifacts. Fix the setting; only if it cannot be fixed, add a reviewed entry with a `statement` to `.trivyignore.yaml`. A committed secret must be **revoked**, not just deleted |
| Build red at *Test* with `Required test coverage of 90% not reached` | New code without tests | Add tests; the console lists the uncovered lines (`term-missing`) |
| Check an image's SBOM | — | `cosign verify-attestation --key cosign/cosign.pub --insecure-ignore-tlog=true --type cyclonedx 2023108/mediguard:<tag>`; the SBOM file is also the `sbom.cdx.json` build artifact |
