#!/usr/bin/env bash
#
# check-logging.sh — verify an OpenShift Logging installation (LokiStack on
# ODF/NooBaa) end to end, following Red Hat OpenShift Logging 6.7 best
# practices:
#
#   https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7
#
# Checks mirror the install steps in this repository's README and the
# "Verify cluster prerequisites", "Troubleshoot the installation", and
# "Enable the Logs tab" chapters of the 6.7 docs:
#
#   - Operators installed and their CSVs Succeeded
#   - LokiStack CR exists, storage class valid, schema effectiveDate sane
#   - S3 credential secret complete
#   - ODF/NooBaa Ready, BackingStore Ready, ObjectBucketClaim Bound
#   - Collector service account + RBAC bindings
#   - ClusterLogForwarder conditions, pipelines, collector DaemonSet
#     readiness and memory limit
#   - All PVCs Bound (Pending PVCs = the classic silent failure)
#   - Logging UIPlugin registered with the console (Observe -> Logs tab)
#   - Recent collector logs scanned for known error signatures
#     (schema rejection, rate limiting, TLS failures)
#
# With --export, also captures a read-only diagnostic bundle (CRs, RBAC,
# storage resources, events, node list, recent collector logs) suitable for
# offline or remote troubleshooting; credentials are redacted unless
# --with-secrets is given.
#
# Read-only: never creates, patches, or deletes anything (the bundle is
# written to the local filesystem only).
#
# Requirements: oc (logged in, cluster-admin recommended), jq.
#
# Exit codes: 0 = no failures (warnings allowed), 1 = one or more failures,
#             2 = environment problem (cannot reach cluster, missing tool).

set -uo pipefail

SCRIPT_VERSION="1.1.0"

# --------------------------------------------------------------------------
# Configuration (env vars provide defaults; flags override)
# --------------------------------------------------------------------------
LOG_NS="${LOG_NAMESPACE:-openshift-logging}"
STORAGE_NS="${STORAGE_NAMESPACE:-openshift-storage}"
LOKISTACK_NAME="${LOKISTACK_NAME:-lokistack}"
CLF_NAME="${CLF_NAME:-instance}"
OBC_NAME="${OBC_NAME:-loki-bucket-odf}"
S3_SECRET_NAME="${S3_SECRET_NAME:-lokistack-s3}"
COLLECTOR_SA="${COLLECTOR_SA:-logging-collector}"
MIN_MEM_GIB="${MIN_COLLECTOR_MEMORY_GIB:-8}"
SKIP_LOG_SCAN=0
DIAG_REQ=0
DIAG_DIR="${DIAG_DIR:-}"
WITH_SECRETS=0
[[ "${DIAG_WITH_SECRETS:-}" =~ ^[1yYtT] ]] && WITH_SECRETS=1
DIAG_LOG_LINES="${DIAG_LOG_LINES:-200}"
[[ "$DIAG_LOG_LINES" =~ ^[0-9]+$ ]] || { echo "error: --diag-log-lines must be a positive integer" >&2; exit 2; }
BUNDLE_PATH=""
MANIFEST=""

usage() {
  cat <<EOF
Usage: ${0##*/} [options]

Verifies an OpenShift Logging (LokiStack) installation, read-only.
Requires 'oc' (authenticated) and 'jq'.

Options:
  -n, --namespace NAME        Logging namespace            (default: $LOG_NS)
      --storage-namespace NS  ODF namespace                (default: $STORAGE_NS)
      --lokistack NAME        LokiStack CR name           (default: $LOKISTACK_NAME)
      --clf NAME              ClusterLogForwarder name    (default: $CLF_NAME)
      --obc NAME              ObjectBucketClaim name      (default: $OBC_NAME)
      --secret NAME           S3 credential secret name   (default: $S3_SECRET_NAME)
      --sa NAME               Collector service account   (default: $COLLECTOR_SA)
      --min-memory-gi N       Min collector memory limit  (default: $MIN_MEM_GIB)
      --no-log-scan           Skip scanning collector pod logs
  -h, --help                  Show this help

Diagnostic bundle (--export):
  --export [DIR]        Capture a read-only diagnostic bundle into DIR
                        (default: logging-diag-<UTC timestamp>)
  --with-secrets        Include unredacted S3 credentials in the bundle
  --diag-log-lines N    Log lines per collector pod in the bundle (default: 200)

Each option also reads its env var counterpart (LOG_NAMESPACE,
STORAGE_NAMESPACE, LOKISTACK_NAME, CLF_NAME, OBC_NAME, S3_SECRET_NAME,
COLLECTOR_SA, MIN_COLLECTOR_MEMORY_GIB, DIAG_DIR, DIAG_WITH_SECRETS,
DIAG_LOG_LINES).

Exit codes: 0 = no failures (warnings allowed)
            1 = one or more failures
            2 = cannot run (oc/jq missing, cluster unreachable)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--namespace)         LOG_NS="$2"; shift 2 ;;
    --storage-namespace)    STORAGE_NS="$2"; shift 2 ;;
    --lokistack)            LOKISTACK_NAME="$2"; shift 2 ;;
    --clf)                  CLF_NAME="$2"; shift 2 ;;
    --obc)                  OBC_NAME="$2"; shift 2 ;;
    --secret)               S3_SECRET_NAME="$2"; shift 2 ;;
    --sa)                   COLLECTOR_SA="$2"; shift 2 ;;
      --min-memory-gi)        MIN_MEM_GIB="$2"; shift 2 ;;
    --no-log-scan)          SKIP_LOG_SCAN=1; shift ;;
    --export)
      DIAG_REQ=1
      if [[ $# -ge 2 && "$2" != -* ]]; then DIAG_DIR="$2"; shift 2; else shift 1; fi
      ;;
    --with-secrets)        WITH_SECRETS=1; shift ;;
    --diag-log-lines)      DIAG_LOG_LINES="$2"; shift 2 ;;
    -h|--help)              usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# --------------------------------------------------------------------------
# Output helpers
# --------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_OK=$'\e[32m';  C_WARN=$'\e[33m'; C_FAIL=$'\e[31m'
  C_INFO=$'\e[36m'; C_BOLD=$'\e[1m';  C_OFF=$'\e[0m'
else
  C_OK=""; C_WARN=""; C_FAIL=""; C_INFO=""; C_BOLD=""; C_OFF=""
fi

PASS=0; WARN=0; FAIL=0

section() { printf '\n%s== %s%s\n' "$C_BOLD" "$1" "$C_OFF"; }
pass()    { PASS=$((PASS+1)); printf '  %s[ OK ]%s %s\n' "$C_OK"   "$C_OFF" "$1"; }
warn()    { WARN=$((WARN+1)); printf '  %s[WARN]%s %s\n' "$C_WARN" "$C_OFF" "$1"; }
fail()    { FAIL=$((FAIL+1)); printf '  %s[FAIL]%s %s\n' "$C_FAIL" "$C_OFF" "$1"; }
info()    { printf '        %s%s%s\n' "$C_INFO" "$1" "$C_OFF"; }

# mem_to_mib converts a Kubernetes quantity (Ki/Mi/Gi/Ti or raw bytes) to MiB.
mem_to_mib() {
  local v="$1" n u
  [[ -z "$v" ]] && { echo 0; return; }
  n="${v//[KkMmGgTt]/}"; n="${n//[Ii]/}"
  u="${v//[0-9]/}"
  case "$u" in
    Ki|"") echo $(( n / 1024 )) ;;
    Mi)    echo "$n" ;;
    Gi)    echo $(( n * 1024 )) ;;
    Ti)    echo $(( n * 1024 * 1024 )) ;;
    *)     echo 0 ;;
  esac
}

# condition_report <json> <type> <expected-status> <label>
condition_report() {
  local j="$1" t="$2" want="$3" label="$4" st
  st=$(jq -r --arg t "$t" '.status.conditions[]? | select(.type==$t) | .status' <<<"$j" 2>/dev/null | head -1)
  if [[ -z "$st" ]]; then
    warn "$label: condition '$t' not reported"
  elif [[ "$st" == "$want" ]]; then
    pass "$label ($t=$st)"
  else
    fail "$label ($t=$st)"
  fi
}

# --------------------------------------------------------------------------
# Preflight
# --------------------------------------------------------------------------
for bin in oc jq; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "error: '$bin' is required but not found in PATH" >&2
    exit 2
  fi
done

who=$(oc whoami 2>/dev/null)
if [[ -z "$who" ]]; then
  echo "error: 'oc whoami' failed — not logged in or cluster unreachable" >&2
  exit 2
fi
server=$(oc whoami --show-server 2>/dev/null)

printf '%sOpenShift Logging installation check%s\n' "$C_BOLD" "$C_OFF"
printf '  cluster : %s\n' "${server:-unknown}"
printf '  user    : %s\n' "$who"
printf '  targets : logging=%s storage=%s lokistack=%s clf=%s obc=%s\n' \
  "$LOG_NS" "$STORAGE_NS" "$LOKISTACK_NAME" "$CLF_NAME" "$OBC_NAME"

# --------------------------------------------------------------------------
# 1. Operators
# --------------------------------------------------------------------------
section "1. Operators"

csv_in_ns() { # <namespace> <name-regex> -> "name phase" lines
  oc get csv -n "$1" -o json 2>/dev/null \
    | jq -r --arg p "$2" '.items[]? | select(.metadata.name | test($p)) | "\(.metadata.name) \(.status.phase)"'
}

logging_csv=$(csv_in_ns "$LOG_NS" '^cluster-logging')
if [[ -z "$logging_csv" ]]; then
  fail "cluster-logging CSV not found in namespace '$LOG_NS' (is the Logging Operator installed?)"
else
  phase=${logging_csv##* }
  if [[ "$phase" == "Succeeded" ]]; then
    pass "Logging Operator installed: ${logging_csv% *}"
  else
    fail "Logging Operator CSV '${logging_csv% *}' phase is '$phase' (expected Succeeded)"
  fi
fi

loki_csv=$(csv_in_ns openshift-operators-redhat '^loki-operator')
if [[ -z "$loki_csv" ]]; then
  fail "loki-operator CSV not found in namespace 'openshift-operators-redhat' (is the Loki Operator installed?)"
else
  phase=${loki_csv##* }
  if [[ "$phase" == "Succeeded" ]]; then
    pass "Loki Operator installed: ${loki_csv% *}"
  else
    fail "Loki Operator CSV '${loki_csv% *}' phase is '$phase' (expected Succeeded)"
  fi
fi

coo_csv=$(oc get csv -A -o json 2>/dev/null | jq -r '.items[]? | select(.metadata.name | test("cluster-observability-operator")) | .status.phase' | head -1)
if [[ "$coo_csv" == "Succeeded" ]]; then
  pass "Cluster Observability Operator installed (needed for the console Logs tab)"
elif [[ -n "$coo_csv" ]]; then
  fail "Cluster Observability Operator CSV phase is '$coo_csv' (expected Succeeded)"
else
  warn "Cluster Observability Operator not found — the Observe -> Logs console tab will not work (see step 13)"
fi

# --------------------------------------------------------------------------
# 2. Namespace
# --------------------------------------------------------------------------
section "2. Logging namespace"

if oc get ns "$LOG_NS" >/dev/null 2>&1; then
  pass "namespace '$LOG_NS' exists"
else
  fail "namespace '$LOG_NS' does not exist"
  printf '\n%sAborting: the logging namespace is missing; further checks would all fail.%s\n' "$C_FAIL" "$C_OFF"
  printf '\n%sSummary:%s %d passed, %d warnings, %d failed\n' "$C_BOLD" "$C_OFF" "$PASS" "$WARN" "$FAIL"
  exit 1
fi

# --------------------------------------------------------------------------
# 3. LokiStack custom resource
# --------------------------------------------------------------------------
section "3. LokiStack"

ls_json=$(oc get lokistack "$LOKISTACK_NAME" -n "$LOG_NS" -o json 2>/dev/null)
if [[ -z "$ls_json" ]]; then
  fail "LokiStack '$LOKISTACK_NAME' not found in namespace '$LOG_NS'"
else
  pass "LokiStack '$LOKISTACK_NAME' exists"

  ls_size=$(jq -r '.spec.size // "unset"' <<<"$ls_json")
  info "size: $ls_size"

  sc_name=$(jq -r '.spec.storageClassName // empty' <<<"$ls_json")
  if [[ -z "$sc_name" ]]; then
    warn "LokiStack has no spec.storageClassName — LokiStack PVCs will use the default StorageClass"
  else
    sc_json=$(oc get storageclass "$sc_name" -o json 2>/dev/null)
    if [[ -z "$sc_json" ]]; then
      fail "StorageClass '$sc_name' referenced by the LokiStack does not exist — PVCs will stay Pending"
    else
      sc_prov=$(jq -r '.provisioner // "unknown"' <<<"$sc_json")
      if [[ "$sc_prov" == *nfs* || "$sc_prov" == *hostpath* || "$sc_prov" == *local* ]]; then
        warn "StorageClass '$sc_name' provisioner '$sc_prov' is not block storage — 6.7 docs recommend block storage for Loki performance (acceptable for lab use)"
      else
        pass "StorageClass '$sc_name' exists (provisioner: $sc_prov)"
      fi
    fi
  fi

  # Schema sanity: version + effectiveDate must not be in the future.
  ed=$(jq -r '.spec.storage.schemas[-1].effectiveDate // empty' <<<"$ls_json")
  ver=$(jq -r '.spec.storage.schemas[-1].version // empty' <<<"$ls_json")
  if [[ -z "$ver" || -z "$ed" ]]; then
    warn "LokiStack has no storage schema configured (spec.storage.schemas)"
  elif [[ -n "$ed" ]] && date -d "$ed" +%s >/dev/null 2>&1; then
    if (( $(date -d "$ed" +%s) > $(date +%s) )); then
      fail "schema effectiveDate '$ed' is in the future — logs older than it (including current journal entries) will be rejected"
    else
      pass "schema $ver effectiveDate $ed is in the past (old logs accepted)"
    fi
  else
    warn "could not parse schema effectiveDate '$ed'"
  fi

  ret=$(jq -r '.spec.limits.global.retention.days // empty' <<<"$ls_json")
  rate=$(jq -r '.spec.limits.global.ingestion.ingestionRate // empty' <<<"$ls_json")
  if [[ -n "$ret" ]]; then info "retention: ${ret} days"; else warn "no retention configured (spec.limits.global.retention.days)"; fi
  if [[ -n "$rate" ]]; then
    info "ingestion rate limit: ${rate} MB/s"
  else
    warn "no ingestion rate limit configured — the ~7.8 MB/s default can cause 429 errors under load (see step 7)"
  fi

  condition_report "$ls_json" "Ready"    "True"  "LokiStack Ready"
  condition_report "$ls_json" "Available" "True" "LokiStack Available"
  degraded=$(jq -r '.status.conditions[]? | select(.type=="Degraded") | .status' <<<"$ls_json" | head -1)
  if [[ "$degraded" == "True" ]]; then
    fail "LokiStack is Degraded"
  fi
fi

# LokiStack pods: every lokistack-* pod must be Running with all containers ready.
lokipods=$(oc get pods -n "$LOG_NS" -o json 2>/dev/null \
  | jq '[.items[]? | select(.metadata.name | startswith("lokistack-"))]')
lp_total=$(jq 'length' <<<"$lokipods")
if [[ "$lp_total" -eq 0 ]]; then
  fail "no LokiStack pods found in '$LOG_NS' — the LokiStack is not deploying"
else
  lp_ready=$(jq '[.[] | select(.status.phase=="Running" or .status.phase=="Succeeded")
                 | select((.status.containerStatuses // [] | length) > 0)
                 | select([.status.containerStatuses[].ready] | all)] | length' <<<"$lokipods")
  lp_restarts=$(jq '[.[] | (.status.containerStatuses // [])[] | .restartCount] | add // 0' <<<"$lokipods")
  if [[ "$lp_ready" -eq "$lp_total" ]]; then
    pass "all $lp_total LokiStack pods ready ($lp_restarts container restarts total)"
    (( lp_restarts > 0 )) && warn "$lp_restarts container restart(s) across LokiStack pods — investigate with 'oc describe pod'"
  else
    fail "only $lp_ready/$lp_total LokiStack pods ready — check 'oc get pods -n $LOG_NS' and Pending PVCs"
  fi
fi

# --------------------------------------------------------------------------
# 4. S3 credential secret
# --------------------------------------------------------------------------
section "4. Object storage credentials"

sec_json=$(oc get secret "$S3_SECRET_NAME" -n "$LOG_NS" -o json 2>/dev/null)
if [[ -z "$sec_json" ]]; then
  fail "secret '$S3_SECRET_NAME' not found in namespace '$LOG_NS' (see step 6)"
else
  missing=()
  for key in access_key_id access_key_secret bucketnames endpoint forcepathstyle; do
    jq -e --arg k "$key" '.data[$k] // empty' <<<"$sec_json" >/dev/null 2>&1 || missing+=("$key")
  done
  if ((${#missing[@]} == 0)); then
    pass "secret '$S3_SECRET_NAME' has all expected keys"
  else
    fail "secret '$S3_SECRET_NAME' is missing keys: ${missing[*]}"
  fi
  ep=$(jq -r '.data.endpoint // empty' <<<"$sec_json" | base64 -d 2>/dev/null)
  if [[ -n "$ep" && "$ep" != http* ]]; then
    warn "endpoint '$ep' does not look like a URL"
  fi
  bn=$(jq -r '.data.bucketnames // empty' <<<"$sec_json" | base64 -d 2>/dev/null)
  if [[ -z "$bn" ]]; then
    warn "bucketnames is empty in '$S3_SECRET_NAME'"
  fi
  info "credentials themselves are not validated here — if LokiStack is Ready but logs are dropped, check the S3 permissions (6.7 docs: ListBucket, PutObject, GetObject, DeleteObject, Get/PutObjectTagging)"
fi

# --------------------------------------------------------------------------
# 5. ODF / NooBaa object storage
# --------------------------------------------------------------------------
section "5. Object storage (ODF/NooBaa)"

if ! oc get ns "$STORAGE_NS" >/dev/null 2>&1; then
  warn "namespace '$STORAGE_NS' not found — OpenShift Data Foundation does not appear to be installed; skipping NooBaa checks"
else
  nb_json=$(oc get noobaa noobaa -n "$STORAGE_NS" -o json 2>/dev/null)
  if [[ -z "$nb_json" ]]; then
    fail "NooBaa CR 'noobaa' not found in namespace '$STORAGE_NS'"
  else
    nb_phase=$(jq -r '.status.phase // .status.relatedObjects[0].phase // "Unknown"' <<<"$nb_json")
    if [[ "$nb_phase" == "Ready" ]]; then
      pass "NooBaa is Ready"
    else
      fail "NooBaa phase is '$nb_phase' (expected Ready)"
    fi
  fi

  bs_json=$(oc get backingstore -n "$STORAGE_NS" -o json 2>/dev/null)
  bs_bad=$(jq -r '.items[]? | select(.status.phase != "Ready") | "\(.metadata.name) (\(.status.phase // "?"))"' <<<"$bs_json")
  if [[ -z "$bs_json" || "$(jq '.items | length' <<<"$bs_json")" -eq 0 ]]; then
    fail "no BackingStore found in namespace '$STORAGE_NS'"
  elif [[ -n "$bs_bad" ]]; then
    fail "BackingStore(s) not Ready: $bs_bad"
  else
    pass "all BackingStores Ready ($(jq -r '.items | length' <<<"$bs_json"))"
  fi

  obc_json=$(oc get objectbucketclaim "$OBC_NAME" -n "$LOG_NS" -o json 2>/dev/null)
  if [[ -z "$obc_json" ]]; then
    fail "ObjectBucketClaim '$OBC_NAME' not found in namespace '$LOG_NS' (see step 5)"
  else
    obc_phase=$(jq -r '.status.phase // "Unknown"' <<<"$obc_json")
    if [[ "$obc_phase" == "Bound" ]]; then
      pass "ObjectBucketClaim '$OBC_NAME' is Bound"
    else
      fail "ObjectBucketClaim '$OBC_NAME' phase is '$obc_phase' (expected Bound)"
    fi
    cm_json=$(oc get configmap "$OBC_NAME" -n "$LOG_NS" -o json 2>/dev/null)
    if [[ -n "$cm_json" ]]; then
      miss=()
      for key in BUCKET_HOST BUCKET_NAME BUCKET_PORT; do
        jq -e --arg k "$key" '.data[$k] // empty' <<<"$cm_json" >/dev/null 2>&1 || miss+=("$key")
      done
      if ((${#miss[@]} == 0)); then
        pass "bucket ConfigMap '$OBC_NAME' has BUCKET_HOST/NAME/PORT"
      else
        fail "bucket ConfigMap '$OBC_NAME' is missing: ${miss[*]}"
      fi
    else
      warn "ConfigMap '$OBC_NAME' not found in '$LOG_NS' — bucket connection info unavailable"
    fi
  fi
fi

# --------------------------------------------------------------------------
# 6. Collector RBAC
# --------------------------------------------------------------------------
section "6. Collector service account and RBAC"

if oc get sa "$COLLECTOR_SA" -n "$LOG_NS" >/dev/null 2>&1; then
  pass "service account '$COLLECTOR_SA' exists"
else
  fail "service account '$COLLECTOR_SA' not found in '$LOG_NS' (see step 8)"
fi

crb_json=$(oc get clusterrolebinding -o json 2>/dev/null)
for role in logging-collector-logs-writer collect-application-logs collect-infrastructure-logs collect-audit-logs; do
  hit=$(jq -r --arg role "$role" --arg sa "$COLLECTOR_SA" --arg ns "$LOG_NS" '
    .items[]? | select(.roleRef.name == $role)
    | .subjects[]? | select(.kind == "ServiceAccount" and .name == $sa and .namespace == $ns)
    | .name' <<<"$crb_json" 2>/dev/null | head -1)
  if [[ -n "$hit" ]]; then
    pass "ClusterRole '$role' bound to service account '$COLLECTOR_SA'"
  else
    fail "no ClusterRoleBinding grants role '$role' to service account '$COLLECTOR_SA'"
  fi
done

# --------------------------------------------------------------------------
# 7. ClusterLogForwarder
# --------------------------------------------------------------------------
section "7. ClusterLogForwarder"

clf_json=$(oc get clusterlogforwarder "$CLF_NAME" -n "$LOG_NS" -o json 2>/dev/null)
if [[ -z "$clf_json" ]]; then
  fail "ClusterLogForwarder '$CLF_NAME' not found in namespace '$LOG_NS' (see step 9)"
else
  condition_report "$clf_json" "Ready"    "True"  "ClusterLogForwarder Ready"
  condition_report "$clf_json" "Available" "True" "ClusterLogForwarder Available"
  degraded=$(jq -r '.status.conditions[]? | select(.type=="Degraded") | .status' <<<"$clf_json" | head -1)
  if [[ "$degraded" == "True" ]]; then
    fail "ClusterLogForwarder is Degraded"
  fi

  mgmt=$(jq -r '.spec.managementState // "Managed"' <<<"$clf_json")
  info "managementState: $mgmt"

  out_types=$(jq -r '.spec.outputs[]?.type' <<<"$clf_json" | tr '\n' ' ')
  if [[ "$out_types" == *lokiStack* ]]; then
    pass "output type lokiStack configured"
    tgt=$(jq -r --arg n "$LOKISTACK_NAME" '[.spec.outputs[]? | select(.type=="lokiStack") | .lokiStack.target.name] | index($n) // empty' <<<"$clf_json")
    if [[ -z "$tgt" ]]; then
      warn "no lokiStack output targets LokiStack '$LOKISTACK_NAME'"
    fi
  else
    fail "no lokiStack output configured (outputs: ${out_types:-none})"
  fi

  inputs=$(jq -r '.spec.pipelines[]?.inputRefs[]?' <<<"$clf_json" | sort -u | tr '\n' ' ')
  missing_in=()
  for need in infrastructure application audit; do
    [[ " $inputs " == *" $need "* ]] || missing_in+=("$need")
  done
  if ((${#missing_in[@]} == 0)); then
    pass "pipelines cover infrastructure, application and audit logs"
  else
    warn "pipelines do not cover: ${missing_in[*]} (see step 9)"
  fi
fi

# Collector DaemonSet: name matches the ClusterLogForwarder name.
ds_sel=""; col_pods=""
ds_json=$(oc get daemonset "$CLF_NAME" -n "$LOG_NS" -o json 2>/dev/null)
if [[ -z "$ds_json" ]]; then
  fail "collector DaemonSet '$CLF_NAME' not found in '$LOG_NS' (the CLF operator creates it; give it a moment after creating the forwarder)"
else
  ds_desired=$(jq -r '.status.desiredNumberScheduled // 0' <<<"$ds_json")
  ds_ready=$(jq -r '.status.numberReady // 0' <<<"$ds_json")
  if (( ds_desired > 0 && ds_ready == ds_desired )); then
    pass "collector DaemonSet: $ds_ready/$ds_desired pods ready"
  else
    fail "collector DaemonSet: $ds_ready/$ds_desired pods ready"
  fi

  mem=$(jq -r '.spec.template.spec.containers[0].resources.limits.memory // empty' <<<"$ds_json")
  if [[ -z "$mem" ]]; then
    warn "collector has no memory limit set — check for OOMKills (exit code 137)"
  else
    mem_mib=$(mem_to_mib "$mem")
    if (( mem_mib >= MIN_MEM_GIB * 1024 )); then
      pass "collector memory limit: ${mem} (>= ${MIN_MEM_GIB}Gi)"
    else
      warn "collector memory limit ${mem} is below ${MIN_MEM_GIB}Gi — OOMKill risk on busy clusters (see step 10)"
    fi
  fi

  # Restart counts across collector pods.
  ds_sel=$(jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$ds_json")
  col_pods=$(oc get pods -n "$LOG_NS" -l "$ds_sel" -o json 2>/dev/null)
  if [[ -n "$col_pods" ]]; then
    restarts=$(jq '[.items[]? | (.status.containerStatuses // [])[] | .restartCount] | add // 0' <<<"$col_pods")
    notready=$(jq '[.items[]? | select(.status.phase != "Running" and .status.phase != "Succeeded")] | length' <<<"$col_pods")
    if (( notready > 0 )); then
      fail "$notready collector pod(s) not Running"
    fi
    if (( restarts > 5 )); then
      warn "$restarts total container restarts across collector pods — possible crash loop"
    else
      pass "collector pods healthy ($restarts total restarts)"
    fi
  fi
fi

# --------------------------------------------------------------------------
# 8. PVCs
# --------------------------------------------------------------------------
section "8. Persistent volume claims"

pvc_json=$(oc get pvc -n "$LOG_NS" -o json 2>/dev/null)
pvc_bad=$(jq -r '.items[]? | select(.status.phase != "Bound") | "\(.metadata.name) (\(.status.phase // "?"))"' <<<"$pvc_json")
pvc_total=$(jq '.items | length' <<<"$pvc_json")
if (( pvc_total == 0 )); then
  warn "no PVCs in namespace '$LOG_NS' — LokiStack stores nothing yet?"
elif [[ -n "$pvc_bad" ]]; then
  fail "PVC(s) not Bound: $pvc_bad"
else
  pass "all $pvc_total PVCs Bound"
fi

# --------------------------------------------------------------------------
# 9. Console Logs tab (UIPlugin)
# --------------------------------------------------------------------------
section "9. Console Logs tab (UIPlugin)"

ui_json=$(oc get uiplugin logging -o json 2>/dev/null)
if [[ -z "$ui_json" ]]; then
  if oc get uiplugin -A >/dev/null 2>&1; then
    warn "UIPlugin 'logging' not found — the Observe -> Logs tab is disabled (see step 13)"
  else
    warn "UIPlugin API not available — Cluster Observability Operator may not be installed (see step 13)"
  fi
else
  condition_report "$ui_json" "Reconciled" "True"  "UIPlugin reconciled"
  condition_report "$ui_json" "Available"  "True"  "UIPlugin available"
  if [[ "$(jq -r '.status.conditions[]? | select(.type=="Degraded") | .status' <<<"$ui_json" | head -1)" == "True" ]]; then
    fail "UIPlugin is Degraded"
  fi
  loki_ref=$(jq -r '.spec.logging.lokiStack.name // empty' <<<"$ui_json")
  if [[ "$loki_ref" == "$LOKISTACK_NAME" ]]; then
    pass "UIPlugin targets LokiStack '$LOKISTACK_NAME'"
  else
    warn "UIPlugin targets LokiStack '${loki_ref:-<unset>}' instead of '$LOKISTACK_NAME'"
  fi
  plugins=$(oc get consoles.operator.openshift.io cluster -o jsonpath='{.spec.plugins}' 2>/dev/null)
  if [[ "$plugins" == *logging* ]]; then
    pass "console registers the logging plugin"
  else
    warn "console does not list the logging plugin yet — refresh the browser; if persistent, re-check the UIPlugin conditions"
  fi
fi

# --------------------------------------------------------------------------
# 10. Collector log scan (known error signatures)
# --------------------------------------------------------------------------
section "10. Collector logs (recent errors)"

if (( SKIP_LOG_SCAN )); then
  info "skipped (--no-log-scan)"
else
  if [[ -n "$ds_sel" ]] && [[ -n "$col_pods" ]]; then
    scan_failed=0
    while IFS= read -r pod; do
      [[ -z "$pod" ]] && continue
      logs=$(oc logs -n "$LOG_NS" "$pod" --tail=200 2>/dev/null)
      errpat='no schema config found|certificate verify failed|too many requests|status[^0-9]{0,5}429|[^0-9]429[^0-9]|rate.?limit|internal server error|connection refused|connection reset|dial tcp|x509|tls handshake'
      hits=$(grep -icE "$errpat" <<<"$logs")
      if (( hits > 0 )); then
        scan_failed=1
        warn "pod $pod: $hits suspicious line(s) in the last 200:"
        grep -iE "$errpat" <<<"$logs" \
          | head -3 | cut -c1-200 | sed 's/^/          /'
      fi
    done < <(jq -r '.items[]? | select(.status.phase == "Running") | .metadata.name' <<<"$col_pods" | head -3)
    if (( scan_failed == 0 )); then
      pass "no known ingest error signatures in recent collector logs"
    else
      info "see the README troubleshooting section for these signatures (schema rejection, 429 rate limits, TLS failures)"
    fi
  else
    info "no running collector pods to scan"
  fi
fi

# --------------------------------------------------------------------------
# Diagnostic bundle export (--export)
# --------------------------------------------------------------------------
export_bundle() {
  local dir="$DIAG_DIR" ok_n fail_n verdict err
  if [[ -z "$dir" ]]; then
    dir="logging-diag-$(date -u +%Y%m%d-%H%M%S)"
  fi
  if [[ -e "$dir" && -n "$(ls -A "$dir" 2>/dev/null)" ]]; then
    warn "cannot write diagnostic bundle: '$dir' exists and is not empty — choose another path"
    return
  fi
  if ! mkdir -p "$dir/resources" "$dir/meta" "$dir/logs" 2>/dev/null; then
    warn "cannot create diagnostic directory '$dir'"
    return
  fi
  BUNDLE_PATH="$dir"
  MANIFEST="$dir/manifest.txt"
  : > "$MANIFEST"

  # cap <relative-path> <description> <oc get args...>
  cap() {
    local rel="$1" desc="$2"
    shift 2
    if err=$(oc "$@" -o yaml 2>&1 >"$dir/$rel"); then
      printf '[ok]   %s\t%s\n' "$rel" "$desc" >> "$MANIFEST"
    else
      printf '[FAIL] %s\t%s\t(%s)\n' "$rel" "$desc" \
        "$(head -c 160 <<< "$err" | tr '\n' ' ')" >> "$MANIFEST"
      rm -f "$dir/$rel"
    fi
  }

  # --- meta ---
  cap meta/nodes.yaml "cluster nodes" get nodes
  if oc get ns "$STORAGE_NS" >/dev/null 2>&1; then
    cap meta/ns-openshift-storage.yaml "ODF namespace" get ns "$STORAGE_NS"
  fi
  cap meta/ns-openshift-logging.yaml "logging namespace" get ns "$LOG_NS"

  # --- core resources ---
  cap resources/lokistack.yaml "LokiStack CR" get lokistack "$LOKISTACK_NAME" -n "$LOG_NS"
  cap resources/clusterlogforwarder.yaml "ClusterLogForwarder CR" get clusterlogforwarder "$CLF_NAME" -n "$LOG_NS"
  cap resources/uiplugin.yaml "Logging UIPlugin CR" get uiplugin logging
  cap resources/pods.yaml "pods in $LOG_NS" get pods -n "$LOG_NS"
  cap resources/pvc.yaml "PVCs in $LOG_NS" get pvc -n "$LOG_NS"
  cap resources/daemonset.yaml "collector DaemonSet" get daemonset "$CLF_NAME" -n "$LOG_NS"
  cap resources/serviceaccount.yaml "collector service account" get sa "$COLLECTOR_SA" -n "$LOG_NS"
  cap resources/rolebindings.yaml "namespaced RoleBindings" get rolebinding -n "$LOG_NS"
  cap resources/roles.yaml "namespaced Roles" get role -n "$LOG_NS"
  cap resources/events.yaml "events in $LOG_NS" get events -n "$LOG_NS" --sort-by=.lastTimestamp
  cap resources/storageclasses.yaml "all StorageClasses" get sc
  if oc get ns "$STORAGE_NS" >/dev/null 2>&1; then
    cap resources/noobaa.yaml "NooBaa CR" get noobaa noobaa -n "$STORAGE_NS"
    cap resources/backingstores.yaml "BackingStore(s)" get backingstore -n "$STORAGE_NS"
    cap resources/storagecluster.yaml "StorageCluster CR" get storagecluster ocs-storagecluster -n "$STORAGE_NS"
    cap resources/objectbucketclaim.yaml "ObjectBucketClaim" get objectbucketclaim "$OBC_NAME" -n "$LOG_NS"
    cap resources/obc-configmap.yaml "bucket ConfigMap" get configmap "$OBC_NAME" -n "$LOG_NS"
  fi

  # --- S3 credential secret (redacted unless --with-secrets) ---
  local sec_j
  if sec_j=$(oc get secret "$S3_SECRET_NAME" -n "$LOG_NS" -o json 2>/dev/null) && [[ -n "$sec_j" ]]; then
    if (( WITH_SECRETS )); then
      jq '.' <<< "$sec_j" > "$dir/resources/secret-$S3_SECRET_NAME.json"
    else
      jq 'if .data then .data |= with_entries(
             if (.key | test("access_key")) then .value = "<REDACTED>" else . end
           ) else . end' <<< "$sec_j" > "$dir/resources/secret-$S3_SECRET_NAME.json"
    fi
    printf '[ok]   resources/secret-%s.json\tS3 credential secret (%s)\n' "$S3_SECRET_NAME" \
      "$( (( WITH_SECRETS )) && echo 'clear-text' || echo 'access_key_* redacted')" >> "$MANIFEST"
  else
    printf '[FAIL] resources/secret-%s.json\tS3 credential secret\t(not found or no access)\n' \
      "$S3_SECRET_NAME" >> "$MANIFEST"
  fi

  # --- filtered inventory captures (JSON) ---
  local crb_j csv_j
  if crb_j=$(oc get clusterrolebinding -o json 2>/dev/null); then
    if jq --arg sa "$COLLECTOR_SA" '{apiVersion:"v1",kind:"ClusterRoleBinding",items:[
          .items[] | select(
            ((.roleRef.name // "") | test("logging|loki|collect-"))
            or ((([.subjects[]?.name] // []) | index($sa)) != null)
          )]}' <<< "$crb_j" > "$dir/resources/clusterrolebindings.json" 2>/dev/null; then
      printf '[ok]   resources/clusterrolebindings.json\tClusterRoleBindings referencing logging/collector\n' >> "$MANIFEST"
    else
      printf '[FAIL] resources/clusterrolebindings.json\tfiltered ClusterRoleBindings\t(jq failed)\n' >> "$MANIFEST"
      rm -f "$dir/resources/clusterrolebindings.json"
    fi
  else
    printf '[FAIL] resources/clusterrolebindings.json\tfiltered ClusterRoleBindings\t(oc get failed)\n' >> "$MANIFEST"
  fi
  if csv_j=$(oc get csv -A -o json 2>/dev/null); then
    if jq '{apiVersion:"v1",kind:"List",items:[
          .items[] | select(.metadata.name | test("cluster-logging|loki|cluster-observability"))
        ]}' <<< "$csv_j" > "$dir/resources/csvs-logging.json" 2>/dev/null; then
      printf '[ok]   resources/csvs-logging.json\tlogging-related operator CSVs\n' >> "$MANIFEST"
    else
      printf '[FAIL] resources/csvs-logging.json\tfiltered CSVs\t(jq failed)\n' >> "$MANIFEST"
      rm -f "$dir/resources/csvs-logging.json"
    fi
  else
    printf '[FAIL] resources/csvs-logging.json\tfiltered CSVs\t(oc get failed)\n' >> "$MANIFEST"
  fi

  # --- collector pod logs ---
  local dsj sel pjs pod n=0
  if dsj=$(oc get daemonset "$CLF_NAME" -n "$LOG_NS" -o json 2>/dev/null) && [[ -n "$dsj" ]]; then
    sel=$(jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' <<< "$dsj")
    pjs=$(oc get pods -n "$LOG_NS" -l "$sel" -o json 2>/dev/null)
    while IFS= read -r pod; do
      [[ -z "$pod" ]] && continue
      if oc logs -n "$LOG_NS" "$pod" --tail="$DIAG_LOG_LINES" > "$dir/logs/$pod.log" 2>&1; then
        printf '[ok]   logs/%s.log\tlast %s lines\n' "$pod" "$DIAG_LOG_LINES" >> "$MANIFEST"
      else
        printf '[FAIL] logs/%s.log\tcollector log capture\t(logs unavailable)\n' "$pod" >> "$MANIFEST"
        rm -f "$dir/logs/$pod.log"
      fi
      n=$((n + 1))
      (( n >= 5 )) && break
    done < <(jq -r '.items[]? | select(.status.phase == "Running") | .metadata.name' <<< "$pjs" 2>/dev/null)
  fi

  # --- summary + manifest tally ---
  ok_n=$(grep -c '^\[ok\]' "$MANIFEST" || true)
  fail_n=$(grep -c '^\[FAIL\]' "$MANIFEST" || true)
  if (( FAIL > 0 )); then verdict="FAILED"; elif (( WARN > 0 )); then verdict="OK with warnings"; else verdict="OK"; fi
  {
    echo "OpenShift Logging diagnostic bundle"
    echo "==================================="
    echo "generated:      $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "script:         check-logging.sh v$SCRIPT_VERSION"
    echo "cluster api:    $(oc whoami --show-server 2>/dev/null || echo unknown)"
    echo "user:           $(oc whoami 2>/dev/null || echo unknown)"
    echo "kube context:   $(oc config current-context 2>/dev/null || echo unknown)"
    echo "health check:   $PASS passed, $WARN warnings, $FAIL failed -> $verdict"
    if (( WITH_SECRETS )); then
      echo "credentials:    INCLUDED IN CLEAR TEXT (--with-secrets)"
    else
      echo "credentials:    redacted (access_key_* masked)"
    fi
    echo "collector logs: last $DIAG_LOG_LINES lines per pod (max 5 pods)"
    echo "captures:       $ok_n ok, $fail_n failed — see manifest.txt"
  } > "$dir/summary.txt"

  if (( fail_n > 0 )); then
    warn "diagnostic bundle written to '$dir' but $fail_n of $((ok_n + fail_n)) captures failed — see '$dir/manifest.txt'"
  elif (( WITH_SECRETS )); then
    pass "diagnostic bundle written to '$dir' ($ok_n captures; WARNING: credentials included in clear text)"
  else
    pass "diagnostic bundle written to '$dir' ($ok_n captures; credentials redacted)"
  fi
}

# --------------------------------------------------------------------------
# Summary
# --------------------------------------------------------------------------
if (( DIAG_REQ )); then
  section "11. Diagnostic bundle"
  export_bundle
fi

printf '\n%sSummary:%s %d passed, %d warnings, %d failed\n' "$C_BOLD" "$C_OFF" "$PASS" "$WARN" "$FAIL"
[[ -n "$BUNDLE_PATH" ]] && printf '  bundle : %s\n' "$BUNDLE_PATH"
if (( FAIL > 0 )); then
  printf '%sVerdict: FAILED%s — the logging stack is incomplete or unhealthy; see the [FAIL] lines above.\n' "$C_FAIL" "$C_OFF"
  exit 1
elif (( WARN > 0 )); then
  printf '%sVerdict: OK with warnings%s — the stack is installed; review the [WARN] lines for tuning or best-practice gaps.\n' "$C_WARN" "$C_OFF"
  exit 0
else
  printf '%sVerdict: OK%s — logging is installed and healthy.\n' "$C_OK" "$C_OFF"
  exit 0
fi