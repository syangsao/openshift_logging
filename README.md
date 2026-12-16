# OpenShift Logging with Loki + ODF (NooBaa)

This repo documents the step-by-step process for installing and configuring Red Hat OpenShift Logging 6.6 with a LokiStack that stores log data in OpenShift Data Foundation (ODF) NooBaa object storage, using a dedicated ~100GiB bucket.

A read-only health-check script ([`scripts/check-logging.sh`](scripts/check-logging.sh)) verifies the full installation against the [Red Hat OpenShift Logging 6.7](https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7) install and troubleshooting best practices — see [Verifying the installation](#verifying-the-installation).

## Architecture

```mermaid
flowchart LR
    subgraph cluster["OpenShift Cluster"]
        direction TB

        CONSOLE["OpenShift Web Console<br/>Observe → Logs<br/>(Logging UIPlugin)"]

        subgraph src["Log Sources"]
            direction TB
            APP["Application<br/>(pod logs)"]
            INFRA["Infrastructure<br/>(kube, node)"]
            AUDIT["Audit<br/>(API, OVN)"]
        end

        subgraph logns["openshift-logging namespace"]
            direction TB
            CLF["ClusterLogForwarder<br/>(Vector collector)<br/>DaemonSet 'instance'"]
            LS["LokiStack<br/>size: 1x.small<br/>distributor / ingester /<br/>querier / compactor /<br/>index-gateway / gateway"]
            S3SECRET[("Secret lokistack-s3<br/>(S3 credentials)")]
        end

        subgraph odfns["openshift-storage namespace (ODF)"]
            direction TB
            NOOBAA["NooBaa Core<br/>S3 endpoint<br/>https://s3.openshift-storage.svc:443"]
            BS["BackingStore<br/>(PV pool, local PV 50Gi)"]
            OBC[("ObjectBucketClaim<br/>loki-bucket-odf<br/>(~100GiB bucket)")]
            CNPG[("CNPG Postgres Cluster<br/>(NooBaa metadata DB)<br/>local PVs on control01/02")]
        end
    end

    APP --> CLF
    INFRA --> CLF
    AUDIT --> CLF
    CLF -- "gRPC push<br/>(TLS, SA token)" --> LS
    S3SECRET -.->|"referenced by"| LS
    LS -- "S3 API<br/>(chunks + indices)" --> NOOBAA
    OBC -- "provisions bucket in" --> NOOBAA
    BS -- "backing storage for" --> NOOBAA
    CNPG -- "metadata store for" --> NOOBAA
    CONSOLE -- "query logs<br/>(via Observatorium API)" --> LS
```

## Prerequisites

- OpenShift 4.22+ cluster with admin access (`oc whoami` → `system:admin`)
- Red Hat OpenShift Logging Operator 6.6.1 installed
- Loki Operator 6.6.1 installed
- Cluster Observability Operator 1.5.2 installed
- OpenShift Data Foundation (ODF) / NooBaa 4.22.5 installed
- A StorageClass for block storage (used by LokiStack WAL/index PVCs and NooBaa DB)
- Sufficient node disk space for local PVs (if using local storage for NooBaa)

## Step-by-Step Setup

### Step 1: Verify Operators Are Installed

```bash
oc get csv -A | grep -iE 'loki|logging|observability'
```

Expected output:
```
cluster-logging.v6.6.1    Red Hat OpenShift Logging   6.6.1   Succeeded
loki-operator.v6.6.1      Loki Operator               6.6.1   Succeeded
cluster-observability-operator.v1.5.2  Cluster Observability Operator  1.5.2  Succeeded
```

If any are missing, install them via the Web Console (Operators → OperatorHub) or CLI:

```bash
# Loki Operator
oc apply -f - <<'EOF'
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: loki-operator
  namespace: openshift-operators-redhat
spec:
  channel: stable-6.6
  installPlanApproval: Automatic
  name: loki-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

# Red Hat OpenShift Logging Operator
oc apply -f - <<'EOF'
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cluster-logging
  namespace: openshift-logging
spec:
  channel: stable-6.6
  installPlanApproval: Automatic
  name: cluster-logging
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

### Step 2: Fix NooBaa Database Storage (Critical)

**Problem:** The default `nfs-csi` StorageClass propagates the setgid bit to subdirectories. PostgreSQL (used by NooBaa's CNPG database cluster) refuses to initialize a data directory with group permission bits set, causing the `noobaa-db-pg-cluster-1-initdb` job to fail in a crash loop with:

```
FATAL:  data directory "/var/lib/postgresql/data/pgdata" has invalid permissions
DETAIL:  Permissions should be u=rwx (0700) or u=rwx,g=rx (0750).
```

**Solution:** Use local PVs for the NooBaa database instead of NFS.

#### 2a. Create a Local StorageClass

```bash
cat <<'EOF' | oc apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-fast
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
EOF
```

#### 2b. Create Local PVs for NooBaa DB (primary + replica)

Create directories on the target nodes first:

```bash
# On control01 (primary)
oc debug --as-root -q node/control01.syangsao.net -- \
  chroot /host sh -c 'mkdir -p /var/lib/noobaa-db'

# On control02 (replica)
oc debug --as-root -q node/control02.syangsao.net -- \
  chroot /host sh -c 'mkdir -p /var/lib/noobaa-db'
```

Create the PVs:

```bash
cat <<'EOF' | oc apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: noobaa-db-local-pv
spec:
  capacity:
    storage: 50Gi
  accessModes:
    - ReadWriteOncePod
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-fast
  local:
    path: /var/lib/noobaa-db
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values:
          - control01.syangsao.net
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: noobaa-db-local-pv-2
spec:
  capacity:
    storage: 50Gi
  accessModes:
    - ReadWriteOncePod
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-fast
  local:
    path: /var/lib/noobaa-db
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values:
          - control02.syangsao.net
EOF
```

#### 2c. Patch the StorageCluster to Use Local Storage for NooBaa DB

The `StorageCluster` CR (owned by OCS operator) controls the NooBaa DB storage class via `spec.multiCloudGateway.dbStorageClassName`. This is what actually gets applied — patching the NooBaa CR directly gets reverted.

```bash
oc patch storagecluster ocs-storagecluster -n openshift-storage \
  --type=merge \
  -p '{"spec":{"multiCloudGateway":{"dbStorageClassName":"local-fast"}}}'
```

#### 2d. Delete and Let NooBaa Recreate the CNPG Cluster

If the CNPG cluster is already in a failed/unrecoverable state:

```bash
# Set cleanup policy to allow NooBaa deletion
oc patch noobaa noobaa -n openshift-storage --type=merge \
  -p '{"spec":{"cleanupPolicy":{"allowNoobaaDeletion":true,"confirmation":"I am aware that this action will delete the NooBaa system and all associated resources"}}}'

# Delete the CNPG cluster (NooBaa operator will recreate it)
oc delete clusters.postgresql.cnpg.noobaa.io noobaa-db-pg-cluster -n openshift-storage --wait=false
```

Wait for the new CNPG cluster to use `local-fast` and bind to the local PVs:

```bash
oc get pvc -n openshift-storage | grep noobaa
# Expected: both PVCs Bound to noobaa-db-local-pv and noobaa-db-local-pv-2
```

### Step 3: Wait for NooBaa Core to Become Ready

```bash
oc get noobaa -n openshift-storage -w
# Wait until PHASE = Ready and S3-ENDPOINTS is populated
```

Expected:
```
NAME     S3-ENDPOINTS                      PHASE
noobaa   ["https://192.168.x.x:32686"]    Ready
```

### Step 4: Create Local PV for NooBaa BackingStore (Object Storage)

The BackingStore uses a PV pool for object storage. It also needs a local PV:

```bash
# Create directory on node
oc debug --as-root -q node/control01.syangsao.net -- \
  chroot /host sh -c 'mkdir -p /var/lib/noobaa-backing-store'

cat <<'EOF' | oc apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: noobaa-backing-store-pv
spec:
  capacity:
    storage: 50Gi
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-fast
  local:
    path: /var/lib/noobaa-backing-store
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values:
          - control01.syangsao.net
EOF
```

Wait for the BackingStore to become Ready:

```bash
oc get backingstore -n openshift-storage -w
# Wait until PHASE = Ready
```

### Step 5: Create ObjectBucketClaim for Loki

This provisions a dedicated S3 bucket in NooBaa for Loki log storage (~100GiB total capacity from the backing store PV pool).

```bash
cat <<'EOF' | oc apply -f -
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  finalizers:
  - objectbucket.io/finalizer
  labels:
    app: noobaa
    bucket-provisioner: openshift-storage.noobaa.io-obc
    noobaa-domain: openshift-storage.noobaa.io
  name: loki-bucket-odf
  namespace: openshift-logging
spec:
  additionalConfig:
    bucketclass: noobaa-default-bucket-class
  generateBucketName: loki-bucket-odf
  objectBucketName: obc-openshift-lokistack-bucket-odf
  storageClassName: openshift-storage.noobaa.io
EOF
```

Wait for the OBC to become Bound:

```bash
oc get objectbucketclaim -n openshift-logging -w
# Wait until PHASE = Bound
```

### Step 6: Create Loki S3 Secret

Extract bucket credentials from the OBC and create a secret for the LokiStack:

```bash
BUCKET_HOST=$(oc get -n openshift-logging configmap loki-bucket-odf -o jsonpath='{.data.BUCKET_HOST}')
BUCKET_NAME=$(oc get -n openshift-logging configmap loki-bucket-odf -o jsonpath='{.data.BUCKET_NAME}')
BUCKET_PORT=$(oc get -n openshift-logging configmap loki-bucket-odf -o jsonpath='{.data.BUCKET_PORT}')
ACCESS_KEY_ID=$(oc get -n openshift-logging secret loki-bucket-odf -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
SECRET_ACCESS_KEY=$(oc get -n openshift-logging secret loki-bucket-odf -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)

oc create -n openshift-logging secret generic lokistack-s3 \
  --from-literal=access_key_id="${ACCESS_KEY_ID}" \
  --from-literal=access_key_secret="${SECRET_ACCESS_KEY}" \
  --from-literal=bucketnames="${BUCKET_NAME}" \
  --from-literal=endpoint="https://${BUCKET_HOST}:${BUCKET_PORT}" \
  --from-literal=forcepathstyle="true"
```

### Step 7: Create the LokiStack CR

Uses `1x.small` size (the `1x.demo` size is too small for production log volumes — the collector OOMs at 2Gi). The LokiStack uses NFS for block storage (WAL/index cache) and NooBaa for object storage (log chunks + indices).

```bash
cat <<'EOF' | oc apply -f -
apiVersion: loki.grafana.com/v1
kind: LokiStack
metadata:
  name: lokistack
  namespace: openshift-logging
spec:
  limits:
    global:
      retention:
        days: 3
      ingestion:
        # Increase from the ~7.8 MB/s default — too low for clusters with
        # high log volume, causes 429 rate-limit errors during catch-up.
        ingestionRate: 50
        ingestionBurstSize: 100
  size: 1x.small
  storageClassName: nfs-csi
  storage:
    schemas:
    # effectiveDate MUST be on or before the oldest log timestamp you want to
    # keep. The systemd journal retains entries from node boot (often days
    # back). If this date is later, Loki rejects old entries with
    # "no schema config found for time" and the collector drops them.
    - effectiveDate: "2026-09-01"
      version: v13
    secret:
      name: lokistack-s3
      type: s3
    tls:
      caName: openshift-service-ca.crt
  tenants:
    mode: openshift-logging
EOF
```

Wait for all LokiStack pods to become Ready:

```bash
oc get pods -n openshift-logging | grep lokistack
# All should be 1/1 Running (gateway is 2/2)
```

### Step 8: Create Collector Service Account and RBAC

```bash
oc create sa logging-collector -n openshift-logging

oc adm policy add-cluster-role-to-user logging-collector-logs-writer \
  -z logging-collector -n openshift-logging
oc adm policy add-cluster-role-to-user collect-application-logs \
  -z logging-collector -n openshift-logging
oc adm policy add-cluster-role-to-user collect-infrastructure-logs \
  -z logging-collector -n openshift-logging
oc adm policy add-cluster-role-to-user collect-audit-logs \
  -z logging-collector -n openshift-logging
```

### Step 9: Create the ClusterLogForwarder

```bash
cat <<'EOF' | oc apply -f -
apiVersion: observability.openshift.io/v1
kind: ClusterLogForwarder
metadata:
  name: instance
  namespace: openshift-logging
spec:
  serviceAccount:
    name: logging-collector
  outputs:
  - name: ocp-lokistack
    type: lokiStack
    lokiStack:
      target:
        name: lokistack
        namespace: openshift-logging
      authentication:
        token:
          from: serviceAccount
    tls:
      ca:
        key: service-ca.crt
        configMapName: openshift-service-ca.crt
  pipelines:
  - name: infra-app-logs
    inputRefs:
    - infrastructure
    - application
    - audit
    outputRefs:
    - ocp-lokistack
EOF
```

### Step 10: Increase Collector Memory (Critical)

The CLF operator sets the collector memory limit to 2Gi based on the LokiStack size profile, which is insufficient for clusters with significant log volume. The collector will OOMKill in a crash loop.

**Solution:** Set the ClusterLogForwarder to `Unmanaged` mode and patch the DaemonSet directly:

```bash
# Switch to Unmanaged so the operator stops overriding resources
oc patch clusterlogforwarder instance -n openshift-logging \
  --type=merge \
  -p '{"spec":{"managementState":"Unmanaged"}}'

# Patch the DaemonSet with higher memory limits
oc patch daemonset instance -n openshift-logging --type=json -p '[
  {"op":"replace","path":"/spec/template/spec/containers/0/resources/limits/memory","value":"8Gi"},
  {"op":"replace","path":"/spec/template/spec/containers/0/resources/requests/memory","value":"1Gi"}
]'
```

Wait for the collector pods to restart with the new limits:

```bash
oc get pods -n openshift-logging | grep instance
# Should be 1/1 Running with 0 restarts
```

### Step 11: Reset Collector State (If Old Logs Cause 500 Errors)

If the collector was previously running and accumulated old log offsets, it may try to replay logs that are outside the LokiStack schema's `effectiveDate` window, causing `500 Internal Server Error` responses from the ingester (`no schema config found for time`).

**Solution:** Delete the collector pods to force a fresh start:

```bash
oc delete pod -n openshift-logging -l app.kubernetes.io/name=cluster-logging-collector --wait=false
# Or by name:
oc delete pod -n openshift-logging instance-<hash> --wait=false
```

The new pods will start reading from the current position, not replaying old logs.

### Step 12: Verify the Full Stack

```bash
# All pods should be Running
oc get pods -n openshift-logging

# ClusterLogForwarder should be Ready
oc get clusterlogforwarder instance -n openshift-logging -o json | \
  python3 -c "import json,sys; d=json.load(sys.stdin); [print(f'{c[\"type\"]}: {c.get(\"message\",\"\")}') for c in d['status'].get('conditions',[])]"

# Check collector logs for successful sends (no 500/429 errors)
oc logs -n openshift-logging $(oc get pods -n openshift-logging -o name | grep instance | head -1 | cut -d/ -f2) --tail=20

# Check Loki ingester for successful stream creation
oc logs -n openshift-logging lokistack-ingester-0 --tail=20
```

### Step 13: Enable the Logs Tab in the Web Console (UI Plugin)

The Cluster Observability Operator provides a **Logging UI plugin** that surfaces logs in the OpenShift web console under **Observe → Logs**. Without it, you can only query logs via the CLI or Loki API directly.

Create a `UIPlugin` CR. The `lokiStack.name` must match your LokiStack instance name:

```bash
cat <<'EOF' | oc apply -f -
apiVersion: observability.openshift.io/v1alpha1
kind: UIPlugin
metadata:
  name: logging
spec:
  type: Logging
  logging:
    lokiStack:
      name: lokistack
    logsLimit: 50
    timeout: 30s
    schema: select
EOF
```

`spec.logging.schema` — one of `otel`, `viaq`, or `select`. The default is `viaq`. Use `select` to choose the mode in the UI when running a query. Known issues: the `schema` feature requires OCP 4.15+, and non-admin users cannot query with `otel` on logging versions 5.8–6.2.

Verify the plugin is reconciled and registered with the console:

```bash
# UIPlugin should show Reconciled=True, Available=True, Degraded=False
oc get uiplugin logging -o json | \
  python3 -c "import json,sys; d=json.load(sys.stdin); [print(f'{c[\"type\"]}: {c[\"status\"]} - {c.get(\"message\",\"\")}') for c in d['status'].get('conditions',[])]"

# The console plugin should be registered and added to the Console spec
oc get consoleplugins | grep logging
oc get consoles.operator.openshift.io cluster -o jsonpath='{.spec.plugins}{"\n"}'
```

Refresh the web console and navigate to **Observe → Logs**. You can also view aggregated logs for individual pods on the pod's detail page under the **Aggregated Logs** tab.

## Verifying the installation

[`scripts/check-logging.sh`](scripts/check-logging.sh) is a read-only health check that walks the entire stack this guide builds — operators, object storage, LokiStack, collector RBAC, ClusterLogForwarder, PVCs, and the console plugin — and reports `[ OK ]` / `[WARN]` / `[FAIL]` per item, ending with a verdict and exit code.

It follows the [OpenShift Logging 6.7](https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7) install and troubleshooting guidance, which warns that misconfigured logging often fails *silently*: the LokiStack reports `Ready` while pods stay `Pending`, or logs are dropped without errors. The script targets exactly those failure modes. `WARN` means a best-practice or tuning gap; `FAIL` means the stack is broken or incomplete.

### Quick start

```bash
# 1. Be logged into the target cluster
oc whoami

# 2. Run the check (needs jq; read-only, safe to run anytime)
./scripts/check-logging.sh

# 3. Read the verdict
echo $?   # 0 = healthy (warnings allowed) · 1 = failures found · 2 = cannot run
```

On a healthy stack the last lines read:

```text
Summary: 32 passed, 1 warnings, 0 failed
Verdict: OK with warnings — the stack is installed; review the [WARN] lines for tuning or best-practice gaps.
```

Every `[FAIL]` line names the exact resource that is broken or missing. Work down the list top-to-bottom — the checks follow the install order (operators → storage → LokiStack → collector RBAC → console plugin) — fix, then re-run.

### What it checks

| # | Check | Basis |
|---|-------|-------|
| 1 | Operators installed, CSVs `Succeeded` (Logging + Loki required; Cluster Observability Operator warned if absent) | Step 1 |
| 2 | `openshift-logging` namespace exists | — |
| 3 | LokiStack CR: size, StorageClass provisioner (block-storage advisory), schema `effectiveDate` not in the future, retention and ingestion-rate limits, Ready/Available/Degraded conditions, all `lokistack-*` pods ready | Step 7; 6.7 *Verify cluster prerequisites* |
| 4 | S3 credential secret complete (`access_key_id`, `access_key_secret`, `bucketnames`, `endpoint`, `forcepathstyle`) | Step 6 |
| 5 | NooBaa `Ready`, BackingStores `Ready`, ObjectBucketClaim `Bound`, bucket ConfigMap present | Steps 3–5 |
| 6 | Collector service account plus the four ClusterRoleBindings | Step 8 |
| 7 | ClusterLogForwarder conditions, lokiStack output, pipeline input coverage, collector DaemonSet readiness, memory limit (default ≥ 8Gi), restart counts | Steps 9–10 |
| 8 | All PVCs in `openshift-logging` `Bound` — Pending PVCs are the classic silent failure | 6.7 *Troubleshoot the installation* |
| 9 | UIPlugin reconciled and registered in the console plugins list | Step 13 |
| 10 | Recent collector logs (last 200 lines, up to 3 pods) scanned for known error signatures: `no schema config found`, 429/rate-limit, certificate verify failed, connection errors | 6.7 troubleshooting chapters |

The script does not validate the S3 credentials themselves (that would require live storage calls). If the stack is otherwise healthy but logs are dropped, check the bucket permissions per the 6.7 docs: `ListBucket`, `PutObject`, `GetObject`, `DeleteObject`, `Get/PutObjectTagging`.

### Requirements

- `oc` logged in with cluster-admin rights — the script is read-only and never creates, patches, or deletes anything
- `jq`

### Usage

```bash
# Defaults match the resource names used by this repo
./scripts/check-logging.sh

# Override names, or skip the collector log scan
./scripts/check-logging.sh --namespace openshift-logging --lokistack lokistack --no-log-scan
```

Options (each also reads its environment variable):

| Flag | Env var | Default |
|------|---------|---------|
| `-n, --namespace` | `LOG_NAMESPACE` | `openshift-logging` |
| `--storage-namespace` | `STORAGE_NAMESPACE` | `openshift-storage` |
| `--lokistack` | `LOKISTACK_NAME` | `lokistack` |
| `--clf` | `CLF_NAME` | `instance` |
| `--obc` | `OBC_NAME` | `loki-bucket-odf` |
| `--secret` | `S3_SECRET_NAME` | `lokistack-s3` |
| `--sa` | `COLLECTOR_SA` | `logging-collector` |
| `--min-memory-gi` | `MIN_COLLECTOR_MEMORY_GIB` | `8` |
| `--no-log-scan` | — | off |
| `--export [DIR]` | `DIAG_DIR` | off (auto-named `logging-diag-<UTC timestamp>`) |
| `--with-secrets` | `DIAG_WITH_SECRETS` | off |
| `--diag-log-lines N` | `DIAG_LOG_LINES` | `200` |

Exit codes: `0` = no failures (warnings allowed), `1` = one or more failures, `2` = cannot run (not logged in, `oc`/`jq` missing). That makes it usable as a cron job or CI gate; set `NO_COLOR=1` for plain output.

### Capturing a diagnostic bundle

`--export` snapshots the whole logging configuration — CRs, RBAC, storage resources, operator CSVs, events, the node list, and recent collector logs — into one directory you can copy to another machine and troubleshoot offline, or generate from a jump box pointed at the problem cluster:

```bash
./scripts/check-logging.sh --export ./diag-$(date +%F)
```

Bundle layout:

```text
diag-2026-12-16/
├── summary.txt      # when/where generated, health-check verdict, credential handling
├── manifest.txt     # every capture: [ok] or [FAIL] + why
├── meta/            # nodes, namespaces, oc version, kube context
├── resources/       # LokiStack, ClusterLogForwarder, UIPlugin, OBC + bucket CM,
│                    # NooBaa, BackingStores, StorageCluster, StorageClasses, PVCs,
│                    # pods, DaemonSet, service account, rolebindings, filtered
│                    # CSVs & ClusterRoleBindings, events
└── logs/            # last N lines per collector pod (--diag-log-lines, max 5 pods)
```

S3 access keys are redacted (`<REDACTED>`) by default — endpoint, bucket name, and every other setting are kept verbatim, which is usually what remote troubleshooting needs anyway. `--with-secrets` includes live credentials in clear text; only use it where you control the destination. The bundle is plain YAML/JSON/text, so it stays readable long after the incident, and the health verdict travels with it in `summary.txt`.

Sample output (abbreviated):

```text
== 3. LokiStack
  [ OK ] LokiStack 'lokistack' exists
        size: 1x.small
  [WARN] StorageClass 'nfs-csi' provisioner 'kubernetes.io/nfs-subdir-external-provisioner' is not block storage — 6.7 docs recommend block storage for Loki performance (acceptable for lab use)
  [ OK ] schema v13 effectiveDate 2026-09-01 is in the past (old logs accepted)
  ...
  [ OK ] all 3 LokiStack pods ready (0 container restarts total)

Summary: 32 passed, 1 warnings, 0 failed
Verdict: OK with warnings — the stack is installed; review the [WARN] lines for tuning or best-practice gaps.
```

## Troubleshooting

### NooBaa DB initdb Fails with "invalid permissions"

**Cause:** NFS StorageClass propagates setgid to subdirectories; PostgreSQL rejects data directories with group bits.

**Fix:** Use local PVs for the NooBaa database (see Step 2). Patch `spec.multiCloudGateway.dbStorageClassName` on the StorageCluster CR — NOT the NooBaa CR directly (it gets reverted by the OCS operator).

### Collector Pods OOMKilled (Exit Code 137)

**Cause:** The CLF operator sets a 2Gi memory limit on the collector, which is insufficient for clusters with high log volume.

**Fix:** Set `managementState: Unmanaged` on the ClusterLogForwarder and patch the DaemonSet to 8Gi (see Step 10).

### Collector Gets 500 / "no schema config found for time" Errors

**Cause:** The LokiStack schema's `effectiveDate` is later than the oldest log timestamp being ingested. The systemd journal retains entries from node boot (often days back), so if `effectiveDate` is set to "today", all older journal entries are rejected with `no schema config found for time`.

**Fix:** Set `spec.storage.schemas[0].effectiveDate` on the LokiStack to a date on or before the oldest log you want to keep (see Step 7). You cannot change it retroactively — delete and recreate the LokiStack. Then delete the collector pods so they re-read against the new schema (see Step 11).

### Collector Gets 429 / "ingestion rate limit exceeded" Errors

**Cause:** The LokiStack's default ingestion rate limit (~7.8 MB/sec for `1x.small`) is too low for clusters with high log volume, especially when the collector is catching up on a backlog after a restart.

**Fix:** Increase `spec.limits.global.ingestion.ingestionRate` (in MB) and `ingestionBurstSize` on the LokiStack (see Step 7). For example, set `ingestionRate: 50` and `ingestionBurstSize: 100`.

### NooBaa BackingStore Stuck in "Creating"

**Cause:** The backing store PV pool PVC can't bind because there's no matching PV available.

**Fix:** Create a local PV for the backing store (see Step 4). The PVC uses the `pvPoolDefaultStorageClass` from the NooBaa CR, which defaults to the cluster's default StorageClass. If using local storage, ensure a matching PV exists.

### LokiStack Pods Pending

**Cause:** The `storageClassName` in the LokiStack CR doesn't have sufficient capacity or the provisioner isn't running.

**Fix:** Verify the StorageClass exists and has available capacity:
```bash
oc get storageclass
oc get pvc -n openshift-logging | grep lokistack
```

## Sizing Reference

| LokiStack Size | Collector Memory | Use Case |
|---------------|-----------------|----------|
| `1x.demo`     | 2Gi (insufficient) | Not recommended — OOMs on real clusters |
| `1x.pico`     | ~2Gi | Very small dev clusters |
| `1x.extra-small` | ~2Gi | Small clusters, low log volume |
| `1x.small`    | 2Gi (needs override to 8Gi) | Medium clusters |
| `1x.medium`   | Larger | Production clusters |

For this setup, `1x.small` with an 8Gi collector memory override works well for a medium-sized cluster.

## Cleanup / Teardown

```bash
# Delete the logging UI plugin (removes the Observe → Logs tab)
oc delete uiplugin logging

# Delete logging resources
oc delete clusterlogforwarder instance -n openshift-logging
oc delete lokistack lokistack -n openshift-logging
oc delete secret lokistack-s3 -n openshift-logging
oc delete objectbucketclaim loki-bucket-odf -n openshift-logging

# Delete NooBaa (if you want to remove ODF object storage)
oc patch noobaa noobaa -n openshift-storage --type=merge \
  -p '{"spec":{"cleanupPolicy":{"allowNoobaaDeletion":true,"confirmation":"I am aware that this action will delete the NooBaa system and all associated resources"}}}'
oc delete noobaa noobaa -n openshift-storage

# Delete local PVs (optional — data is retained on disk)
oc delete pv noobaa-db-local-pv noobaa-db-local-pv-2 noobaa-backing-store-pv
```

## References

- [Red Hat OpenShift Logging 6.7 documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7)
  - [Verify cluster prerequisites for logging](https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7/install-verify_cluster_prerequisites)
  - [Enable the Logs tab in the web console](https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7/install-enable_the_logs_tab_in_the_web_console)
  - [Troubleshoot the installation](https://docs.redhat.com/en/documentation/red_hat_openshift_logging/6.7/troubleshoot-troubleshoot_installation)
- [Fabio Reis: OpenShift Observability - Configuring Logging](https://fabreur.medium.com/openshift-observability-configuring-logging-1b149ecd25c7)
- [LokiStack Sizing Guide (OCP 4.10+)](https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/logging/cluster-logging-loki)
