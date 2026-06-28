local wezterm = require 'wezterm'
local config = wezterm.config_builder()

local session_recall = require 'session_recall'

session_recall.apply_to_config(config, {
  save_file = wezterm.home_dir .. '/.local/state/wezterm-session-recall/session.json',

  -- current_window | active_workspace | all_windows
  -- active_workspace saves all GUI windows in the focused workspace into one JSON.
  scope = 'active_workspace',

  -- Commands saved/restored per pane (shell hooks track up to
  -- WEZ_RECALL_HISTORY_MAX, default 50, so this works up to 50 as-is).
  history_limit = 5,

  restore_history = true,

  -- standard: restore into normal zsh/bash history, preserving standard shell behavior.
  -- private: restore into pane-private history files if shared history merging bothers you.
  -- off: restore layout/cwd only.
  restore_history_backend = 'private',

  -- If default_prog starts tmux/nvim/etc, force restored panes to start a shell.
  -- spawn_args = { '/bin/zsh', '-l' },

  keys = {
    save = { key = 's', mods = 'CTRL|SHIFT|ALT' },
    restore = { key = 'r', mods = 'CTRL|SHIFT|ALT' },
    save_and_quit = { key = 'q', mods = 'CTRL|SHIFT|ALT' },
  },
})

return config
