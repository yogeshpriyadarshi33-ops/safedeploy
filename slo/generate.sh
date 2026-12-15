#!/usr/bin/env bash
# Regenerates deploy/slo-rules.yaml (a PrometheusRule) from slo/safedeploy-slo.yaml using Sloth.
# Usage:  bash slo/generate.sh            (uses the pinned Sloth version below)
#         SLOTH_VER=v0.x.y bash slo/generate.sh   (try another version)
set -euo pipefail
cd "$(dirname "$0")/.."
SLOTH_VER="${SLOTH_VER:-v0.16.0}"   # pinned Sloth release (image ghcr.io/slok/sloth:<version>)
echo "Using Sloth $SLOTH_VER"
docker run --rm -v "$PWD/slo":/slo "ghcr.io/slok/sloth:$SLOTH_VER" \
  generate -i /slo/safedeploy-slo.yaml > /tmp/slo-rules.yaml
# Make sure Prometheus will load it (kube-prometheus-stack only reads rules labelled release=monitoring)
if ! grep -q 'release: monitoring' /tmp/slo-rules.yaml; then
  kubectl label --local -f /tmp/slo-rules.yaml release=monitoring -o yaml > /tmp/slo-rules-labelled.yaml
  mv /tmp/slo-rules-labelled.yaml /tmp/slo-rules.yaml
fi
mv /tmp/slo-rules.yaml deploy/slo-rules.yaml
echo "OK -> deploy/slo-rules.yaml : $(grep -c 'record:' deploy/slo-rules.yaml) recording rules, $(grep -c 'alert:' deploy/slo-rules.yaml) alerts"
