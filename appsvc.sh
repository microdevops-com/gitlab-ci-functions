#!/usr/bin/env bash
# CI helpers for the appsvc Salt formula (microdevops-formula, appsvc/).
#
# Source it in a job:  . .gitlab-ci-functions/appsvc.sh
# Sourcing fails if jq is missing: every function builds its pillar with jq
# (1.6 or newer: $ARGS.positional).
#
# Not here on purpose: helpers that don't depend on appsvc, e.g.
# ssh_copy_from_docker (misc.sh) works with an appsvc
# instance as it is.

if ! command -v jq >/dev/null 2>&1; then
	echo "ERROR: appsvc.sh: jq is not installed on this runner; the appsvc functions need it" >&2
	return 1 2>/dev/null || exit 1
fi

# Deploy ONE `ci_deploy_only` container of an appsvc instance with the image CI
# built: `state.apply appsvc` with pillar `appsvc:_ci_deploy_docker_v1`. Two
# ways to run Salt, same arguments:
#
#   ssh_salt_call_appsvc_deploy  hosts with a Salt master: ssh to the host as
#                                root and run salt-call there.
#   docker_salt_appsvc_deploy    hosts without a Salt master: run salt-ssh from
#                                the client's Salt Docker image on this runner.
#
# Usage:
#   <function> SERVER INSTANCE CONTAINER IMAGE \
#       [--environment VAR]... [--environment-file VAR]...
#
#   SERVER     the target host: ssh host (salt-call) or roster id (salt-ssh)
#   INSTANCE   appsvc:instances:<INSTANCE>
#   CONTAINER  key under that instance's docker.containers
#   IMAGE      image to deploy; the formula always pulls it with the registry
#              login from pillar, so the host needs no `docker login`
#   --environment VAR       container env VAR=<value of the CI variable VAR>,
#                           merged under the pillar's (the pillar wins). Not for secrets.
#   --environment-file VAR  VAR=<value> in the container's environment_file
#                           (the container must have one). For secrets: kept
#                           out of the job log.
#   VAR is the name of an exported CI variable; it may be empty, not unset.
#
# Never call these under `set -x`: they turn xtrace off for themselves anyway.
# A failed state fails the job.
# Job timeout: allow the container's stop timeout + image pull + start.

# ssh_salt_call_appsvc_deploy: salt-call on the host over ssh.
#
# Optional env:
#   DOCKER_SERVER_SSH_PORT  ssh port (default 22)
#   SALT_CALL_EXTRA_ARGS    extra salt-call args, e.g. "--state-output=mixed"
#
# The pillar goes to the server on ssh's stdin, so values are never in this
# job's log or in the runner's process list. On the server they are in
# salt-call's `pillar=` argument while it runs, and salt-call's return event
# carries them to the Salt master (event bus, job cache: keep_jobs).
# --retcode-passthrough is always on.
function ssh_salt_call_appsvc_deploy () {
	{ local restore_xtrace=false; [[ $- == *x* ]] && restore_xtrace=true; set +x; } 2>/dev/null
	_appsvc_ssh_salt_call ssh_salt_call_appsvc_deploy "$@"
	local rc=$?
	if [[ $restore_xtrace == true ]]; then set -x; fi
	return $rc
}

# docker_salt_appsvc_deploy: salt-ssh in the client's Salt image, on this runner.
#
# Required env:
#   SALT_REGISTRY  registry of the Salt image, e.g. gitlab.example.com:5001
#   SALT_USER      registry user, e.g. a deploy token's username
#   SALT_TOKEN     registry password, e.g. the deploy token (read_registry)
#   SALT_IMAGE     the Salt image, under SALT_REGISTRY/
# Optional env:
#   SALT_SSH_EXTRA_ARGS  extra salt-ssh args, e.g. "--roster-file=/etc/salt/roster_x"
#
# The runner needs: this runner's ssh key (`ssh-add` with no arguments loads
# it) in root's authorized_keys on SERVER, and access to SALT_REGISTRY.
# The registry login goes to a temporary DOCKER_CONFIG, removed after the pull,
# so the credentials don't stay in the runner's docker config.
# The pillar goes to the container on stdin, so values stay out of this job's
# log and `docker inspect`; inside the container (and so in the runner's
# process list) they are in salt-ssh's `pillar=` argument while it runs.
# salt-ssh runs with -i (no host key check) and --wipe; it exits non-zero
# when a state fails.
function docker_salt_appsvc_deploy () {
	{ local restore_xtrace=false; [[ $- == *x* ]] && restore_xtrace=true; set +x; } 2>/dev/null
	# A subshell: the ssh-agent env, the temp DOCKER_CONFIG and the EXIT trap
	# that cleans them up stay out of the caller's shell.
	( _appsvc_docker_salt_ssh docker_salt_appsvc_deploy "$@" )
	local rc=$?
	if [[ $restore_xtrace == true ]]; then set -x; fi
	return $rc
}

# Parses SERVER INSTANCE CONTAINER IMAGE [--environment VAR]... and builds the
# pillar. Sets, in the caller's scope (declare them local there):
# server instance container image env_names file_names pillar.
function _appsvc_parse () {
	local fn="$1"
	shift
	if (( $# < 4 )); then
		echo "ERROR: usage: $fn SERVER INSTANCE CONTAINER IMAGE [--environment VAR]... [--environment-file VAR]..." >&2
		return 1
	fi
	server="$1" instance="$2" container="$3" image="$4"
	shift 4
	local arg
	for arg in server instance container image; do
		if [[ -z ${!arg} ]]; then
			echo "ERROR: $fn: ${arg^^} is empty" >&2
			return 1
		fi
	done

	env_names=() file_names=()
	local flag name
	while (( $# > 0 )); do
		flag="$1"
		if [[ $flag != --environment && $flag != --environment-file ]]; then
			echo "ERROR: $fn: unknown argument '$flag' (expected --environment VAR or --environment-file VAR)" >&2
			return 1
		fi
		if (( $# < 2 )); then
			echo "ERROR: $fn: $flag needs a variable name" >&2
			return 1
		fi
		name="$2"
		shift 2
		if [[ ! $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
			echo "ERROR: $fn: $flag '$name' is not a variable name" >&2
			return 1
		fi
		# jq reads the values from the environment (env[...]), so they never
		# appear on a command line: the variable must be exported.
		if ! printenv "$name" >/dev/null; then
			echo "ERROR: $fn: $flag $name: no such exported variable" >&2
			return 1
		fi
		if [[ $flag == --environment ]]; then
			env_names+=("$name")
		else
			if [[ $(printenv "$name"; echo x) == *$'\n'*$'\n'* ]]; then
				echo "ERROR: $fn: --environment-file $name: the value contains a newline" >&2
				return 1
			fi
			file_names+=("$name")
		fi
	done

	local env_json file_json
	# Names only (validated above); the values come from env[...] inside jq.
	env_json=$(jq -cn '$ARGS.positional' --args "${env_names[@]}") &&
	file_json=$(jq -cn '$ARGS.positional' --args "${file_names[@]}") &&
	pillar=$(jq -cn \
		--arg instance "$instance" --arg container "$container" --arg image "$image" \
		--argjson env_names "$env_json" --argjson file_names "$file_json" '
		{appsvc: {_ci_deploy_docker_v1: (
			{instance: $instance, container: $container, image: $image}
			+ (if ($env_names | length) > 0
			   then {environment: ($env_names | map({(.): env[.]}) | add)} else {} end)
			+ (if ($file_names | length) > 0
			   then {environment_file: {vars: ($file_names | map({(.): env[.]}) | add)}} else {} end)
		)}}') || {
		echo "ERROR: $fn: building the pillar with jq failed" >&2
		return 1
	}

	echo "appsvc: deploying ${instance}/${container} on ${server} with ${image}" \
		"(environment: ${env_names[*]:-none}; environment_file: ${file_names[*]:-none})" >&2
}

function _appsvc_ssh_salt_call () {
	local fn="$1"
	shift
	local server instance container image pillar
	local -a env_names file_names
	_appsvc_parse "$fn" "$@" || return 1

	# $p and the extra args expand on the server; the pillar is read from stdin.
	printf '%s' "$pillar" | ssh -o Port="${DOCKER_SERVER_SSH_PORT:-22}" -o BatchMode=yes \
		-o StrictHostKeyChecking=no "root@${server}" \
		'p=$(cat) && salt-call state.apply appsvc queue=True --retcode-passthrough '"${SALT_CALL_EXTRA_ARGS:-}"' pillar="$p"'
}

# Runs in a subshell (see docker_salt_appsvc_deploy).
function _appsvc_docker_salt_ssh () {
	local fn="$1"
	shift
	local var
	for var in SALT_REGISTRY SALT_USER SALT_TOKEN SALT_IMAGE; do
		if [[ -z ${!var:-} ]]; then
			echo "ERROR: $fn: $var is not set" >&2
			return 1
		fi
	done
	if [[ $SALT_IMAGE != "$SALT_REGISTRY"/* ]]; then
		echo "ERROR: $fn: SALT_IMAGE '$SALT_IMAGE' is not under SALT_REGISTRY '$SALT_REGISTRY'" >&2
		return 1
	fi

	local server instance container image pillar
	local -a env_names file_names
	_appsvc_parse "$fn" "$@" || return 1

	# Globals, not locals: the EXIT trap runs after this function has returned.
	# They are still private, as this runs in a subshell.
	_appsvc_docker_config=$(mktemp -d) || return 1
	SSH_AGENT_PID=""
	trap 'rm -rf "$_appsvc_docker_config"; if [[ -n $SSH_AGENT_PID ]]; then kill "$SSH_AGENT_PID" 2>/dev/null; fi' EXIT

	echo "appsvc: pulling $SALT_IMAGE" >&2
	printf '%s' "$SALT_TOKEN" | DOCKER_CONFIG=$_appsvc_docker_config \
		docker login --username "$SALT_USER" --password-stdin "$SALT_REGISTRY" >/dev/null || {
		echo "ERROR: $fn: docker login to $SALT_REGISTRY failed" >&2
		return 1
	}
	DOCKER_CONFIG=$_appsvc_docker_config docker pull --quiet "$SALT_IMAGE" >/dev/null || {
		echo "ERROR: $fn: docker pull $SALT_IMAGE failed" >&2
		return 1
	}
	rm -rf "$_appsvc_docker_config"

	eval "$(ssh-agent -s)" >/dev/null || {
		echo "ERROR: $fn: ssh-agent failed to start" >&2
		return 1
	}
	ssh-add || {
		echo "ERROR: $fn: ssh-add found no usable key for this runner's user" >&2
		return 1
	}

	# SALT_SSH_EXTRA_ARGS is split into words on purpose; the pillar is read
	# from stdin inside the container.
	# shellcheck disable=SC2086
	printf '%s' "$pillar" | docker run --rm -i \
		-v "$SSH_AUTH_SOCK:/root/.ssh-agent" -e SSH_AUTH_SOCK=/root/.ssh-agent \
		"$SALT_IMAGE" sh -c \
		'p=$(cat) && exec salt-ssh -i --wipe "$@" state.apply appsvc queue=True pillar="$p"' \
		sh ${SALT_SSH_EXTRA_ARGS:-} "$server"
}
