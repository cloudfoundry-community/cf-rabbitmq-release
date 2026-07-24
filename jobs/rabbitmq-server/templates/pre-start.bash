#!/bin/bash -e

[ -z "$DEBUG" ] || set -x

JOB_DIR=/var/vcap/jobs/rabbitmq-server
PID_FILE=/var/vcap/sys/run/rabbitmq-server/pid
HOME_DIR=/var/vcap/store/rabbitmq
SERVICE_METRICS_DIR=/var/vcap/sys/log/service-metrics
ROOT_LOG_DIR=/var/vcap/sys/log
INIT_LOG_DIR=/var/vcap/sys/log/rabbitmq-server
HTTP_ACCESS_LOG_DIR="${INIT_LOG_DIR}"/management-ui
STARTUP_LOG="${INIT_LOG_DIR}"/startup_stdout.log
STARTUP_ERR_LOG="${INIT_LOG_DIR}"/startup_stderr.log
SHUTDOWN_LOG="${INIT_LOG_DIR}"/shutdown_stdout.log
SHUTDOWN_ERR_LOG="${INIT_LOG_DIR}"/shutdown_stderr.log
USER=vcap

# C.UTF-8 is always present on Ubuntu stemcells; en_US.UTF-8 is not generated
# and falls back to latin1, making the RabbitMQ 4.x (Elixir) CLIs emit a
# "native name encoding of latin1" warning onto stdout that corrupts parsed
# command output (e.g. the plugin list consumed by plugins.sh).
export LANGUAGE="C.UTF-8"
export LANG="C.UTF-8"
export LC_ALL="C.UTF-8"
export ELIXIR_ERL_OPTIONS="${ELIXIR_ERL_OPTIONS:-+fnu}"
export RABBITMQ_CTL_ERL_ARGS="${RABBITMQ_CTL_ERL_ARGS:-+fnu}"

source /var/vcap/packages/rabbitmq-common/ensure_dir_with_permissions

main() {
  write_log "pre-start script started"
  remove_old_syslog_config

  ensure_dir_with_permissions "${ROOT_LOG_DIR}"
  ensure_dir_with_permissions "${INIT_LOG_DIR}"
  ensure_dir_with_permissions "${HTTP_ACCESS_LOG_DIR}"
  ensure_dir_with_permissions "$(dirname "${PID_FILE}")"
  ensure_dir_with_permissions "${HOME_DIR}"
  ensure_dir_with_permissions "${JOB_DIR}"
  ensure_dir_with_permissions "${SERVICE_METRICS_DIR}"
  ensure_log_files
  ensure_http_log_cleanup_cron_job

  # shellcheck disable=SC1090
  . "${JOB_DIR}"/lib/prepare-for-upgrade.bash
  . "${JOB_DIR}"/lib/rabbitmq-config-vars.bash

  local rmq_server_package
  rmq_server_package=$(configure_rmq_version)
  configure_erlang_version

  # Provision the persistent RabbitMQ home (rabbitmq-env.conf, erl_inetrc,
  # mnesia dir, ownership) here, in the host mount namespace. bpm runs its
  # pre_start hook in the container namespace, where /var/vcap/store/rabbitmq
  # is not the additional-volume-backed persistent disk the server later
  # reads; writes made there are discarded before the process starts. The
  # host pre-start writes to the real disk, which bpm bind-mounts into the
  # container, so the server finds erl_inetrc and boots.
  export HOME="${HOME_DIR}"
  # shellcheck disable=SC1091
  . /var/vcap/packages/rabbitmq-server/privbin/rabbitmq-defaults
  # shellcheck disable=SC1091
  . "${JOB_DIR}"/bin/setup.sh
  provision_rabbitmq_home

  run_rabbitmq_upgrade_preparation_shutdown_cluster_if_cookie_changed "$ERLANG_COOKIE" "${HOME_DIR}/.erlang.cookie" "$RABBITMQ_NODES_STRING" "$rmq_server_package"
  # Write the cookie only after the change check above has compared it against
  # the previous on-disk cookie.
  create_erlang_cookie "${HOME_DIR}" "${ERLANG_COOKIE}" "${VCAP_HOME}" "${VCAP_USER}" "${VCAP_GROUP}"

  add_env_to_global_shell_profile
  ${JOB_DIR}/bin/plugins.sh
  write_log "pre-start script completed"
}

# Create the persistent directories and configuration the rabbitmq-server
# process reads at boot. Reuses the helpers sourced from bin/setup.sh
# (create_env_config_file) and the paths exported by rabbitmq-defaults
# (CONF_ENV_FILE, ERL_INETRC, ENABLED_PLUGINS_FILE).
provision_rabbitmq_home() {
  mkdir -p "${HOME_DIR}/etc/rabbitmq"
  mkdir -p "${HOME_DIR}/mnesia"

  # The server process runs as vcap; hand it ownership of the persistent home
  # so it can create its Ra/mnesia data directories on a fresh node.
  chown -R "${VCAP_USER}:${VCAP_GROUP}" "${HOME_DIR}"

  create_env_config_file \
    "${CONF_ENV_FILE:-${HOME_DIR}/etc/rabbitmq/rabbitmq-env.conf}" \
    "${SELF_NODE}" \
    "${HOME_DIR}" \
    "${ENABLED_PLUGINS_FILE:-${HOME_DIR}/enabled_plugins}" \
    "${USE_LONGNAME}" \
    "${INTER_NODE_TLS}"

  write_erl_inetrc
}

# Write erl_inetrc so the node resolves its own rabbit@<md5> short name from a
# file instead of /etc/hosts. See http://erlang.org/doc/apps/erts/inet_cfg.html
write_erl_inetrc() {
  local inetrc_file
  inetrc_file="${ERL_INETRC:-${HOME_DIR}/erl_inetrc}"
  mkdir -p "$(dirname "${inetrc_file}")"
  printf "%s{lookup, [file, native]}.\n" "${ERL_INETRC_HOSTS}" > "${inetrc_file}"
}

write_log() {
  echo "$(date -u +"%Y-%m-%dT%H:%M:%SZ"): $*"
}

remove_old_syslog_config() {
  rm -f /etc/rsyslog.d/00-syslog_forwarder.conf
  rm -f /etc/rsyslog.d/rabbitmq_syslog.conf
}

ensure_log_files() {
  touch "$STARTUP_LOG"
  touch "$STARTUP_ERR_LOG"
  touch "$SHUTDOWN_LOG"
  touch "$SHUTDOWN_ERR_LOG"
  chown "$USER":"$USER" "$INIT_LOG_DIR"/startup*
  chown "$USER":"$USER" "$INIT_LOG_DIR"/shutdown*
}

ensure_http_log_cleanup_cron_job() {
  cp "$JOB_DIR/bin/cleanup-http-logs" /etc/cron.daily
}

configure_rmq_version() {
  rm -rf /var/vcap/packages/rabbitmq-server
  ln -s /var/vcap/packages/rabbitmq-server-"$RMQ_SERVER_VERSION" /var/vcap/packages/rabbitmq-server
  echo "/var/vcap/packages/rabbitmq-server"
}

configure_erlang_version() {
  rm -rf /var/vcap/packages/erlang
  ln -s /var/vcap/packages/erlang-"$ERLANG_MAJOR_VERSION" /var/vcap/packages/erlang
  echo "/var/vcap/packages/erlang"
}


add_env_to_global_shell_profile() {
  ln -sf "$JOB_DIR/bin/env" "/etc/profile.d/rabbitmq-server-env.sh"
}

main
