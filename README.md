# About
Functions to create dynamic envs per $CI_COMMIT_REF_SLUG.
- Rancher project namespaces
- RabbitMQ virtual hosts
- Docker Registry parallel logins
- PostgreSQL databases

Kubectl, rancher cli, helm calls are parallel job safe.

# Usage
## Add this repo as Git Submodule to a project

```
git submodule add --name .gitlab-ci-functions -b master -- https://github.com/microdevops-com/gitlab-ci-functions.git .gitlab-ci-functions
```

P.S. You can directly fetch code from https://raw.githubusercontent.com each time pipeline runs, it is a quick way to start, but not a smart way to use permanently.
```
before_script:
  - rm -f kubernetes.sh && curl -L -s -o kubernetes.sh https://raw.githubusercontent.com/microdevops-com/gitlab-ci-functions/master/kubernetes.sh && . ./kubernetes.sh
  - ...

...

after_script:
  - . ./kubernetes.sh
  - rancher_logout
  - ...
```
## Pipeline
Add the following to `.gitlab-ci.yml` depending on needs:
```
variables:
  GIT_SUBMODULE_STRATEGY: normal

before_script:
  - . .gitlab-ci-functions/kubernetes.sh
  - . .gitlab-ci-functions/docker.sh
  - . .gitlab-ci-functions/rabbitmq.sh
  - . .gitlab-ci-functions/postgresql.sh
  # this vars are available to script but not available to yml
  - KUBE_NAMESPACE=$(kubernetes_namespace_sanitize $RANCHER_PROJECT-$CI_COMMIT_REF_SLUG)
  - RABBITMQ_VHOST=$(rabbitmq_vhost_sanitize $RABBITMQ_VHOST_PREFIX-$CI_COMMIT_REF_SLUG)
  - registry_login
  - rancher_login
  - helm_cluster_login

after_script:
  - . .gitlab-ci-functions/kubernetes.sh
  - rancher_logout
  - helm_cluster_logout

...

prepare_rabbitmq_vhost:
  stage: prerequisites
  script:
    - rabbitmq_create_vhost $RABBITMQ_VHOST
    - rabbitmq_add_permission $RABBITMQ_VHOST $RABBITMQ_USER

prepare_postgresql_db:
  stage: prerequisites
  script:
    - postgresql_create_db $POSTGRESQL_DB_PREFIX-$CI_COMMIT_REF_SLUG
  

prepare_rancher_namespace:
  stage: prerequisites
  script:
    - rancher_namespace
    - namespace_secret_project_registry
    - namespace_secret_rabbitmq rabbitmq
    - helm_init_namespace

my-app:
  stage: app_deploy
  script:
    - helm_deploy my-app $CI_COMMIT_REF_SLUG
    #- helm_deploy my-app $CI_COMMIT_REF_SLUG "--set env=dev"
```
## Envs
Required envs for CI:
```
RANCHER_PROJECT=Project

RABBITMQ_HOST=rabbitmq.example.com
RABBITMQ_PORT=5672
RABBITMQ_MANAGEMENT_PORT=15672
RABBITMQ_USER=project-user
RABBITMQ_PASS=PASS1
RABBITMQ_MANAGEMENT_USER=project-admin
RABBITMQ_MANAGEMENT_PASS=PASS2
RABBITMQ_VHOST_PREFIX=project
POSTGRESQL_HOST=postgresql.example.com
POSTGRESQL_PORT=5432
POSTGRESQL_USER=project-user
POSTGRESQL_PASS=PASS2
POSTGRESQL_DB_PREFIX=project

KUBE_SERVER=https://rancher.example.com/k8s/clusters/local
KUBE_TOKEN=kubeconfig-u-xxxxx:xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
ADMIN_EMAIL=admin@example.com
```

## Docker app deploy via Salt (`misc.sh`)
For hosts managed by the `app.docker` state of microdevops-formula. All functions ssh as `root`
to the target; port comes from `DOCKER_SERVER_SSH_PORT` (`NGINX_SERVER_SSH_PORT` for `ssh_copy_from_docker`).

| Function | Purpose |
|---|---|
| `ssh_salt_call_app_docker SERVER IMAGE APP [EXEC]` | `salt-call state.apply app.docker` for one app with a new image. Env: `DEPLOY_PRE_START=true` also runs the app's `pre_start` with the same image; `SALT_CALL_EXTRA_ARGS` (e.g. `--retcode-passthrough --state-output=mixed`) |
| `ssh_copy_from_docker SERVER IMAGE SOURCE TARGET STRIP [EXCLUDES]` | Copy a path from the image to the host (e.g. `public/` for a host nginx) |
| `ssh_install_file SERVER SOURCE TARGET [OWNER] [MODE]` | Upload a file (e.g. a GitLab File variable) only if changed; prints `changed`/`unchanged` |
| `ssh_docker_container_id SERVER CONTAINER` | Container ID, empty if missing |
| `ssh_docker_restart SERVER CONTAINER [STOP_TIMEOUT]` | Restart a container |
| `ssh_docker_wait_healthy SERVER CONTAINER [TIMEOUT]` | Wait for the image healthcheck; fail with log tail on timeout |

```
deploy_dev:
  script:
    - . .gitlab-ci-functions/misc.sh
    - ssh_copy_from_docker "$DEPLOY_SERVER" "$IMAGE" app/public "/var/www/$DEPLOY_APP/public" 2
    - ENV_STATE=$(ssh_install_file "$DEPLOY_SERVER" "$APP_ENV_FILE" "/var/www/$DEPLOY_APP/.env.local" 1000:1000 0400)
    - OLD_ID=$(ssh_docker_container_id "$DEPLOY_SERVER" "app-$DEPLOY_APP")
    - DEPLOY_PRE_START=true SALT_CALL_EXTRA_ARGS=--retcode-passthrough ssh_salt_call_app_docker "$DEPLOY_SERVER" "$IMAGE" "$DEPLOY_APP"
    # salt does not recreate the container when only the env file changed
    - if [ "$ENV_STATE" = changed ] && [ "$OLD_ID" = "$(ssh_docker_container_id "$DEPLOY_SERVER" "app-$DEPLOY_APP")" ]; then ssh_docker_restart "$DEPLOY_SERVER" "app-$DEPLOY_APP" 60; fi
    - ssh_docker_wait_healthy "$DEPLOY_SERVER" "app-$DEPLOY_APP"
```

## Docker app deploy via Salt appsvc (`appsvc.sh`)
For hosts managed by the `appsvc` formula of microdevops-formula. Deploys one
`ci_deploy_only` container of an appsvc instance with the image CI built
(`state.apply appsvc` with pillar `appsvc:_ci_deploy_docker_v1`). Two functions
with the same arguments, one per way Salt reaches the host. Needs `jq` 1.6 or
newer on the runner (sourcing fails without jq).

| Function | Purpose |
|---|---|
| `ssh_salt_call_appsvc_deploy SERVER INSTANCE CONTAINER IMAGE [--environment VAR]... [--environment-file VAR]...` | Hosts with a Salt master: ssh as `root` to `SERVER` and run `salt-call` there. Port from `DOCKER_SERVER_SSH_PORT`, extra salt-call args from `SALT_CALL_EXTRA_ARGS` |
| `docker_salt_appsvc_deploy SERVER INSTANCE CONTAINER IMAGE [--environment VAR]... [--environment-file VAR]...` | Hosts without a Salt master: log in to `SALT_REGISTRY` with `SALT_USER`/`SALT_TOKEN`, pull `SALT_IMAGE` (the client's salt-ssh image) and run `salt-ssh` from it on the runner, through a fresh ssh-agent holding the runner's key. `SERVER` is the roster id. Extra salt-ssh args from `SALT_SSH_EXTRA_ARGS`, e.g. `--roster-file=...` |

Both deploy `IMAGE` to container `CONTAINER` of appsvc instance `INSTANCE`.
`--environment VAR` adds the CI variable `VAR` to the container env (pillar
wins; not for secrets); `--environment-file VAR` writes it to the container's
`environment_file` (for secrets). `VAR` must be exported. A failed state fails
the job.

```
deploy_dev:
  script:
    - . .gitlab-ci-functions/appsvc.sh
    - ssh_salt_call_appsvc_deploy "$DEPLOY_SERVER" "$DEPLOY_APP" app "$IMAGE" --environment-file APP_SECRET

deploy_no_salt_master:
  script:
    - . .gitlab-ci-functions/appsvc.sh
    - docker_salt_appsvc_deploy "$DEPLOY_SERVER" "$DEPLOY_APP" app "$IMAGE" --environment-file APP_SECRET
```

Values never reach the job log or a command line on the runner's shell side:
they go on stdin, to ssh or to `docker run`.

- `ssh_salt_call_appsvc_deploy`: on the server they are in salt-call's
  `pillar=` argument while it runs, and salt-call's return event carries them to
  the Salt master: its event bus and job cache (`keep_jobs`, 24h by default)
  hold the `--environment-file` values too. That is accepted on purpose: the
  Salt master already holds every secret of the hosts it manages.
- `docker_salt_appsvc_deploy`: inside the container, and so in the runner's
  process list, they are in salt-ssh's `pillar=` argument while it runs. The
  registry login goes to a temporary `DOCKER_CONFIG` that is removed after the
  pull, so `SALT_TOKEN` doesn't stay in the runner's docker config. What this
  setup needs, beyond the variables: the runner reaches `SALT_REGISTRY`, and
  the runner's ssh key is in root's `authorized_keys` on `SERVER`. Keep in mind
  that `SALT_IMAGE` holds the client's whole Salt tree, pillars included.
