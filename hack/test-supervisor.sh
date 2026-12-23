#!/usr/bin/env bash
# Exercises the ephemeral-agent supervisor against a real Docker daemon, using a
# stand-in agent image so no Buildkite token or API is needed.

set -euo pipefail

HELM="${HELM:-helm}"
CHART_DIR="${HELM_CHART_DIR:-charts/buildkite-operator}"
SCRIPT="${CHART_DIR}/files/supervisor.sh"

# Use the chart's own pinned images, as rendered for an ephemeral sysbox runner.
rendered=$("${HELM}" template test "${CHART_DIR}" \
	--api-versions keda.sh/v1alpha1/ScaledObject \
	--api-versions keda.sh/v1alpha1/TriggerAuthentication \
	--set-string runnerPools.test.queue=test \
	--set runnerPools.test.maxReplicas=1 \
	--set-string runnerPools.test.runtime=sysbox \
	--set runnerPools.test.ephemeralAgent=true \
	--set-string defaults.docker.defaultStepImage=test-step:default \
	--set-string agentToken.value=unused)
image_for() { grep -A1 -- "- name: $1\$" <<<"${rendered}" | sed -n 's/^ *image: "\(.*\)"$/\1/p'; }
DIND_IMAGE=$(image_for dockerd)
CLI_IMAGE=$(image_for supervisor)
[[ -n "${DIND_IMAGE}" && -n "${CLI_IMAGE}" ]]
STEP_IMAGE_SCRIPT=$(grep -A1 -- '- name: STEP_IMAGE_SCRIPT$' <<<"${rendered}" | sed -n 's/^ *value: //p')
[[ "${STEP_IMAGE_SCRIPT}" == /opt/step-image/step-image.sh ]]
ID="bk-supervisor-test-$$"

cleanup() {
	docker rm --force "${ID}-supervisor" "${ID}-dockerd" >/dev/null 2>&1 || true
	docker volume rm "${ID}-run" "${ID}-workspace" "${ID}-docker-config" "${ID}-data" >/dev/null 2>&1 || true
}
trap cleanup EXIT

inner() { docker exec "${ID}-dockerd" docker "$@"; }

wait_for() {
	local description="$1"
	shift
	for _ in $(seq 1 60); do
		if "$@" >/dev/null 2>&1; then
			return 0
		fi
		sleep 1
	done
	echo "Timed out waiting for ${description}" >&2
	docker logs "${ID}-supervisor" >&2 || true
	exit 1
}

agent_name() { inner inspect --format '{{range .Config.Env}}{{println .}}{{end}}' buildkite-agent | sed -n 's/^BUILDKITE_AGENT_NAME=//p'; }
agent_running() { [[ "$(inner inspect --format '{{.State.Running}}' buildkite-agent 2>/dev/null)" == true ]]; }
new_agent_running() { agent_running && [[ "$(agent_name)" != "$1" ]]; }

DOCKER_CONFIG_DIR=/etc/buildkite-agent/docker
docker_args=()
if [[ -z "${TEST_AGENT_RUNTIME_IMAGE:-}" ]]; then
	# Match Sysbox's classic store, then exercise containerd with a runtime image.
	docker_args+=(--storage-driver=overlay2)
fi
docker run --detach --privileged --name "${ID}-dockerd" \
	--volume "${ID}-run:/var/run" --volume "${ID}-workspace:/buildkite" \
	--volume "${ID}-data:/var/lib/docker" \
	--volume "${ID}-docker-config:${DOCKER_CONFIG_DIR}" \
	--volume "$(pwd)/${CHART_DIR}/files/step-image.sh:${STEP_IMAGE_SCRIPT}:ro" \
	"${DIND_IMAGE}" dockerd --host=unix:///var/run/docker.sock "${docker_args[@]}" >/dev/null
wait_for "Docker daemon" inner info
docker exec "${ID}-dockerd" sh -c "echo '{\"auths\":{}}' >${DOCKER_CONFIG_DIR}/config.json"
docker exec "${ID}-dockerd" sh -ec 'mkdir /opt/agent-hooks && touch /opt/agent-hooks/environment'
docker exec "${ID}-dockerd" sh -ec 'mkdir -p /etc/buildkite-agent/git-accelerator && echo accelerator-cert >/etc/buildkite-agent/git-accelerator/ca.crt'

# The stand-in agent checks the supervisor's arguments, records which agent
# ran the job, and exits once the test releases it. Like the real agent, it
# treats SIGTERM as a request to finish its in-flight job before exiting.
docker exec -i "${ID}-dockerd" sh -c 'mkdir -p /ctx && cat >/ctx/agent && chmod +x /ctx/agent' <<'EOF'
#!/bin/sh
[ "$*" = "start --disconnect-after-job" ] || { echo "unexpected arguments: $*" >&2; exit 64; }
[ "$DOCKER_CONFIG" = /etc/buildkite-agent/docker ] && [ -f "$DOCKER_CONFIG/config.json" ] ||
	{ echo "Docker client configuration missing" >&2; exit 65; }
# /buildkite is the daemon's, so jobs can bind-mount the binary from there.
source=/usr/local/bin/buildkite-agent
if [ "$(cat "$DOCKER_CONFIG/expected-runtime")" = ubuntu ]; then
	. /etc/os-release
	[ "$ID" = ubuntu ] || { echo "Agent did not run in Ubuntu" >&2; exit 69; }
	source=/opt/buildkite-agent-source/usr/local/bin/buildkite-agent
	if touch /opt/buildkite-agent-source/write-test 2>/dev/null; then
		echo "Source image mount is writable" >&2; exit 70
	fi
	[ ! -e /usr/local/bin/buildkite-agent ] || { echo "Source was merged over runtime root" >&2; exit 71; }
fi
[ "$(command -v buildkite-agent)" = /buildkite/bin/buildkite-agent ] &&
	cmp -s "$source" /buildkite/bin/buildkite-agent ||
	{ echo "Agent binary not first on PATH from the workspace" >&2; exit 66; }
# Jobs run through the step-image script, from the Docker daemon's container.
[ "$BUILDKITE_BOOTSTRAP_SCRIPT_PATH" = "/bin/sh /opt/step-image/step-image.sh" ] && [ -f /opt/step-image/step-image.sh ] &&
	[ "$BUILDKITE_JOB_CONTEXT_DIR" = /buildkite/job-context ] ||
	{ echo "Agent does not run jobs through the step-image script" >&2; exit 67; }
[ "$DEFAULT_STEP_IMAGE" = test-step:default ] ||
	{ echo "Agent did not inherit the default command image" >&2; exit 68; }
[ "$RUNNER_CPU_LIMIT_MILLICORES" = 1500 ] ||
	{ echo "Agent did not receive the step-image CPU limit" >&2; exit 72; }
[ -f "$BUILDKITE_HOOKS_PATH/environment" ] && ! touch "$BUILDKITE_HOOKS_PATH/write-test" 2>/dev/null ||
	{ echo "Agent hooks missing or writable" >&2; exit 73; }
[ "$BUILDKITE_AGENT_EXPERIMENT" = git-accelerator-mirror,git-accelerator-clonekit ] &&
	[ "$GIT_CONFIG_VALUE_0" = "$(printf '%s\n%s' "it's \"one\"" 'line $two \')" ] &&
	[ -z "${AGENT_ENV_BUILDKITE_AGENT_EXPERIMENT+set}" ] ||
	{ echo "Agent did not receive AGENT_ENV_ variables under their own names" >&2; exit 74; }
[ "$(cat "$GIT_ACCELERATOR_CERT_DIR/ca.crt")" = accelerator-cert ] && ! touch "$GIT_ACCELERATOR_CERT_DIR/write-test" 2>/dev/null ||
	{ echo "Git Accelerator certificate missing or writable" >&2; exit 75; }
touch "$DOCKER_CONFIG/seen-$BUILDKITE_AGENT_NAME"
mkdir -p /buildkite/builds
touch "/buildkite/builds/$BUILDKITE_AGENT_NAME"
draining=0
trap 'draining=1' TERM
until [ -e "/buildkite/release-$BUILDKITE_AGENT_NAME" ] || [ "$draining" -eq 1 ]; do sleep 0.2; done
if [ "$draining" -eq 1 ]; then
	touch /buildkite/drain-started
	sleep 3
	touch /buildkite/drain-finished
fi
EOF
docker exec -i "${ID}-dockerd" sh -c 'cat >/ctx/Dockerfile && docker build --quiet --tag test-agent:1 /ctx >/dev/null' <<'EOF'
FROM busybox:1.37
COPY agent /usr/local/bin/buildkite-agent
EOF

expected=busybox
if [[ -n "${TEST_AGENT_RUNTIME_IMAGE:-}" ]]; then
	expected=ubuntu
	# Keep image download time outside the agent-readiness deadline.
	inner pull --quiet "${TEST_AGENT_RUNTIME_IMAGE}" >/dev/null
	# The runtime's default stop signal must not override the agent's graceful
	# TERM handler: the drain assertions below must still complete.
	docker exec -i "${ID}-dockerd" sh -c 'mkdir -p /runtime-ctx && cat >/runtime-ctx/Dockerfile &&
		docker build --quiet --tag test-agent-runtime:quit /runtime-ctx >/dev/null' <<EOF
FROM ${TEST_AGENT_RUNTIME_IMAGE}
STOPSIGNAL SIGQUIT
EOF
	TEST_AGENT_RUNTIME_IMAGE=test-agent-runtime:quit
fi
docker exec "${ID}-dockerd" sh -c 'printf "%s" "$1" >"$2/expected-runtime"' sh "${expected}" "${DOCKER_CONFIG_DIR}"
# Fail a prune on demand while leaving all other Docker operations real.
docker exec -i "${ID}-dockerd" sh -c 'mkdir -p "$1/bin" && cat >"$1/bin/docker" && chmod +x "$1/bin/docker"' sh "${DOCKER_CONFIG_DIR}" <<'EOF'
#!/bin/sh
if [ "$1 $2" = "image prune" ] && [ -e "$DOCKER_CONFIG/fail-prune" ]; then
	exit 1
fi
exec /usr/local/bin/docker "$@"
EOF
start_supervisor() {
	docker run --detach --read-only --cap-drop ALL --name "${ID}-supervisor" \
		--volume "${ID}-run:/var/run" \
		--volume "${ID}-docker-config:${DOCKER_CONFIG_DIR}" \
		--volume "$(pwd)/${SCRIPT}:/opt/supervisor/supervisor.sh:ro" \
		--env "DOCKER_CONFIG=${DOCKER_CONFIG_DIR}" \
		--env "AGENT_IMAGE=$1" --env BUILDKITE_AGENT_TOKEN=unused \
		--env "AGENT_RUNTIME_IMAGE=${TEST_AGENT_RUNTIME_IMAGE:-}" \
		--env "DOCKER_PRUNE_THRESHOLD_KIB=${PRUNE_THRESHOLD_KIB:-33554432}" \
		--env AGENT_TAGS=queue=test --env POD_NAME=runner-pod \
		--env RUNNER_CPU_LIMIT_MILLICORES=1500 \
		--env TERMINATION_GRACE_PERIOD_SECONDS=20 \
		--env "STEP_IMAGE_SCRIPT=${STEP_IMAGE_SCRIPT}" \
		--env BUILDKITE_HOOKS_PATH=/opt/agent-hooks \
		--env DEFAULT_STEP_IMAGE=test-step:default \
		--env AGENT_ENV_BUILDKITE_AGENT_EXPERIMENT=git-accelerator-mirror,git-accelerator-clonekit \
		--env "AGENT_ENV_GIT_CONFIG_VALUE_0=it's \"one\""$'\n''line $two \' \
		--env AGENT_ENV_GIT_ACCELERATOR_CERT_DIR=/etc/buildkite-agent/git-accelerator \
		"${CLI_IMAGE}" /bin/sh -c 'export PATH="$DOCKER_CONFIG/bin:$PATH"; exec /bin/sh /opt/supervisor/supervisor.sh' >/dev/null
}
start_supervisor test-agent:1

wait_for "first agent" agent_running
first=$(agent_name)
[[ "$(inner inspect --format '{{.HostConfig.CpuQuota}} {{.HostConfig.CpuPeriod}}' buildkite-agent)" == "150000 100000" ]] || {
	echo "Agent did not inherit the runner CPU limit" >&2
	exit 1
}
[[ "${first}" == runner-pod-???? ]]
wait_for "first agent's runtime checks" docker exec "${ID}-dockerd" test -e "${DOCKER_CONFIG_DIR}/seen-${first}"

# Leave state behind as a job would.
inner run --detach --name leftover busybox:1.37 sleep 600 >/dev/null
job_image=$(inner commit leftover test-job:1)
untagged_image=$(inner commit leftover)
docker exec -i "${ID}-dockerd" sh -c 'mkdir -p /job-ctx && cat >/job-ctx/Dockerfile &&
	docker build --quiet --tag test-job-build:1 /job-ctx >/dev/null' <<'EOF'
FROM busybox:1.37
RUN echo job-cache >/job-cache && mkdir /private && chown 12345 /private && chmod 700 /private
EOF
inner volume create leftover >/dev/null
inner network create leftover >/dev/null
inner exec buildkite-agent sh -c 'mkdir -p "$BUILDKITE_PLUGINS_PATH/$BUILDKITE_AGENT_NAME/cached-plugin/.git" &&
	touch /buildkite/builds/leftover-file /buildkite/.leftover'

docker exec "${ID}-dockerd" touch "/buildkite/release-${first}"
wait_for "replacement agent" new_agent_running "${first}"
second=$(agent_name)

if inner inspect leftover >/dev/null 2>&1 ||
	inner volume inspect leftover >/dev/null 2>&1 ||
	inner network inspect leftover >/dev/null 2>&1; then
	echo "Previous job's container, volume, or network survived" >&2
	exit 1
fi
inner exec buildkite-agent sh -c 'test -d "$BUILDKITE_PLUGINS_PATH/$BUILDKITE_AGENT_NAME/cached-plugin/.git" &&
	test ! -e "$BUILDKITE_PLUGINS_PATH/$1"' cache "${first}" || {
	echo "Plugin cache was not moved to the replacement agent" >&2
	exit 1
}
workspace=$(docker exec "${ID}-dockerd" ls -A /buildkite/builds)
if [[ "${workspace}" != "${second}" ]] || inner exec buildkite-agent test -e /buildkite/.leftover; then
	echo "Workspace was not reset between jobs: ${workspace}" >&2
	exit 1
fi
for image in busybox:1.37 test-job:1 test-job-build:1 "${job_image}" "${untagged_image}"; do
	inner image inspect "${image}" >/dev/null || {
		echo "Cached image was pruned below the threshold: ${image}" >&2
		exit 1
	}
done
if inner system df --format '{{.Type}}: {{.Size}}' | grep -qx 'Build Cache: 0B'; then
	echo "Build cache was pruned below the threshold" >&2
	exit 1
fi

# Read the full log. With pipefail, grep -q can make docker logs fail with SIGPIPE.
supervisor_logged() { docker logs "${ID}-supervisor" 2>&1 | grep -F "$1" >/dev/null; }

# Restart with a low threshold. Protected images alone exceed it, but pruning
# must run only once and still allow the next agent to start.
docker stop --time 30 "${ID}-supervisor" >/dev/null
docker rm "${ID}-supervisor" >/dev/null
PRUNE_THRESHOLD_KIB=1 start_supervisor test-agent:1
wait_for "agent after pruning" new_agent_running "${second}"
second=$(agent_name)
supervisor_logged 'Warning: Docker data remains at or above the prune threshold'
for image in busybox:1.37 test-job:1 test-job-build:1 "${job_image}" "${untagged_image}"; do
	if inner image inspect "${image}" >/dev/null 2>&1; then
		echo "Previous job's image survived: ${image}" >&2
		exit 1
	fi
done
inner system df --format '{{.Type}}: {{.Size}}' | grep -qx 'Build Cache: 0B'
inner image inspect test-agent:1 >/dev/null
if [[ -n "${TEST_AGENT_RUNTIME_IMAGE:-}" ]]; then
	inner image inspect "${TEST_AGENT_RUNTIME_IMAGE}" >/dev/null
fi
[[ "$(inner ps -aq --no-trunc)" == "$(inner inspect --format '{{.Id}}' buildkite-agent)" ]] || {
	echo "Cleanup left containers other than the replacement agent" >&2
	exit 1
}
# Every agent shares the Pod's Docker client configuration, which persists.
docker exec "${ID}-dockerd" test -e "${DOCKER_CONFIG_DIR}/seen-${first}"
wait_for "second agent's Docker client configuration" docker exec "${ID}-dockerd" test -e "${DOCKER_CONFIG_DIR}/seen-${second}"

# A failed prune must block the next agent until cleanup succeeds.
docker exec "${ID}-dockerd" touch "${DOCKER_CONFIG_DIR}/fail-prune" "/buildkite/release-${second}"
wait_for "prune failure" supervisor_logged 'Could not start agent; retrying'
if agent_running; then
	echo "A replacement agent started despite pruning failing" >&2
	exit 1
fi
docker exec "${ID}-dockerd" rm "${DOCKER_CONFIG_DIR}/fail-prune"
wait_for "agent after prune recovery" new_agent_running "${second}"
second=$(agent_name)

# A missing measurement command must fall back to pruning, even with the
# normal high threshold. The cleanup image still has to survive that pruning.
inner pull --quiet busybox:1.37 >/dev/null
inner tag busybox:1.37 test-fallback:1
docker stop --time 30 "${ID}-supervisor" >/dev/null
docker rm "${ID}-supervisor" >/dev/null
docker exec -i "${ID}-dockerd" sh -c 'cat >/ctx/Dockerfile && docker build --quiet --tag test-agent:no-du /ctx >/dev/null' <<'EOF'
FROM test-agent:1
RUN rm /bin/du
EOF
start_supervisor test-agent:no-du
wait_for "agent after measurement failure" new_agent_running "${second}"
supervisor_logged 'Could not measure Docker data usage; pruning caches'
if inner image inspect test-fallback:1 >/dev/null 2>&1; then
	echo "Measurement failure did not prune cached images" >&2
	exit 1
fi
inner image inspect test-agent:no-du >/dev/null

# Stopping the supervisor must let the in-flight job drain, not kill it at the
# stop timeout.
docker stop --time 30 "${ID}-supervisor" >/dev/null
[[ "$(docker inspect --format '{{.State.ExitCode}}' "${ID}-supervisor")" == 0 ]]
! agent_running
docker exec "${ID}-dockerd" test -e /buildkite/drain-started
docker exec "${ID}-dockerd" test -e /buildkite/drain-finished || {
	echo "Agent was stopped before its in-flight job finished draining" >&2
	exit 1
}
[[ "$(inner inspect --format '{{.State.ExitCode}}' buildkite-agent)" == 0 ]] || {
	echo "Agent did not exit cleanly after draining" >&2
	exit 1
}

echo "Supervisor cleaned job state, retained caches below the threshold, pruned above it and on measurement failure, and drained on shutdown"

# Cleanup failure must not be mistaken for a measurement failure and allow a
# replacement agent to start on the previous job's workspace.
docker rm "${ID}-supervisor" >/dev/null
docker exec -i "${ID}-dockerd" sh -c 'cat >/ctx/Dockerfile && docker build --quiet --tag test-agent:no-rm /ctx >/dev/null' <<'EOF'
FROM test-agent:no-du
RUN rm /bin/rm
EOF
start_supervisor test-agent:no-rm
wait_for "workspace cleanup failure" supervisor_logged 'Could not start agent; retrying'
if agent_running; then
	echo "A replacement agent started despite workspace cleanup failing" >&2
	exit 1
fi
docker stop --time 30 "${ID}-supervisor" >/dev/null
echo "Workspace cleanup failure blocked agent startup"

if [[ -n "${TEST_AGENT_RUNTIME_IMAGE:-}" ]]; then
	# A source without the agent must fail closed, not start some binary from
	# the runtime or reuse a stale shared copy left by the previous agent.
	docker rm "${ID}-supervisor" >/dev/null
	inner pull --quiet busybox:1.37 >/dev/null
	inner tag busybox:1.37 test-agent:missing
	start_supervisor test-agent:missing
	wait_for "missing source binary failure" supervisor_logged 'Agent exited with status 1'
	! agent_running
	docker exec "${ID}-dockerd" test ! -e /buildkite/bin/buildkite-agent
	docker stop --time 30 "${ID}-supervisor" >/dev/null
	echo "Missing source binary blocked agent startup without retaining the previous shared copy"
else
	cleanup
	trap - EXIT
	TEST_AGENT_RUNTIME_IMAGE=buildkite/agent-base:ubuntu-noble-hosted-toolchains "$0"
fi
