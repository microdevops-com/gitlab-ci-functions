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
# built: `state.apply appsvc` with pillar `appsvc:_ci_deploy_docker_v1`, run by
# salt-call on the server over ssh.
#
# Usage:
#   ssh_salt_call_appsvc_deploy SERVER INSTANCE CONTAINER IMAGE \
#       [--environment VAR]... [--environment-file VAR]...
#
#   SERVER     host to ssh to as root (salt-call runs there)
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
# Optional env:
#   DOCKER_SERVER_SSH_PORT  ssh port (default 22)
#   SALT_CALL_EXTRA_ARGS    extra salt-call args, e.g. "--state-output=mixed"
#
# The pillar goes to the server on ssh's stdin, so values are never in this
# job's log or in the runner's process list. On the server they are in
# salt-call's `pillar=` argument while it runs, and salt-call's return event
# carries them to the Salt master (event bus, job cache: keep_jobs). Never call
# this under `set -x`:
# the function turns xtrace off for itself anyway.
# A failed state fails the job (--retcode-passthrough is always on).
# Job timeout: allow the container's stop timeout + image pull + start.
function ssh_salt_call_appsvc_deploy () {
	{ local restore_xtrace=false; [[ $- == *x* ]] && restore_xtrace=true; set +x; } 2>/dev/null
	_appsvc_deploy "$@"
	local rc=$?
	if [[ $restore_xtrace == true ]]; then set -x; fi
	return $rc
}

function _appsvc_deploy () {
	if (( $# < 4 )); then
		echo "ERROR: usage: ssh_salt_call_appsvc_deploy SERVER INSTANCE CONTAINER IMAGE [--environment VAR]... [--environment-file VAR]..." >&2
		return 1
	fi
	local server="$1" instance="$2" container="$3" image="$4"
	shift 4
	local arg
	for arg in server instance container image; do
		if [[ -z ${!arg} ]]; then
			echo "ERROR: ssh_salt_call_appsvc_deploy: ${arg^^} is empty" >&2
			return 1
		fi
	done

	local -a env_names=() file_names=()
	local flag name
	while (( $# > 0 )); do
		flag="$1"
		if [[ $flag != --environment && $flag != --environment-file ]]; then
			echo "ERROR: ssh_salt_call_appsvc_deploy: unknown argument '$flag' (expected --environment VAR or --environment-file VAR)" >&2
			return 1
		fi
		if (( $# < 2 )); then
			echo "ERROR: ssh_salt_call_appsvc_deploy: $flag needs a variable name" >&2
			return 1
		fi
		name="$2"
		shift 2
		if [[ ! $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
			echo "ERROR: ssh_salt_call_appsvc_deploy: $flag '$name' is not a variable name" >&2
			return 1
		fi
		# jq reads the values from the environment (env[...]), so they never
		# appear on a command line: the variable must be exported.
		if ! printenv "$name" >/dev/null; then
			echo "ERROR: ssh_salt_call_appsvc_deploy: $flag $name: no such exported variable" >&2
			return 1
		fi
		if [[ $flag == --environment ]]; then
			env_names+=("$name")
		else
			if [[ $(printenv "$name"; echo x) == *$'\n'*$'\n'* ]]; then
				echo "ERROR: ssh_salt_call_appsvc_deploy: --environment-file $name: the value contains a newline" >&2
				return 1
			fi
			file_names+=("$name")
		fi
	done

	local pillar env_json file_json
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
		echo "ERROR: ssh_salt_call_appsvc_deploy: building the pillar with jq failed" >&2
		return 1
	}

	echo "appsvc: deploying ${instance}/${container} on ${server} with ${image}" \
		"(environment: ${env_names[*]:-none}; environment_file: ${file_names[*]:-none})" >&2
	# $p and the extra args expand on the server; the pillar is read from stdin.
	printf '%s' "$pillar" | ssh -o Port="${DOCKER_SERVER_SSH_PORT:-22}" -o BatchMode=yes \
		-o StrictHostKeyChecking=no "root@${server}" \
		'p=$(cat) && salt-call state.apply appsvc queue=True --retcode-passthrough '"${SALT_CALL_EXTRA_ARGS:-}"' pillar="$p"'
}
