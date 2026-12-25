#!/usr/bin/env bash
# Runs the k6 load test from inside the cluster (about 2 minutes).
# Exit code 0 = all thresholds passed, anything else = failed.
set -uo pipefail
cd "$(dirname "$0")"
K6_VERSION="${K6_VERSION:-2.4.0}"   # pinned
PEAK="${PEAK:-50}"                 # peak requests per second
echo "Peak: $PEAK requests/s"
kubectl delete pod k6 -n safedeploy --ignore-not-found >/dev/null
kubectl run k6 -n safedeploy --image="grafana/k6:$K6_VERSION" --restart=Never --rm -i \
  --pod-running-timeout=5m -- run --quiet -e "PEAK=$PEAK" - < load.js
code=$?
echo
if [ $code -eq 0 ]; then echo "LOAD TEST PASSED at $PEAK requests/s"; else echo "LOAD TEST FAILED at $PEAK requests/s (exit code $code)"; fi
exit $code
