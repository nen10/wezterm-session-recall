# wezterm-session-recall.bash
# Source from ~/.bashrc.
# Emits two pane-local WezTerm UserVars:
#   WEZ_RECALL_HISTORY       = shell-native Up-arrow history snapshot
#   WEZ_RECALL_PANE_COMMANDS = commands observed as executed in this WezTerm pane

[[ -n "${__WEZ_RECALL_HOOK_LOADED:-}" ]] && return 0
__WEZ_RECALL_HOOK_LOADED=1

: "${WEZ_RECALL_HISTORY_MAX:=50}"
: "${WEZ_RECALL_HISTORY_IGNORE_REGEX:=}"
# User-private runtime dir (replay handoff files + private histories + debug log).
# Deliberately NOT under /tmp: a world-writable parent would let other local
# users pre-create the directory or seed replay files into your Up-arrow history.
# Must stay in sync with replay_dir() in session_recall.lua.
: "${WEZ_RECALL_RUNTIME_DIR:=$HOME/.local/state/wezterm-session-recall/runtime}"
WEZ_RECALL_RUNTIME_DIR=${WEZ_RECALL_RUNTIME_DIR%/}
: "${WEZ_RECALL_RESTORE_BACKEND:=standard}"

__wez_recall_ensure_dir() {
  mkdir -p -m 700 "${WEZ_RECALL_RUNTIME_DIR}" 2>/dev/null
  chmod 700 "${WEZ_RECALL_RUNTIME_DIR}" 2>/dev/null
}

# Diagnostics are opt-in: WEZ_RECALL_DEBUG=1 logs replay delivery per pane.
__wez_recall_debug_log() {
  [[ -n "${WEZ_RECALL_DEBUG:-}" ]] || return 0
  __wez_recall_ensure_dir
  printf '%s %s\n' "$(date '+%F %T')" "$*" >> "${WEZ_RECALL_RUNTIME_DIR}/spawn-debug.log" 2>/dev/null
}

__wez_recall_pane_commands=()
__wez_recall_last_cmd=''
__wez_recall_skip_next_capture=0

__wez_recall_base64() {
  if command base64 --help 2>&1 | grep -q -- '-w'; then
    command base64 -w 0
  else
    command base64 | tr -d '\n'
  fi
}

__wez_recall_base64_decode() {
  if printf '' | command base64 --decode >/dev/null 2>&1; then
    command base64 --decode
  elif printf '' | command base64 -d >/dev/null 2>&1; then
    command base64 -d
  else
    command base64 -D
  fi
}

__wez_recall_set_user_var() {
  local name="$1"
  local value="$2"
  local encoded
  encoded=$(printf '%s' "$value" | __wez_recall_base64)

  if [[ -n "${TMUX:-}" ]]; then
    # Requires: set -g allow-passthrough on
    printf '\033Ptmux;\033\033]1337;SetUserVar=%s=%s\007\033\\' "$name" "$encoded"
  else
    printf '\033]1337;SetUserVar=%s=%s\007' "$name" "$encoded"
  fi
}

__wez_recall_filter_lines() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" ]] && continue
    if [[ -n "${WEZ_RECALL_HISTORY_IGNORE_REGEX:-}" ]]; then
      [[ "$line" =~ ${WEZ_RECALL_HISTORY_IGNORE_REGEX} ]] && continue
    fi
    printf '%s\n' "$line"
  done
}

__wez_recall_native_history_snapshot() {
  local max="${WEZ_RECALL_HISTORY_MAX:-5}"
  # This is bash's in-memory history list used by normal readline Up Arrow.
  builtin history "$max" 2>/dev/null \
    | sed 's/^[[:space:]]*[0-9][0-9]*[* ]*[[:space:]]*//' \
    | __wez_recall_filter_lines
}

__wez_recall_trim_pane_commands() {
  local max="${WEZ_RECALL_HISTORY_MAX:-5}"
  while (( ${#__wez_recall_pane_commands[@]} > max )); do
    __wez_recall_pane_commands=("${__wez_recall_pane_commands[@]:1}")
  done
}

__wez_recall_emit_native_history() {
  local payload
  payload="$(__wez_recall_native_history_snapshot)"
  __wez_recall_set_user_var 'WEZ_RECALL_HISTORY' "$payload"
  __wez_recall_set_user_var 'WEZ_RECALL_HISTORY_KIND' 'shell_up_history'
}

__wez_recall_emit_pane_commands() {
  __wez_recall_trim_pane_commands
  local payload
  payload=$(printf '%s\n' "${__wez_recall_pane_commands[@]}")
  __wez_recall_set_user_var 'WEZ_RECALL_PANE_COMMANDS' "$payload"
}

__wez_recall_emit_all() {
  __wez_recall_emit_native_history
  __wez_recall_emit_pane_commands
}

__wez_recall_should_ignore_cmd() {
  local cmd="$1"
  [[ -n "${WEZ_RECALL_REPLAYING:-}" ]] && return 0
  [[ -z "$cmd" ]] && return 0
  [[ "$cmd" == __wez_recall_* ]] && return 0
  [[ "$cmd" == *WEZ_RECALL_REPLAYING* ]] && return 0
  [[ "$cmd" == *WEZ_RECALL_REPLAY_B64* ]] && return 0
  if [[ -n "${WEZ_RECALL_HISTORY_IGNORE_REGEX:-}" ]]; then
    [[ "$cmd" =~ ${WEZ_RECALL_HISTORY_IGNORE_REGEX} ]] && return 0
  fi
  return 1
}

__wez_recall_begin_private_history_if_requested() {
  local mode="${WEZ_RECALL_RESTORE_BACKEND:-${WEZ_RECALL_REPLAY_MODE:-standard}}"
  [[ "$mode" == 'private' || "$mode" == 'private_overlay' ]] || return 0

  __wez_recall_ensure_dir
  local id="${WEZ_RECALL_RESTORE_SLOT:-${WEZTERM_PANE:-$$}}"
  id=${id//[^A-Za-z0-9_.:-]/_}
  export HISTFILE="${WEZ_RECALL_RUNTIME_DIR}/bash-${id}.hist"
  : > "$HISTFILE" 2>/dev/null || true
  chmod 600 "$HISTFILE" 2>/dev/null || true
  builtin history -c 2>/dev/null || true
}

__wez_recall_capture() {
  if [[ "${__wez_recall_skip_next_capture:-0}" == 1 ]]; then
    __wez_recall_skip_next_capture=0
    __wez_recall_emit_all
    return 0
  fi

  local cmd
  cmd=$(HISTTIMEFORMAT= builtin fc -ln -1 2>/dev/null | sed 's/^[[:space:]]*//') || {
    __wez_recall_emit_all
    return 0
  }
  __wez_recall_should_ignore_cmd "$cmd" && {
    __wez_recall_emit_all
    return 0
  }
  [[ "$cmd" == "$__wez_recall_last_cmd" ]] && {
    __wez_recall_emit_all
    return 0
  }

  cmd=${cmd//$'\n'/ ; }
  __wez_recall_last_cmd="$cmd"
  __wez_recall_pane_commands+=("$cmd")
  __wez_recall_emit_all
}

__wez_recall_consume_replay_env() {
  [[ -n "${WEZ_RECALL_REPLAY_B64:-}" ]] || return 0

  local payload line
  payload=$(printf '%s' "${WEZ_RECALL_REPLAY_B64}" | __wez_recall_base64_decode 2>/dev/null) || {
    unset WEZ_RECALL_REPLAY_B64 WEZ_RECALL_REPLAY_COUNT WEZ_RECALL_RESTORE_SLOT WEZ_RECALL_RESTORE_BACKEND WEZ_RECALL_REPLAY_MODE
    return 0
  }

  export WEZ_RECALL_REPLAYING=1
  __wez_recall_begin_private_history_if_requested

  # Insert into bash's normal interactive history. In standard mode this is
  # exactly the standard Up-arrow backend; in private mode it is a temp backend.
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" ]] && continue
    builtin history -s -- "$line"
  done <<< "$payload"

  local mode="${WEZ_RECALL_RESTORE_BACKEND:-${WEZ_RECALL_REPLAY_MODE:-standard}}"
  if [[ ( "$mode" == 'private' || "$mode" == 'private_overlay' ) && -n "${HISTFILE:-}" ]]; then
    builtin history -w "$HISTFILE" 2>/dev/null || true
  fi

  __wez_recall_skip_next_capture=1
  unset WEZ_RECALL_REPLAYING WEZ_RECALL_REPLAY_B64 WEZ_RECALL_REPLAY_COUNT WEZ_RECALL_RESTORE_SLOT WEZ_RECALL_RESTORE_BACKEND WEZ_RECALL_REPLAY_MODE
  __wez_recall_emit_all
}

# WezTerm's Lua mux APIs drop set_environment_variables on some versions, so
# the restore payload arrives as a file keyed by this pane's id instead:
#   ${WEZ_RECALL_RUNTIME_DIR}/replay-${WEZTERM_PANE}.txt
__wez_recall_consume_replay_file() {
  [[ -n "${WEZTERM_PANE:-}" ]] || return 1
  local f="${WEZ_RECALL_RUNTIME_DIR}/replay-${WEZTERM_PANE}.txt"
  [[ -r "$f" ]] || return 1

  local line state=header created='' slot='' backend=''
  local -a payload=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$state" == header ]]; then
      case "$line" in
        created=*) created=${line#created=} ;;
        slot=*) slot=${line#slot=} ;;
        backend=*) backend=${line#backend=} ;;
        --) state=body ;;
      esac
    else
      payload+=("$line")
    fi
  done < "$f"
  command rm -f -- "$f" 2>/dev/null

  # Guard against stale files from a previous WezTerm instance reusing pane ids.
  if [[ -n "$created" ]] && (( $(command date +%s) - created > 300 )); then
    return 1
  fi
  (( ${#payload[@]} )) || return 1

  export WEZ_RECALL_RESTORE_SLOT="${slot:-${WEZTERM_PANE}}"
  export WEZ_RECALL_RESTORE_BACKEND="${backend:-standard}"
  export WEZ_RECALL_REPLAYING=1
  __wez_recall_begin_private_history_if_requested

  local cmd n=0
  for cmd in "${payload[@]}"; do
    [[ -z "$cmd" ]] && continue
    builtin history -s -- "$cmd"
    (( n++ ))
  done

  if [[ "${WEZ_RECALL_RESTORE_BACKEND}" == private* && -n "${HISTFILE:-}" ]]; then
    builtin history -w "$HISTFILE" 2>/dev/null || true
  fi

  __wez_recall_debug_log "replay-file pane=${WEZTERM_PANE} lines=${n} slot=${WEZ_RECALL_RESTORE_SLOT} backend=${WEZ_RECALL_RESTORE_BACKEND}"

  __wez_recall_skip_next_capture=1
  unset WEZ_RECALL_REPLAYING WEZ_RECALL_RESTORE_SLOT WEZ_RECALL_RESTORE_BACKEND
  __wez_recall_emit_all
  return 0
}

# bash reads HISTFILE *after* the rc files finish, so replaying at source time
# would bury the restored commands underneath the shared HISTFILE entries.
# Replay runs from PROMPT_COMMAND instead. The replay file may be written
# slightly after this shell starts, so keep checking for the first 60 seconds.
__wez_recall_replay_pending() {
  [[ -n "${__wez_recall_replay_done:-}" ]] && return 0
  if [[ -n "${WEZ_RECALL_REPLAY_B64:-}" ]]; then
    __wez_recall_replay_done=1
    __wez_recall_consume_replay_env
    return 0
  fi
  if __wez_recall_consume_replay_file; then
    __wez_recall_replay_done=1
    return 0
  fi
  (( SECONDS > 60 )) && __wez_recall_replay_done=1
  return 0
}

case ";${PROMPT_COMMAND:-};" in
  *";__wez_recall_capture;"*) ;;
  *) PROMPT_COMMAND="__wez_recall_replay_pending;__wez_recall_capture${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
esac

__wez_recall_emit_all
