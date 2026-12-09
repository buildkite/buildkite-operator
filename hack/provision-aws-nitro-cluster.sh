#!/usr/bin/env bash

# Create an EKS Auto Mode cluster and install KEDA and a Buildkite runner pool
# that runs in AWS Nitro Sandboxes. This provisions billable AWS resources.
# Before running, install aws, eksctl, kubectl, and helm, and sign in to AWS
# with permission to create an EKS cluster and its supporting resources.
# Have a Buildkite queue key and an agent token for the same cluster ready.

set -euo pipefail

chart_dir=$(dirname "${BASH_SOURCE[0]}")/../charts/buildkite-operator

prompt() {
	local answer
	read -r -p "$1 [$2]: " answer
	printf '%s\n' "${answer:-$2}"
}

CLUSTER=$(prompt 'EKS cluster name' buildkite-agents)
REGION=$(prompt 'AWS region' us-west-2)
CTX="$CLUSTER"

namespace=$(prompt 'Runner namespace' buildkite-agents)
release=$(prompt 'Runner Helm release' buildkite-agents)
queue=$(prompt 'Buildkite queue' my-nitro-queue)
min=$(prompt 'Minimum runners' 1)
max=$(prompt 'Maximum runners' 1)
secret=buildkite-agent-token

set +x
read -r -s -p 'Buildkite agent token: ' token
printf '\n' >&2

# Create an EKS Auto Mode cluster and give its kubeconfig context a short name.
eksctl create cluster --name "$CLUSTER" --region "$REGION" \
	--version 1.36 --enable-auto-mode
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --alias "$CTX"

kubectl --context "$CTX" get runtimeclass isolated-sandbox

# Install KEDA so it can scale the runner Deployment.
helm upgrade --install keda keda --kube-context "$CTX" \
	--repo https://kedacore.github.io/charts --version 2.20.0 \
	--namespace keda --create-namespace --wait --timeout 10m

# The Nitro runner's Docker sidecar needs a namespace that allows privileged Pods.
kubectl --context "$CTX" create namespace "$namespace"
kubectl --context "$CTX" label namespace "$namespace" \
	pod-security.kubernetes.io/enforce=privileged

# Store the token for the agent and the Authorization header for KEDA.
printf 'token=%s\nauthorization=Token %s\n' "$token" "$token" |
	kubectl --context "$CTX" -n "$namespace" create secret generic "$secret" --from-env-file=/dev/stdin
unset token

# Install the runner pool with the Nitro RuntimeClass.
helm upgrade --install "$release" "$chart_dir" \
	--kube-context "$CTX" --namespace "$namespace" \
	--set-string "agentToken.existingSecret.name=$secret" \
	--set-string "metricsToken.existingSecret.name=$secret" \
	--set-string "runnerPools.nitro.queue=$queue" \
	--set-string runnerPools.nitro.runtime=nitro \
	--set "runnerPools.nitro.minReplicas=$min" \
	--set "runnerPools.nitro.maxReplicas=$max"
