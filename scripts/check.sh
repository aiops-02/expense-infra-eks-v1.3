#!/usr/bin/env bash
# Static checks of the monitoring config. Run on the workstation (Linux), from anywhere in the repo.
#
#   scripts/check.sh          no cluster needed (internet only, to fetch the charts):
#                               1. rules       promtool check rules + promtool test rules (the three PrometheusRules)
#                               2. kps         helm template with the rendered values (sample domain/e-mails)
#                               3. alertmanager amtool check-config on the root config from that render
#                               4. routes      the six README route tests, against the root config with the
#                                              expense AlertmanagerConfig merged in the way the Operator does
#                               5. logs        Loki + Alloy helm template, alloy fmt/validate of config.alloy,
#                                              LogQL rules (lokitool lint/check, team + namespace labels),
#                                              nginx -t of the frontend's default.conf with the image's nginx
#                               6. dashboards  every query parses: PromQL with promtool, LogQL with lokitool
#   scripts/check.sh --live   the six route tests against the config Alertmanager really runs
#                             (Secret alertmanager-kps-alertmanager-generated), and the Loki ruler has
#                             loaded the expense log rules; needs kubectl access
#
# Needs promtool, amtool, lokitool, alloy, yq, jq, helm (the workstation userdata installs them);
# kubectl for --live. nginx -t runs the frontend image with docker or podman if there is one
# (laptop), otherwise as a short-lived pod in namespace default (workstation: needs the cluster).
# Exit code 0 only if every check passed; every failed check is listed at the end.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2   # repo root

MODE="${1:-offline}"
case "$MODE" in
  offline | --live) ;;
  *) echo "usage: scripts/check.sh [--live]" >&2; exit 2 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILED=()
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED+=("$1"); }
# check <name> <command...>: runs it, shows its output only if it fails.
check() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then pass "$name"; else printf '%s\n' "$out" | sed 's/^/      /'; fail "$name"; fi
}
section() { printf '\n==> %s\n' "$*"; }

need="amtool yq jq"
[ "$MODE" = offline ] && need="$need promtool helm lokitool alloy"
[ "$MODE" = --live ] && need="$need kubectl"
for t in $need; do
  command -v "$t" >/dev/null || { echo "missing tool: $t (installed by the workstation userdata)" >&2; exit 2; }
done

# ---- The six route tests (README, "Verify the routing"). expected|labels --------
# "null" in a result means: stop, send nothing more. expense-slack,null = expense only.
ROUTE_TESTS='expense/expense-alerting/expense-slack,null|alertname=PodCrashLooping namespace=expense team=expense severity=warning
expense/expense-alerting/expense-critical,null|alertname=BackendDown namespace=expense team=expense severity=critical
platform|alertname=PodCrashLooping namespace=sandbox-a severity=warning
platform-incident|alertname=ClusterWideImpact team=platform severity=critical
platform-incident|alertname=NodeNotReady team=platform severity=critical node=x
expense/expense-alerting/expense-slack,platform|alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning'

# route_tests <alertmanager config file> <label for the output>
route_tests() {
  local cfg="$1" tag="$2" expected labels got
  while IFS='|' read -r expected labels; do
    # shellcheck disable=SC2086 # labels are separate arguments on purpose
    got="$(amtool config routes test --config.file="$cfg" $labels 2>&1 | tr -d '\r')"
    if [ "$got" = "$expected" ]; then
      pass "$tag: $labels -> $got"
    else
      echo "      expected: $expected"
      echo "      got:      $got"
      fail "$tag: $labels"
    fi
  done <<<"$ROUTE_TESTS"
}

summary() {
  echo
  if [ "${#FAILED[@]}" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
    exit 0
  fi
  echo "FAILED CHECKS (${#FAILED[@]}):"
  printf '  - %s\n' "${FAILED[@]}"
  exit 1
}

# ================================================================== --live
if [ "$MODE" = --live ]; then
  section "routes: the generated config in the cluster"
  if kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated \
    -o jsonpath='{.data.alertmanager\.yaml\.gz}' | base64 -d | gunzip >"$WORK/am-live.yaml" 2>/dev/null &&
    [ -s "$WORK/am-live.yaml" ]; then
    pass "read Secret alertmanager-kps-alertmanager-generated"
    echo "      route order (top level): $(yq -o=json -I=0 '[.route.routes[] | .receiver + (select(.continue == true) | " (continue)" // "")]' "$WORK/am-live.yaml")"
    route_tests "$WORK/am-live.yaml" "live route"
  else
    fail "read Secret alertmanager-kps-alertmanager-generated (kubectl access? kps installed?)"
  fi

  section "logs: the Loki ruler (tenant fake) has the expense rules"
  check "live: Loki ruler lists group expense_logs (BackendErrorLogsHigh, BackendCannotReachMySQL, FrontendServing5xx)" bash -c '
    kubectl get --raw "/api/v1/namespaces/monitoring/services/loki:3100/proxy/prometheus/api/v1/rules" |
      jq -e "[.data.groups[] | select(.name == \"expense_logs\") | .rules[].name] | sort == [\"BackendCannotReachMySQL\", \"BackendErrorLogsHigh\", \"FrontendServing5xx\"]"'
  summary
fi

# ================================================================== offline
# Sample values for the .tftpl files (Terraform fills in the real ones from terraform.tfvars).
SAMPLE_DOMAIN="example.com"
SAMPLE_FROM="lab.sender@gmail.com"
SAMPLE_PLATFORM="platform-team@example.com"
SAMPLE_EXPENSE="expense-team@example.com"
SAMPLE_BUCKET="expense-loki-123456789012-us-east-1"
SAMPLE_REGION="us-east-1"
SAMPLE_RETENTION="168"

# render <file.tftpl> <out>: what templatefile() does for our variables. Fails on any other
# ${...}; afterwards undoes Terraform's escapes ($${ -> ${, %%{ -> %{).
render() {
  sed -e "s/\${domain}/$SAMPLE_DOMAIN/g" \
    -e "s/\${alert_email_from}/$SAMPLE_FROM/g" \
    -e "s/\${alert_email_platform}/$SAMPLE_PLATFORM/g" \
    -e "s/\${alert_email_expense}/$SAMPLE_EXPENSE/g" \
    -e "s/\${bucket}/$SAMPLE_BUCKET/g" \
    -e "s/\${region}/$SAMPLE_REGION/g" \
    -e "s/\${retention}/$SAMPLE_RETENTION/g" "$1" >"$2.tmp" || return 1
  if grep -n '\(^\|[^$]\)\${' "$2.tmp"; then
    echo "$1: unknown template variable (above)"
    return 1
  fi
  sed -e 's/\$\${/${/g' -e 's/%%{/%{/g' "$2.tmp" >"$2" && rm -f "$2.tmp"
}

# ---- 1. rules -------------------------------------------------------------------
section "1. rules (promtool)"
mkdir -p monitoring/tests/rendered   # git-ignored; the *-test.yml files read it
check "rules: extract .spec of the three PrometheusRules" bash -c '
  yq ".spec" k8s/expense/monitoring/rules/expense-rules.yaml >monitoring/tests/rendered/expense-rules.yaml &&
  yq ".spec" k8s/platform/rules/pod-health.yaml >monitoring/tests/rendered/pod-health.yaml &&
  yq ".spec" k8s/platform/rules/logging-pipeline.yaml >monitoring/tests/rendered/logging-pipeline.yaml'
check "rules: promtool check rules" promtool check rules \
  monitoring/tests/rendered/expense-rules.yaml monitoring/tests/rendered/pod-health.yaml \
  monitoring/tests/rendered/logging-pipeline.yaml
check "rules: promtool test rules (expense-rules, pod-health, logging-pipeline)" bash -c \
  'cd monitoring/tests && promtool test rules expense-rules-test.yml pod-health-test.yml logging-pipeline-test.yml'

# ---- 2. kps: render + helm template ----------------------------------------------
section "2. kube-prometheus-stack (helm template)"
# tf_default <variable>: the default of a variable in terraform/variables.tf
tf_default() { awk -v v="variable \"$1\"" 'index($0, v) == 1 { f = 1 } f && $1 == "default" { gsub(/"/, "", $3); print $3; exit }' terraform/variables.tf; }
KPS_VERSION="$(tf_default kps_chart_version)"
check "kps: render kps-values.yaml.tftpl (sample values)" render k8s/platform/kps-values.yaml.tftpl "$WORK/kps-values.yaml"
check "kps: helm template kube-prometheus-stack ${KPS_VERSION:-?} (version from terraform/variables.tf)" bash -c "
  [ -n '$KPS_VERSION' ] &&
  helm template kps kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
    --version '$KPS_VERSION' -n monitoring -f '$WORK/kps-values.yaml' >'$WORK/kps.yaml'"

# expect <name> <yq expression over ALL documents of the rendered chart> <expected output>
expect() {
  local got
  got="$(yq ea "$2" "$WORK/kps.yaml" 2>&1 | tr -d '\r' | grep -v '^---$')"
  if [ "$got" = "$3" ]; then pass "$1"; else echo "      expected: $3"; echo "      got:      $got"; fail "$1"; fi
}
if [ -s "$WORK/kps.yaml" ]; then
  expect "kps: Prometheus enforcedNamespaceLabel = namespace" 'select(.kind == "Prometheus") | .spec.enforcedNamespaceLabel' "namespace"
  expect "kps: Alertmanager selects AlertmanagerConfigs labelled release=kps" 'select(.kind == "Alertmanager") | .spec.alertmanagerConfigSelector.matchLabels.release' "kps"
  expect "kps: Alertmanager matcher strategy OnNamespace" 'select(.kind == "Alertmanager") | .spec.alertmanagerConfigMatcherStrategy.type' "OnNamespace"
  expect "kps: no kubernetes-apps default rules" '[select(.kind == "PrometheusRule" and .metadata.name == "kps-kubernetes-apps")] | length' "0"
  expect "kps: KSM exports the namespace label team" 'select(.kind == "Deployment" and .metadata.name == "kps-kube-state-metrics") | .spec.template.spec.containers[0].args[] | select(test("labels-allowlist"))' "--metric-labels-allowlist=namespaces=[team]"
  expect "kps: Grafana datasource Loki (uid loki, http://loki.monitoring.svc:3100)" 'select(.kind == "ConfigMap" and .metadata.name == "kps-grafana-datasource") | .data["datasource.yaml"] | from_yaml | .datasources[] | select(.uid == "loki") | .type + " " + .url' "loki http://loki.monitoring.svc:3100"
fi

# ---- 3. alertmanager root config ---------------------------------------------------
section "3. Alertmanager root config (amtool)"
check "alertmanager: extract the root config from Secret alertmanager-kps-alertmanager" bash -c "
  yq 'select(.kind == \"Secret\" and .metadata.name == \"alertmanager-kps-alertmanager\") | .data[\"alertmanager.yaml\"]' '$WORK/kps.yaml' |
    tr -d '\r' | grep -v '^---\$' | base64 -d >'$WORK/am-root.yaml' && [ -s '$WORK/am-root.yaml' ]"
check "alertmanager: amtool check-config (root config)" amtool check-config "$WORK/am-root.yaml"

# ---- 4. routes: emulated Operator merge ------------------------------------------
# The Operator puts each AlertmanagerConfig's route IN FRONT of the root routes, with a
# namespace="<its namespace>" matcher (OnNamespace) and continue: true; receivers are
# renamed <namespace>/<name>/<receiver>. Built here from the rendered expense file, so the
# emulation follows that file. The real result: scripts/check.sh --live.
section "4. routes (root config + expense AlertmanagerConfig, merged like the Operator)"
check "routes: render alertmanagerconfig.yaml.tftpl (sample values)" \
  render k8s/expense/monitoring/alertmanagerconfig.yaml.tftpl "$WORK/amc.yaml"
check "routes: build the emulated generated config" bash -c "
  export AMC_PREFIX=\"\$(yq '.metadata.namespace + \"/\" + .metadata.name + \"/\"' '$WORK/amc.yaml')\" &&
  export TEAM_ROUTE=\"\$(yq -o=json -I=0 '{
      \"receiver\": strenv(AMC_PREFIX) + .spec.route.receiver,
      \"matchers\": [\"namespace=\\\"\" + .metadata.namespace + \"\\\"\"],
      \"continue\": true,
      \"routes\": [.spec.route.routes[] | {
        \"receiver\": strenv(AMC_PREFIX) + .receiver,
        \"matchers\": [.matchers[] | .name + (.matchType // \"=\") + \"\\\"\" + .value + \"\\\"\"]}]
    }' '$WORK/amc.yaml')\" &&
  export TEAM_RECEIVERS=\"\$(yq -o=json -I=0 '[.spec.receivers[] | {\"name\": strenv(AMC_PREFIX) + .name}]' '$WORK/amc.yaml')\" &&
  yq '.route.routes = [env(TEAM_ROUTE)] + .route.routes | .receivers += env(TEAM_RECEIVERS)' '$WORK/am-root.yaml' >'$WORK/am-emulated.yaml' &&
  amtool check-config '$WORK/am-emulated.yaml'"
if [ -s "$WORK/am-emulated.yaml" ]; then
  route_tests "$WORK/am-emulated.yaml" "route"
else
  fail "route tests skipped: no emulated config"
fi

# ---- 5. logs: Loki, Alloy, LogQL rules, the frontend's nginx config -----------------
section "5. logs (Loki, Alloy, LogQL rules, nginx)"
LOKI_VERSION="$(tf_default loki_chart_version)"
ALLOY_VERSION="$(tf_default alloy_chart_version)"
check "logs: render loki-values.yaml.tftpl (sample bucket/region/retention)" render k8s/platform/loki-values.yaml.tftpl "$WORK/loki-values.yaml"
check "logs: helm template loki ${LOKI_VERSION:-?} (community chart, version from terraform/variables.tf)" bash -c "
  [ -n '$LOKI_VERSION' ] &&
  helm template loki loki --repo https://grafana-community.github.io/helm-charts \
    --version '$LOKI_VERSION' -n monitoring -f '$WORK/loki-values.yaml' >'$WORK/loki.yaml'"
# expect_in <file> <name> <yq expression over all documents> <expected output>
expect_in() {
  local got
  got="$(yq ea "$3" "$1" 2>&1 | tr -d '\r' | grep -v '^---$')"
  if [ "$got" = "$4" ]; then pass "$2"; else echo "      expected: $4"; echo "      got:      $got"; fail "$2"; fi
}
if [ -s "$WORK/loki.yaml" ]; then
  expect_in "$WORK/loki.yaml" "logs: one Loki StatefulSet, 1 replica, service account loki" 'select(.kind == "StatefulSet") | .metadata.name + " " + (.spec.replicas | tostring) + " " + .spec.template.spec.serviceAccountName' "loki 1 loki"
  expect_in "$WORK/loki.yaml" "logs: Service loki has port 3100 (Alloy, Grafana, ruler URLs)" 'select(.kind == "Service" and .metadata.name == "loki") | .spec.ports[] | select(.port == 3100) | .name' "http-metrics"
  expect_in "$WORK/loki.yaml" "logs: rules sidecar watches loki_rule=1 in ALL namespaces into /rules/fake" 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "loki-sc-rules") | [.env[] | select(.name == "LABEL" or .name == "LABEL_VALUE" or .name == "NAMESPACE" or .name == "FOLDER") | .value] | join(" ")' "loki_rule 1 /rules/fake ALL"
  expect_in "$WORK/loki.yaml" "logs: Loki config: tenantless, retention, ruler -> kps Alertmanager" 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data["config.yaml"] | from_yaml | [.auth_enabled, .limits_config.retention_period, .compactor.retention_enabled, .ruler.alertmanager_url] | map(tostring) | join(" ")' "false ${SAMPLE_RETENTION}h true http://kps-alertmanager.monitoring.svc:9093"
  expect_in "$WORK/loki.yaml" "logs: no access keys in the Loki config (Pod Identity)" 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data["config.yaml"] | from_yaml | [.. | select(key == "access_key_id" or key == "secret_access_key" or key == "accessKeyId" or key == "secretAccessKey") | select(. != null)] | length' "0"
fi
check "logs: helm template alloy ${ALLOY_VERSION:-?} with config.alloy" bash -c "
  [ -n '$ALLOY_VERSION' ] &&
  F=k8s/platform/alloy/config.alloy yq -n '.alloy.configMap.content = load_str(strenv(F))' >'$WORK/alloy-content.yaml' &&
  helm template alloy alloy --repo https://grafana.github.io/helm-charts --version '$ALLOY_VERSION' -n monitoring \
    -f k8s/platform/alloy-values.yaml -f '$WORK/alloy-content.yaml' >'$WORK/alloy.yaml'"
if [ -s "$WORK/alloy.yaml" ]; then
  expect_in "$WORK/alloy.yaml" "logs: Alloy is a DaemonSet that rolls on a config change (checksum/config)" 'select(.kind == "DaemonSet") | .spec.template.metadata.annotations | has("checksum/config")' "true"
fi
check "logs: alloy fmt (config.alloy is formatted)" alloy fmt --test k8s/platform/alloy/config.alloy
check "logs: alloy validate (config.alloy)" alloy validate k8s/platform/alloy/config.alloy
check "logs: no double curly braces in config.alloy (the chart runs it through Helm tpl)" bash -c '! grep -n "{{" k8s/platform/alloy/config.alloy'

check "logs: extract the expense LogQL rules (ConfigMap expense-loki-rules)" bash -c "
  yq '.data[\"expense-logs.yaml\"]' k8s/expense/monitoring/loki-rules.yaml >'$WORK/expense-logs.yaml' && [ -s '$WORK/expense-logs.yaml' ]"
check "logs: lokitool rules lint (LogQL parses)" lokitool rules lint --dry-run "$WORK/expense-logs.yaml"
check "logs: lokitool rules check" lokitool rules check "$WORK/expense-logs.yaml"
check "logs: every LogQL alert carries team=expense, namespace=expense, severity, annotation logql" bash -c "
  bad=\"\$(yq '[.groups[].rules[] | select(.labels.team != \"expense\" or .labels.namespace != \"expense\" or .labels.severity == null or .annotations.logql == null) | .alert] | join(\" \")' '$WORK/expense-logs.yaml')\" &&
  [ -z \"\$bad\" ] || { echo \"missing labels/annotation: \$bad\"; exit 1; }"

# nginx -t with the frontend image's own nginx (and its nginx.conf, which includes our file inside
# http {}). "backend" must resolve at config test time: mapped to 127.0.0.1.
nginx_test() {
  local conf="$WORK/default.conf" image runtime
  yq 'select(.kind == "ConfigMap" and .metadata.name == "frontend-nginx") | .data["default.conf"]' k8s/expense/app/frontend.yaml >"$conf" &&
    [ -s "$conf" ] || { echo "no default.conf in k8s/expense/app/frontend.yaml"; return 1; }
  image="$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "frontend") | .image' k8s/expense/app/frontend.yaml)"
  echo "image: $image"
  runtime="$(command -v docker || command -v podman)"
  if [ -n "$runtime" ]; then
    "$runtime" run --rm --add-host backend:127.0.0.1 --entrypoint nginx \
      -v "$conf:/etc/nginx/conf.d/default.conf:ro" "$image" -t
  elif kubectl get --raw /version >/dev/null 2>&1; then
    kubectl -n default run "nginx-t-$$" --rm -i --quiet --restart=Never --image="$image" --command -- \
      sh -c 'echo "127.0.0.1 backend" >>/etc/hosts && cat >/etc/nginx/conf.d/default.conf && nginx -t' <"$conf"
  else
    echo "no docker/podman here and no cluster access: run it on the workstation (pod in namespace default)"
    return 1
  fi
}
check "logs: nginx -t of the frontend's default.conf (image's nginx)" nginx_test

# ---- 6. dashboards ------------------------------------------------------------------
# Every query of every dashboard, Grafana variables replaced ($__rate_interval -> 5m,
# $__range -> 1h, $__interval / $__auto -> 1m, any other $var -> .*):
#   PromQL (datasource prometheus) -> recording rules -> promtool check rules
#   LogQL  (datasource loki)       -> metric queries as they are, log queries wrapped in
#                                     count_over_time(... [1m]) -> lokitool rules lint
section "6. dashboard queries (promtool, lokitool)"
check "dashboards: valid JSON" bash -c 'for f in k8s/*/dashboards/*.json; do jq empty "$f" || { echo "$f"; exit 1; }; done'
# dashboard_rules <prometheus|loki>: every target of that datasource type as a rule group
dashboard_rules() {
  jq -s --arg ds "$1" '{groups: [{name: "dashboards", rules: (
      [.[] | .. | objects | select(has("targets")) | . as $p | .targets[]
        | select(((.datasource.type // $p.datasource.type) // "prometheus") == $ds) | .expr | strings]
      | map(gsub("\\$__rate_interval"; "5m") | gsub("\\$__range"; "1h") | gsub("\\$__interval"; "1m") | gsub("\\$__auto"; "1m")
            | gsub("\\$[A-Za-z_][A-Za-z0-9_]*"; ".*")
            | if $ds == "loki" and startswith("{") then "count_over_time(" + . + " [1m])" else . end)
      | to_entries | map({record: ("dashboard:query" + (.key | tostring)), expr: .value}))}]}' k8s/*/dashboards/*.json
}
check "dashboards: every PromQL query parses (promtool)" bash -c "
  $(declare -f dashboard_rules); dashboard_rules prometheus >'$WORK/dashboard-promql.json' &&
  echo \"\$(jq '.groups[0].rules | length' '$WORK/dashboard-promql.json') queries\" &&
  promtool check rules '$WORK/dashboard-promql.json'"
check "dashboards: every LogQL query parses (lokitool)" bash -c "
  $(declare -f dashboard_rules); dashboard_rules loki | yq -P >'$WORK/dashboard-logql.yaml' &&
  echo \"\$(yq '.groups[0].rules | length' '$WORK/dashboard-logql.yaml') queries\" &&
  lokitool rules lint --dry-run '$WORK/dashboard-logql.yaml'"

summary
