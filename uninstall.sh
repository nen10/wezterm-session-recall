#!/usr/bin/env bash
set -euo pipefail
config_dir="${WEZTERM_CONFIG_DIR:-$HOME/.config/wezterm}"
rm -f "$config_dir/session_recall.lua"
rm -f "$config_dir/shell/wezterm-session-recall.zsh"
rm -f "$config_dir/shell/wezterm-session-recall.bash"
echo "Removed session_recall files. Remove the require/source lines manually from wezterm.lua and shell rc files."
