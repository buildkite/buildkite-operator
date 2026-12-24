{{- define "buildkite-operator.name" -}}
buildkite-operator
{{- end }}

{{- define "buildkite-operator.fullname" -}}
{{- $name := include "buildkite-operator.name" . }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "buildkite-operator.labels" -}}
app.kubernetes.io/name: {{ include "buildkite-operator.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
{{- end }}

{{/*
Validates every runner pool entry and returns them as a JSON list of
{name, resourceName, settings}, sorted by name. settings is the entry merged
over .Values.defaults, with the entry taking precedence.

queues was renamed to runnerPools. Without the check below, upgrading with old
values would silently render no runner pools and delete every runner.
*/}}
{{- define "buildkite-operator.runnerPoolEntries" -}}
{{- $root := . }}
{{- if hasKey .Values "queues" }}
{{- fail "queues was renamed to runnerPools in chart 0.20.0; move its entries under runnerPools" }}
{{- end }}
{{- $entries := list }}
{{- range $name := keys (.Values.runnerPools | default dict) | sortAlpha }}
{{- $entry := get $root.Values.runnerPools $name }}
{{- if kindIs "invalid" $entry }}
{{- continue }}
{{- end }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name) }}
{{- fail (printf "runnerPools.%s: names must be lowercase letters, digits and hyphens, starting and ending with a letter or digit" $name) }}
{{- end }}
{{- $settings := mergeOverwrite (deepCopy ($root.Values.defaults | default dict)) (deepCopy $entry) }}
{{- $resourceName := printf "%s-%s" $root.Release.Name $name }}
{{- if gt (len $resourceName) 50 }}
{{- fail (printf "runnerPools.%s: release and runner pool names combined (%s) must be at most 50 characters" $name $resourceName) }}
{{- end }}
{{- $queue := $settings.queue | default "" }}
{{- if not $queue }}
{{- fail (printf "runnerPools.%s.queue is required" $name) }}
{{- end }}
{{- $maxReplicas := int ($settings.maxReplicas | default 0) }}
{{- if lt $maxReplicas 1 }}
{{- fail (printf "runnerPools.%s.maxReplicas must be at least 1" $name) }}
{{- end }}
{{- if gt (int $settings.minReplicas) $maxReplicas }}
{{- fail (printf "runnerPools.%s.minReplicas must be less than or equal to maxReplicas" $name) }}
{{- end }}
{{- if and (has (toString $settings.rollingUpdate.maxUnavailable) (list "0" "0%")) (has (toString $settings.rollingUpdate.maxSurge) (list "0" "0%")) }}
{{- fail (printf "runnerPools.%s.rollingUpdate.maxUnavailable and maxSurge must not both be zero" $name) }}
{{- end }}
{{- if and $settings.docker.agentRuntimeImage (not (and $settings.ephemeralAgent (has $settings.runtime (list "dind" "kata" "sysbox")))) }}
{{- fail (printf "runnerPools.%s.docker.agentRuntimeImage requires ephemeralAgent and a dind, kata or sysbox runtime" $name) }}
{{- end }}
{{- if has $settings.runtime (list "dind" "kata" "sysbox") }}
{{- $limits := $settings.docker.resources.limits | default dict }}
{{- $limit := get $limits "ephemeral-storage" }}
{{- if and (hasKey $limits "ephemeral-storage") (not (kindIs "invalid" $limit)) }}
{{- $data := include "buildkite-operator.storageBytes" (dict "value" $settings.docker.storage.data "field" (printf "runnerPools.%s.docker.storage.data" $name)) | float64 }}
{{- $workspace := include "buildkite-operator.storageBytes" (dict "value" $settings.docker.storage.workspace "field" (printf "runnerPools.%s.docker.storage.workspace" $name)) | float64 }}
{{- $budget := include "buildkite-operator.storageBytes" (dict "value" $limit "field" (printf "runnerPools.%s.docker.resources.limits.ephemeral-storage" $name)) | float64 }}
{{- /* Only disk-backed volumes count. Leave the memory-backed socket out. */}}
{{- if gt (addf $data $workspace 16777216) $budget }}
{{- fail (printf "runnerPools.%s: docker.storage.data (%s) + docker.storage.workspace (%s) + docker-config (16Mi) exceeds docker.resources.limits.ephemeral-storage (%v)" $name $settings.docker.storage.data $settings.docker.storage.workspace $limit) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Variables the chart sets for agents, which agentEnv must not replace. */}}
{{- $managedEnv := list "BUILDKITE_AGENT_CONFIG" "BUILDKITE_AGENT_TOKEN" "BUILDKITE_AGENT_NAME" "BUILDKITE_AGENT_TAGS" "BUILDKITE_AGENT_HEALTH_CHECK_ADDR" "BUILDKITE_BUILD_PATH" "BUILDKITE_PLUGINS_PATH" "BUILDKITE_HOOKS_PATH" "BUILDKITE_SOCKETS_PATH" "BUILDKITE_BOOTSTRAP_SCRIPT_PATH" "BUILDKITE_JOB_CONTEXT_DIR" "DEFAULT_STEP_IMAGE" "DOCKER_HOST" "DOCKER_CONFIG" "RUNNER_CPU_LIMIT_MILLICORES" }}
{{- if include "buildkite-operator.usesGitAccelerator" (dict "root" $root "settings" $settings) }}
{{- $managedEnv = concat $managedEnv (keys (include "buildkite-operator.gitAcceleratorAgentEnv" $root | fromJson)) }}
{{- end }}
{{- range $key := keys ($settings.agentEnv | default dict) | sortAlpha }}
{{- if has $key $managedEnv }}
{{- fail (printf "runnerPools.%s.agentEnv.%s is managed by the chart" $name $key) }}
{{- end }}
{{- end }}
{{- $entries = append $entries (dict "name" $name "resourceName" $resourceName "settings" $settings) }}
{{- end }}
{{- toJson $entries }}
{{- end }}

{{/*
A runner pool's node placement as JSON {nodeSelector, tolerations}: the pool's
own, plus the node label and taint toleration of the kata or sysbox runtime.
Called with the pool's settings.
*/}}
{{- define "buildkite-operator.runnerPlacement" -}}
{{- $nodeSelector := deepCopy (.nodeSelector | default dict) }}
{{- $tolerations := .tolerations | default list }}
{{- if has .runtime (list "kata" "sysbox") }}
{{- $_ := set $nodeSelector "experiments.buildkite.com/runtime" .runtime }}
{{- $toleration := dict "key" "experiments.buildkite.com/runtime" "operator" "Equal" "value" .runtime "effect" "NoSchedule" }}
{{- if not (has $toleration $tolerations) }}
{{- $tolerations = append $tolerations $toleration }}
{{- end }}
{{- end }}
{{- dict "nodeSelector" $nodeSelector "tolerations" $tolerations | toJson }}
{{- end }}

{{/* Convert a positive Kubernetes storage quantity to bytes, rounding up. */}}
{{- define "buildkite-operator.storageBytes" -}}
{{- $quantity := toString .value }}
{{- $unit := regexFind "(Ki|Mi|Gi|Ti|Pi|Ei|[numkMGTPE])$" $quantity }}
{{- $number := trimSuffix $unit $quantity }}
{{- $units := dict "" 1 "n" 1e-9 "u" 1e-6 "m" 1e-3 "k" 1e3 "M" 1e6 "G" 1e9 "T" 1e12 "P" 1e15 "E" 1e18
    "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 "Pi" 1125899906842624 "Ei" 1152921504606846976 }}
{{- if or (not (regexMatch "^[+]?([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?$" $number)) (le (float64 $number) 0.0) }}
{{- fail (printf "%s must be a positive Kubernetes storage quantity" .field) }}
{{- end }}
{{- mulf (float64 $number) (get $units $unit) | ceil | printf "%.0f" }}
{{- end }}

{{- define "buildkite-operator.agentTokenSecretName" -}}
{{- printf "%s-agent-token" (include "buildkite-operator.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "buildkite-operator.triggerAuthenticationName" -}}
{{- printf "%s-metrics" (include "buildkite-operator.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "buildkite-operator.deletionCostName" -}}
{{- printf "%s-deletion-cost" (include "buildkite-operator.fullname" . | trunc 49 | trimSuffix "-") }}
{{- end }}

{{- define "buildkite-operator.ephemeralAgentName" -}}
{{- printf "%s-ephemeral-agent" (include "buildkite-operator.fullname" . | trunc 47 | trimSuffix "-") }}
{{- end }}

{{- define "buildkite-operator.stepImageName" -}}
{{- printf "%s-step-image" (include "buildkite-operator.fullname" . | trunc 52 | trimSuffix "-") }}
{{- end }}

{{- define "buildkite-operator.ociAcceleratorName" -}}
{{- printf "%s-oci-accelerator" (include "buildkite-operator.fullname" . | trunc 36 | trimSuffix "-") }}
{{- end }}

{{/*
Returns "true" when a runner pool's Docker daemon pulls through the OCI
accelerator. Called with (dict "root" $ "settings" <entry settings>).
*/}}
{{- define "buildkite-operator.usesOciAccelerator" -}}
{{- if and .root.Values.ociAccelerator.enabled (has .settings.runtime (list "dind" "kata" "sysbox")) .settings.docker.ociAccelerator -}}
true
{{- end }}
{{- end }}

{{/*
Returns "true" when any runner pool pulls through OCI Accelerator, so the
release installs it.
*/}}
{{- define "buildkite-operator.ociAcceleratorUsed" -}}
{{- $root := . }}
{{- range $entry := include "buildkite-operator.runnerPoolEntries" . | fromJsonArray }}
{{- if include "buildkite-operator.usesOciAccelerator" (dict "root" $root "settings" $entry.settings) }}
{{- print "true" }}
{{- break }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Node placement for a per-node accelerator's Pod spec and the hook Pods that
hold its keys. Called with root, the accelerator's values, and uses, the name
of the helper that says whether a runner pool uses it. The accelerator
tolerates the taints of the runner pools that use it and, without its own
nodeSelector, requires a node one of those pools can run on. A pool with no
node selector can run on any node, so then no affinity is added.
*/}}
{{- define "buildkite-operator.acceleratorPlacement" -}}
{{- $root := .root }}
{{- $accelerator := .accelerator }}
{{- $uses := .uses }}
{{- $tolerations := $accelerator.tolerations | default list }}
{{- $terms := list }}
{{- $anyNode := false }}
{{- range $entry := include "buildkite-operator.runnerPoolEntries" $root | fromJsonArray }}
{{- if include $uses (dict "root" $root "settings" $entry.settings) }}
{{- $placement := include "buildkite-operator.runnerPlacement" $entry.settings | fromJson }}
{{- range $toleration := $placement.tolerations }}
{{- if not (has $toleration $tolerations) }}
{{- $tolerations = append $tolerations $toleration }}
{{- end }}
{{- end }}
{{- if $placement.nodeSelector }}
{{- $expressions := list }}
{{- range $key := keys $placement.nodeSelector | sortAlpha }}
{{- $expressions = append $expressions (dict "key" $key "operator" "In" "values" (list (get $placement.nodeSelector $key))) }}
{{- end }}
{{- $term := dict "matchExpressions" $expressions }}
{{- if not (has $term $terms) }}
{{- $terms = append $terms $term }}
{{- end }}
{{- else }}
{{- $anyNode = true }}
{{- end }}
{{- end }}
{{- end }}
{{- if or $anyNode $accelerator.nodeSelector }}
{{- $terms = list }}
{{- end }}
{{- with $accelerator.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $terms }}
# Only nodes a runner pool using the accelerator can run on.
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        {{- toYaml . | nindent 8 }}
{{- end }}
{{- with $tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/*
OCI Accelerator placement. StatefulSet replicas use only the user's
nodeSelector and tolerations.
*/}}
{{- define "buildkite-operator.ociAcceleratorPlacement" -}}
{{- if .Values.ociAccelerator.perNode }}
{{- include "buildkite-operator.acceleratorPlacement" (dict "root" . "accelerator" .Values.ociAccelerator "uses" "buildkite-operator.usesOciAccelerator") }}
{{- else }}
{{- with .Values.ociAccelerator.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.ociAccelerator.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}
{{- end }}

{{- define "buildkite-operator.ociAcceleratorCASecretName" -}}
{{- .Values.ociAccelerator.ca.existingSecret.name | default (printf "%s-ca" (include "buildkite-operator.ociAcceleratorName" .)) }}
{{- end }}

{{/*
ConfigMap holding only the CA certificate, which runner Pods mount.
*/}}
{{- define "buildkite-operator.ociAcceleratorCACertName" -}}
{{- printf "%s-ca-cert" (include "buildkite-operator.ociAcceleratorName" .) }}
{{- end }}

{{- define "buildkite-operator.ociAcceleratorCAHookName" -}}
{{- printf "%s-ca-hook" (include "buildkite-operator.ociAcceleratorName" .) }}
{{- end }}

{{/*
The accelerator Pods' ServiceAccount, or empty for the namespace's default.
*/}}
{{- define "buildkite-operator.ociAcceleratorServiceAccountName" -}}
{{- $sa := .Values.ociAccelerator.serviceAccount }}
{{- if $sa.create }}
{{- $sa.name | default (include "buildkite-operator.ociAcceleratorName" .) }}
{{- else }}
{{- $sa.name }}
{{- end }}
{{- end }}

{{- define "buildkite-operator.ociAcceleratorProxyURL" -}}
{{- printf "http://%s.%s.svc:5128" (include "buildkite-operator.ociAcceleratorName" .) .Release.Namespace }}
{{- end }}

{{/*
The accelerators' PriorityClass name, or nothing for none. Cluster-scoped, so
the created class's name includes the namespace to stay unique.
*/}}
{{- define "buildkite-operator.acceleratorPriorityClassName" -}}
{{- $class := .Values.acceleratorPriorityClass }}
{{- if and $class.create (not $class.name) }}
{{- printf "%s-%s-accelerator" .Release.Namespace (include "buildkite-operator.fullname" .) }}
{{- else }}
{{- $class.name }}
{{- end }}
{{- end }}

{{- define "buildkite-operator.gitAcceleratorName" -}}
{{- printf "%s-git-accelerator" (include "buildkite-operator.fullname" . | trunc 36 | trimSuffix "-") }}
{{- end }}

{{/*
Returns "true" when a runner pool checks out through Git Accelerator. Called
with (dict "root" $ "settings" <entry settings>).
*/}}
{{- define "buildkite-operator.usesGitAccelerator" -}}
{{- if and .root.Values.gitAccelerator.enabled .settings.gitAccelerator -}}
true
{{- end }}
{{- end }}

{{/*
Returns the runtimes of runner pools that check out through Git Accelerator,
as a JSON list, so the release installs it when the list isn't empty.
*/}}
{{- define "buildkite-operator.gitAcceleratorRuntimes" -}}
{{- $root := . }}
{{- $runtimes := list }}
{{- range $entry := include "buildkite-operator.runnerPoolEntries" . | fromJsonArray }}
{{- if include "buildkite-operator.usesGitAccelerator" (dict "root" $root "settings" $entry.settings) }}
{{- $runtimes = append $runtimes $entry.settings.runtime | uniq }}
{{- end }}
{{- end }}
{{- toJson $runtimes }}
{{- end }}

{{- define "buildkite-operator.gitAcceleratorHost" -}}
{{- printf "%s.%s.svc" (include "buildkite-operator.gitAcceleratorName" .) .Release.Namespace }}
{{- end }}

{{- define "buildkite-operator.gitAcceleratorTLSSecretName" -}}
{{- printf "%s-tls" (include "buildkite-operator.gitAcceleratorName" .) }}
{{- end }}

{{/*
ConfigMap holding only the TLS certificate, which runner Pods mount.
*/}}
{{- define "buildkite-operator.gitAcceleratorCertName" -}}
{{- printf "%s-cert" (include "buildkite-operator.gitAcceleratorName" .) }}
{{- end }}

{{- define "buildkite-operator.gitAcceleratorSigningSecretName" -}}
{{- .Values.gitAccelerator.objectStorage.signingKey.existingSecret.name | default (printf "%s-signing-key" (include "buildkite-operator.gitAcceleratorName" .)) }}
{{- end }}

{{- define "buildkite-operator.gitAcceleratorHookName" -}}
{{- printf "%s-hook" (include "buildkite-operator.gitAcceleratorName" .) }}
{{- end }}

{{/*
The accelerator Pods' ServiceAccount, or empty for the namespace's default.
*/}}
{{- define "buildkite-operator.gitAcceleratorServiceAccountName" -}}
{{- $sa := .Values.gitAccelerator.serviceAccount }}
{{- if $sa.create }}
{{- $sa.name | default (include "buildkite-operator.gitAcceleratorName" .) }}
{{- else }}
{{- $sa.name }}
{{- end }}
{{- end }}

{{/*
Git Accelerator placement: on the nodes of the runner pools that use it.
*/}}
{{- define "buildkite-operator.gitAcceleratorPlacement" -}}
{{- include "buildkite-operator.acceleratorPlacement" (dict "root" . "accelerator" .Values.gitAccelerator "uses" "buildkite-operator.usesGitAccelerator") }}
{{- end }}

{{/*
Where runner containers find the accelerator's certificate, as ca.crt.
*/}}
{{- define "buildkite-operator.gitAcceleratorCertDir" -}}
/etc/buildkite-agent/git-accelerator
{{- end }}

{{/*
Environment that points an agent at Git Accelerator: the agent's experiments
and settings, Git config that trusts the accelerator's certificate and sends
its requests without a proxy, and GIT_ACCELERATOR_CERT_DIR, which step-image.sh
bind-mounts into step containers. Called with the root context.
*/}}
{{- define "buildkite-operator.gitAcceleratorAgentEnv" -}}
{{- $url := printf "https://%s" (include "buildkite-operator.gitAcceleratorHost" .) }}
{{- $certDir := include "buildkite-operator.gitAcceleratorCertDir" . }}
{{- $config := list (list (printf "http.%s/.sslCAInfo" $url) (printf "%s/ca.crt" $certDir)) (list (printf "http.%s/.proxy" $url) "") }}
{{- $env := dict
    "BUILDKITE_AGENT_EXPERIMENT" "git-accelerator-mirror,git-accelerator-clonekit"
    "BUILDKITE_GIT_ACCELERATOR_URL" $url
    "BUILDKITE_GIT_ACCELERATOR_HOSTS" (join "," .Values.gitAccelerator.hosts)
    "GIT_ACCELERATOR_CERT_DIR" $certDir
    "GIT_CONFIG_COUNT" (len $config | toString) }}
{{- range $index, $entry := $config }}
{{- $_ := set $env (printf "GIT_CONFIG_KEY_%d" $index) (index $entry 0) }}
{{- $_ := set $env (printf "GIT_CONFIG_VALUE_%d" $index) (index $entry 1) }}
{{- end }}
{{- toJson $env }}
{{- end }}

{{- define "buildkite-operator.agentTokenSecretRef" -}}
{{- if .Values.agentToken.existingSecret.name -}}
name: {{ .Values.agentToken.existingSecret.name | quote }}
key: {{ .Values.agentToken.existingSecret.key | quote }}
{{- else -}}
name: {{ include "buildkite-operator.agentTokenSecretName" . }}
key: token
{{- end }}
{{- end }}

{{- define "buildkite-operator.registryCredentialsEnabled" -}}
{{- if or .Values.registryCredentials.auths .Values.registryCredentials.existingSecret.name -}}
true
{{- end }}
{{- end }}

{{- define "buildkite-operator.registryCredentialsSecretName" -}}
{{- .Values.registryCredentials.existingSecret.name | default (printf "%s-registry-credentials" (include "buildkite-operator.fullname" . | trunc 42 | trimSuffix "-")) }}
{{- end }}

{{/*
The .dockerconfigjson content of the chart-managed registry credentials Secret.
*/}}
{{- define "buildkite-operator.registryCredentialsConfig" -}}
{{- if and .Values.registryCredentials.auths .Values.registryCredentials.existingSecret.name }}
{{- fail "set only one of registryCredentials.auths or registryCredentials.existingSecret.name" }}
{{- end }}
{{- $auths := dict }}
{{- range $credential := .Values.registryCredentials.auths }}
{{- if hasKey $auths $credential.registry }}
{{- fail (printf "registryCredentials.auths lists registry %s more than once" $credential.registry) }}
{{- end }}
{{- $_ := set $auths $credential.registry (dict "username" $credential.username "password" $credential.password "auth" (printf "%s:%s" $credential.username $credential.password | b64enc)) }}
{{- end }}
{{- dict "auths" $auths | toJson }}
{{- end }}

{{/*
imagePullSecrets for a Pod spec, or nothing without registry credentials.
*/}}
{{- define "buildkite-operator.imagePullSecrets" -}}
{{- if include "buildkite-operator.registryCredentialsEnabled" . -}}
imagePullSecrets:
  - name: {{ include "buildkite-operator.registryCredentialsSecretName" . | quote }}
{{- end }}
{{- end }}

{{- define "buildkite-operator.registryCredentialsHookSecretName" -}}
{{- printf "%s-registry-credentials-hook" (include "buildkite-operator.fullname" . | trunc 37 | trimSuffix "-") }}
{{- end }}

{{/*
imagePullSecrets for hook Pods. Hooks run before the release's own resources
exist, so with chart-managed credentials they use a hook copy of the Secret.
*/}}
{{- define "buildkite-operator.hookImagePullSecrets" -}}
{{- if .Values.registryCredentials.existingSecret.name -}}
imagePullSecrets:
  - name: {{ .Values.registryCredentials.existingSecret.name | quote }}
{{- else if .Values.registryCredentials.auths -}}
imagePullSecrets:
  - name: {{ include "buildkite-operator.registryCredentialsHookSecretName" . | quote }}
{{- end }}
{{- end }}

{{/*
Pod template annotation that rolls Pods when chart-managed registry credentials
change.
*/}}
{{- define "buildkite-operator.registryCredentialsChecksum" -}}
{{- if .Values.registryCredentials.auths -}}
checksum/registry-credentials: {{ include "buildkite-operator.registryCredentialsConfig" . | sha256sum }}
{{- end }}
{{- end }}

{{/*
Docker client configuration directory shared by the containers of a Docker
runner Pod that run the docker CLI.
*/}}
{{- define "buildkite-operator.dockerConfigPath" -}}
/etc/buildkite-agent/docker
{{- end }}

{{- define "buildkite-operator.metricsTokenSecretName" -}}
{{- if .Values.metricsToken.existingSecret.name }}
{{- .Values.metricsToken.existingSecret.name }}
{{- else }}
{{- include "buildkite-operator.agentTokenSecretName" . }}
{{- end }}
{{- end }}
