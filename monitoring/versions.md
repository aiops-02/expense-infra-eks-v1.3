# Monitoring: pinned versions

Pinned on 2026-12-08 (v1.2), re-checked for v1.3 on 2026-12-09, logs added for v1.3.0 on 2026-12-10: each is the latest stable release on that day
(GitHub releases of `prometheus-community/helm-charts`, Docker Hub tags). Charts were pulled from the OCI registry
`oci://ghcr.io/prometheus-community/charts/<chart>` and their `values.yaml`, templates and CRDs read to confirm
every key used in `k8s/platform/kps-values.yaml.tftpl` and `k8s/platform/blackbox-values.yaml`.

Terraform installs everything (`terraform/k8s-platform.tf`, `terraform/logging.tf`, `terraform/k8s-expense.tf`). The
chart versions are the variables `kps_chart_version`, `blackbox_chart_version`, `loki_chart_version` and
`alloy_chart_version` (`terraform/variables.tf`; keep them in step with the table below). The Loki and Alloy charts come from
`https://grafana-community.github.io/helm-charts` (Loki) and `https://grafana.github.io/helm-charts` (Alloy).

| Component | Version | Notes |
| --- | --- | --- |
| `prometheus-community/kube-prometheus-stack` | **94.5.0** | Operator v0.95.2, Prometheus v3.16.0, Alertmanager v0.35.1, Grafana chart 14.7.1, kube-state-metrics chart 9.1.1, node-exporter chart 6.0.0 |
| `prometheus-community/prometheus-blackbox-exporter` | **12.1.0** | blackbox_exporter v0.30.0 |
| `prom/mysqld-exporter` | **v0.21.0** | `k8s/expense/app/mysql.yaml` (sidecar image) |
| `nginx/nginx-prometheus-exporter` | **1.5.4** | `k8s/expense/app/frontend.yaml` (sidecar image) |
| `aws-load-balancer-controller` (Terraform) | **3.7.0** | controller v3.7.0. `TargetGroupBinding` `elbv2.k8s.aws/v1beta1` has `spec.targetGroupName` (only `serviceRef` required): checked in the chart's `crds/crds.yaml` |
| `grafana/k6` | **2.4.0** | `k8s/expense/loadtest/k6-<profile>.yaml`. k6 v2 removed `externally-controlled`, `k6 login`, `--no-summary`: none used by the script |
| Terraform provider `alekc/kubectl` | **~> 2.4** (2.4.1 at build time) | `lazy_load = true` (providers.tf): the first plan, before the cluster exists, has no host yet. `kubectl_manifest` (server-side apply, no cluster access or CRDs at plan time), `kubectl_file_documents` (skips empty and comment-only documents). 2.4.1 waits for Deployment **and StatefulSet** rollouts (`wait_for_rollout`, default true) and compares Secret `stringData` as `data` (no drift). Read in the provider source at tag v2.4.1 |
| Terraform provider `hashicorp/time` | **~> 0.13** | `time_sleep.volume_cleanup`: 60 s pause on destroy only |
| Workstation: `promtool`, `amtool`, `yq` | **v3.16.0**, **v0.35.1**, **v4.54.3** | `prometheus_version`, `alertmanager_version`, `yq_version` (`terraform/variables.tf`), installed by the userdata from the GitHub releases into `/opt/<tool>-<version>` (checksum-verified). promtool/amtool match the kps chart's Prometheus/Alertmanager. Used by `scripts/check.sh` |
| `grafana-community/loki` (Helm) | **22.0.0** | Loki **3.7.11** (`loki_chart_version`). The community chart that replaced `grafana/loki`; `deploymentMode: Monolithic` is its name for the single binary |
| `grafana/alloy` (Helm) | **1.16.1** | Alloy **v1.22.1** (`alloy_chart_version`) |
| Workstation: `lokitool`, `alloy` | **v3.7.11**, **v1.22.1** | `loki_version`, `alloy_version`; from the GitHub release zips (`lokitool-linux-<arch>.zip`, `alloy-linux-<arch>.zip`), checked against the release `SHA256SUMS`, into `/opt/<tool>-<version>`. Used by `scripts/check.sh` (LogQL rules and dashboard queries, `alloy fmt` / `validate`) |
| Frontend image `joindevops/expense-frontend:eks-1.0.0` | nginx **1.30.8** (alpine) | its `nginx.conf` includes `conf.d/*.conf` inside `http {}`: `log_format`, `map` and `access_log` in our `default.conf` are valid there (`nginx -t` in `scripts/check.sh`) |
| Backend image `joindevops/expense-backend:eks-1.1.0` | Node.js 24.23.0 (alpine), JSON logs (pino 10.4.0, pino-http 11.0.0) | built from `expense-backend-v1.1` (the app team's code change; `eks-1.0.0` wrote plain text). One JSON line per finished request on stdout. Fields: `time` (ISO), `level` (text: info / warn / error; 5xx → error, 4xx → warn), `msg` (`POST /api/expenses 201`, `POST /api/auth/signin failed: ENOTFOUND`), `service`, `version` (= `APP_REF`), `request_id` (nginx's `X-Request-ID`, echoed in the response), `req.method`, `req.url`, `route` (the `route` label of `http_requests_total`; `unmatched` for a 404 or a malformed body), `res.statusCode`, `responseTime` (ms); a failed request carries `err.{type,message,code,errno,syscall,stack}` and, for DB errors, `db_host` in **that same line** (no separate error line). Not logged: `/api/health/*`, `/metrics`, bodies, headers, SQL text. Shutdown: msg `SIGTERM received, shutting down ...`, `shutdown complete`. `LOG_LEVEL` (default info) |
| LogQL names of the backend fields (checked with Loki 3.7.11 on real lines) | after `\| json` | `err_code`, `err_message`, `err_type`, `res_statusCode`, `req_method`, `req_url`, `responseTime`, `route`, `request_id`, `db_host`. The JSON `level` becomes `level_extracted` (the name `level` is taken by Alloy's structured metadata, which `\| level="error"` filters without `\| json`). MySQL scaled to 0: `err_code="ENOTFOUND"` (`getaddrinfo ENOTFOUND mysql`: the headless Service has no address) |
| Drill images | `busybox:1.36`, `polinux/stress`, `nginx:1.27-alpine` | `drills/`, `drills/logs/` |

## Service names and ports (from `helm template kps ... -f <rendered kps-values>`)

| Service (namespace `monitoring`) | Port | Pod port | Used in |
| --- | --- | --- | --- |
| `kps-prometheus` | 9090 (`http-web`) | 9090 | TargetGroupBinding `prometheus` (`k8s/platform/targetgroupbindings.yaml`) |
| `kps-alertmanager` | 9093 (`http-web`) | 9093 | TargetGroupBinding `alertmanager` |
| `grafana` | 80 (`http-web`) | 3000 (`grafana`) | TargetGroupBinding `grafana` |
| `blackbox-exporter` | 9115 (`http`) | 9115 | ScrapeConfigs `blackbox-public`/`blackbox-internal` (`k8s/expense/monitoring/scrapeconfigs.yaml.tftpl`) |
| `loki` | 3100 (`http-metrics`), 9095 (`grpc`) | 3100 | Alloy push URL, Grafana Loki datasource, ServiceMonitor `loki`, ruler check in `scripts/check.sh --live` |
| `loki-headless` | 3100 | 3100 | labelled `prometheus.io/service-monitor: "false"`: the ServiceMonitor excludes it (one target, not two) |
| `alloy` | 12345 (`http-metrics`) | 12345 | ServiceMonitor `alloy` (one target per node), Alloy UI via port-forward |

Other names that come from these values: Secret `alertmanager-kps-alertmanager` (rendered root config), Secret
`alertmanager-kps-alertmanager-generated` (what Alertmanager really runs: root config + every AlertmanagerConfig),
StatefulSets `prometheus-kps-prometheus` and `alertmanager-kps-alertmanager`, Grafana datasource uid `prometheus`
(chart default `grafana.sidecar.datasources.uid`, set explicitly), Alertmanager datasource uid `alertmanager`.

## Template variables (`k8s/**/*.tftpl`, all from `terraform.tfvars`)

| File | Variables |
| --- | --- |
| `k8s/platform/kps-values.yaml.tftpl` | `domain` (Prometheus/Alertmanager `externalUrl`, Grafana `root_url`), `alert_email_from`, `alert_email_platform` |
| `k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl` | `alert_email_expense`, `alert_email_from` |
| `k8s/expense/monitoring/scrapeconfigs.yaml.tftpl` | `domain` (the 3 public blackbox targets) |
| `k8s/platform/loki-values.yaml.tftpl` | `bucket` (S3 bucket, from `terraform/logging.tf`), `region` (`aws_region`), `retention` (`loki_retention_hours`) |

`k8s/platform/alloy/config.alloy` is **not** a template (`file()`, not `templatefile()`): `$1` in it is Alloy's own
syntax. The Alloy chart passes the config through Helm `tpl`, so it must not contain a double opening brace
(`scripts/check.sh` checks it).

Alertmanager templates (`{{ ... }}`) pass through `templatefile()` unchanged; a literal dollar-brace or percent-brace
would have to be doubled (none exist today). Rendered with sample values and checked: valid YAML, `helm template`
of the pinned chart succeeds, `amtool check-config` on the rendered root config succeeds.

## v1.3 values keys (each checked in kube-prometheus-stack 94.5.0)

| Key | Where it lands (checked with `helm template`) |
| --- | --- |
| `defaultRules.rules.kubernetesApps: false` | PrometheusRule `kps-kubernetes-apps` is not rendered (KubePodCrashLooping, KubeContainerWaiting ... gone). Every other default group stays |
| `defaultRules.additionalRuleLabels: {team: platform}` | all 117 rendered default alerts carry `team: platform` |
| `kube-state-metrics.metricLabelsAllowlist: ["namespaces=[team]"]` | KSM arg `--metric-labels-allowlist=namespaces=[team]` → `kube_namespace_labels{label_team}` |
| `prometheus.prometheusSpec.{serviceMonitor,podMonitor,rule,probe,scrapeConfig}NamespaceSelector: {}` | Prometheus CR: every namespace |
| `prometheus.prometheusSpec.enforcedNamespaceLabel: namespace` | Prometheus CR `spec.enforcedNamespaceLabel` |
| `prometheus.prometheusSpec.excludedFromEnforcement` | Prometheus CR. The CRD's `ObjectReference.resource` enum allows `prometheusrules, servicemonitors, podmonitors, probes, scrapeconfigs`; `name` optional (= every object of that kind in the namespace). The chart also prepends its own `kps-*` PrometheusRules on its own (harmless duplicates). **No fallback needed**: the pinned Operator supports it |
| `prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy`, same under `alertmanager.alertmanagerSpec` | CR `spec.persistentVolumeClaimRetentionPolicy` (`whenDeleted: Delete`: PVCs go on destroy) |
| `alertmanager.alertmanagerSpec.alertmanagerConfigSelector: {matchLabels: {release: kps}}` | Alertmanager CR |
| `alertmanager.alertmanagerSpec.alertmanagerConfigNamespaceSelector: {}` | Alertmanager CR (empty = every namespace; nil would mean only `monitoring`) |
| `alertmanager.alertmanagerSpec.alertmanagerConfigMatcherStrategy: {type: OnNamespace}` | Alertmanager CR (the Operator's default, written out) |

AlertmanagerConfig `monitoring.coreos.com/v1alpha1` (served, storage) in the pinned CRDs: `route.{receiver,
groupBy, groupWait, groupInterval, repeatInterval, routes, matchers[{name, value, matchType}]}`,
`slackConfigs[].{apiURL (SecretKeySelector), channel, sendResolved, title, text}`,
`emailConfigs[].{to, from, smarthost, authUsername, authPassword (SecretKeySelector), sendResolved}`.

Default alerts named in the root incident route: `KubeAPIDown`, `KubeAPIErrorBudgetBurn`, `KubeletDown` exist in
94.5.0; **`CoreDNSDown` does not** (the matcher is kept for charts that ship it; it costs nothing). `NodeNotReady`
and `ClusterWideImpact` are ours (`k8s/platform/rules/pod-health.yaml`).

## ScrapeConfig (blackbox jobs)

kube-prometheus-stack 94.5.0 ships the `ScrapeConfig` CRD as `monitoring.coreos.com/v1alpha1` (served, storage),
with `spec.jobName`, `staticConfigs[].targets/labels`, `metricsPath`, `scrapeInterval`, `relabelings`.
`scrapeConfigSelectorNilUsesHelmValues: true` (chart default, set explicitly), so a ScrapeConfig needs
`release: kps`. v1.3: they live in namespace `expense` (owned by the expense team), so the scrape pool in
Status → Targets is `scrapeConfig/expense/blackbox-public` and every probe series carries `namespace="expense"`.
`jobName` keeps the `job` label `blackbox-public`/`blackbox-internal`.

## Alertmanager file-based secrets

Alertmanager v0.35.1 supports both options used in the root config: `slack_configs[].api_url_file` and
`email_configs[].auth_password_file`. The expense AlertmanagerConfig uses Secret key references instead
(`apiURL`, `authPassword`); the Operator copies those values into the generated config.

## Values keys checked (from v1.2, unchanged)

Every key in `k8s/platform/kps-values.yaml.tftpl` and `k8s/platform/blackbox-values.yaml` exists in the pinned chart's
`values.yaml`, except these, which are commented out there and confirmed in the templates instead:

| Key | Read by |
| --- | --- |
| `grafana.fullnameOverride` | grafana chart `_helpers.tpl` |
| `grafana.sidecar.dashboards.folderAnnotation` | grafana chart `_pod.tpl` |
| `grafana.sidecar.dashboards.provider.foldersFromFilesStructure` | grafana chart `_config.tpl` |
| `fullnameOverride` (blackbox) | blackbox chart `_helpers.tpl` |

## Logs: chart facts (checked with `helm template` of the pinned charts)

Differences from what a reader of older Loki docs would expect:

| Item | Fact in Loki chart 22.0.0 / Alloy chart 1.16.1 |
| --- | --- |
| Mode | `deploymentMode: Monolithic` (old name `SingleBinary`): StatefulSet `loki`, 1 replica; `read`/`write`/`backend` set to 0, gateway, caches, canary and helm test off |
| Storage | `loki.storage.bucketNames.{chunks,ruler}` = our bucket; **no `admin` bucket** (enterprise only); no MinIO; no access keys: the S3 client (aws-sdk-go-v2) uses the default chain, which includes EKS Pod Identity (association `monitoring/loki`) |
| Tenancy | `auth_enabled: false`: one tenant `fake`; rule files land in `/rules/fake` |
| Rules sidecar | `sidecar.rules.searchNamespace` is a **string** (`ALL`), not a list (the schema rejects a list); label `loki_rule: "1"` |
| Auto labels | `discover_service_name: []` and `discover_log_levels: false`: otherwise Loki adds `service_name` / `detected_level` to every stream |
| Volume | `enableStatefulSetAutoDeletePVC: true`, `whenDeleted: Delete` (PVC goes on destroy), `whenScaled: Retain` (drill L7 scales to 0 and back without losing the WAL) |
| Alloy reload | the chart adds the `checksum/config` pod annotation only with `configReloader.enabled: false`: so the reloader is off and a config change rolls the DaemonSet |
| Alloy positions | hostPath `/var/lib/alloy` (`storagePath`), so a restarted Alloy pod continues where it stopped instead of re-reading or skipping lines |
| Alloy level | `stage.regex` takes `[error]`/`[warn]` from the nginx error log; `stage.json` takes `level` from JSON apps (the backend); a line that isn't JSON passes untouched; `stage.drop` (source `level`, value `debug`, reason `debug_level`) drops debug lines |
| Alloy discovery | `discovery.kubernetes` `attach_metadata { namespace = true }` gives `__meta_kubernetes_namespace_label_team`; a pod with several container ports is one file per container (duplicates are read once) |

### Metric names used by the pipeline rules and the Logging pipeline dashboard

| Source | Metrics |
| --- | --- |
| Alloy | `loki_source_file_read_lines_total`, `loki_source_file_files_active_total`, `loki_process_dropped_lines_total{reason}`, `loki_write_sent_bytes_total`, `loki_write_dropped_entries_total{reason}`, `loki_write_batch_retries_total`, `loki_write_request_duration_seconds_count{status_code}`, `prometheus_sd_kubernetes_events_total{role,event}` |
| Loki | `loki_distributor_lines_received_total`, `loki_distributor_bytes_received_total`, `loki_discarded_samples_total{reason,tenant}`, `loki_ingester_memory_streams`, `loki_ingester_memory_chunks`, `loki_ingester_chunks_flushed_total{reason}`, `loki_s3_request_duration_seconds{operation,status_code}` (`status_code` is only `200` or `500`) |

## Retention

Metrics: `retention: 15d`, `retentionSize: 8GB` on a 10Gi gp3 volume. Same edge rule as VM v1.5: no rule or dashboard
uses a range longer than `[15d]`. 30-day SLO, error budget and SLA belong in Mimir.

Logs: `retention_period` = `loki_retention_hours` (168 h = 7 days, whole days between 1 and 30), enforced by the
compactor (`retention_enabled: true`, `delete_request_store: s3`). The bucket's lifecycle rule expires objects after
30 days as a safety net and aborts unfinished multipart uploads.
