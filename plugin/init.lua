-- wezterm-session-recall
-- Save/restore WezTerm windows/tabs/panes/cwd and pane-classified command history.
--
-- As a WezTerm plugin:
--   local session_recall = wezterm.plugin.require('https://github.com/nen10/wezterm-session-recall')
-- Or manual install (install.sh copies this file to ~/.config/wezterm/session_recall.lua):
--   local session_recall = require 'session_recall'

local wezterm = require 'wezterm'
local mux = wezterm.mux
local act = wezterm.action

local M = {}

local function get_home()
  if type(wezterm.home_dir) == 'function' then
    return wezterm.home_dir()
  end
  return wezterm.home_dir or os.getenv('HOME') or os.getenv('USERPROFILE') or '.'
end

local DEFAULTS = {
  save_file = get_home() .. '/.local/state/wezterm-session-recall/session.json',

  -- current_window | active_workspace | all_windows
  scope = 'active_workspace',

  -- WEZ_RECALL_HISTORY is emitted by the shell hook as the shell-native
  -- Up-arrow history snapshot for that specific WezTerm pane.
  history_var = 'WEZ_RECALL_HISTORY',
  -- WEZ_RECALL_PANE_COMMANDS is an additional audit/debug stream: commands
  -- observed as executed in that specific WezTerm pane.
  pane_commands_var = 'WEZ_RECALL_PANE_COMMANDS',
  history_limit = 5,
  restore_history = true,

  -- standard replays into the shell's normal history backend: the same backend
  -- used by normal Up Arrow navigation. Use private only if you intentionally
  -- want restored panes isolated from shell shared-history settings.
  restore_history_backend = 'standard', -- standard | private | off
  -- Backward-compatible alias accepted by older configs: global_overlay/private_overlay/off.
  history_replay_mode = nil,

  restore_domains = false,
  spawn_args = nil,
  set_environment_variables = nil,

  notifications = true,
  default_keybindings = true,

  -- Allow save/restore to be triggered by the WEZ_RECALL_TRIGGER user var.
  -- Off by default: anything that can print an OSC sequence into a pane
  -- (including displayed file contents) could fire it.
  enable_external_trigger = false,
  keys = {
    save = { key = 'S', mods = 'CTRL|SHIFT|ALT' },
    restore = { key = 'R', mods = 'CTRL|SHIFT|ALT' },
    save_and_quit = { key = 'Q', mods = 'CTRL|SHIFT|ALT' },
  },
}

local BASE64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

local function base64_encode(data)
  data = tostring(data or '')
  return ((data:gsub('.', function(x)
    local bits = ''
    local byte = x:byte()
    for i = 8, 1, -1 do
      bits = bits .. (byte % 2 ^ i - byte % 2 ^ (i - 1) > 0 and '1' or '0')
    end
    return bits
  end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(x)
    if #x < 6 then
      return ''
    end
    local c = 0
    for i = 1, 6 do
      c = c + (x:sub(i, i) == '1' and 2 ^ (6 - i) or 0)
    end
    return BASE64_CHARS:sub(c + 1, c + 1)
  end) .. ({ '', '==', '=' })[#data % 3 + 1])
end

local function copy_table(t)
  local out = {}
  if type(t) ~= 'table' then
    return out
  end
  for k, v in pairs(t) do
    if type(v) == 'table' then
      out[k] = copy_table(v)
    else
      out[k] = v
    end
  end
  return out
end

local function merge_opts(opts)
  local merged = copy_table(DEFAULTS)
  if opts then
    for k, v in pairs(opts) do
      if k == 'keys' and type(v) == 'table' then
        merged.keys = merged.keys or {}
        for kk, vv in pairs(v) do
          merged.keys[kk] = vv
        end
      else
        merged[k] = v
      end
    end
  end
  return merged
end

local function notify(window, opts, title, message)
  local msg = '[session_recall] ' .. tostring(title) .. ': ' .. tostring(message)
  wezterm.log_info(msg)
  if opts.notifications and window and window.toast_notification then
    pcall(function()
      window:toast_notification('session_recall', tostring(title) .. ': ' .. tostring(message), nil, 3500)
    end)
  end
end

local function shell_quote(s)
  s = tostring(s or '')
  if type(wezterm.shell_quote_arg) == 'function' then
    local ok, quoted = pcall(function()
      return wezterm.shell_quote_arg(s)
    end)
    if ok and quoted then
      return quoted
    end
  end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function dirname(path)
  return path and path:match('^(.*)[/\\][^/\\]+$') or nil
end

local function mkdir_p_for_file(path)
  local dir = dirname(path)
  if not dir or dir == '' then
    return
  end
  if package.config:sub(1, 1) == '\\' then
    os.execute('mkdir "' .. dir .. '" >NUL 2>NUL')
  else
    os.execute('mkdir -p ' .. shell_quote(dir))
  end
end

local function read_file(path)
  local f, err = io.open(path, 'r')
  if not f then
    return nil, err
  end
  local s = f:read('*a')
  f:close()
  return s
end

local function write_file(path, content)
  mkdir_p_for_file(path)
  local tmp = path .. '.tmp'
  local f, err = io.open(tmp, 'w')
  if not f then
    return nil, err
  end
  f:write(content)
  f:close()
  os.remove(path)
  local ok, rename_err = os.rename(tmp, path)
  if not ok then
    return nil, rename_err
  end
  -- The state file holds plaintext command history; don't rely on the umask.
  os.execute('chmod 600 "' .. path .. '" 2>/dev/null')
  return true
end

local function safe(default, fn)
  local ok, value = pcall(fn)
  if ok then
    return value
  end
  return default
end

local function percent_decode(s)
  if not s then
    return nil
  end
  return (s:gsub('%%(%x%x)', function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function cwd_uri_to_path(uri)
  if not uri then
    return nil
  end
  if type(uri) == 'userdata' then
    local ok, file_path = pcall(function()
      return uri.file_path
    end)
    if ok and file_path and file_path ~= '' then
      return file_path
    end
  end
  local s = tostring(uri)
  if s == '' then
    return nil
  end
  if s:sub(1, 7) == 'file://' then
    local rest = s:sub(8)
    local path = rest
    if rest:sub(1, 1) ~= '/' then
      local slash = rest:find('/')
      if slash then
        path = rest:sub(slash)
      end
    end
    path = percent_decode(path)
    if path and path:match('^/[A-Za-z]:/') then
      path = path:sub(2)
    end
    return path
  end
  return s
end

local function split_lines(s)
  local out = {}
  if type(s) ~= 'string' or s == '' then
    return out
  end
  for line in (s .. '\n'):gmatch('([^\n]*)\n') do
    if line ~= '' then
      table.insert(out, line)
    end
  end
  return out
end

local function last_n(items, n)
  local out = {}
  n = tonumber(n) or 5
  local start = math.max(1, #items - n + 1)
  for i = start, #items do
    table.insert(out, items[i])
  end
  return out
end

local function rect_right(rect)
  return (rect.left or 0) + (rect.width or 0)
end

local function rect_bottom(rect)
  return (rect.top or 0) + (rect.height or 0)
end

local function bounds_for(items)
  local left, top, right, bottom
  for _, item in ipairs(items) do
    local r = item.rect or { left = 0, top = 0, width = 1, height = 1 }
    left = left and math.min(left, r.left) or r.left
    top = top and math.min(top, r.top) or r.top
    right = right and math.max(right, rect_right(r)) or rect_right(r)
    bottom = bottom and math.max(bottom, rect_bottom(r)) or rect_bottom(r)
  end
  return {
    left = left or 0,
    top = top or 0,
    width = math.max(1, (right or 1) - (left or 0)),
    height = math.max(1, (bottom or 1) - (top or 0)),
  }
end

local function copy_leaf(pane)
  return {
    kind = 'pane',
    pane_id = pane.pane_id,
    index = pane.index,
    is_active = pane.is_active,
    is_zoomed = pane.is_zoomed,
    title = pane.title,
    domain = pane.domain,
    cwd = pane.cwd,
    foreground_process = pane.foreground_process,
    history = pane.history or {},
    pane_commands = pane.pane_commands or {},
    history_context = pane.history_context,
    rect = pane.rect,
  }
end

local function candidate_coords(panes, orientation, bound)
  local seen = {}
  local coords = {}
  local min_coord
  local max_coord
  if orientation == 'vertical' then
    min_coord = bound.left
    max_coord = bound.left + bound.width
    for _, pane in ipairs(panes) do
      seen[pane.rect.left] = true
      seen[rect_right(pane.rect)] = true
    end
  else
    min_coord = bound.top
    max_coord = bound.top + bound.height
    for _, pane in ipairs(panes) do
      seen[pane.rect.top] = true
      seen[rect_bottom(pane.rect)] = true
    end
  end
  for coord in pairs(seen) do
    if coord > min_coord and coord < max_coord then
      table.insert(coords, coord)
    end
  end
  table.sort(coords)
  return coords
end

local function split_panes_at(panes, orientation, coord)
  local first = {}
  local second = {}
  for _, pane in ipairs(panes) do
    local r = pane.rect
    if orientation == 'vertical' then
      if r.left < coord and rect_right(r) > coord then
        return nil
      elseif rect_right(r) <= coord then
        table.insert(first, pane)
      else
        table.insert(second, pane)
      end
    else
      if r.top < coord and rect_bottom(r) > coord then
        return nil
      elseif rect_bottom(r) <= coord then
        table.insert(first, pane)
      else
        table.insert(second, pane)
      end
    end
  end
  if #first == 0 or #second == 0 then
    return nil
  end
  return first, second
end

local function best_split(panes, bound)
  local best
  for _, orientation in ipairs({ 'vertical', 'horizontal' }) do
    for _, coord in ipairs(candidate_coords(panes, orientation, bound)) do
      local first, second = split_panes_at(panes, orientation, coord)
      if first then
        local total = orientation == 'vertical' and bound.width or bound.height
        local second_size
        if orientation == 'vertical' then
          second_size = (bound.left + bound.width) - coord
        else
          second_size = (bound.top + bound.height) - coord
        end
        local ratio = total > 0 and second_size / total or 0.5
        ratio = math.max(0.05, math.min(0.95, ratio))
        local imbalance = math.abs(#first - #second)
        local score = imbalance * 10 + math.abs(ratio - 0.5)
        if not best or score < best.score then
          best = {
            direction = orientation == 'vertical' and 'Right' or 'Bottom',
            ratio = ratio,
            first = first,
            second = second,
            score = score,
          }
        end
      end
    end
  end
  return best
end

local function fallback_tree(panes)
  table.sort(panes, function(a, b)
    if a.rect.top == b.rect.top then
      return a.rect.left < b.rect.left
    end
    return a.rect.top < b.rect.top
  end)
  local root = copy_leaf(panes[1])
  for i = 2, #panes do
    local second = copy_leaf(panes[i])
    root = {
      kind = 'split',
      direction = 'Bottom',
      ratio = 1 / i,
      rect = bounds_for({ root, second }),
      first = root,
      second = second,
      fallback = true,
    }
  end
  return root
end

local function build_tree(panes)
  if #panes == 0 then
    return nil
  end
  if #panes == 1 then
    return copy_leaf(panes[1])
  end
  local bound = bounds_for(panes)
  local split = best_split(panes, bound)
  if not split then
    return fallback_tree(panes)
  end
  return {
    kind = 'split',
    direction = split.direction,
    ratio = split.ratio,
    rect = bound,
    first = build_tree(split.first),
    second = build_tree(split.second),
  }
end

local function first_leaf(node)
  if not node then
    return nil
  end
  if node.kind == 'pane' then
    return node
  end
  return first_leaf(node.first) or first_leaf(node.second)
end

local function count_leaves(node)
  if not node then
    return 0
  end
  if node.kind == 'pane' then
    return 1
  end
  return count_leaves(node.first) + count_leaves(node.second)
end

local function pane_foreground_name(pane)
  return safe(nil, function()
    return pane:get_foreground_process_name()
  end)
end

local function snapshot_pane(info, opts, ctx)
  local pane = info.pane
  local cwd_uri = safe(nil, function()
    return pane:get_current_working_dir()
  end)
  local vars = safe({}, function()
    return pane:get_user_vars()
  end) or {}
  local history = last_n(split_lines(vars[opts.history_var]), opts.history_limit)
  local pane_commands = last_n(split_lines(vars[opts.pane_commands_var]), opts.history_limit)
  local history_kind = vars[opts.history_var .. '_KIND'] or 'shell_up_history'
  local pane_id = safe(nil, function()
    return pane:pane_id()
  end)
  local pane_index = info.index or info.pane_index or ctx.pane_ordinal
  local slot = string.format('w%d-t%d-p%d', ctx.window_index or 1, ctx.tab_index or 1, pane_index or ctx.pane_ordinal or 1)

  return {
    kind = 'pane',
    pane_id = pane_id,
    index = pane_index,
    is_active = info.is_active and true or false,
    is_zoomed = info.is_zoomed and true or false,
    title = safe('', function()
      return pane:get_title()
    end),
    domain = safe('', function()
      return pane:get_domain_name()
    end),
    cwd = cwd_uri_to_path(cwd_uri),
    cwd_uri = cwd_uri and tostring(cwd_uri) or nil,
    foreground_process = pane_foreground_name(pane),
    -- history is the shell-native history snapshot: what this shell exposes to
    -- normal Up Arrow navigation. pane_commands is separate and records the
    -- commands observed as executed in this WezTerm pane.
    history = history,
    pane_commands = pane_commands,
    history_context = {
      source = history_kind,
      history_var = opts.history_var,
      pane_commands_var = opts.pane_commands_var,
      slot = slot,
      window_index = ctx.window_index,
      window_id = ctx.window_id,
      workspace = ctx.workspace,
      tab_index = ctx.tab_index,
      tab_id = ctx.tab_id,
      pane_index = pane_index,
      pane_id = pane_id,
    },
    rect = {
      left = info.left or 0,
      top = info.top or 0,
      width = info.width or 1,
      height = info.height or 1,
    },
  }
end

local function snapshot_tab(tab_info, opts, ctx)
  local tab = tab_info.tab
  local tab_id = safe(nil, function()
    return tab:tab_id()
  end)
  local tab_index = (tab_info.index or 0) + 1
  local panes_info = tab:panes_with_info()
  local panes = {}
  for ordinal, info in ipairs(panes_info) do
    table.insert(panes, snapshot_pane(info, opts, {
      window_index = ctx.window_index,
      window_id = ctx.window_id,
      workspace = ctx.workspace,
      tab_index = tab_index,
      tab_id = tab_id,
      pane_ordinal = ordinal,
    }))
  end
  table.sort(panes, function(a, b)
    return (a.index or 0) < (b.index or 0)
  end)
  local layout = build_tree(panes)
  local rect = layout and layout.rect or { left = 0, top = 0, width = 80, height = 24 }
  return {
    kind = 'tab',
    index = tab_index,
    tab_id = tab_id,
    is_active = tab_info.is_active and true or false,
    title = safe('', function()
      return tab:get_title()
    end),
    width = rect.width,
    height = rect.height,
    layout = layout,
    pane_count = #panes,
  }
end

local function snapshot_window(mux_window, opts, window_index, active_window_id)
  local window_id = safe(nil, function()
    return mux_window:window_id()
  end)
  local workspace = safe(nil, function()
    return mux_window:get_workspace()
  end)
  local tabs_info = mux_window:tabs_with_info()
  local tabs = {}
  for _, tab_info in ipairs(tabs_info) do
    table.insert(tabs, snapshot_tab(tab_info, opts, {
      window_index = window_index,
      window_id = window_id,
      workspace = workspace,
    }))
  end
  local active_tab_index = 0
  for i, tab in ipairs(tabs) do
    if tab.is_active then
      active_tab_index = i - 1
      break
    end
  end
  return {
    kind = 'window',
    index = window_index,
    window_id = window_id,
    is_active = window_id ~= nil and active_window_id ~= nil and window_id == active_window_id,
    title = safe('', function()
      return mux_window:get_title()
    end),
    workspace = workspace,
    active_tab_index = active_tab_index,
    tabs = tabs,
  }
end

local function selected_mux_windows(gui_window, opts)
  local current_mux_window = gui_window:mux_window()
  local current_window_id = safe(nil, function()
    return current_mux_window:window_id()
  end)

  if opts.scope == 'current_window' or opts.scope == 'active_window' then
    return { current_mux_window }, current_window_id
  end

  local all = safe({}, function()
    return mux.all_windows()
  end) or {}

  if opts.scope == 'all_windows' then
    return all, current_window_id
  end

  local active_workspace = safe(nil, function()
    return current_mux_window:get_workspace()
  end) or safe(nil, function()
    return mux.get_active_workspace()
  end)

  local selected = {}
  for _, mux_window in ipairs(all) do
    local workspace = safe(nil, function()
      return mux_window:get_workspace()
    end)
    if workspace == active_workspace then
      table.insert(selected, mux_window)
    end
  end
  if #selected == 0 then
    selected = { current_mux_window }
  end
  return selected, current_window_id
end

function M.capture_session(window, opts)
  opts = merge_opts(opts)
  local mux_windows, active_window_id = selected_mux_windows(window, opts)
  local windows = {}
  local active_window_index = 0
  for i, mux_window in ipairs(mux_windows) do
    local win = snapshot_window(mux_window, opts, i, active_window_id)
    table.insert(windows, win)
    if win.is_active then
      active_window_index = i - 1
    end
  end
  return {
    schema = 'wezterm-session-recall.v1',
    created_at = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    history_semantics = 'WEZ_RECALL_HISTORY is emitted per pane from the native shell history that Up Arrow traverses at the last prompt',
    scope = opts.scope,
    active_window_index = active_window_index,
    history_model = 'pane-classified-native-shell-history',
    windows = windows,
  }
end

-- Backwards-compatible single-window capture name.
function M.capture(window, opts)
  return M.capture_session(window, opts)
end

local function summarize_state(state)
  local window_count = 0
  local tab_count = 0
  local pane_count = 0
  local windows = state.windows
  if type(windows) ~= 'table' and state.tabs then
    windows = { { tabs = state.tabs } }
  end
  for _, win in ipairs(windows or {}) do
    window_count = window_count + 1
    for _, tab in ipairs(win.tabs or {}) do
      tab_count = tab_count + 1
      pane_count = pane_count + count_leaves(tab.layout)
    end
  end
  return window_count, tab_count, pane_count
end

function M.save(window, pane, opts)
  opts = merge_opts(opts)
  local ok, state_or_err = pcall(function()
    return M.capture_session(window, opts)
  end)
  if not ok then
    notify(window, opts, 'save failed', state_or_err)
    return false, state_or_err
  end
  local encoded = wezterm.json_encode(state_or_err)
  local wrote, err = write_file(opts.save_file, encoded)
  if not wrote then
    notify(window, opts, 'save failed', err)
    return false, err
  end
  local window_count, tab_count, pane_count = summarize_state(state_or_err)
  notify(window, opts, 'saved', string.format('%d windows / %d tabs / %d panes -> %s', window_count, tab_count, pane_count, opts.save_file))
  return true
end

-- Backwards-compatible name retained for existing configs.
function M.save_current_window(window, pane, opts)
  return M.save(window, pane, opts)
end

local function sanitize_slot(slot)
  slot = tostring(slot or 'pane')
  return (slot:gsub('[^A-Za-z0-9_.:-]', '_'))
end

local function merge_env(base, overlay)
  local out = {}
  if type(base) == 'table' then
    for k, v in pairs(base) do
      out[k] = v
    end
  end
  if type(overlay) == 'table' then
    for k, v in pairs(overlay) do
      out[k] = v
    end
  end
  return out
end

local function history_payload(history, opts)
  local backend = opts.restore_history_backend or opts.history_replay_mode or 'standard'
  if not opts.restore_history or backend == 'off' or not history or #history == 0 then
    return nil, 0
  end
  local lines = {}
  for _, cmd in ipairs(last_n(history, opts.history_limit)) do
    cmd = tostring(cmd):gsub('\r', ''):gsub('\n', ' ; ')
    if cmd ~= '' then
      table.insert(lines, cmd)
    end
  end
  if #lines == 0 then
    return nil, 0
  end
  return table.concat(lines, '\n'), #lines
end

local function slot_for_leaf(leaf, fallback)
  if leaf and leaf.history_context and leaf.history_context.slot then
    return leaf.history_context.slot
  end
  return fallback or 'pane'
end

-- pane_commands is purely per-pane (preexec-tracked); history (fc snapshot) contains
-- shared HISTFILE entries that make all panes look identical. Prefer pane_commands.
local function restore_source_for_leaf(leaf)
  if leaf and leaf.pane_commands and #leaf.pane_commands > 0 then
    return leaf.pane_commands
  end
  return leaf and leaf.history
end

local function resolved_backend(opts)
  local backend = opts.restore_history_backend or opts.history_replay_mode or 'standard'
  if backend == 'global_overlay' then
    return 'standard'
  elseif backend == 'private_overlay' then
    return 'private'
  end
  return tostring(backend)
end

-- User-private runtime dir for the replay handoff files. Deliberately NOT
-- under /tmp: a world-writable parent would let other local users pre-create
-- the directory or seed replay files into someone else's Up-arrow history.
-- Must stay in sync with WEZ_RECALL_RUNTIME_DIR in the shell hooks.
local function replay_dir()
  local override = os.getenv('WEZ_RECALL_RUNTIME_DIR')
  if override and override ~= '' then
    return (override:gsub('/+$', ''))
  end
  return get_home() .. '/.local/state/wezterm-session-recall/runtime'
end

local function ensure_replay_dir()
  local dir = replay_dir()
  os.execute('mkdir -p -m 700 "' .. dir .. '" && chmod 700 "' .. dir .. '" 2>/dev/null')
  return dir
end

local function clear_replay_files()
  os.execute('rm -f "' .. replay_dir() .. '"/replay-*.txt 2>/dev/null')
end

-- WezTerm's mux spawn/split APIs silently drop set_environment_variables on
-- some versions (observed on 20240203), so env delivery cannot be relied on.
-- Instead the payload is written to a file keyed by the new pane's id; the
-- shell hook picks it up on precmd via $WEZTERM_PANE and deletes it.
local function write_replay_file(pane, leaf, opts)
  local payload = history_payload(restore_source_for_leaf(leaf), opts)
  if not payload then
    return
  end
  local pane_id = safe(nil, function()
    return pane:pane_id()
  end)
  if not pane_id then
    return
  end
  local dir = ensure_replay_dir()
  local path = string.format('%s/replay-%d.txt', dir, pane_id)
  local f = io.open(path, 'w')
  if not f then
    wezterm.log_error('[session_recall] cannot write replay file: ' .. path)
    return
  end
  f:write('wez-layout-replay v1\n')
  f:write('created=' .. tostring(os.time()) .. '\n')
  f:write('slot=' .. sanitize_slot(slot_for_leaf(leaf)) .. '\n')
  f:write('backend=' .. resolved_backend(opts) .. '\n')
  f:write('--\n')
  f:write(payload .. '\n')
  f:close()
  os.execute('chmod 600 "' .. path .. '" 2>/dev/null')
end

local function spawn_spec_for_leaf(leaf, opts, slot)
  local spec = {}
  if leaf and leaf.cwd and leaf.cwd ~= '' then
    spec.cwd = leaf.cwd
  end
  if opts.spawn_args then
    spec.args = opts.spawn_args
  end
  if opts.restore_domains and leaf and leaf.domain and leaf.domain ~= '' then
    spec.domain = { DomainName = leaf.domain }
  end

  local payload, count = history_payload(restore_source_for_leaf(leaf), opts)
  local env = {}
  if payload then
    env.WEZ_RECALL_RESTORE_SLOT = sanitize_slot(slot_for_leaf(leaf, slot))
    env.WEZ_RECALL_REPLAY_B64 = base64_encode(payload)
    env.WEZ_RECALL_REPLAY_COUNT = tostring(count or 0)
    local backend = opts.restore_history_backend or opts.history_replay_mode or 'standard'
    if backend == 'global_overlay' then
      backend = 'standard'
    elseif backend == 'private_overlay' then
      backend = 'private'
    end
    -- The shell hook resolves the mode from WEZ_RECALL_RESTORE_BACKEND first
    -- (it defaults that variable itself), so it must be set explicitly here;
    -- passing only WEZ_RECALL_REPLAY_MODE would always resolve to standard.
    env.WEZ_RECALL_RESTORE_BACKEND = tostring(backend)
    if backend == 'standard' then
      env.WEZ_RECALL_REPLAY_MODE = 'global_overlay'
    elseif backend == 'private' then
      env.WEZ_RECALL_REPLAY_MODE = 'private_overlay'
    else
      env.WEZ_RECALL_REPLAY_MODE = tostring(backend)
    end
    env.WEZ_RECALL_HISTORY_MAX = tostring(opts.history_limit or 5)
  end
  if opts.set_environment_variables then
    env = merge_env(opts.set_environment_variables, env)
  end
  if next(env) ~= nil then
    spec.set_environment_variables = env
  end
  return spec
end

local function apply_leaf_to_pane(pane, leaf, opts, ctx)
  if not pane or not leaf then
    return
  end
  write_replay_file(pane, leaf, opts)
  if leaf.is_active then
    ctx.active_pane = pane
  end
end

local function restore_tree_into_pane(node, pane, opts, ctx, slot_prefix)
  if not node or not pane then
    return
  end
  if node.kind == 'pane' then
    apply_leaf_to_pane(pane, node, opts, ctx)
    return
  end
  local second_leaf = first_leaf(node.second)
  local second_slot = slot_prefix .. 'b'
  local spec = spawn_spec_for_leaf(second_leaf, opts, second_slot)
  spec.direction = node.direction or 'Right'
  spec.size = node.ratio or 0.5
  local ok, new_pane_or_err = pcall(function()
    return pane:split(spec)
  end)
  if not ok or not new_pane_or_err then
    wezterm.log_error('[session_recall] pane split failed: ' .. tostring(new_pane_or_err))
    return
  end
  restore_tree_into_pane(node.first, pane, opts, ctx, slot_prefix .. 'a')
  restore_tree_into_pane(node.second, new_pane_or_err, opts, ctx, second_slot)
end

local function restore_tab(mux_window, tab_data, existing_tab, existing_pane, opts, window_index, tab_index)
  local tab, pane
  if existing_tab and existing_pane then
    tab, pane = existing_tab, existing_pane
  else
    local leaf = first_leaf(tab_data.layout) or {}
    local spec = spawn_spec_for_leaf(leaf, opts, string.format('w%d-t%d-pa', window_index, tab_index))
    tab, pane = mux_window:spawn_tab(spec)
  end
  if tab_data.title and tab_data.title ~= '' then
    pcall(function()
      tab:set_title(tab_data.title)
    end)
  end
  local ctx = {}
  restore_tree_into_pane(tab_data.layout, pane, opts, ctx, string.format('w%d-t%d-p', window_index, tab_index))
  if ctx.active_pane then
    pcall(function()
      ctx.active_pane:activate()
    end)
  end
  if tab_data.layout and tab_data.layout.is_zoomed then
    pcall(function()
      tab:set_zoomed(true)
    end)
  end
  return tab, ctx
end

local function restore_one_window(window_data, opts, window_index)
  if not window_data.tabs or #window_data.tabs == 0 then
    return nil, 'no tabs'
  end

  local first_tab = window_data.tabs[1]
  local first_leaf_data = first_leaf(first_tab.layout) or {}
  local spec = spawn_spec_for_leaf(first_leaf_data, opts, string.format('w%d-t1-pa', window_index))
  if window_data.workspace and window_data.workspace ~= '' then
    spec.workspace = window_data.workspace
  end
  if first_tab.width and first_tab.height then
    spec.width = first_tab.width
    spec.height = first_tab.height
  end

  local new_tab, new_pane, new_window = mux.spawn_window(spec)
  if window_data.title and window_data.title ~= '' then
    pcall(function()
      new_window:set_title(window_data.title)
    end)
  end

  local restored_tabs = {}
  local active_pane_to_focus
  for i, tab_data in ipairs(window_data.tabs) do
    local tab, ctx
    if i == 1 then
      tab, ctx = restore_tab(new_window, tab_data, new_tab, new_pane, opts, window_index, i)
    else
      tab, ctx = restore_tab(new_window, tab_data, nil, nil, opts, window_index, i)
    end
    restored_tabs[i] = tab
    if ctx and ctx.active_pane then
      active_pane_to_focus = ctx.active_pane
    end
  end

  local active_index = tonumber(window_data.active_tab_index or 0) + 1
  if restored_tabs[active_index] then
    pcall(function()
      restored_tabs[active_index]:activate()
    end)
  end
  if active_pane_to_focus then
    pcall(function()
      active_pane_to_focus:activate()
    end)
  end
  return new_window, nil
end

local function normalize_state(state)
  if state.windows then
    return state
  end
  if state.tabs then
    return {
      schema = 'wezterm-session-recall.v1',
      created_at = state.created_at,
      scope = 'current_window',
      active_window_index = 0,
      history_model = state.history_model or 'pane-classified-command-ring',
      windows = {
        {
          kind = 'window',
          index = 1,
          workspace = state.workspace,
          active_tab_index = state.active_tab_index,
          tabs = state.tabs,
        },
      },
    }
  end
  return state
end

function M.restore(window, pane, opts)
  opts = merge_opts(opts)
  local content, err = read_file(opts.save_file)
  if not content then
    notify(window, opts, 'restore failed', 'cannot read ' .. opts.save_file .. ': ' .. tostring(err))
    return false, err
  end
  local ok, state = pcall(function()
    return wezterm.json_parse(content)
  end)
  if not ok or type(state) ~= 'table' then
    notify(window, opts, 'restore failed', 'invalid JSON')
    return false, 'invalid JSON'
  end

  local supported = {
    ['layout-resurrect.v1'] = true,
    ['layout-resurrect.v2'] = true,
    ['layout-resurrect.v3'] = true,
    ['layout-resurrect.v4'] = true,
    ['layout-resurrect.v5'] = true,
    ['wezterm-session-recall.v1'] = true,
  }
  if not supported[state.schema] then
    notify(window, opts, 'restore failed', 'unsupported schema: ' .. tostring(state.schema))
    return false, 'unsupported schema'
  end

  state = normalize_state(state)
  if not state.windows or #state.windows == 0 then
    notify(window, opts, 'restore failed', 'no windows in state')
    return false, 'no windows'
  end

  clear_replay_files()

  local restored_windows = {}
  for i, window_data in ipairs(state.windows) do
    local new_window, restore_err = restore_one_window(window_data, opts, i)
    if new_window then
      restored_windows[i] = new_window
    else
      wezterm.log_error('[session_recall] failed to restore window #' .. tostring(i) .. ': ' .. tostring(restore_err))
    end
  end

  local active_window_index = tonumber(state.active_window_index or 0) + 1
  local active_mux_window = restored_windows[active_window_index]
  if active_mux_window then
    local gui_window = safe(nil, function()
      return active_mux_window:gui_window()
    end)
    if gui_window then
      pcall(function()
        gui_window:focus()
      end)
    end
  end

  notify(window, opts, 'restored', string.format('%d windows from %s', #restored_windows, opts.save_file))
  return true
end

function M.save_action(opts)
  return wezterm.action_callback(function(window, pane)
    M.save_current_window(window, pane, opts)
  end)
end

function M.restore_action(opts)
  return wezterm.action_callback(function(window, pane)
    M.restore(window, pane, opts)
  end)
end

function M.save_and_quit_action(opts)
  return wezterm.action_callback(function(window, pane)
    if M.save_current_window(window, pane, opts) then
      window:perform_action(act.QuitApplication, pane)
    end
  end)
end

-- Allow save/restore to be triggered from outside the GUI (tests, scripts):
--   printf '\027]1337;SetUserVar=WEZ_RECALL_TRIGGER=%s\007' "$(printf restore | base64)"
-- Gated behind enable_external_trigger (default off) because any process that
-- can write to a pane's output stream could emit this sequence.
wezterm.on('user-var-changed', function(window, pane, name, value)
  if name ~= 'WEZ_RECALL_TRIGGER' then
    return
  end
  local opts = merge_opts(M.__applied_opts)
  if not opts.enable_external_trigger then
    wezterm.log_warn('[session_recall] WEZ_RECALL_TRIGGER ignored: enable_external_trigger is off')
    return
  end
  if value == 'restore' then
    M.restore(window, pane, M.__applied_opts)
  elseif value == 'save' then
    M.save(window, pane, M.__applied_opts)
  end
end)

function M.apply_to_config(config, opts)
  M.__applied_opts = opts
  opts = merge_opts(opts)
  if opts.default_keybindings ~= false then
    config.keys = config.keys or {}
    if opts.keys.save then
      table.insert(config.keys, { key = opts.keys.save.key, mods = opts.keys.save.mods, action = M.save_action(opts) })
    end
    if opts.keys.restore then
      table.insert(config.keys, { key = opts.keys.restore.key, mods = opts.keys.restore.mods, action = M.restore_action(opts) })
    end
    if opts.keys.save_and_quit then
      table.insert(config.keys, { key = opts.keys.save_and_quit.key, mods = opts.keys.save_and_quit.mods, action = M.save_and_quit_action(opts) })
    end
  end
  return config
end

return M
