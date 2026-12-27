-- Report this maki instance to Herdr: lifecycle state, session identity, the
-- resume command, and the session title for the sidebar. Loaded from init.lua.
-- Does nothing outside a Herdr pane.
--
-- Herdr has no bundled maki integration, so this plugin is the integration.
-- It uses the documented protocol, in two separate calls that never share
-- authority:
--   herdr pane report-agent <pane> --source maki-herdr ...
--     --agent-session-id <id> -- maki --resume <id>
--   herdr pane report-metadata <pane> --source maki-herdr-title
--     --applies-to-source maki-herdr --title <title> --token session=<title>

local uv = maki.uv
local fn = maki.fn

-- Must stay stable and unique, and must not start with "herdr:".
local SOURCE = "maki-herdr"
local TITLE_SOURCE = "maki-herdr-title"
local AGENT = "maki"

local STATE = {
  working = "working",
  needs_input = "blocked",
  idle = "idle",
  -- Nothing runs a stored session, but maki can open it from this pane and
  -- the user is not waiting on it: idle, never blocked.
  stored = "idle",
}

local RETRY_MS = 500
local MAX_RETRIES = 3
local STARTUP_MS = 1500
local STARTUP_TRIES = 5
-- Herdr caps presentation text at 80 characters and trims it. Capping here
-- keeps the cached title equal to what herdr stores, so the next diff is real.
local TITLE_MAX = 80
-- maki's placeholder title for a session with no name yet (DEFAULT_TITLE in
-- maki-storage and in maki-session-bar). The maki-session-bar plugin hides it
-- from the bar and the window title, so herdr clears its title and `session`
-- token for it too.
local DEFAULT_TITLE = "New session"

-- Herdr restores a pane by spawning the configured shell, which here is maki
-- itself, and typing the saved resume command into its terminal. No shell runs
-- that line, so the characters land in the chat input; the plugin recognizes
-- them there and opens the session itself. The line is the resume command herdr
-- saves, which is why the report below hands it this exact shape.
local RESTORE_MARKER = "maki-herdr-resume"
local RESTORE_FLAG = "--herdr-restore"
local RESTORE_PREFIX = RESTORE_MARKER .. " " .. RESTORE_FLAG .. " "

-- Session ids and the two words above only spell [A-Za-z0-9_.-], and the line
-- must be the whole of the composer: anything the user added is not a restore.
-- Herdr sends the line with a carriage return, which lands in the composer as a
-- newline, so trailing whitespace is part of the line and not part of the id.
local function restore_target(text)
  if type(text) ~= "string" then
    return nil
  end
  text = text:gsub("%s+$", "")
  if text:sub(1, #RESTORE_PREFIX) ~= RESTORE_PREFIX then
    return nil
  end
  local sid = text:sub(#RESTORE_PREFIX + 1)
  if sid == "" or sid:find("[^%w_.-]") then
    return nil
  end
  return sid
end

local function state_for(status)
  return STATE[status]
end

-- Herdr ignores a report whose sequence is not higher than the last one it
-- accepted for that source, so seed from the wall clock in milliseconds and
-- never go backwards. Seconds would let a maki restart in the same second
-- reuse a sequence that herdr silently ignores.
local function wall_ms()
  local sec, usec = uv.gettimeofday()
  return sec * 1000 + math.floor(usec / 1000)
end

local function next_seq(prev, now)
  return math.max((prev or 0) + 1, now or wall_ms())
end

local function same_report(last, sid, state)
  return last ~= nil and last.sid == sid and last.state == state
end

-- Surrounding blanks and control characters would make herdr's stored value
-- differ from the cached one, so normalize before reporting. Herdr trims
-- Unicode whitespace and filters Unicode control characters; Lua's %s and %c
-- cover only ASCII, so the common non-ASCII whitespace is handled here too.
local function utf8_char_at(s, i)
  local b = s:byte(i)
  local size = b >= 0xF0 and 4 or b >= 0xE0 and 3 or b >= 0xC0 and 2 or 1
  return s:sub(i, i + size - 1), size
end

local function is_unicode_space(ch)
  if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "\v" or ch == "\f" then
    return true
  end
  if ch == "\194\160" or ch == "\225\154\128" or ch == "\226\129\159" or ch == "\227\128\128" then
    return true
  end
  if ch:sub(1, 2) == "\226\128" then
    local b = ch:byte(3)
    return b ~= nil and ((b >= 0x80 and b <= 0x8A) or b == 0xA8 or b == 0xA9 or b == 0xAF)
  end
  return false
end

local function trim_space(s)
  local first, last = 1, #s
  while first <= last do
    local ch, size = utf8_char_at(s, first)
    if not is_unicode_space(ch) then
      break
    end
    first = first + size
  end
  local stop = last
  while stop >= first do
    local i = stop
    while i > first and s:byte(i) >= 0x80 and s:byte(i) < 0xC0 do
      i = i - 1
    end
    local ch, size = utf8_char_at(s, i)
    if i + size - 1 ~= stop or not is_unicode_space(ch) then
      break
    end
    stop = i - 1
  end
  return s:sub(first, stop)
end

local function normalize_title(title)
  if type(title) ~= "string" then
    return nil
  end
  title = title:gsub("%c", " "):gsub("\194[\128-\159]", " ")
  title = trim_space(title)
  if title == "" then
    return nil
  end
  if #title > TITLE_MAX then
    -- Herdr counts characters, not bytes. Cut after TITLE_MAX UTF-8
    -- characters so a multibyte title keeps up to 80 whole characters in herdr.
    local chars, i = 0, 1
    while i <= #title do
      if chars == TITLE_MAX then
        title = trim_space(title:sub(1, i - 1))
        return title ~= "" and title or nil
      end
      local b = title:byte(i)
      local size = b >= 0xF0 and 4 or b >= 0xE0 and 3 or b >= 0xC0 and 2 or 1
      i = i + size
      chars = chars + 1
    end
  end
  return title
end

local function display_title(title)
  title = normalize_title(title)
  if title == DEFAULT_TITLE then
    return nil
  end
  return title
end

-- Normalized titles and directory names hold no control characters, so NUL
-- marks an absent value and SOH cannot appear in either one.
local function title_key(title, dir)
  return (title or "\0") .. "\1" .. (dir or "\0")
end

local function report_argv(bin, pane, sid, state, seq)
  return {
    bin,
    "pane",
    "report-agent",
    pane,
    "--source",
    SOURCE,
    "--agent",
    AGENT,
    "--state",
    state,
    "--seq",
    tostring(seq),
    "--agent-session-id",
    sid,
    -- Herdr types this line into the pane's terminal on restore. maki reads it
    -- from the chat input, but a shell could still run it, so the first word is
    -- a real script on PATH and never a path. The session carries its own
    -- directory, so the line does not need `cwd`: opening a session adopts the
    -- directory it was saved in.
    "--",
    RESTORE_MARKER,
    RESTORE_FLAG,
    sid,
  }
end

local function metadata_argv(bin, pane, title, seq, dir)
  local argv = {
    bin,
    "pane",
    "report-metadata",
    pane,
    "--source",
    TITLE_SOURCE,
    "--agent",
    AGENT,
    "--applies-to-source",
    SOURCE,
    "--seq",
    tostring(seq),
    -- Clears the parenthesized agent name earlier versions reported.
    "--clear-display-agent",
  }
  if title then
    argv[#argv + 1] = "--title"
    argv[#argv + 1] = title
    -- The sidebar row renders this as $session.
    argv[#argv + 1] = "--token"
    argv[#argv + 1] = "session=" .. title
  else
    -- Metadata is not restored after a herdr restart and a stale title
    -- outlives the session, so an empty title clears instead of staying.
    argv[#argv + 1] = "--clear-title"
    argv[#argv + 1] = "--clear-token"
    argv[#argv + 1] = "session"
  end
  if dir then
    -- The sidebar row renders this as $dir: the session's directory name.
    argv[#argv + 1] = "--token"
    argv[#argv + 1] = "dir=" .. dir
  else
    argv[#argv + 1] = "--clear-token"
    argv[#argv + 1] = "dir"
  end
  return argv
end

-- Last path component, or nil for a root path or a missing value.
local function dir_name(cwd)
  if type(cwd) ~= "string" or cwd == "" then
    return nil
  end
  local name = cwd:match("([^/]+)/*$")
  if not name or name == "" then
    return nil
  end
  return name
end

local M = {
  _test = {
    state_for = state_for,
    next_seq = next_seq,
    same_report = same_report,
    normalize_title = normalize_title,
    display_title = display_title,
    title_key = title_key,
    report_argv = report_argv,
    metadata_argv = metadata_argv,
    restore_target = restore_target,
    RESTORE_PREFIX = RESTORE_PREFIX,
  },
}


local bin = uv.os_getenv("HERDR_BIN_PATH")
local pane = uv.os_getenv("HERDR_PANE_ID")

if uv.os_getenv("HERDR_ENV") ~= "1" or not bin or not pane or pane == "" then
  return M
end
-- Binaries are not probed with maki.fn.executable: that costs the fs_read
-- permission, and a jobstart that cannot spawn answers with nil and a reason.

local function warn(msg)
  maki.log.warn("herdr_bridge: " .. tostring(msg))
end

local function spawn(argv, on_exit)
  local id, err = fn.jobstart(argv, {
    scope = "plugin",
    stdout = false,
    stderr = false,
    on_exit = on_exit,
  })
  if not id then
    warn(err)
    return nil
  end
  return id
end

-- Lifecycle authority. Herdr keeps one agent per pane, so what it last
-- accepted for this pane is one (session, state) pair, not one per session.
local sent = nil
local active = nil
local in_flight = false
local queued = nil
local retries = 0
local retry_pending = false
local state_seq = 0
local state_gen = 0

-- Display only, its own source and its own sequence.
local title_sent = false
local last_title = nil
local title_seq = 0

local pump
local schedule_resync

local function launch(item)
  state_seq = next_seq(state_seq)
  in_flight = true
  active = item
  local argv = report_argv(bin, pane, item.sid, item.state, state_seq)
  local id = spawn(argv, function(_, code)
    in_flight = false
    active = nil
    if code == 0 then
      sent = item
      retries = 0
    else
      -- Nothing reached herdr. Forget the report, or the same state would
      -- be deduplicated away and the pane would keep the older one.
      sent = nil
      warn(string.format("report-agent exited %d", code))
      schedule_resync()
    end
    pump()
  end)
  if not id then
    in_flight = false
    active = nil
    sent = nil
    schedule_resync()
  end
end

pump = function()
  if in_flight or not queued then
    return
  end
  local item = queued
  queued = nil
  if same_report(sent, item.sid, item.state) then
    return
  end
  launch(item)
end

local function send_state(sid, state)
  if not sid or not state then
    return
  end
  -- Keep at most one report in flight and one waiting: herdr only needs the
  -- latest state, and a transition storm must not spawn a process per frame.
  -- While a report is in flight, it, not the last accepted one, is what the
  -- next state has to differ from.
  local baseline = in_flight and active or sent
  if same_report(baseline, sid, state) or same_report(queued, sid, state) then
    return
  end
  queued = { sid = sid, state = state }
  pump()
end

-- Display only. Its own source and its own sequence, so a title report can
-- never change lifecycle authority.
local function send_title(title, dir)
  title = display_title(title)
  dir = normalize_title(dir)
  local key = title_key(title, dir)
  if title_sent and key == last_title then
    return
  end
  title_sent = true
  last_title = key
  title_seq = next_seq(title_seq)
  local id = spawn(metadata_argv(bin, pane, title, title_seq, dir), function(_, code)
    if code == 0 then
      retries = 0
      return
    end
    -- Herdr refused the report or the CLI failed. Forget the title only if no
    -- newer one replaced it, so the retry resends it with a fresh sequence.
    if last_title == key then
      title_sent = false
      last_title = nil
    end
    warn(string.format("report-metadata exited %d", code))
    schedule_resync()
  end)
  if not id then
    -- Nothing reached herdr: report the same title again after a retry.
    title_sent = false
    last_title = nil
    schedule_resync()
  end
end

-- A sync runs from autocmd callbacks and deferred timers, which can overlap at
-- maki.session.read() and resume out of order. Only the newest one publishes.
local sync_gen = 0

-- The resume command rides on the state report, and herdr holds it only while
-- this source holds the pane, so a focus change must report both.
local function sync_focused()
  sync_gen = sync_gen + 1
  local gen = sync_gen
  local sgen = state_gen
  local s = maki.session.read()
  if not s or not s.id then
    -- The UI has no session yet, or the host is detaching.
    return false
  end
  if gen ~= sync_gen then
    -- A newer sync started while this read was in flight and will publish its
    -- own snapshot. Sending this older one last would win by sequence number.
    return false
  end
  -- A status event during the read already reported the newer state.
  if sgen == state_gen then
    send_state(s.id, state_for(s.status))
  end
  send_title(s.title, dir_name(s.cwd))
  return true
end

schedule_resync = function()
  if retry_pending or retries >= MAX_RETRIES then
    return
  end
  retry_pending = true
  maki.defer_fn(function()
    retry_pending = false
    retries = retries + 1
    sync_focused()
  end, RETRY_MS)
end

maki.api.create_autocmd("SessionStatusChanged", {
  callback = function(ev)
    if ev.data.focused then
      state_gen = state_gen + 1
      send_state(ev.data.session_id, state_for(ev.data.status))
    end
  end,
})

-- A /cd must reach herdr's sidebar: the pane's saved spawn directory never
-- changes, and the directory token is display only. This event carries no
-- `focused` field, and /cd changes the focused session's directory.
maki.api.create_autocmd("SessionCwdChanged", {
  callback = function()
    sync_focused()
  end,
})

maki.api.create_autocmd("SessionFocusChanged", {
  callback = function()
    sync_focused()
  end,
})

-- Opens the session herdr asked for, from a line herdr typed into a pane it
-- could not run a command in. The line must never become a message, so it is
-- cleared first, while its version is still the tab's.
local function restore(sid, st)
  if st.version and st.text then
    local done, err = maki.ui.input_edit({
      start = 0,
      stop = #st.text,
      text = "",
      version = st.version,
      session_id = st.session_id,
    })
    if not done then
      warn("could not clear the restore line: " .. tostring(err))
    end
  end
  local ok, err = maki.session.focus(sid)
  if not ok then
    warn(string.format("could not open session %s: %s", sid, tostring(err)))
    maki.notify("maki-herdr: could not restore session " .. sid, "error")
  end
end

-- Armed until the line is seen or a message is sent. A stray change must not
-- disarm it: only the exact line does anything, so waiting costs nothing.
local restore_armed = true

-- Owns <CR> only while armed, so the Enter herdr sends with the line cannot turn
-- it into a message, and gives the key back the moment the window closes.
local restore_key = false

local function disarm()
  restore_armed = false
  if restore_key then
    pcall(maki.keymap.del, "i", "<CR>")
    restore_key = false
  end
end

local function try_restore(st)
  if not restore_armed or not st or st.text == nil then
    return false
  end
  local sid = restore_target(st.text)
  if not sid then
    return false
  end
  disarm()
  restore(sid, st)
  return true
end

-- Herdr writes the line as soon as it spawns the pane, often before this file
-- is loaded, and then no "InputChanged" carries it: the text just sits in the
-- composer. Watch the composer for the life of the process instead, quickly at
-- first and slowly afterwards, until the line is seen or a turn starts.
local RESTORE_POLL_MS = 250
local RESTORE_POLL_FAST_TRIES = 120
local RESTORE_POLL_SLOW_MS = 2000
-- Herdr starts restored panes one at a time, so the line can be late, but a
-- pane that is still silent after five minutes is not a restore at all.
local RESTORE_POLL_TRIES = 270

local function poll_restore(n)
  if not restore_armed then
    return
  end
  local st = maki.ui.input()
  if try_restore(st) then
    return
  end
  if n >= RESTORE_POLL_TRIES then
    return
  end
  local delay = n < RESTORE_POLL_FAST_TRIES and RESTORE_POLL_MS or RESTORE_POLL_SLOW_MS
  maki.defer_fn(function()
    poll_restore(n + 1)
  end, delay)
end

maki.defer_fn(function()
  poll_restore(1)
end, RESTORE_POLL_MS)

maki.api.create_autocmd("TurnStart", {
  callback = function()
    disarm()
  end,
})

-- A throw here must not break the load: the reports matter more than the key.
restore_key = pcall(maki.keymap.set, "i", "<CR>", function(ev)
  if ev.input and try_restore(ev.input) then
    -- The key is consumed: the line never becomes a message.
    return
  end
  if ev.fallback then
    ev.fallback()
  end
end)

maki.api.create_autocmd("InputChanged", {
  callback = function(ev)
    try_restore(ev.data)
  end,
})

maki.api.create_autocmd("SessionTitleChanged", {
  callback = function(ev)
    if ev.data.focused then
      sync_focused()
    end
  end,
})

maki.api.create_autocmd({ "SessionReset", "SessionEnd" }, {
  callback = function(ev)
    -- The kept report names a session that is gone, so the next report must
    -- reach herdr even when it carries the same state as the last one.
    if sent and sent.sid == ev.data.session_id then
      sent = nil
    end
    if queued and queued.sid == ev.data.session_id then
      queued = nil
    end
    -- No release-agent here. A session-owned or plugin-owned job is killed
    -- when this runtime drops, which is the very moment maki quits, so the
    -- call would be killed in flight. Herdr clears the agent and its resume
    -- command when the pane returns to its shell prompt.
    maki.defer_fn(sync_focused, 200)
  end,
})

-- The first focus at startup fires an event, but under /reload and on a fast
-- start it can land before the session is readable, so retry a few times.
--
-- Herdr returns success and drops reports from an agent label it just saw
-- exit, until it detects the agent process again. A quick maki restart can
-- land in that window and no later event may correct it, so repeat the
-- reports once detection settles.
local CONFIRM_MS = 3000
local CONFIRM_TRIES = 2

local function confirm_reports(n)
  maki.defer_fn(function()
    sent = nil
    queued = nil
    title_sent = false
    last_title = nil
    sync_focused()
    if n < CONFIRM_TRIES then
      confirm_reports(n + 1)
    end
  end, CONFIRM_MS)
end

maki.defer_fn(function()
  local function attempt(n)
    if sync_focused() then
      confirm_reports(1)
      return
    end
    if n < STARTUP_TRIES then
      maki.defer_fn(function()
        attempt(n + 1)
      end, STARTUP_MS)
    end
  end
  attempt(1)
end, STARTUP_MS)

return M
