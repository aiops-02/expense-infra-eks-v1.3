# Expense on EKS: metrics, alert ownership and logs (v1.3.0)

The Expense app on EKS with **one `terraform apply`**: cluster, ALB, workstation, the app with its exporter
sidecars, kube-prometheus-stack + blackbox, pod-health alerts for every namespace, **alert ownership**
(platform team vs expense team, two Slack channels), failure drills, and **logs**:

- the frontend writes **JSON access logs** (a config change, the image is unchanged),
- **Grafana Alloy** (one pod per node) collects every container's log,
- **Loki** (one pod, S3, 7 days, tenantless) stores them, Grafana searches them,
- Loki's ruler sends **log alerts** to the same Alertmanager, with the same ownership routing.

**Repo:** `expense-infra-eks-v1.3.0`, `git clone https://github.com/<org>/expense-infra-eks-v1.3.0.git`
(set the same URL as `repo_url` in `terraform.tfvars` and the `drills` output prints it).
Below, `$REPO_URL` stands for that URL.

## What you edit: only `terraform/terraform.tfvars`

Domain, Slack webhooks, Gmail app password and alert e-mails all come from `terraform.tfvars` (git-ignored).
Files that need them are templates (`*.tftpl`, filled by `templatefile()`). There is nothing to edit in `k8s/`.
The logs need **no** new variable.

| Variable | What |
| --- | --- |
| `aws_region`, `domain_name`, `admin_principal_arn` | region, an existing Route 53 public zone, the IAM user/role you run Terraform as (`terraform.tfvars.example`) |
| `admin_cidrs` *(optional)* | left out: your public IP `/32`, detected on every plan (`data.http.my_ip`). After an IP change, `terraform apply` updates the ALB rules, EKS API allow-list and SSH rule |
| `workstation_ami_name`, `workstation_ami_owner` *(optional)* | default: the JoinDevOps `Redhat-9-DevOps-Practice*` AMI of `973714476881`, found by `data.aws_ami.workstation` |
| `slack_webhook_expense` *(sensitive)* | incoming webhook of **#expense-alerts** |
| `slack_webhook_platform` *(sensitive)* | incoming webhook of **#platform-alerts** (may be the same URL if you have one channel: the `[expense]` / `[platform]` title prefix still shows the route) |
| `smtp_password` *(sensitive)* | Gmail **app password** of `alert_email_from` (Google account → Security → 2-Step Verification → App passwords) |
| `alert_email_from` | that Gmail account: sender of every alert e-mail and the SMTP login |
| `alert_email_expense` | gets critical expense alerts |
| `alert_email_platform` | gets critical platform alerts and `[INCIDENT]` e-mails |
| `loki_retention_hours`, `enable_alb_access_logs`, `repo_url` *(optional)* | log retention (168 = 7 days), the ALB's own access logs into S3 (§ Logs), the clone URL printed by `terraform output drills` |

The other passwords (MySQL, JWT, exporter, Grafana `admin / ExpenseLab@123`) are **fixed lab values committed
in Git** (`k8s/expense/app/secrets.yaml`, `k8s/platform/grafana-admin.yaml`). Loki reaches S3 through **EKS Pod
Identity**: there are no access keys anywhere.

## Install

One stack per account and region: the names (cluster `expense-eks`, ALB, target groups, DNS records, buckets)
are fixed. Destroy any other copy of this course stack first.

```bash
# laptop (Git Bash), AWS CLI logged in as admin_principal_arn
git clone "$REPO_URL" && cd "$(basename "$REPO_URL" .git)/terraform"
cp terraform.tfvars.example terraform.tfvars      # fill in every value
terraform init
terraform apply                                   # from zero, no manual step (EKS alone takes ~15 min)
terraform plan                                    # must say: No changes
terraform output                                  # urls, grafana_login, workstation_ssh, drills, loki_bucket
```

What the apply builds, in order (`terraform/k8s-platform.tf`, `terraform/logging.tf`, `terraform/k8s-expense.tf`):

| Step | What | Owner |
| --- | --- | --- |
| 0 | VPC, EKS, ALB + 4 target groups, ACM, Route 53, LB controller, EBS CSI + `gp3`, metrics-server, workstation; S3 bucket `expense-loki-<account>-<region>` + Loki's IAM role and Pod Identity association | platform |
| 1 | Namespaces `monitoring` (`team: platform`), `expense` (`team: expense`); label `team: platform` on `kube-system` | platform |
| 2 | Secrets: `alertmanager-secrets` (monitoring), `alerting-secrets` (expense) from tfvars; `grafana-admin`; app Secrets | both |
| 3 | `helm_release.kps`: kube-prometheus-stack 94.5.0 (values from `kps-values.yaml.tftpl`, incl. the Loki datasource) | platform |
| 4 | `helm_release.blackbox` 12.1.0; `helm_release.loki` (community chart 22.0.0, Loki 3.7.11); `helm_release.alloy` (chart 1.16.1, Alloy v1.22.1) | platform |
| 5 | MySQL → backend → frontend (JSON access log) → PDBs → frontend TargetGroupBinding (each waits for its rollout) | expense |
| 6 | Pod-health and logging-pipeline rules, Loki/Alloy ServiceMonitors, Grafana/Prometheus/Alertmanager TGBs; expense ServiceMonitors, ScrapeConfigs, rules, **LogQL rules**, AlertmanagerConfig | both |
| 7 | Dashboards: folder **Platform** (Pod health, Nodes, Logging pipeline), folder **Expense App** (3 + Expense / Logs) | both |

Check after the apply:

- `https://expense.<domain>` answers 200 (the ALB gives 503 for about a minute until pod IPs are healthy).
- `https://grafana.<domain>` (`admin / ExpenseLab@123`), `https://prometheus.<domain>`, `https://alertmanager.<domain>`
  open from an `admin_cidrs` IP. Prometheus → Status → Targets: backend 2, frontend 2, mysql 1, blackbox, loki 1,
  alloy (one per node) up; `mysql_up` = 1.
- Enforcement did not hide platform metrics: `count by (namespace) (kube_pod_info)` lists every namespace and
  `container_memory_working_set_bytes{namespace="expense"}` returns series.
- Prometheus → Rules: groups `ownership`, `pod_health`, `platform`, `logging_pipeline` and the expense groups;
  no `kubernetes-apps`.
- Grafana → Platform → Pod health → "Namespace owners": `monitoring`, `kube-system` → platform, `expense` → expense.
- Logs: see "Logs → Check after the apply".

## Teams and alert ownership

| | Platform team | Expense team |
| --- | --- | --- |
| Owns | the cluster and the monitoring stack (`monitoring`, `kube-system`), the log pipeline | namespace `expense` |
| Writes | kps values (root Alertmanager config), generic pod-health rules, Alloy + its pipeline, Loki, its limits and storage, the pipeline's alerts (`k8s/platform/`) | its app, its rules, its probes, **its own receiver**, its **log format** (nginx config), its **LogQL alerts**, its log dashboard (`k8s/expense/`) |
| Slack | `#platform-alerts`: platform alerts, unowned namespaces, `[INCIDENT]`, the log pipeline | `#expense-alerts`: everything about namespace `expense`, metric and log alerts |
| E-mail (critical) | `alert_email_platform` | `alert_email_expense` |

**A namespace's owner is its label `team`.** kube-state-metrics exports it (`kube_namespace_labels{label_team}`), the
recording rule `namespace:team:info` turns it into a `team` label, and the generic pod-health rules (written once by
the platform, no namespace filter) attach `team` and `node` to every pod alert. So a crash loop in `expense` is an
expense alert, the same crash loop in an unlabelled namespace is a platform alert. Alloy copies the same namespace
label onto every log stream (`team`).

**Each team declares its own receiver** in its own namespace (`AlertmanagerConfig`,
`k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl`). The platform owns only the root route and never lists a team's
channel:

```text
alert ──► [expense AlertmanagerConfig]  namespace="expense" (added by the Operator), continue: true
          └─► #expense-alerts (+ e-mail if critical)
      ──► root routes, in order (kps values):
          1. Watchdog | InfoInhibitor                    → null
          2. team set and team != platform               → null   (the team's own route delivered it)
          3. NodeNotReady | ClusterWideImpact | KubeAPIDown | KubeAPIErrorBudgetBurn | KubeletDown | CoreDNSDown
                                                         → platform-incident  [INCIDENT] #platform-alerts + e-mail
          4. severity = critical                         → platform-critical  #platform-alerts + e-mail
          5. everything else                             → platform           #platform-alerts
```

Route 5 is written out on purpose: after a team route has matched, Alertmanager no longer falls back to the root
receiver, so without it a platform alert from a team namespace (e.g. `KubePersistentVolumeFillingUp` in `expense`)
would reach only the team. With it, that alert goes to **both** (the team's disk, the platform's storage).

**Enforced namespace label** (kps values): every series scraped by, and every rule from, an object in a team's
namespace gets `namespace="<that namespace>"`, so even `BackendDown` (an `absent(...)`, which has no labels of its own)
reaches the expense team. The platform's objects in `monitoring` are excluded and keep each pod's real namespace.
**Loki rules are not covered by this**: each LogQL alert sets `team` and `namespace` itself (`scripts/check.sh` checks it).

**Known risk**: an alert that has a `team` label, but whose team has **no** AlertmanagerConfig, is dropped by root
route 2. A new team must ship its AlertmanagerConfig together with its namespace label.

Inhibition (one root cause, one page): critical silences warning of the same alert and namespace; a pod that
crash-loops / can't pull / can't be created / can't be scheduled does not also page `PodNotReady`; a `NodeNotReady`
node silences every `Pod*` / `Container*` alert on it. Team `Down` / SLO alerts are never inhibited.

### Verify the routing on the live cluster

The Operator merges the root config and every AlertmanagerConfig into one generated config. Test what really runs,
from the workstation (clone the repo there; the userdata installs `amtool`, `yq` and `jq`):

```bash
scripts/check.sh --live
```

It reads the Secret `alertmanager-kps-alertmanager-generated`, prints the top-level route order (where the team route
sits, and whether it has `continue: true`), then runs these six tests; it also checks that the Loki ruler has loaded
the expense log rules. The exit code is non-zero if anything fails.

| Alert labels | Expected receivers |
|---|---|
| `alertname=PodCrashLooping namespace=expense team=expense severity=warning` | `expense/expense-alerting/expense-slack,null` |
| `alertname=BackendDown namespace=expense team=expense severity=critical` | `expense/expense-alerting/expense-critical,null` |
| `alertname=PodCrashLooping namespace=sandbox-a severity=warning` | `platform` |
| `alertname=ClusterWideImpact team=platform severity=critical` | `platform-incident` |
| `alertname=NodeNotReady team=platform severity=critical node=x` | `platform-incident` |
| `alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning` | `expense/expense-alerting/expense-slack,platform` |

`null` in a result means "stop, send nothing more": `expense-slack,null` = expense only. The expected results come
from the offline check (`scripts/check.sh`, below), which emulates the Operator's merge (team route first, with
`namespace="expense"` and `continue: true`). Write the real order down here after the first live run; if the Operator
places the team route differently, adjust the root routes until `--live` passes.

## Logs

```text
container stdout/stderr ─► kubelet ─► /var/log/pods/<ns>_<pod>_<uid>/<container>/<n>.log   (on the node)
  ─► Alloy (DaemonSet, k8s/platform/alloy/config.alloy)
       1 list+watch the pods of its node   2 labels per file   3 read, remember the position
       4 per line: CRI prefix off, probe noise dropped (counted), level -> structured metadata,
         debug lines dropped (counted)
       5 batch 1 MiB / 1 s, compress, push
  ─► Loki (single binary, loki-values.yaml.tftpl): index + chunks in S3, 7 days; ruler every minute
  ─► Grafana: Explore → Loki, dashboards Expense / Logs and Platform / Logging pipeline
  ─► Loki ruler ─► the same Alertmanager ─► the same team routing
```

**Labels** (the index; few labels with few values = few streams): `cluster`, `namespace`, `pod`, `container`, `app`,
`node`, `team`. **Never a label**: the pod UID (only in the file path), request/trace/user ids, `level`, any JSON field;
search those in the line (`| json`, `|=`) or as **structured metadata**: `level` (from the line) and `stream`
(stdout/stderr) travel next to each line, filterable as `{...} | level="error"`, not indexed.

**Formats.** JSON where we own the format: the frontend's nginx writes one JSON object per request
(`k8s/expense/app/frontend.yaml`: numbers unquoted, `x_forwarded_for` = the real client behind the ALB, `request_id`
also sent to the backend as `X-Request-ID`; kubelet and ALB health checks are not logged at all). The backend writes
JSON since image `eks-1.1.0` (pino, the app team's code change): one line per request with `level` (text),
`request_id` (nginx's id), `route` (the metrics label value; `unmatched` for a 404), `res.statusCode`, `responseTime`
(ms); a failed request carries `err.code` in that same line. After `| json`, nested keys flatten with `_`:
`err_code`, `res_statusCode`, `req_method`, `req_url`. Health checks are not logged. Example (a line the eks-1.1.0 code printed in a
local run with an unreachable database; host name as in the cluster, stack shortened):

```json
{"level":"error","time":"2026-12-10T12:53:25.706Z","service":"expense-backend","version":"eks-1.1.0","req":{"method":"POST","url":"/api/auth/signin"},"request_id":"9b1e4d7c2a5f48e3b6d0c8a1f2e3d4c5","res":{"statusCode":500},"err":{"type":"Error","message":"getaddrinfo ENOTFOUND mysql","code":"ENOTFOUND","errno":-3008,"syscall":"getaddrinfo","stack":"Error: getaddrinfo ENOTFOUND mysql ..."},"responseTime":60,"route":"/api/auth/signin","db_host":"mysql","msg":"POST /api/auth/signin failed: ENOTFOUND"}
```

`level` is also structured metadata (Alloy), so `{container="backend"} | level="error"` needs no `| json`; after
`| json` the line's own field is called `level_extracted`. Parse at query time where we don't own the format:
MySQL its own text format (`| pattern`), the nginx error log plain text into the same stream as the JSON
(`| json | __error__=""` keeps the JSON lines). A change to the nginx config rolls the frontend pods by itself
(the `config-hash` annotation, computed by Terraform).

| Alert (owner) | Rule | Channel |
| --- | --- | --- |
| `BackendErrorLogsHigh`, `BackendCannotReachMySQL`, `FrontendServing5xx` (expense) | LogQL, Loki ruler: `k8s/expense/monitoring/loki-rules.yaml` (ConfigMap `loki_rule: "1"`, picked up from any namespace) | #expense-alerts; the Slack text shows the LogQL to paste into Explore |
| `LokiDown`, `AlloyNotOnEveryNode`, `LokiRejectingLogs`, `AlloyCannotSendLogs`, `LokiS3Errors` (platform) | PromQL, Prometheus: `k8s/platform/rules/logging-pipeline.yaml` | #platform-alerts |

Limits (lab values, `loki-values.yaml.tftpl`): 8 MB/s for the tenant (= the cluster), **1 MB/s per stream** (low
on purpose: drill L4), 15 labels per stream. Retention: the compactor deletes after `loki_retention_hours` (168);
the bucket's lifecycle rule deletes anything older than 30 days as a safety net. Chunks leave memory for S3 when
~1.5 MB full, idle 30 min, or 2 h old; the 10Gi volume holds only the WAL and caches.

Alloy UI (the pipeline as a graph, live debugging of each component), from the workstation:

```bash
kubectl -n monitoring port-forward ds/alloy 12345     # then http://localhost:12345 (laptop: ssh -L 12345:localhost:12345 first)
```

**ALB access logs** (optional, `enable_alb_access_logs = true`): the ALB itself writes gzip files into a second
bucket about every 5 minutes, one space-separated line per request, fixed format. Shown in class to compare a
managed service's logs with a pod's; **not** shipped to Loki. `terraform output alb_access_logs` prints the path.

### Check after the apply (logs)

- Frontend: `kubectl -n expense logs deploy/frontend -c frontend --tail=5` prints JSON lines; no `kube-probe` /
  `ELB-HealthChecker` lines.
- Backend: `kubectl -n expense logs deploy/backend --tail=50 | jq -c '{level, msg, request_id, route, status: .res.statusCode}'`
  parses every line; no `/api/health` or `/metrics` lines.
- Loki ready: `kubectl -n monitoring get pods -l app.kubernetes.io/name=loki` (2/2: loki + rules sidecar); its log
  has no `NoCredentialProviders` / `AccessDenied`:
  `kubectl -n monitoring logs statefulset/loki -c loki | grep -iE 'accessdenied|credential'` prints nothing.
- S3: objects appear after the first flush (an index upload within ~15 min; chunks after 30 min idle / 2 h). For the
  demo, from the workstation: `kubectl -n monitoring port-forward svc/loki 3100 &` then
  `curl -X POST localhost:3100/flush`, then `aws s3 ls s3://<loki_bucket output>/ --recursive | tail`.
- Alloy: one Ready pod per node (`kubectl -n monitoring get ds alloy`).
- Grafana → Explore → Loki → `{namespace="expense"}`: containers `frontend`, `nginx-exporter`, `backend`, `mysql`,
  `mysqld-exporter`, labels `namespace, pod, container, app, node, team, cluster`, no UID label; `level` shows as
  structured metadata on error lines.
- `{namespace="expense", container="frontend"} | json | __error__="" | status >= 500` returns only real 5xx.
- The ruler has the expense rules: `scripts/check.sh --live`, or
  `kubectl get --raw /api/v1/namespaces/monitoring/services/loki:3100/proxy/loki/api/v1/rules`.

## Drills

Failure drills, applied by hand with `kubectl` from the workstation, never by Terraform: [drills/README.md](drills/README.md)
(15 metric drills: crash loop, image pull, OOM, missing Secret key, unschedulable, readiness, scaled to zero, MySQL down,
failed Job, pending PVC, CPU throttling, memory near limit, unowned namespace, cluster-wide incident, node down;
9 log drills L1–L9: list+watch, the files on the node, logs outlive pods, a noisy stream, drop rules, MySQL down in
the logs, Loki down, formats, follow one request).

```bash
terraform output drills                     # ssh to the workstation, clone, first drill
kubectl apply -f drills/01-crashloop.yaml   # PodCrashLooping in #expense-alerts after 2-3 min
kubectl delete -f drills/01-crashloop.yaml
```

## Load test

k6 Jobs (`k8s/expense/loadtest/k6-{smoke,steady,spike,mixed}.yaml`) call the frontend Service inside the cluster
(`http://frontend.expense.svc.cluster.local`, no domain). Not applied by Terraform:

```bash
kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml
kubectl -n expense logs -f job/k6-smoke
kubectl -n expense delete job k6-smoke      # before running the same profile again
```

The Jobs are generated from `monitoring/loadtest/expense-load.js`: after changing the script run
`python3 monitoring/loadtest/gen-k6-manifests.py` and commit the four files.

## Changing something

Edit the file in `k8s/` (or the variable in `terraform.tfvars`), then `terraform plan` / `terraform apply`. That is the
only way in: a `kubectl edit` on a Terraform-managed object shows up as drift in the next `terraform plan`.

- `k8s/expense/app/frontend.yaml` ConfigMap (nginx, its log format): `terraform apply` rolls the frontend pods by
  itself (config-hash annotation; 2 replicas + PDB, no downtime). Run `scripts/check.sh` first: it runs `nginx -t`.
- `k8s/platform/alloy/config.alloy`: `terraform apply` rolls the Alloy DaemonSet (the chart's `checksum/config`).
  Check it first: `alloy fmt --test` and `alloy validate` (both in `scripts/check.sh`).
- `k8s/expense/monitoring/loki-rules.yaml`: the Loki rules sidecar reloads it within a minute, no restart.
- MySQL passwords and the exporter user are read only on the first start of an empty volume. Every apply from zero
  starts empty; on a running stack a change needs a new PVC (`kubectl -n expense delete pvc data-mysql-0`, then
  restart `mysql-0`: the database starts empty).
- A new chart version (`kps_chart_version`, `blackbox_chart_version`, `loki_chart_version`, `alloy_chart_version`):
  check the values keys first (`monitoring/versions.md`). Helm installs CRDs on first install only.

## Tests

Terraform, on the laptop:

```bash
cd terraform && terraform fmt -check -recursive && terraform init -backend=false && terraform validate && cd ..
```

Monitoring and logging config, on the workstation (no cluster needed, only internet to fetch the charts; the
`nginx -t` step runs a short-lived pod with the frontend image there):

```bash
scripts/check.sh
```

| Check | What it does |
|---|---|
| 1. rules | extracts `.spec` from the three PrometheusRules (promtool can't read the object) → `promtool check rules` + `promtool test rules` (`monitoring/tests/*-test.yml`) |
| 2. kps | `helm template` of kube-prometheus-stack (version from `terraform/variables.tf`) with `kps-values.yaml.tftpl` rendered with sample domain/e-mails; asserts the namespace enforcement, AlertmanagerConfig selector, `OnNamespace` matcher, no `kubernetesApps` rules, KSM `team` label allowlist, the Loki datasource |
| 3. alertmanager | extracts the Alertmanager config from that render → `amtool check-config` |
| 4. routes | merges the expense AlertmanagerConfig into the root config the way the Operator does → `amtool check-config` + the six route tests above |
| 5. logs | `helm template` of Loki (rendered `loki-values.yaml.tftpl`) and Alloy (with `config.alloy`) + assertions (one StatefulSet, Service `loki:3100`, rules sidecar, tenantless, retention, ruler URL, no access keys, Alloy rolls on config change); `alloy fmt --test` + `alloy validate`; the LogQL rules through `lokitool rules lint` / `check` and their `team`/`namespace` labels; `nginx -t` of the frontend's `default.conf` with the image's own nginx |
| 6. dashboards | every dashboard query parses: PromQL with promtool, LogQL with lokitool |

It prints `PASS`/`FAIL` per check, lists the failed ones at the end and exits non-zero if any failed.

`pod-health-test.yml` fires every pod-health alert and checks its `team` and `node` labels, plus the negative cases
(a Succeeded pod is not "not ready", spec = available is quiet, an unlabelled namespace gives alerts without `team`).
`logging-pipeline-test.yml` fires each pipeline alert and checks that a healthy pipeline (and a missing object on
S3 GetObject) fires nothing.

## Destroy

```bash
cd terraform && terraform destroy     # one run, nothing to remove by hand first
```

Terraform removes it in reverse: our manifests (target group bindings deregister their pods while the LB controller,
its IAM access and the target groups still exist) → Helm releases → namespaces
(PVCs with their EBS volumes, while the EBS CSI driver still runs; then a 60 s pause for the volume deletions) → LB
controller, workstation → cluster. The Loki bucket is emptied and deleted (`force_destroy`). MySQL, Prometheus,
Alertmanager and Loki PVCs are deleted with their StatefulSets.

**If the destroy stops on a TargetGroupBinding** (`timeout while waiting for resource to be gone` after 5 minutes, on
`kubectl_manifest.frontend_tgb` or `platform_tgbs`): its finalizer is waiting for the LB controller. Terraform keeps
the workstation until every namespace is gone, so from the workstation:

```bash
kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=100     # why: save this, report it
kubectl get targetgroupbindings -A
kubectl -n expense patch targetgroupbinding frontend --type=merge -p '{"metadata":{"finalizers":null}}'
# (namespace monitoring: grafana, prometheus, alertmanager the same way)
```

then run `terraform destroy` again. Removing the finalizer by hand can leave pod IPs registered in a target group;
the target group itself is deleted a moment later by the same destroy.

Drill leftovers are deleted with their namespaces. After the destroy: no EBS volumes tagged with the cluster, no ENIs
of the VPC, no Route 53 records `<host>.<domain>`, no `expense-loki-*` bucket left.

Cost: about USD 0.31/hour while it runs (EKS control plane, NAT, nodes, ALB, workstation; S3 for the logs is cents). Destroy after
every class.

## Layout

```text
terraform/        the stack: VPC, EKS, ALB, workstation; k8s-platform.tf, logging.tf, k8s-expense.tf (inside the cluster)
k8s/platform/     namespaces, Grafana login, kps / blackbox / Loki / Alloy values, alloy/config.alloy, pod-health and
                  logging-pipeline rules, Loki/Alloy ServiceMonitors, UI target group bindings, dashboards
k8s/expense/      app (MySQL, backend, frontend, PDBs, TGB, lab Secrets), monitoring (ServiceMonitors, ScrapeConfigs,
                  rules, LogQL rules, AlertmanagerConfig), dashboards, k6 load test Jobs
drills/           15 failure drills + drills/logs/ L1-L9 (by hand, kubectl)
monitoring/       rule unit tests, k6 script and generator, pinned versions
scripts/          check.sh: static checks of rules, kps values, Alertmanager routing, Loki/Alloy, LogQL, nginx, dashboards
                  (--live: real routing, Loki ruler)
```
