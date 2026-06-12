# wezterm-session-recall.zsh
# Source from ~/.zshrc.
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
  print -r -- "$(date '+%F %T') $*" >> "${WEZ_RECALL_RUNTIME_DIR}/spawn-debug.log" 2>/dev/null
}

__wez_recall_debug_log "start pane=${WEZTERM_PANE:-?} replay_b64_len=${#WEZ_RECALL_REPLAY_B64} slot=${WEZ_RECALL_RESTORE_SLOT:-none} backend=${WEZ_RECALL_RESTORE_BACKEND} mode=${WEZ_RECALL_REPLAY_MODE:-unset}"

autoload -Uz add-zsh-hook

typeset -ga __wez_recall_pane_commands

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
      [[ "$line" =~ "${WEZ_RECALL_HISTORY_IGNORE_REGEX}" ]] && continue
    fi
    print -r -- "$line"
  done
}

__wez_recall_native_history_snapshot() {
  emulate -L zsh
  local max="${WEZ_RECALL_HISTORY_MAX:-5}"
  # This is the shell-native history list that zsh's line editor traverses.
  # We only read it; we do not replace HISTFILE or alter sharing options.
  builtin fc -ln -${max} 2>/dev/null \
    | sed 's/^[[:space:]]*//' \
    | __wez_recall_filter_lines
}

__wez_recall_trim_pane_commands() {
  emulate -L zsh
  local max="${WEZ_RECALL_HISTORY_MAX:-5}"
  while (( ${#__wez_recall_pane_commands[@]} > max )); do
    __wez_recall_pane_commands[1]=()
  done
}

__wez_recall_emit_native_history() {
  emulate -L zsh
  local payload
  payload="$(__wez_recall_native_history_snapshot)"
  __wez_recall_set_user_var 'WEZ_RECALL_HISTORY' "$payload"
  __wez_recall_set_user_var 'WEZ_RECALL_HISTORY_KIND' 'shell_up_history'
}

__wez_recall_emit_pane_commands() {
  emulate -L zsh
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
  emulate -L zsh
  local cmd="$1"
  [[ -n "${WEZ_RECALL_REPLAYING:-}" ]] && return 0
  [[ -z "$cmd" ]] && return 0
  [[ "$cmd" == __wez_recall_* ]] && return 0
  [[ "$cmd" == *WEZ_RECALL_REPLAYING* ]] && return 0
  [[ "$cmd" == *WEZ_RECALL_REPLAY_B64* ]] && return 0
  [[ "$cmd" == *'OSC 1337'* ]] && return 0
  if [[ -n "${WEZ_RECALL_HISTORY_IGNORE_REGEX:-}" ]]; then
    [[ "$cmd" =~ "${WEZ_RECALL_HISTORY_IGNORE_REGEX}" ]] && return 0
  fi
  return 1
}

__wez_recall_preexec() {
  emulate -L zsh
  local cmd="$1"
  __wez_recall_should_ignore_cmd "$cmd" && return 0
  cmd=${cmd//$'\n'/ ; }
  __wez_recall_pane_commands+=("$cmd")
  __wez_recall_emit_pane_commands
}

__wez_recall_precmd() {
  emulate -L zsh
  __wez_recall_emit_all
}

__wez_recall_private_history_file() {
  local id="${WEZ_RECALL_RESTORE_SLOT:-${WEZTERM_PANE:-$$}}"
  id=${id//[^A-Za-z0-9_.:-]/_}
  print -r -- "${WEZ_RECALL_RUNTIME_DIR}/zsh-${id}.hist"
}

__wez_recall_begin_private_history_if_requested() {
  local mode="${WEZ_RECALL_RESTORE_BACKEND:-${WEZ_RECALL_REPLAY_MODE:-standard}}"
  [[ "$mode" == 'private' || "$mode" == 'private_overlay' ]] || return 0

  __wez_recall_ensure_dir
  local file
  file="$(__wez_recall_private_history_file)"
  : >| "$file" 2>/dev/null || true
  chmod 600 "$file" 2>/dev/null || true

  fc -p "$file" "${HISTSIZE:-1000}" "${SAVEHIST:-1000}" 2>/dev/null || {
    export HISTFILE="$file"
    fc -R "$HISTFILE" 2>/dev/null || true
  }

  unsetopt SHARE_HISTORY INC_APPEND_HISTORY INC_APPEND_HISTORY_TIME 2>/dev/null || true
  setopt APPEND_HISTORY 2>/dev/null || true
}

__wez_recall_consume_replay_env() {
  emulate -L zsh
  [[ -n "${WEZ_RECALL_REPLAY_B64:-}" ]] || return 0

  local payload line
  payload=$(printf '%s' "${WEZ_RECALL_REPLAY_B64}" | __wez_recall_base64_decode 2>/dev/null) || {
    unset WEZ_RECALL_REPLAY_B64 WEZ_RECALL_REPLAY_COUNT WEZ_RECALL_RESTORE_SLOT WEZ_RECALL_RESTORE_BACKEND WEZ_RECALL_REPLAY_MODE
    return 0
  }

  export WEZ_RECALL_REPLAYING=1
  __wez_recall_begin_private_history_if_requested

  # Insert into zsh's normal interactive history. In standard mode this is
  # exactly the standard Up-arrow backend; in private mode it is a temp backend.
  local __wez_replayed=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" ]] && continue
    print -s -- "$line"
    (( __wez_replayed++ ))
  done <<< "$payload"

  __wez_recall_debug_log "replay pane=${WEZTERM_PANE:-?} lines=${__wez_replayed} slot=${WEZ_RECALL_RESTORE_SLOT:-none} mode=${WEZ_RECALL_RESTORE_BACKEND:-${WEZ_RECALL_REPLAY_MODE:-standard}}"

  local mode="${WEZ_RECALL_RESTORE_BACKEND:-${WEZ_RECALL_REPLAY_MODE:-standard}}"
  if [[ "$mode" == 'private' || "$mode" == 'private_overlay' ]]; then
    fc -W "$(__wez_recall_private_history_file)" 2>/dev/null || true
  fi

  unset WEZ_RECALL_REPLAYING WEZ_RECALL_REPLAY_B64 WEZ_RECALL_REPLAY_COUNT WEZ_RECALL_RESTORE_SLOT WEZ_RECALL_RESTORE_BACKEND WEZ_RECALL_REPLAY_MODE
  __wez_recall_emit_all
}

# WezTerm's Lua mux APIs drop set_environment_variables on some versions, so
# the restore payload arrives as a file keyed by this pane's id instead:
#   ${WEZ_RECALL_RUNTIME_DIR}/replay-${WEZTERM_PANE}.txt
__wez_recall_consume_replay_file() {
  emulate -L zsh
  [[ -n "${WEZTERM_PANE:-}" ]] || return 1
  local f="${WEZ_RECALL_RUNTIME_DIR}/replay-${WEZTERM_PANE}.txt"
  [[ -r "$f" ]] || return 1

  local line state=header created='' slot='' backend=''
  local -a payload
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
    print -s -- "$cmd"
    (( n++ ))
  done

  if [[ "${WEZ_RECALL_RESTORE_BACKEND}" == private* ]]; then
    fc -W "$(__wez_recall_private_history_file)" 2>/dev/null || true
  fi

  __wez_recall_debug_log "replay-file pane=${WEZTERM_PANE} lines=${n} slot=${WEZ_RECALL_RESTORE_SLOT} backend=${WEZ_RECALL_RESTORE_BACKEND}"

  unset WEZ_RECALL_REPLAYING WEZ_RECALL_RESTORE_SLOT WEZ_RECALL_RESTORE_BACKEND
  __wez_recall_emit_all
  return 0
}

# zsh reads HISTFILE *after* .zshrc finishes, so replaying at source time would
# bury the restored commands underneath the shared HISTFILE entries. Replay is
# deferred to precmd. The replay file may be written slightly after this shell
# starts (the Lua side writes it right after spawning the pane), so keep
# checking on every prompt for the first 60 seconds.
__wez_recall_replay_pending_precmd() {
  if [[ -n "${WEZ_RECALL_REPLAY_B64:-}" ]]; then
    add-zsh-hook -d precmd __wez_recall_replay_pending_precmd
    __wez_recall_consume_replay_env
    return 0
  fi
  if __wez_recall_consume_replay_file; then
    add-zsh-hook -d precmd __wez_recall_replay_pending_precmd
    return 0
  fi
  if (( SECONDS > 60 )); then
    add-zsh-hook -d precmd __wez_recall_replay_pending_precmd
  fi
  return 0
}

add-zsh-hook precmd __wez_recall_replay_pending_precmd
add-zsh-hook preexec __wez_recall_preexec
add-zsh-hook precmd __wez_recall_precmd

__wez_recall_emit_all
