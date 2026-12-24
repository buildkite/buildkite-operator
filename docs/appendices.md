# Appendices

Supporting details for the [README](../README.md), grouped by purpose.

## Setup

### Production secret management

Helm stores supplied values in its release data. For production secret
management, create the Secrets separately in the release namespace and
reference them instead:

```bash
helm upgrade --install buildkite-operator ./charts/buildkite-operator \
  --namespace buildkite-runner-stack \
  --create-namespace \
  --set-string runnerPools.linux.queue=<queue> \
  --set runnerPools.linux.maxReplicas=<maximum> \
  --set-string agentToken.existingSecret.name=<agent-secret> \
  --set-string metricsToken.existingSecret.name=<metrics-secret>
```

The metrics Secret key must contain the complete `Authorization` value in the
form `Token <cluster-agent-token>`.

### Installing Kata and Sysbox

Kata and Sysbox are host runtimes, so the chart deliberately does not install
them or modify containerd. Like KEDA, they are cluster-wide installs, done once
per cluster before installing the chart. See
[Runtimes](../README.md#runtimes) for what each runtime needs.

| `runtime` | RuntimeClass | Installer | Nodes |
| --- | --- | --- | --- |
| `kata` | `kata-qemu-runtime-rs` | [kata-deploy](https://github.com/kata-containers/kata-containers/tree/main/tools/packaging/kata-deploy) | KVM-capable, labeled and tainted (`NoSchedule`) `experiments.buildkite.com/runtime=kata` |
| `sysbox` | `sysbox-runc` | [sysbox-deploy-k8s](https://github.com/nestybox/sysbox/blob/master/docs/user-guide/install-k8s.md) | Kubernetes user namespaces support, labeled and tainted (`NoSchedule`) `experiments.buildkite.com/runtime=sysbox` |

Each installer must target the runtime's nodes and tolerate their
`experiments.buildkite.com/runtime=<kata|sysbox>:NoSchedule` taint. Neither
does by default. With node autoscaling, the installer must also run on newly
added nodes before runners are scheduled there. For kata-deploy, add to its
Helm values:

```yaml
nodeSelector:
  experiments.buildkite.com/runtime: kata
tolerations:
  - {key: experiments.buildkite.com/runtime, operator: Equal, value: kata, effect: NoSchedule}
```

For Sysbox, label the nodes `sysbox-install=yes` as upstream requires, and
patch the `sysbox-deploy-k8s` DaemonSet, for example as a Kustomize patch.
The tolerations list replaces upstream's, so keep its
`sysbox-runtime=not-running` toleration:

```yaml
spec:
  template:
    spec:
      nodeSelector:
        experiments.buildkite.com/runtime: sysbox
      tolerations:
        - {key: sysbox-runtime, operator: Equal, value: not-running, effect: NoSchedule}
        - {key: experiments.buildkite.com/runtime, operator: Equal, value: sysbox, effect: NoSchedule}
```

### Dedicated runner nodes

Runner Pods request their jobs' disk and compute, so a node group of their
own keeps them from competing with other workloads. Most node groups already
carry a label naming them, which `nodeSelector` can use:

| Node group | Label |
| --- | --- |
| [EKS managed node group](https://docs.aws.amazon.com/eks/latest/userguide/managed-node-groups.html) | `eks.amazonaws.com/nodegroup=<name>` |
| [GKE node pool](https://cloud.google.com/kubernetes-engine/docs/concepts/node-pools) | `cloud.google.com/gke-nodepool=<name>` |
| [AKS node pool](https://learn.microsoft.com/en-us/azure/aks/create-node-pools) | `kubernetes.azure.com/agentpool=<name>` |
| [Karpenter NodePool](https://karpenter.sh/docs/concepts/nodepools/) | `karpenter.sh/nodepool=<name>` |

To keep other workloads off the group, taint its nodes, for example
`buildkite.com/runners=true:NoSchedule`, and add the toleration to
`defaults.tolerations`. Each provider sets taints in its node group
configuration, and they apply to nodes the group adds later:

- DaemonSets that every node needs, such as the network plugin and log
  collectors, must tolerate the taint. Most tolerate every taint already.
- Kata and Sysbox nodes need the runtime label and taint from
  [Installing Kata and Sysbox](#installing-kata-and-sysbox), usually in their
  own node groups.
- Put `dind` pools in a node group of their own, without the accelerator.
  See [OCI Accelerator CA](#oci-accelerator-ca).

### Custom agent images

If you replace the agent `image`, check that it still has what the chart's
scripts use. With [step images](../README.md#step-images) enabled, the image
the agent runs in needs the `docker` CLI and `setsid`, which `buildkite/agent`
images have.

### Resources the chart creates

For each runner pool, named `<release>-<pool>`:

- A `Deployment` of runner Pods, labeled `buildkite.com/runner-pool: <pool>`.
- A KEDA `ScaledObject` that scales it.

Shared by all pools in a release:

- The agent token Secret, when you set `agentToken.value` or
  `metricsToken.value` rather than an existing Secret.
- A KEDA `TriggerAuthentication` for the Agent Metrics API.
- The deletion-cost sidecar's ServiceAccount, Role, RoleBinding and script
  ConfigMap.
- The cluster-scoped deletion-cost `ValidatingAdmissionPolicy` and binding.
  See [Deletion-cost admission policy](#deletion-cost-admission-policy).
- The cluster-scoped accelerator `PriorityClass`, when an accelerator runs.
  See [Accelerator priority](#accelerator-priority).
- ConfigMaps for the ephemeral agent and step image scripts, when a pool uses
  them.
- The registry credentials Secret, when you set `registryCredentials.auths`.
  See [Registry credentials](#registry-credentials).

With OCI Accelerator enabled and used by a pool, the accelerator's
StatefulSet or DaemonSet, Services, NetworkPolicy and CA objects. See
[OCI Accelerator resources and peering](#oci-accelerator-resources-and-peering)
and [OCI Accelerator CA](#oci-accelerator-ca).

With Git Accelerator enabled and used by a pool, the accelerator's DaemonSet,
Service, NetworkPolicy, TLS and signing key objects. See
[Git Accelerator](#git-accelerator).

## Running jobs

### Ephemeral agents

How each runtime replaces the agent after every job. See
[Ephemeral agents](../README.md#ephemeral-agents).

- `standard`: a small loop in the agent container empties the build directory,
  then runs `buildkite-agent start --disconnect-after-job` again.
  The container never restarts, so restart backoff doesn't delay the next job.
  The agent image needs `/bin/sh`.
- `dind`, `kata`, `sysbox`: a supervisor starts each agent as a fresh container
  in the Pod's Docker daemon. After each job it removes the job's containers,
  networks and volumes, and clears `/buildkite` except for `/buildkite/plugins`.
  Image and build caches persist until the [cache pruning](#cache-pruning)
  threshold is reached.

Ephemeral agents also behave as follows:

- Plugin checkouts are stored under the agent name in `/buildkite/plugins`.
  After an agent exits, the runner renames its cache directory so the next
  agent on the same Pod can find it. New Pods start without that cache.
- If cleanup fails, no new agent starts until it succeeds.
- On SIGTERM, from scale-in, upgrades or node scale-down, the current agent
  finishes its job within `terminationGracePeriodSeconds`, and no further agent
  starts.
- While one agent replaces the next, the deletion-cost sidecar marks the Pod
  busy until the new agent reports idle, so scale-in prefers other Pods.

#### Cache pruning

With ephemeral `dind`, `kata` and `sysbox` agents, the supervisor measures
allocated disk usage in `/var/lib/docker` after ordinary cleanup and before
starting the next agent. At `docker.pruneThresholdPercent` of
`docker.storage.data` (default 80% of 35Gi, or 28Gi), it prunes all unused Docker
images and build cache. It retains the configured `image` and optional
`docker.agentRuntimeImage`.

The workspace cleanup container also measures Docker data through a read-only
mount using `du`, not the backing filesystem's capacity reported by `df`. It
uses its existing root permissions to traverse private image directories. The
supervisor adds no capabilities and does not mount Docker data.

The agent `image` must provide `du`. Custom daemon images must keep their image
and build data beneath `/var/lib/docker` for this measurement to cover it. After
pruning, a second short-lived container measures the remaining usage.

- If measurement fails, the supervisor logs the failure and prunes caches.
- If pruning fails, the supervisor delays agent startup and retries cleanup.
  Each retry measures usage again and skips pruning if usage is below the
  threshold, even if a previous prune only partially succeeded.
- If pruning succeeds but usage remains above the threshold, the supervisor
  warns and starts the next agent without repeatedly pruning.
- Logs report usage before and after pruning, and pruning duration.

The threshold triggers cleanup, not a storage reservation or an admission
limit. Leave enough headroom for a job's peak storage use. A single job can
still exhaust storage or trigger eviction because pruning only runs between
jobs. Cached images, including locally built tags, remain visible to later jobs
until pruning or Pod removal.

### Step images

On `dind`, `kata` and `sysbox` runners, the agent runs each job through a
script from the chart instead of `buildkite-agent bootstrap`. When the job has
a step image or a default step image, the script starts a step container in
the Pod's Docker daemon. See [Step images](../README.md#step-images).

The step container:

- Runs one full `buildkite-agent bootstrap`: plugins, checkout, hooks and
  commands.
- Mounts the `/buildkite` workspace at the same path, so it sees the checkout,
  plugins, Job API socket and agent binary.
- Gets the job's environment, the Pod's Docker daemon and the Docker client
  configuration (`DOCKER_CONFIG`), like the agent.
- Carries environment and working-directory changes from hooks through to the
  command phase.
- Is named `buildkite-step-<job ID>` and labeled `buildkite.com/job-id`, is
  stopped when the job is cancelled and removed when the job finishes.

Agent 4.8 can still bring back a variable a hook unset, if it was set when the
bootstrap started, because its subprocess layer merges the original
environment back in. Variables that an earlier hook created and a later one
unset aren't affected.

### Agent runtime image

See [Agent runtime image](../README.md#agent-runtime-image) for what it does and
how to set it.

Where the job runs:

- Without a step image, the whole job, including its first hooks, runs in the
  runtime image.
- With a step image or a default step image, the whole job runs there instead.
- If the runtime image is already your job image, leave `defaultStepImage`
  empty to avoid an extra container.
- `docker.stepImages: false` keeps every job in the runtime image, and ignores
  step `image:` too.

The runtime image must:

- Match the agent binary's architecture.
- Provide `/bin/sh`, `cp`, a writable workspace, and the tools and hooks your
  jobs need.
- Provide the Docker CLI and `setsid` when step images are enabled.

Configuration and hooks from `image` aren't copied into it.

Before you enable it:

- The pool's Docker daemon must be Docker Engine 29 or later.
- The chart switches the daemon to the containerd image store, replacing
  `overlay2` on Sysbox.
- Changing the setting rolls the pool's Pods, which start with empty image
  caches.
- CI tests the image mounts in Docker but not on Kata or Sysbox, so test those
  before rolling it out.

Both images are pulled only when missing, so a cached tag isn't refreshed for
each job. Coordinate with active jobs before changing either image or
upgrading runner Pods.

#### How it works

With `docker.agentRuntimeImage` set, the supervisor starts each agent in the
runtime image and mounts the agent `image` into it with a Docker `type=image`
mount.

- Docker mounts the agent image's filesystem read-only at
  `/opt/buildkite-agent-source`, rather than overlaying it on the runtime
  image's root.
- At startup, only the agent binary is copied to
  `/buildkite/bin/buildkite-agent`, and the agent runs that copy.
- That path is first on `PATH` and is the agent's `BUILDKITE_BIN_PATH`, so
  Docker and Docker Compose plugins and step containers can bind-mount it
  without the source image's mount.
- No extraction container or combined image is needed, and the workspace
  cleanup between jobs is unchanged.
- The supervisor refuses to start on a daemon without the containerd image
  store, rather than falling back to another way of getting the binary.

If you replace `docker.image` on a pool that sets `docker.agentRuntimeImage`,
it must be Docker Engine 29 or later, with support for the containerd image
store.

### Bind mounts

On `dind`, `kata` and `sysbox` runners, the Docker daemon resolves bind-mount
sources in its own container, which shares only the `/buildkite` workspace with
the agent. See [Bind mounts](../README.md#bind-mounts).

So that the Docker and Docker Compose plugins' `mount-buildkite-agent` option
works, each agent copies its binary to `/buildkite/bin/buildkite-agent` and
puts that directory first on `PATH`, where the plugins look for it. This is why
the agent image needs `/bin/sh`.

## Scaling

### Scale-in and node autoscaling

See [Autoscaling](../README.md#autoscaling).

#### Scale-in preference

Each runner Pod includes a small sidecar that polls the agent's
local `/status.json` endpoint every second. On each change between busy and
idle it patches two annotations together, retrying until the patch succeeds:

| Agent | Annotations |
| --- | --- |
| Busy or unknown (including at startup) | `controller.kubernetes.io/pod-deletion-cost: "100"`<br>`cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` |
| Idle | `controller.kubernetes.io/pod-deletion-cost` removed<br>`cluster-autoscaler.kubernetes.io/safe-to-evict: "true"` |

The deletion cost makes the ReplicaSet prefer removing runner Pods with idle
agents. This is best-effort:

- Kubernetes can still remove a runner Pod whose agent is busy.
- Deletion cost doesn't protect against node drains or evictions.

The sidecar is always enabled, its Python image is pinned by digest, and it
holds the only Kubernetes API token in the Pod. The chart limits what that
token can change with an admission policy. See
[Deletion-cost admission policy](#deletion-cost-admission-policy).

#### Node autoscaling

This applies if your cluster runs
[Cluster Autoscaler](https://github.com/kubernetes/autoscaler/tree/master/cluster-autoscaler),
which this chart doesn't install. Cluster Autoscaler removes underused nodes by
evicting their Pods, and caps graceful termination at
`--max-graceful-termination-sec` (600 seconds by default). That's well below
the chart's default `terminationGracePeriodSeconds`, so the `safe-to-evict`
annotation from [Scale-in preference](#scale-in-preference) steers it:

- A busy runner Pod's `"false"` stops Cluster Autoscaler from removing its
  node, so running jobs aren't cut short.
- An idle runner Pod's `"true"` lets Cluster Autoscaler remove its node, which
  its default `--skip-nodes-with-local-storage=true` would otherwise block for
  `dind`, `kata` and `sysbox` runners with their disk-backed `emptyDir`
  volumes.

This is best-effort:

- An agent that accepts a job after Cluster Autoscaler checks its node, but
  before eviction, is still cut off after `--max-graceful-termination-sec`.
- Node drains outside Cluster Autoscaler, such as `kubectl drain` or spot
  interruptions, ignore the annotation.

### Accelerator priority

See [Accelerator priority](../README.md#accelerator-priority).

| Setting | Description |
| --- | --- |
| `acceleratorPriorityClass.create` | (default `true`) Create a PriorityClass for accelerator Pods when an accelerator runs. |
| `acceleratorPriorityClass.name` | (default none) With `create`, the created class's name, defaulting to `<namespace>-<release>-accelerator`. Without `create`, an existing PriorityClass, or empty for none. |

The created class has value 1000 and `preemptionPolicy: PreemptLowerPriority`:

- It outranks Pods without a PriorityClass, which have priority 0. If your
  cluster sets a `globalDefault` class at 1000 or above, runner Pods get it
  and accelerators preempt nothing, so name a higher class instead.
- The value is fixed, because Kubernetes rejects changes to a PriorityClass's
  value.
- Hook Jobs and runner Pods keep the cluster's default priority.

When an accelerator doesn't fit on its node, the scheduler evicts the fewest,
lowest-priority Pods that make room:

- It can evict any Pod on the node with a lower priority, not only runner
  Pods. Give other workloads on shared nodes a PriorityClass of 1000 or
  above, or keep accelerators off those nodes with their `nodeSelector`.
- It doesn't know which agents are busy, and ignores deletion cost and
  `safe-to-evict`. Preempted runner Pods get their
  `terminationGracePeriodSeconds`, and then their jobs are cancelled.
- Updates replace `rollingUpdate.maxUnavailable` accelerator Pods at a time,
  which limits how many nodes preempt at once.
- When a node runs low on memory or disk, the kubelet evicts Pods using more
  than they request first, and lower-priority ones among those, so runner
  Pods go before accelerators.

### Deletion-cost admission policy

Each runner Pod's deletion-cost sidecar holds a Kubernetes API token so it can
patch its Pod's annotations. See
[Scale-in preference](../README.md#scale-in-preference).

Deployment Pod names are generated, so the sidecar's Role can't be limited to
its own Pod and lets its token patch every Pod in the release namespace. A job
that escapes to its node could read the tokens of the Pods there, and use one
to take over another runner Pod, or the accelerator, by changing its image.

To limit this, the chart installs a `ValidatingAdmissionPolicy` and binding,
both named `<namespace>-<release>-buildkite-operator-deletion-cost`. Using the
Pod name that the kubelet binds into each sidecar's token, the policy allows a
sidecar to patch only:

- Its own Pod.
- The `controller.kubernetes.io/pod-deletion-cost` and
  `cluster-autoscaler.kubernetes.io/safe-to-evict` annotations, leaving the
  spec, labels, finalizers, owner references and every other annotation
  unchanged.

The policy and binding are cluster-scoped, so installing the chart needs
Kubernetes 1.30 or later and permission to create them. If you can't grant
that:

- Set `deletionCost.admissionPolicy.enabled: false`.
- The sidecar still works, but its token can change any Pod in the namespace.
- Install the chart in a namespace dedicated to runners.

## Images and registries

### Registry credentials

See [Registry credentials](../README.md#registry-credentials).

- The CA hook Jobs use a temporary copy of the Secret,
  `<release>-buildkite-operator-registry-credentials-hook`, because they run
  before the Secret exists on install and after it's deleted on uninstall.
- On `dind`, `kata` and `sysbox` runners, the Docker client configuration
  lives in `/etc/buildkite-agent/docker`, set as `DOCKER_CONFIG` for the agent
  and, with ephemeral agents, for the supervisor and every agent container.

### OCI Accelerator resources and peering

With `ociAccelerator.enabled`, the chart installs:

- A StatefulSet running `ociAccelerator.replicas` accelerator replicas
  (default 1), or with `perNode` a DaemonSet, and a ClusterIP Service that
  the Docker daemons use as their HTTPS proxy.
- Without `perNode`, a headless Service providing stable per-Pod DNS names for
  the StatefulSet, also used for discovery when peering is enabled.
- With `serviceAccount.create`, a ServiceAccount for the accelerator Pods.
- A NetworkPolicy allowing this release's runner Pods to reach the accelerator
  on port 5128 (`networkPolicy.enabled`). Enforcement requires a network plugin
  that supports NetworkPolicy.

Accelerator replicas prefer spreading across zones and nodes, without needing
a separate zone or node for each replica. Nodes without a
`topology.kubernetes.io/zone` label still spread by node. See
[Image pull caching](../README.md#image-pull-caching).

The accelerator Service sets `trafficDistribution` to `PreferSameZone`, or
`PreferClose` before Kubernetes 1.34, so each runner's connections go to a
ready replica in its zone:

- A zone with no ready replica uses replicas in any zone.
- Each zone's replicas take all of that zone's pulls, so a zone with many
  runners and one replica can saturate it. Add replicas, or compare
  per-replica request rates in [metrics](#oci-accelerator-metrics).
- kube-proxy honors the setting from Kubernetes 1.31, and earlier versions
  spread connections across all replicas. If your network plugin replaces
  kube-proxy, check that it supports `trafficDistribution`.
- With [peering](#peering), a layer crosses zones at most once per replica,
  when that replica fetches it from a peer, instead of on every pull.

#### OCI Accelerator metrics

| Setting | Description |
| --- | --- |
| `ociAccelerator.metrics.remote` | (default `false`) Listen on `0.0.0.0:9090` instead of loopback, allowing remote scrapes. |
| `ociAccelerator.networkPolicy.metricsFrom` | (default `[]`) Kubernetes NetworkPolicyPeer sources allowed to reach TCP 9090 when remote metrics and the chart's NetworkPolicy are enabled. |
| `ociAccelerator.podAnnotations` | (default `{}`) Annotations added to every accelerator Pod. The chart's registry-credentials checksum takes precedence if a key conflicts. |

For example, admit collector Pods from a monitoring namespace:

```yaml
ociAccelerator:
  enabled: true
  metrics:
    remote: true
  networkPolicy:
    enabled: true
    metricsFrom:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: monitoring
        podSelector:
          matchLabels:
            app: metrics-collector
```

- Selectors in one list item combine with AND. Separate items combine with OR.
  A Pod selector without a namespace selector selects the release namespace.
- An empty `metricsFrom` adds no metrics ingress rule. With
  `networkPolicy.enabled: false`, the chart creates no NetworkPolicy and
  ignores `metricsFrom`. Other policies determine access, and without an
  applicable policy incoming traffic is unrestricted. Policies are additive.
- The metrics listener also serves `/livez` and `/readyz`, all without
  authentication. Keep it on a private network with appropriate restrictions.
  Health probes continue to use loopback in either mode.
- Scrape each replica's Pod IP. The chart does not expose metrics through its
  Services or create monitoring custom resources. Configure your collector's
  discovery separately, using `podAnnotations` where supported.

The [peering example](../charts/buildkite-operator/examples/peering/values.yaml)
includes Datadog OpenMetrics discovery annotations. Match its selectors to
your scraping Agents, not the Datadog Operator. Host-networked Agents may
appear as node traffic, depending on your network plugin, so verify how your
cluster enforces their access. Collecting all metrics can increase custom
metric costs.

See OCI Accelerator's
[metrics reference](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/metrics.md)
for metric names.

#### Peering

With `ociAccelerator.peering.enabled`:

- The chart sets up peer discovery and mutual TLS with the release's CA, and
  runners keep using the same accelerator Service.
- Runners use the accelerator Service on port 5128, and the headless Service
  also exposes the peer port, 5130.
- The NetworkPolicy allows port 5130 only between this release's accelerator
  replicas.
- Changing the replica count changes the peer seed list and rolls the
  accelerator.
- Switching peering on or off rolls the StatefulSet, without changing the
  Service runners use or the CA, so runner Pods need no restart.
- The accelerator Pods' 50-second termination grace period covers a 10-second
  delay while the Service stops routing to the Pod, then the default proxy and
  peer drains. Keep any `OCI_ACCELERATOR_SHUTDOWN_TIMEOUT` override below 20
  seconds, to leave time for cleanup.

The chart configures peer discovery for each accelerator replica. See
[Peering](../README.md#peering).

- Each replica is seeded with every replica's DNS name from the StatefulSet's
  headless Service, including its own, which OCI Accelerator ignores.
- Seeds are DNS names, not Pod IPs, so replaced Pods can find each other again.
- Pods start in parallel, and peer DNS records are published before the Pods
  are ready.
- No Kubernetes API access or discovery sidecar is needed.
- Discovery and cache listings refresh asynchronously, so a new replica can
  fetch from origin before it learns what its peers have.

#### Cache storage

- The cache is an `emptyDir` on the accelerator's node, limited to
  `cache.size` (default 20Gi). It survives container restarts, but starts
  empty when the accelerator Pod is replaced.
- The accelerator requests `cache.size` of `ephemeral-storage`, so size it to
  fit beside runner Pods, or place the accelerator with `nodeSelector` and
  `tolerations`.
- Keep `cache.maxBytes` below `cache.size`.
- Tag lookups are cached in memory for 30 seconds, so a tag pushed in one step
  can still resolve to its old digest in the next. To turn this off, set
  `OCI_ACCELERATOR_CACHE_MUTABLE_TTL: "0s"` in `ociAccelerator.extraEnv`.

Pass other `OCI_ACCELERATOR_*` settings through `ociAccelerator.extraEnv`. See
OCI Accelerator's
[cache storage](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/deployment.md#cache-storage) and
[settings](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/settings.md) docs.

See OCI Accelerator's
[peer discovery](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/deployment.md#peer-discovery)
docs for how peering works and its limits.

#### Per-node accelerators

With `ociAccelerator.perNode`, a DaemonSet runs one accelerator on every node
that the runner pools using it can run on. See
[Per-node accelerators](../README.md#per-node-accelerators).

The chart places the DaemonSet from those pools' node selectors, including the
`kata` and `sysbox` runtime labels:

- A required node affinity has one term per distinct node selector, so a node
  matching any pool's selector runs an accelerator.
- The DaemonSet tolerates every taint those pools tolerate, plus
  `ociAccelerator.tolerations`.
- `ociAccelerator.nodeSelector` replaces the affinity, and so does any of
  those pools having no node selector, which leaves every node eligible.

The accelerator Service sets `trafficDistribution` to `PreferSameNode`, and
runner Pods use the same Service URL as with a StatefulSet:

- A runner whose node has a ready accelerator uses only that one.
- Otherwise it uses a ready accelerator in its zone, then any ready one, such
  as while its own starts on a new node or restarts during an update.
- `PreferSameNode` needs Kubernetes 1.34 or later, including kube-proxy. If
  your network plugin replaces kube-proxy, check that it supports
  `PreferSameNode`.

Per-node accelerators differ from a StatefulSet in other ways:

- Each Pod keeps its own `emptyDir` cache, so a new node or a replaced Pod
  starts empty. [Object storage](#oci-accelerator-object-storage) lets it fill
  from the bucket instead of the registries.
- Updates replace one Pod at a time, and its node's runners use another node
  until the new Pod is ready. In-flight pulls through the old Pod can fail.
- Switching `perNode` on or off replaces the StatefulSet with a DaemonSet or
  back, which empties every cache. Runner Pods don't restart.
- Peering isn't available, because peer seeds are the StatefulSet's stable Pod
  names and OCI Accelerator's peer address book holds at most 32 members.
- Each node requests `cache.size` of `ephemeral-storage` and the accelerator's
  `resources`, which node autoscalers count as DaemonSet overhead.

#### OCI Accelerator object storage

| Setting | Description |
| --- | --- |
| `ociAccelerator.objectStorage.url` | (default none) Bucket as `s3://bucket[/prefix][?endpoint=host[:port]]`. Setting it enables object storage. |
| `ociAccelerator.objectStorage.region` | (default none) Set as `AWS_REGION`. |
| `ociAccelerator.objectStorage.existingSecret.name` | (default none) Secret in the release namespace with static keys. Empty uses the standard AWS credential chain. |
| `ociAccelerator.objectStorage.existingSecret.accessKeyIdKey` | (default `AWS_ACCESS_KEY_ID`) Secret key holding the access key ID. |
| `ociAccelerator.objectStorage.existingSecret.secretAccessKeyKey` | (default `AWS_SECRET_ACCESS_KEY`) Secret key holding the secret access key. |
| `ociAccelerator.serviceAccount.create` | (default `false`) Create a ServiceAccount for the accelerator Pods. |
| `ociAccelerator.serviceAccount.name` | (default none) ServiceAccount name. With `create`, defaults to `<release>-buildkite-operator-oci-accelerator`. Without either, the Pods use the namespace's default ServiceAccount. |
| `ociAccelerator.serviceAccount.annotations` | (default `{}`) Annotations on the created ServiceAccount, such as `eks.amazonaws.com/role-arn` for IRSA. |

See [Object storage](../README.md#object-storage). For credentials and region:

- On EKS, bind an IAM role with IRSA through `serviceAccount.annotations`, or
  with an EKS Pod Identity association for the ServiceAccount's name. Both
  inject their own token, so the chart still mounts no Kubernetes API token.
- For MinIO, Ceph, Cloudflare R2 or Google Cloud Storage HMAC keys, set the
  store's host as the URL's `endpoint` and its keys in `existingSecret`.
- The accelerator fails to start unless a region resolves, and it never reads
  one from instance metadata. R2 uses `auto`.
- The store must present a certificate the accelerator image trusts. The chart
  doesn't add a CA bundle for stores with a private CA.

Give the accelerator's role `s3:GetObject` and `s3:PutObject` on the prefix and
`s3:ListBucket` on the bucket. Without `s3:ListBucket`, every miss counts as
unavailable and every upload fails. Listing covers the whole bucket, so use one
dedicated to the cache. The accelerator never deletes objects, so add a
lifecycle rule that expires them.

Anyone who can read the bucket gets every cached layer, including layers of
private images, and anyone who can write to it is trusted like an accelerator.
Any registry that a release sharing the prefix caches can approve reads of any
object under it, so share a prefix only between releases whose registries you
trust. See OCI Accelerator's
[object storage](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/deployment.md#object-storage),
[bucket security](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/deployment.md#object-storage-bucket)
and
[how objects are named](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/how-it-works.md#objects-are-named-by-digest)
docs.

### OCI Accelerator CA

The accelerator signs registry certificates with its own root CA, which it
loads from a Secret in the release namespace. It never generates one itself.
Runner Pods trust only the CA's certificate, which they mount from a separate
ConfigMap, `<release>-buildkite-operator-oci-accelerator-ca-cert`, so only the
accelerator references the Secret holding the private key.

By default the chart generates the CA with Helm hook Jobs:

- Before install and every upgrade, a Job runs OCI Accelerator's `init-ca` and
  stores the result in the Secret
  `<release>-buildkite-operator-oci-accelerator-ca`, unless it already exists,
  so the CA is created once and then kept.
- The same Job copies the certificate from the Secret into the ConfigMap,
  creating or updating it.
- After `helm uninstall`, a second Job deletes the ConfigMap and the Secret.
  `helm uninstall --no-hooks` leaves them behind.
- The Jobs run with a short-lived ServiceAccount that may create Secrets and
  ConfigMaps, but may read or delete only that Secret and ConfigMap, and update
  only the ConfigMap.
- Helm itself never renders or stores the private key.

To rotate the CA, delete the Secret, run `helm upgrade`, then restart the
accelerator StatefulSet or DaemonSet and the runner Deployments.

To manage the CA yourself instead, for example to keep it across reinstalls,
create it once and store it in a Secret in the release namespace. This runs
`init-ca` in a throwaway container and copies the files out:

```bash
mkdir -m 0700 oci-accelerator-ca
docker run --rm --entrypoint /bin/sh buildkite/oci-accelerator:v0.6.0 -ec \
  'mkdir -m 0700 /tmp/state; oci-accelerator init-ca --dir /tmp/state/ca >&2; tar -C /tmp/state/ca -cf - ca.crt ca.key' |
  tar -C oci-accelerator-ca -xf -
kubectl create secret generic oci-accelerator-ca \
  --namespace buildkite-runner-stack \
  --from-file=oci-accelerator-ca/ca.crt \
  --from-file=oci-accelerator-ca/ca.key
```

Keep a secure backup of `ca.key`. Anyone with it can impersonate registries
to the runners' Docker daemons. Then set `ociAccelerator.ca.existingSecret.name:
oci-accelerator-ca`. The chart never creates, changes or deletes a Secret you
name. Its hook Job only reads it, before install and every upgrade, to copy the
certificate into the runners' ConfigMap, so install and upgrade fail until the
Secret exists. After replacing the Secret, run `helm upgrade` to copy the new
certificate, then restart the accelerator StatefulSet or DaemonSet and the
runner Deployments.

The Docker daemons trust OCI Accelerator's CA for every host, not only
`registries`, because Docker doesn't read `/etc/docker/certs.d` for Docker Hub
with the classic image store that `sysbox` uses. The accelerator's node holds
the CA private key that every accelerated daemon trusts, including those of
`kata` and `sysbox` pools running untrusted jobs. See OCI Accelerator's
[security model](https://github.com/buildkite/oci-accelerator/blob/v0.6.0/docs/deployment.md#security-model).

The CA's private key stays off runner Pods:

- A node's kubelet can read every key of any Secret that a Pod on the node
  references, so a job that escapes to its node can read those Secrets.
- Runner Pods reference only the certificate's ConfigMap, never the CA Secret.
- The private key is mounted only in the accelerator, and held briefly by the
  hook Job that generates or copies it.
- The hook Jobs that generate, copy and delete the CA use the accelerator's
  node placement.
- Without the [deletion-cost admission policy](#deletion-cost-admission-policy),
  an escaped job could instead use a runner Pod's token to change the
  accelerator Pod's image.

Pods read the CA at startup, so after replacing it, restart the accelerator
StatefulSet or DaemonSet and the runner Deployments.

### Git Accelerator

See [Git checkout caching](../README.md#git-checkout-caching). With
`gitAccelerator.enabled` and at least one pool using it, the chart installs:

- A DaemonSet running one accelerator on each node the runner pools using it
  can run on, placed the same way as
  [per-node OCI Accelerators](#per-node-accelerators).
- A ClusterIP Service on port 443 with `trafficDistribution: PreferSameNode`,
  so each runner uses the accelerator on its own node, then one in its zone,
  then any ready one.
- A NetworkPolicy that admits only runner Pods of pools using the accelerator,
  and any [metrics collectors](#git-accelerator-metrics) you allow.
- The TLS and signing key Secrets, and the certificate ConfigMap, described
  below.

| Setting | Description |
| --- | --- |
| `gitAccelerator.enabled` | (default `false`) Install the accelerator for pools with `gitAccelerator`. |
| `gitAccelerator.hosts` | (default `[github.com]`) Exact DNS names of the public Git hosts to cache. |
| `gitAccelerator.objectStorage.url` | (default none) Bucket as `s3://bucket[/prefix][?endpoint=host[:port]]`. Setting it shares seeds and mirror snapshots. |
| `gitAccelerator.objectStorage.region` | (default none) Set as `AWS_REGION`, which the accelerator needs even on EC2. |
| `gitAccelerator.objectStorage.existingSecret.name` | (default none) Secret in the release namespace with static keys. Empty uses the standard AWS credential chain. |
| `gitAccelerator.objectStorage.existingSecret.accessKeyIdKey` | (default `AWS_ACCESS_KEY_ID`) Secret key holding the access key ID. |
| `gitAccelerator.objectStorage.existingSecret.secretAccessKeyKey` | (default `AWS_SECRET_ACCESS_KEY`) Secret key holding the secret access key. |
| `gitAccelerator.objectStorage.signingKey.existingSecret.name` | (default none) Secret in the release namespace holding the signing key. Empty generates one. |
| `gitAccelerator.objectStorage.signingKey.existingSecret.key` | (default `signing-key`) Secret key holding the signing key. |
| `gitAccelerator.serviceAccount.create` | (default `false`) Create a ServiceAccount for the accelerator Pods. |
| `gitAccelerator.serviceAccount.name` | (default none) ServiceAccount name. With `create`, defaults to `<release>-buildkite-operator-git-accelerator`. |
| `gitAccelerator.serviceAccount.annotations` | (default `{}`) Annotations on the created ServiceAccount, such as `eks.amazonaws.com/role-arn`. |
| `gitAccelerator.storage.size` | (default `20Gi`) Size of each node's `emptyDir`, also requested as `ephemeral-storage`. |
| `gitAccelerator.extraEnv` | (default `{}`) Extra `GIT_ACCELERATOR_*` settings. The chart rejects ones it manages. |
| `gitAccelerator.networkPolicy.enabled` | (default `true`) Create the NetworkPolicy. |
| `gitAccelerator.nodeSelector` | (default `{}`) Nodes to run the accelerator on. Empty follows the node selectors of the pools using it. |
| `gitAccelerator.tolerations` | (default `[]`) Tolerations added to those of the pools using it. |
| `gitAccelerator.rollingUpdate.maxUnavailable` | (default `10%`) Accelerator Pods an update replaces at once. |
| `gitAccelerator.resources` | (default 250m CPU and 512Mi memory requested, memory limited to 4Gi) Resources for each accelerator Pod. |

#### Checkouts

The chart configures each runner pool that uses the accelerator:

- It enables the agent's `git-accelerator-mirror` and
  `git-accelerator-clonekit` experiments, and sets the accelerator's URL and
  `hosts`.
- `GIT_CONFIG_COUNT` variables trust the accelerator's certificate and send
  its requests without a proxy, for the accelerator's URL only.
- The certificate is mounted at `/etc/buildkite-agent/git-accelerator` in the
  agent and Docker daemon containers. Ephemeral agents and step image
  containers bind-mount it from the daemon.

The agent decides how to fetch each checkout. A fresh checkout of a build
pinned to a commit downloads the default branch's seed and fetches only the
commit if the seed lacks it. Other checkouts fetch through the accelerator's
mirror. A Git remote mirror the pipeline sets takes precedence over the
accelerator.

A seeded checkout has the build commit's full history, but not other branches,
or tags outside the build's branch. Pull request builds also lack the base
branch, so commands such as `git diff origin/main...` can fail. Set
`BUILDKITE_GIT_FETCH_BASE_BRANCH=optimistic` to fetch the base branch during
checkout.

The accelerator caches the Git host's approval of a credential for 30 seconds,
or 15 minutes for anonymous access. Revoked credentials, or a repository made
private, can read cached data until then. Set
`GIT_ACCELERATOR_AUTHORIZATION_TTL` or
`GIT_ACCELERATOR_AUTHORIZATION_ANONYMOUS_TTL` to `"0s"` in `extraEnv` to check
every request with the Git host.

#### Storage and updates

Each accelerator keeps mirrors and seeds in its `emptyDir`:

- The accelerator never removes mirrors. When its storage fills, Kubernetes
  evicts the Pod, and its replacement starts empty.
- With object storage, half of `storage.size` caps the seeds it copies from
  the bucket.
- Updates replace `rollingUpdate.maxUnavailable` Pods at a time, and those
  nodes' runners use other nodes' accelerators until the new Pods are ready.
  Without object storage, another node's accelerator can't verify the seed
  download URLs it hands out, so fresh checkouts routed there fall back to the
  Git host straight away.
- On shutdown the accelerator keeps accepting connections for 10 seconds while
  the Service stops routing to the Pod, then gets 30 seconds to finish
  requests. Checkouts it cuts off fall back to the Git host.

Snapshot builds of large repositories can take minutes of CPU and several GiB
of memory, so the default memory limit is 4Gi. Raise it for large
repositories, or the accelerator restarts with empty storage.

#### Object storage and signing key

With `objectStorage.url`, accelerators publish seeds and mirror snapshots to
the bucket, and every accelerator serves them:

- Give the accelerator's role `s3:GetObject`, `s3:PutObject` and
  `s3:DeleteObject` on the prefix, and `s3:ListBucket` on the bucket. The
  store must support conditional writes.
- The accelerator removes old seeds and snapshots itself. Don't let lifecycle
  rules expire its objects, or a repository whose seed file is gone won't get
  a new one until its branch changes.
- Anyone who can read the bucket can read every cached repository.
- The agent doesn't rehash a seed's objects, and commit verification doesn't
  detect changed ones. Anyone who can write to the bucket can change the code
  that seeded checkouts build. Every accelerator Pod holds write credentials,
  so a job that escapes to an accelerator's node can reach them.

A signing key protects seed download URLs and snapshot records. By default, a
hook Job generates 32 random bytes into the Secret
`<release>-buildkite-operator-git-accelerator-signing-key` if it doesn't exist,
and deletes it on uninstall. Releases that share a bucket prefix need the same
key, so create it once and name it in each release:

```bash
# Create a signing key to share between releases
kubectl create secret generic git-accelerator-signing-key \
  --namespace buildkite-runner-stack \
  --from-literal=signing-key="$(openssl rand -base64 32)"
```

Then set `gitAccelerator.objectStorage.signingKey.existingSecret.name:
git-accelerator-signing-key`. The chart never creates, changes or deletes a
Secret you name. Changing the key invalidates download URLs and snapshot
records signed with the old one, so new mirrors fetch whole repositories from
the Git host until the next snapshot. Seeds stay usable.

#### Git Accelerator metrics

| Setting | Description |
| --- | --- |
| `gitAccelerator.metrics.remote` | (default `false`) Listen on `0.0.0.0:9090` instead of loopback, allowing remote scrapes. |
| `gitAccelerator.networkPolicy.metricsFrom` | (default `[]`) Kubernetes NetworkPolicyPeer sources allowed to reach TCP 9090 when remote metrics and the chart's NetworkPolicy are enabled. |
| `gitAccelerator.podAnnotations` | (default `{}`) Annotations added to every accelerator Pod. The chart's registry-credentials checksum takes precedence if a key conflicts. |

For example, admit Prometheus from a monitoring namespace:

```yaml
gitAccelerator:
  enabled: true
  metrics:
    remote: true
  networkPolicy:
    metricsFrom:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: monitoring
        podSelector:
          matchLabels:
            app.kubernetes.io/name: prometheus
```

- `metricsFrom` works like
  [OCI Accelerator's](#oci-accelerator-metrics): selectors in one item combine
  with AND, an empty list adds no metrics ingress rule, and
  `networkPolicy.enabled: false` leaves access to other policies.
- The metrics listener also serves `/livez` and `/readyz`, all without
  authentication. Health probes use them on loopback in either mode.
- Scrape each accelerator Pod's IP. The chart doesn't expose metrics through
  its Service or create monitoring custom resources.
- Metric names start with `git_accelerator_`, and cover requests,
  authorization checks, mirror jobs, object storage calls, seeds and
  snapshots. Labels never name repositories, clients or credentials.

#### Certificate

Runners reach the accelerator over HTTPS with a self-signed certificate for
the Service's DNS name, valid for 2 years:

- A hook Job generates it with `git-accelerator init` before the first
  install into the Secret `<release>-buildkite-operator-git-accelerator-tls`,
  and keeps it across upgrades. Helm never renders or stores the private key.
- Runner Pods trust only that certificate, from the ConfigMap
  `<release>-buildkite-operator-git-accelerator-cert`, and only for the
  accelerator's URL.
- After `helm uninstall`, a hook Job deletes both, and any generated signing
  key. `helm uninstall --no-hooks` leaves them behind, as does turning the
  accelerator off with an upgrade. Delete them yourself in that case.

The chart never renews the certificate. Once it expires, every checkout falls
back to the Git host without failing, so rotate it before then. To see when it
expires:

```bash
# Print the certificate's expiry date
kubectl get configmap <release>-buildkite-operator-git-accelerator-cert \
  --namespace buildkite-runner-stack -o jsonpath='{.data.tls\.crt}' \
  | openssl x509 -noout -enddate
```

To rotate the certificate, delete the Secret, run `helm upgrade`, then restart
the accelerator:

```bash
# Restart the accelerator to load a new certificate
kubectl rollout restart daemonset/<release>-buildkite-operator-git-accelerator \
  --namespace buildkite-runner-stack
```

Runner Pods read the new certificate within a minute, without restarting.
Until the accelerator restarts, checkouts fall back to the Git host.
