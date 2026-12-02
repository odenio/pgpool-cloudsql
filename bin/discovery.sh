#!/bin/bash -e

# Copyright 2021 Oden Technologies Inc (https://oden.io/)
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

PGPDIR="${PGPDIR:-"/etc/pgpool"}"
CONFIG="${PGPDIR}/pgpool.conf"
TMPLDIR="${TMPLDIR:-"/etc/templates"}"
TEMPLATE="${TMPLDIR}/pgpool.conf.tmpl"
STATEDIR="${STATEDIR:-"/etc/pgpool/nodes"}"
REFRESH_INTERVAL="${REFRESH_INTERVAL:-60}" # how often in seconds to check for topology changes
PRUNE_THRESHOLD="${PRUNE_THRESHOLD:-900}"  # how long to wait before pruning a missing replica
STAY_IN_REGION="${STAY_IN_REGION:-"true"}"
REATTACH_AFTER_LOOPS="${REATTACH_AFTER_LOOPS:-2}" # loops a replica must be down in pgpool but pass a health-check login before re-attaching; 0 disables
REDEGENERATE_WINDOW=10                             # a re-attached node that goes down again within this many loops doubles its required streak

export STATEDIR

PATH=/bin:/usr/bin:/usr/local/bin:/usr/local/gcloud/google-cloud-sdk/bin

# shellcheck disable=SC1091
. /usr/bin/functions.sh

if [ -z "${PRIMARY_INSTANCE_PREFIX}" ]; then
  log fatal "PRIMARY_INSTANCE_PREFIX unset"
fi

get_metadata

if [ "${STAY_IN_REGION}" = "false" ]; then
  REGION='*'
fi

# set up passwordless pcp auth
if [ -z "${PCP_PASSWORD}" ]; then
  log info "PCP_PASSWORD unset; generating a random one"
  PCP_PASSWORD="$(head -c 10 /dev/urandom | base64)"
fi
PCP_PASSWORD_HASH="$(pg_md5 "${PCP_PASSWORD}")"
LOG_CLIENT_MESSAGES="${LOG_CLIENT_MESSAGES:-off}"
export PCP_PASSWORD PCP_PASSWORD_HASH LOG_CLIENT_MESSAGES
envtpl -m error -o /root/.pcppass "${TMPLDIR}/pcppass.tmpl" || log fatal "Error processing ${TMPLDIR}/pcppass.tmpl"
envtpl -m error -o "${PGPDIR}/pcp.conf" "${TMPLDIR}/pcp.conf.tmpl" || log fatal "Error processing ${TMPLDIR}/pcp.conf.tmpl"
chmod 0600 /root/.pcppass

# copy in static config files
for conf in "${TMPLDIR}"/*.conf; do
  log info "Copying ${conf} to ${PGPDIR}"
  cp "${conf}" "${PGPDIR}/"
done

mkdir -p "${STATEDIR}"

declare -a active_replicas
declare -A replica_touchpoints
declare -A down_reachable_loops
declare -A down_reachable_last_loop
declare -A reattached_at_loop
declare -A reattach_backoff
loop_seq=0

reattach_enabled=true
if [[ "${REATTACH_AFTER_LOOPS}" == "0" ]]; then
  log info "REATTACH_AFTER_LOOPS=0: replicas that pgpool marks down will not be re-attached"
  reattach_enabled=false
elif ! health_check_password="$(health_check_plain_password)"; then
  log warning "HEALTH_CHECK_PASSWORD is md5, AES or SCRAM encoded and cannot be used for a login check; replicas that pgpool marks down will not be re-attached"
  reattach_enabled=false
fi

while true; do
  loop_seq=$((loop_seq + 1))
  log info "Looking up primary instance matching prefix '${PRIMARY_INSTANCE_PREFIX}'"
  until mapfile -t primary_instances < <(
    gcloud \
      --project "${PROJECT_ID}" \
      sql instances list \
      --filter "region:${REGION} AND name~^${PRIMARY_INSTANCE_PREFIX} AND state:RUNNABLE AND instanceType:CLOUD_SQL_INSTANCE" \
      --format 'csv[no-heading](name,ip_addresses.filter("type:PRIVATE").*extract(ip_address).flatten())'
  ); do
    log error "Could not successfully look up primary instance matching ${PRIMARY_INSTANCE_PREFIX}, sleeping 5s and re-looping"
    sleep 5
    continue
  done

  if [[ "${#primary_instances[@]}" -ne 1 ]]; then
    log error "${#primary_instances[@]} entries returned by primary lookup?! '${primary_instances[*]}' sleeping 5s and retrying."
    sleep 5
    continue
  fi

  unset primary_name primary_ip
  IFS="," read -r primary_name primary_ip <<<"${primary_instances[0]}"

  if [ -z "${primary_ip}" ]; then
    log error "No primary IP found for ${primary_name}; sleeping 5s and retrying."
    sleep 5
    continue
  fi

  log info "found primary instance ${primary_name} at ${primary_ip}"
  export "primary_ip=${primary_ip}"

  log info "Looking up replicas"

  # prune missing replicas if they have been missing for over the pruning threshold
  mapfile -t replica_vars < <(compgen -A variable replica_ip_)
  now="$(date +%s)"
  if [[ "${#replica_vars[@]}" -gt 0 ]]; then
    for repl_var in "${replica_vars[@]}"; do
      age="$((now - replica_touchpoints["${repl_var}"]))"
      log debug "${repl_var} is ${age} seconds since last check"
      if [[ age -gt PRUNE_THRESHOLD ]]; then
        log info "Unsetting ${repl_var} due to it being missing for over ${PRUNE_THRESHOLD} seconds"
        unset "${repl_var}"
      fi
    done
  fi

  replica_filter="region:${REGION} AND masterInstanceName:${PROJECT_ID}:${primary_name} AND state:RUNNABLE"
  if [[ -n "${REPLICA_SKIP_LABEL:-}" ]]; then
    # Support either a single label or a comma-separated list in REPLICA_SKIP_LABEL.
    IFS=',' read -r -a replica_skip_labels <<<"${REPLICA_SKIP_LABEL}"
    for replica_skip_label in "${replica_skip_labels[@]}"; do
      # Trim surrounding whitespace and ignore empty entries so values like
      # "foo, bar, ,baz" generate only the intended filter clauses.
      replica_skip_label="${replica_skip_label#"${replica_skip_label%%[![:space:]]*}"}"
      replica_skip_label="${replica_skip_label%"${replica_skip_label##*[![:space:]]}"}"
      if [[ -n "${replica_skip_label}" ]]; then
        replica_filter+=" AND NOT labels.${replica_skip_label}=true"
      fi
    done
  fi

  mapfile -t current_replicas < <(
    gcloud \
      --project "${PROJECT_ID}" \
      sql instances list \
      --sort-by serverCaCert.createTime \
      --filter "${replica_filter}" \
      --format 'csv[no-heading](name,ip_addresses.filter("type:PRIVATE").*extract(ip_address).flatten())'
  )

  for replspec in "${current_replicas[@]}"; do
    IFS="," read -r repl_dbname repl_private_ip <<<"${replspec}"
    if [[ "${repl_private_ip}" ]]; then
      pool_node_id="$(get_repl_pool_node_id "${repl_private_ip}" "${STATEDIR}")"
      if [[ -z "${pool_node_id}" ]]; then
        log error "Could not get a pool node id for ${repl_private_ip}, which is probably very bad; skipping"
        continue
      fi
      log info "${repl_dbname} at ${repl_private_ip} assigned node ID: ${pool_node_id}"
      export "replica_ip_${pool_node_id}=${repl_private_ip}"
    else
      log warning "Could not find a private IP address for ${repl_dbname} -- skipping"
    fi
  done

  # update the map of replica ages
  mapfile -t replica_vars < <(compgen -A variable replica_ip_)
  now="$(date +%s)"
  if [[ "${#replica_vars[@]}" -gt 0 ]]; then
    for repl_var in "${replica_vars[@]}"; do
      replica_touchpoints["${repl_var}"]="${now}"
    done
  fi

  tmpfile="$(mktemp)"
  log info "Generating temporary config ${tmpfile}"
  envtpl -m error -o "${tmpfile}" "${TEMPLATE}" || log fatal "Error processing ${TEMPLATE}"

  if ! [[ -f "${CONFIG}" ]]; then
    log warning "No config file present; we must be in pod startup"
    mv "${tmpfile}" "${CONFIG}"
    log info "Sleeping ${REFRESH_INTERVAL} seconds before looking again"
    # since we're starting up, active_replicas == current_replicas
    active_replicas=("${current_replicas[@]}")
    sleep "${REFRESH_INTERVAL}"
    continue
  fi

  if ! cmp "${tmpfile}" "${CONFIG}"; then
    log info "Config diff found:"
    diff "${CONFIG}" "${tmpfile}" || true
    log info "Updating ${CONFIG}"
    ${DRY_RUN} mv "${tmpfile}" "${CONFIG}"
    log info "Forcing pgpool config reload"
    ${DRY_RUN} pcp_reload_config -h localhost --no-password || log fatal "pgpool reload returned status $?"
  else
    log info "No config diff found; nothing to do"
  fi
  ${DRY_RUN} rm -f "${tmpfile}"

  # Just adding a node to the config isn't enough: we need to attach any new ones.
  # (if by some chance our container restarts w/o the pod restarting, we'll re-attach
  # all of the current replicas, but that's fine: it's a no-op)
  for replspec in "${current_replicas[@]}"; do
    IFS="," read -r repl_dbname repl_private_ip <<<"${replspec}"
    [[ -n "${repl_private_ip}" ]] || continue
    if ! replspec_has_ip "${repl_private_ip}" "${active_replicas[@]}"; then
      pool_node_id="$(get_repl_pool_node_id "${repl_private_ip}" "${STATEDIR}")"
      if [[ -z "${pool_node_id}" ]]; then
        log error "Could not get a pool node id for ${repl_private_ip}, which is probably very bad; skipping"
        continue
      fi
      log info "Attaching node ${pool_node_id} (${repl_private_ip})"
      pcp_attach_node -h localhost -w "${pool_node_id}" || log error "Could not attach node ${pool_node_id}"
    fi
  done

  # pgpool never fails a degenerated replica back on its own: auto_failback
  # requires a streaming replication state that Cloud SQL replicas do not
  # report.  Re-attach replicas that pgpool holds down but that accept a
  # health-check login, once that has held for REATTACH_AFTER_LOOPS loops in a
  # row.
  # A streak continues only from the immediately preceding loop, so any loop
  # that skips or fails this check (including whole-loop retries) resets it.
  # A node that goes down again soon after a re-attach needs a longer streak
  # next time, so a replica that keeps failing pgpool's check stops flapping.
  reattach_candidates=()
  [[ "${reattach_enabled}" != true ]] || reattach_candidates=("${current_replicas[@]}")
  for replspec in "${reattach_candidates[@]}"; do
    IFS="," read -r repl_dbname repl_private_ip <<<"${replspec}"
    [[ -n "${repl_private_ip}" ]] || continue
    pool_node_id="$(get_repl_pool_node_id "${repl_private_ip}" "${STATEDIR}")" || true
    [[ -n "${pool_node_id}" ]] || continue
    streak_key="${pool_node_id},${repl_private_ip}"

    if ! node_info="$(pcp_node_info -h localhost -w -n "${pool_node_id}" 2>&1)"; then
      log error "pcp_node_info failed for node ${pool_node_id} (${repl_private_ip}): ${node_info}"
      continue
    fi
    if ! read -r node_host node_status node_status_name < <(parse_pcp_node_info <<<"${node_info}"); then
      log error "Could not parse pcp_node_info output for node ${pool_node_id} (${repl_private_ip}): ${node_info}"
      continue
    fi
    if [[ "${node_host}" != "${repl_private_ip}" ]]; then
      log warning "pgpool node ${pool_node_id} is ${node_host}, expected ${repl_private_ip}; not checking it this loop"
      continue
    fi
    reattached_at="${reattached_at_loop["${streak_key}"]:-}"
    if [[ "${node_status}" != "3" ]]; then
      if [[ -n "${reattached_at}" ]] && ((loop_seq - reattached_at > REDEGENERATE_WINDOW)); then
        unset "reattached_at_loop[${streak_key}]" "reattach_backoff[${streak_key}]"
      fi
      continue
    fi
    if [[ -n "${reattached_at}" ]]; then
      if ((loop_seq - reattached_at <= REDEGENERATE_WINDOW)); then
        backoff=$((${reattach_backoff["${streak_key}"]:-1} * 2))
        ((backoff <= 32)) || backoff=32
        reattach_backoff["${streak_key}"]="${backoff}"
        log warning "Node ${pool_node_id} (${repl_dbname} at ${repl_private_ip}) went down again $((loop_seq - reattached_at)) loops after being re-attached; next re-attach needs $((REATTACH_AFTER_LOOPS * backoff)) loops"
      else
        unset "reattach_backoff[${streak_key}]"
      fi
      unset "reattached_at_loop[${streak_key}]"
    fi

    if ! login_err="$(health_check_login "${repl_private_ip}" "${health_check_password}")"; then
      log warning "Node ${pool_node_id} (${repl_dbname} at ${repl_private_ip}) is ${node_status_name} in pgpool and health-check login fails: ${login_err}"
      continue
    fi

    required=$((REATTACH_AFTER_LOOPS * ${reattach_backoff["${streak_key}"]:-1}))
    streak=1
    if [[ "${down_reachable_last_loop["${streak_key}"]:-}" == "$((loop_seq - 1))" ]]; then
      streak=$((${down_reachable_loops["${streak_key}"]} + 1))
    fi
    down_reachable_loops["${streak_key}"]="${streak}"
    down_reachable_last_loop["${streak_key}"]="${loop_seq}"
    if [[ "${streak}" -lt "${required}" ]]; then
      log warning "Node ${pool_node_id} (${repl_dbname} at ${repl_private_ip}) is ${node_status_name} in pgpool but health-check login succeeds (${streak}/${required}); will re-attach if this persists"
      continue
    fi

    log warning "Re-attaching node ${pool_node_id} (${repl_dbname} at ${repl_private_ip}): ${node_status_name} in pgpool but health-check login succeeded for ${streak} loops"
    ${DRY_RUN} pcp_attach_node -h localhost -w -n "${pool_node_id}" || log error "Could not re-attach node ${pool_node_id} (${repl_private_ip})"
    unset "down_reachable_last_loop[${streak_key}]" "down_reachable_loops[${streak_key}]"
    reattached_at_loop["${streak_key}"]="${loop_seq}"
  done
  for streak_key in "${!down_reachable_last_loop[@]}"; do
    if [[ "${down_reachable_last_loop["${streak_key}"]}" != "${loop_seq}" ]]; then
      unset "down_reachable_last_loop[${streak_key}]" "down_reachable_loops[${streak_key}]"
    fi
  done

  active_replicas=("${current_replicas[@]}")

  log info "Sleeping ${REFRESH_INTERVAL} seconds before looking again"
  sleep "${REFRESH_INTERVAL}"
done
