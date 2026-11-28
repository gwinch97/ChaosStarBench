#!/bin/bash
# Regenerate one Social Network dataset, following the procedure that produced the published ones:
# socialNetwork/experiments/chaos-experiments/locustchaos/run_multiple_chaos_sin_sanitised.sh
# (minikube delete; k8startup.sh 2 8000 5 1; init_social_graph.py --graph=socfb-Reed98) and
# run_chaos_sin.sh (three Locust streams, --users 1 --spawn-rate 20; 5400 s; fault; 3600 s; scrape
# the last 7200 s with scrape_k8metrics_old.py's raw-counter queries).
#
# Chart: socialNetwork/helm-chart exactly as committed at 4c82243 (per-service CPU limits, Jaeger
# sampling const 1). The published June 2025 data matches it: targets pinned at those limits and
# ~160 traces/s, i.e. every request traced. The current working-copy chart (limits commented out,
# sampling 0.1) was changed later.
# Differences from June 2025, kept to things that do not change the CPU data: Chaos Mesh pinned to
# CHAOS_MESH_TAG (the CPU stressor is the same stress-ng hog), kubectl port-forward for nginx instead
# of minikube tunnel, no trace scrape, plus the hotel pipeline's guards (clock check, port-forward
# watchdog, robust fault removal).
#
# Usage: run_sn_one.sh NAME WORKLOAD_FOLDER MANIFEST
#   e.g. run_sn_one.sh hts_cpuhog_sin_0 0 sn_regen/hts_cpuhog.yaml   (paths relative to fcadl/)
# Output: $SN_DATA_DIR/NAME (default ~/projects/deathstar-data): cpu_usage.json, mem_usage.json,
# deployment.csv, the manifest, Locust logs, run.log.
set -euo pipefail
cd "$(dirname "$0")/.."                       # fcadl/
source ./config.sh
REPO=$(cd .. && pwd)
NAME=$1; WL=$2; MAN=$(realpath "$3")
SN_COMMIT=4c82243
OUT=${SN_DATA_DIR:-$HOME/projects/deathstar-data}/$NAME
mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
echo "== $NAME  $(date "+%Y-%m-%dT%H:%M:%S%z")  commit $(git rev-parse --short HEAD)  chart $SN_COMMIT  chaos-mesh $CHAOS_MESH_TAG"

python3 - <<'PY' || { echo "ABORT: kernel clock is being adjusted"; exit 1; }
import sys, time
m0, r0 = time.monotonic(), time.clock_gettime(time.CLOCK_MONOTONIC_RAW); time.sleep(10)
err = ((time.monotonic() - m0) - (time.clock_gettime(time.CLOCK_MONOTONIC_RAW) - r0)) / 10
print(f"clock check (start, 10 s): monotonic/raw rate error {err:+.3%}"); sys.exit(0 if abs(err) < 0.005 else 1)
PY

CHART_DIR=$(mktemp -d)
git -C "$REPO" archive "$SN_COMMIT" socialNetwork/helm-chart | tar -x -C "$CHART_DIR"
CHART="$CHART_DIR/socialNetwork/helm-chart/socialnetwork"

# SKIP_SETUP=1: reuse a cluster this script has just built (e.g. after a failure in the pod wait)
if [ "${SKIP_SETUP:-0}" != 1 ]; then
echo "----- CLUSTER (as socialNetwork/k8startup.sh 2 8000 5 1) -----"
minikube delete || true
minikube start --kubernetes-version=v1.28.6 --driver=docker --cpus=2 --memory=8000 --nodes=5 \
  --extra-config=kubelet.housekeeping-interval=1s --extra-config=kubelet.fail-swap-on=false
minikube ssh -- "sudo sysctl -w fs.inotify.max_user_instances=8192"
kubectl taint node minikube node-role.kubernetes.io/control-plane=:NoSchedule --overwrite || true
minikube addons disable storage-provisioner || true
minikube addons disable default-storageclass || true
minikube addons enable volumesnapshots
minikube addons enable csi-hostpath-driver
kubectl delete storageclass csi-hostpath-sc --ignore-not-found
cat <<YAML | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-sc
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: hostpath.csi.k8s.io
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Delete
allowVolumeExpansion: true
YAML
minikube ssh -- "sudo mkdir -p /data/prometheus && sudo chown docker:docker /data/prometheus"
cat <<YAML | kubectl apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: prometheus-minikube-local-pv
spec:
  capacity:
    storage: 24Gi
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Delete
  storageClassName: csi-hostpath-sc
  volumeMode: Filesystem
  local:
    path: /data/prometheus
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - {key: kubernetes.io/hostname, operator: In, values: [minikube]}
YAML

echo "----- SOCIAL NETWORK (chart $SN_COMMIT), PROMETHEUS, CHAOS MESH -----"
kubectl create namespace socialnetwork
helm install socialnetwork "$CHART" -n socialnetwork
# Bitnami removed its free images from Docker Hub in 2025 (moved to bitnamilegacy/, same tags), so
# the chart's Elasticsearch (Jaeger trace storage) could not pull docker.io/bitnami/os-shell and
# docker.io/bitnami/elasticsearch. Point its StatefulSets at the identical legacy images.
kubectl get sts -n socialnetwork -o yaml | sed 's#docker.io/bitnami/#docker.io/bitnamilegacy/#g' | kubectl apply -f - >/dev/null
kubectl delete pod -n socialnetwork -l app.kubernetes.io/name=elasticsearch --wait=false || true
# pods created just before the patch keep the old image, and a StatefulSet does not replace a pod
# that is not Ready: keep deleting any Elasticsearch pod still on docker.io/bitnami/ for ~2 min
for i in $(seq 1 12); do
  sleep 10
  old=$(kubectl get pods -n socialnetwork -l app.kubernetes.io/name=elasticsearch \
        -o jsonpath='{range .items[*]}{.metadata.name} {.spec.initContainers[0].image}{"\n"}{end}' | awk '$2 ~ /docker.io\/bitnami\// {print $1}')
  [ -n "$old" ] && kubectl delete pod -n socialnetwork $old --wait=false || true
done
# The 4c82243 chart pins nginx-thrift and media-frontend to the control-plane node and lets them
# tolerate a 'monitoring' taint; the control plane here carries the standard control-plane taint
# (which Prometheus, whose volume lives there, tolerates). Add that toleration to these two so the
# placement matches the published data: nginx-thrift + media-frontend on minikube, every other
# socialnetwork pod on the workers (deployment.csv of hts_cpuhog_sin_1 / cp_cpuhog_sin_2).
for d in nginx-thrift media-frontend; do
  kubectl patch deploy "$d" -n socialnetwork --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/tolerations/-","value":{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"}}]'
done
kubectl create configmap jaeger-sampling-strategy -n socialnetwork --from-file="$REPO/jaeger/sampling-strategy.json"
kubectl create namespace prometheus
helm install prometheus "$REPO/prometheus" -n prometheus
kubectl create namespace chaos-mesh
helm install chaos-mesh "$REPO/chaos-mesh" -n chaos-mesh --set dashboard.securityMode=false --set images.tag="$CHAOS_MESH_TAG"
minikube cp "$REPO/socialNetwork/k8install_chaosd.sh" minikube:/home/docker/k8install_chaosd.sh
minikube ssh -- "bash ./k8install_chaosd.sh" || true
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml || true
else
  echo "----- SKIP_SETUP=1: reusing the cluster built by the previous attempt -----"
fi

echo "----- WAIT FOR PODS -----"
# re-list the pods on every try: the patches above replace some pods, and 'kubectl wait --all'
# on a fixed list fails with NotFound when a listed pod disappears
for ns in socialnetwork prometheus chaos-mesh; do
  for try in $(seq 1 25); do
    kubectl wait --for=condition=Ready pods --all -n "$ns" --timeout=60s >/dev/null 2>&1 && { echo "$ns: all pods ready"; break; }
    [ "$try" = 25 ] && { echo "ABORT: pods in $ns not ready after 25 min:"; kubectl get pods -n "$ns" | grep -v Running; exit 1; }
  done
done

ensure_pf() {  # LOCAL_PORT NAMESPACE SERVICE REMOTE_PORT
  curl -s -o /dev/null -m 5 "http://localhost:$1/" && return 0
  echo "port-forward to $3 not answering, (re)starting $(date +%T)"
  pkill -f "port-forward -n $2 svc/$3 " 2>/dev/null || true
  nohup kubectl port-forward -n "$2" "svc/$3" "$1:$4" >>"/tmp/pf-sn-$3.log" 2>&1 &
  sleep 5
}
pf_check() { ensure_pf 8080 socialnetwork nginx-thrift 8080; ensure_pf "$PROM_PORT" prometheus prometheus-server 80; }
pkill -f 'kubectl port-[f]orward' || true
pf_check
for i in 1 2 3 4 5 6; do curl -s -o /dev/null -m 5 http://localhost:8080/ && break; sleep 10; pf_check; done
curl -s -o /dev/null -m 5 http://localhost:8080/ || { echo "ABORT: nginx not answering"; exit 1; }
( while sleep 30; do pf_check; done ) & PFWATCH=$!

echo "----- SOCIAL GRAPH (socfb-Reed98) -----"
(cd "$REPO/socialNetwork" && python3 scripts/init_social_graph.py --graph=socfb-Reed98)

echo "----- LOAD (as run_chaos_sin.sh, workload sin/$WL) -----"
cd "$REPO/socialNetwork/locust"
PIDS=()
COMPOSE_CSV=workloads/sin/$WL/cp_workload.csv locust --headless --locustfile=locust_compose_post.py --users 1 --spawn-rate 20 >"$OUT/locust_cp.log" 2>&1 & PIDS+=($!)
HOME_TL_CSV=workloads/sin/$WL/hts_workload.csv locust --headless --locustfile=locust_home_tl.py --users 1 --spawn-rate 20 >"$OUT/locust_ht.log" 2>&1 & PIDS+=($!)
USER_TL_CSV=workloads/sin/$WL/uts_workload.csv locust --headless --locustfile=locust_user_tl.py --users 1 --spawn-rate 20 >"$OUT/locust_ut.log" 2>&1 & PIDS+=($!)
cd "$REPO/fcadl"
python3 - "$OUT/.clock_start" <<'PY'
import sys, time; open(sys.argv[1], "w").write(f"{time.monotonic()} {time.clock_gettime(time.CLOCK_MONOTONIC_RAW)}")
PY
echo "load started $(date "+%Y-%m-%dT%H:%M:%S%z")"
sleep "$PRE_FAULT_S"

kubectl apply -f "$MAN"
date +%s > "$OUT/fault_time.txt"
echo "fault applied $(date "+%Y-%m-%dT%H:%M:%S%z"): $MAN"
sleep "$FAULT_S"
kill "${PIDS[@]}" 2>/dev/null || true
python3 - "$OUT/.clock_start" <<'PY' || { echo "ABORT: kernel clock drifted during the run"; exit 1; }
import sys, time
m0, r0 = map(float, open(sys.argv[1]).read().split()); m1, r1 = time.monotonic(), time.clock_gettime(time.CLOCK_MONOTONIC_RAW)
err = ((m1 - m0) - (r1 - r0)) / (r1 - r0)
print(f"clock check (run, {r1 - r0:.0f} s): monotonic/raw rate error {err:+.3%}"); sys.exit(0 if abs(err) < 0.005 else 1)
PY

kill "$PFWATCH" 2>/dev/null || true
for attempt in 1 2 3; do
  pf_check
  python3 scrape_cpu.py "${SCRAPE_WINDOW_S}s" "$OUT" --namespace socialnetwork --prom "http://localhost:$PROM_PORT" && break
  [ "$attempt" = 3 ] && { echo "ABORT: could not scrape Prometheus"; exit 1; }
  echo "scrape failed (attempt $attempt), retrying in 20 s"; sleep 20
done
kubectl get pods -A -o json | python3 -c 'import csv,json,sys; w=csv.writer(sys.stdout,quoting=csv.QUOTE_ALL,lineterminator="\n"); w.writerow(["name","namespace","node"]); [w.writerow([p["metadata"]["name"],p["metadata"]["namespace"],p["spec"].get("nodeName","")]) for p in json.load(sys.stdin)["items"]]' > "$OUT/deployment.csv"
bash ./remove_fault.sh "$MAN" || true
cp "$MAN" "$OUT/"
rm -rf "$CHART_DIR"
echo "== done $NAME $(date "+%Y-%m-%dT%H:%M:%S%z")"
