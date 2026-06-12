#!/usr/bin/env bash
set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
config_dir="${WEZTERM_CONFIG_DIR:-$HOME/.config/wezterm}"

mkdir -p "$config_dir/shell"
cp "$root_dir/plugin/init.lua" "$config_dir/session_recall.lua"
cp "$root_dir/shell/wezterm-session-recall.zsh" "$config_dir/shell/wezterm-session-recall.zsh"
cp "$root_dir/shell/wezterm-session-recall.bash" "$config_dir/shell/wezterm-session-recall.bash"

cat <<MSG
Installed:
  $config_dir/session_recall.lua
  $config_dir/shell/wezterm-session-recall.zsh
  $config_dir/shell/wezterm-session-recall.bash

Next:
  1. Add the README's Lua snippet to $config_dir/wezterm.lua
  2. zsh:  source $config_dir/shell/wezterm-session-recall.zsh
     bash: source $config_dir/shell/wezterm-session-recall.bash
  3. Restart shells / reload WezTerm config.
MSG
