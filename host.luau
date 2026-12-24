--!strict
-- AGY Swarm Board — Tern Host Runtime:
-- 1. Single coordinator for pane <-> swarm discovery, auto-open leases, dismissal suppression,
--    retarget vs manual lock, non-swarm soft notice, and AGY pane close cascading.
-- 2. Defines read-only block `swarm-board.board` with adaptive polling (1.5s working / 3.0s idle),
--    member cards + live inline activity drawer, markdown message feed with auto-follow,
--    Threads view from plan.json, and block-internal keyboard navigation.
-- 3. Calls `scripts/swarm_reader.py` via Python 3 stdlib; NEVER writes to `tern.plugin.dir`
--    (writes `discover_panes.json` and `reader_state.json` under `tern.plugin.data`).

local ui = tern.ui
local t = tern.i18n.t

-- ==========================================================================
-- Constants & Types
-- ==========================================================================

local BLOCK_KIND = "swarm-board.board"
local FEED_SCROLL_ID = "main.root.body.feed-scroll"
local CLAIM_LEASE_MS = 3000
local LIVE_WINDOW_MS = 15 * 60 * 1000
local POLL_WORKING_MS = 1500
local POLL_IDLE_MS = 3000
local MAX_MESSAGES = 200

type FileChip = {
	label: string,
	path: string,
	line: number?,
}

type SwarmSummary = {
	id: string,
	title: string,
	cwd: string,
	created_at: string?,
	board_seq: number,
	updated_at_ms: number?,
	working_members: number?,
	waiting_input_members: number?,
	waiting_members: number?,
	active_members: number?,
	killed_members: number?,
	total_members: number?,
	is_live: boolean?,
}

type MemberItem = {
	name: string,
	conversation_id: string?,
	role: string,
	model: string?,
	phase: string?,
	wake_mode: string?,
	status: string,
	killed: boolean?,
	last_read_seq: number,
	wait_since: number?,
	step_count: number?,
	last_modified_time: string?,
}

type MessageItem = {
	seq: number,
	agent: string,
	text: string,
	time: string?,
	time_short: string?,
	kind: string?,
	is_done: boolean?,
	mentions: { string }?,
	preview: string?,
	truncated_preview: boolean?,
	char_count: number?,
	line_count: number?,
	files: { FileChip }?,
}

type ActivityItem = {
	step_index: number?,
	kind: string?,
	summary: string?,
	status: string?,
	time_short: string?,
}

type PlanGoal = {
	title: string?,
	line: string?,
}

type PlanThread = {
	id: string?,
	title: string?,
	goal: string?,
	tasks: { string }?,
}

type SwarmPlan = {
	goal: PlanGoal?,
	tasks: { [string]: string }?,
	threads: { PlanThread }?,
}

type SwarmCounts = {
	working: number,
	waiting_input: number,
	waiting: number,
	active: number,
	killed: number,
	total: number,
	messages: number,
	briefs: number,
	chats: number,
}

type SwarmSnapshot = {
	ok: boolean,
	found: boolean,
	ts_ms: number?,
	total_messages: number?,
	swarm: SwarmSummary?,
	plan: SwarmPlan?,
	counts: SwarmCounts?,
	members: { MemberItem }?,
	messages: { MessageItem }?,
	worker_activity: { ActivityItem }?,
	swarms: { SwarmSummary }?,
	error: string?,
}

type PairRecord = {
	agy_pane: number,
	board_pane: number,
	paired_swarm_id: string,
	board_swarm_id: string,
	had_real_swarm: boolean,
	window_key: string?,
}

type BoardBlockState = {
	cx: BlockCx,
	agy_pane: number?,
	swarm_id: string,
	cwd: string,
	view_mode: string, -- "board" | "threads"
	active_only: boolean,
	chat_only: boolean,
	members_collapsed: boolean,
	member_filter: string?,
	thread_filter_id: string?,
	thread_filter_title: string?,
	thread_filter_members: { [string]: boolean }?,
	auto_follow: boolean,
	locked_swarm: boolean,
	non_swarm_notice: boolean,
	switcher_open: boolean,
	activity_member: string?,
	activity_conv_id: string?,
	activity_items: { ActivityItem }?,
	activity_loading: boolean,
	expanded_seqs: { [number]: boolean },
	selected_seq: number?,
	last_board_seq: number,
	pending_scroll_end: boolean,
	snap: SwarmSnapshot?,
	all_swarms: { SwarmSummary },
	loading: boolean,
	in_flight: boolean,
	pending_refresh: boolean,
	req_seq: number,
	active_req_seq: number,
	error_msg: string?,
}

-- ==========================================================================
-- Helpers
-- ==========================================================================

local function norm_slashes(p: string): string
	return (string.gsub(p, "\\", "/"))
end

local function path_basename(p: string): string
	local s = norm_slashes(p)
	while #s > 1 and string.sub(s, -1) == "/" do
		s = string.sub(s, 1, -2)
	end
	return string.match(s, "([^/]+)$") or s
end

local function activity_kind_label(kind: string): string
	if kind == "tool_call" then
		return t("board.act_tool_call")
	elseif kind == "running" then
		return t("board.act_running")
	elseif kind == "thinking" then
		return t("board.act_thinking")
	elseif kind == "reply" then
		return t("board.act_reply")
	elseif kind == "tool" then
		return t("board.act_tool")
	end
	return t("board.act_step")
end

local function safe_str(v: any, fallback: string): string
	if v == nil or v == tern.json.null then
		return fallback
	end
	if type(v) == "string" then
		return v
	end
	return tostring(v)
end

local function safe_num(v: any, fallback: number): number
	if v == nil or v == tern.json.null then
		return fallback
	end
	if type(v) == "number" then
		return v
	end
	local n = tonumber(v)
	return if n then n else fallback
end

local function safe_bool(v: any): boolean
	return v == true
end

local function safe_table(v: any): { any }
	if type(v) == "table" then
		return v
	end
	return {}
end

local function url_encode(s: string): string
	return (string.gsub(s, "([^%w%-_%.~])", function(c)
		return string.format("%%%02X", string.byte(c))
	end))
end

local function short_model_name(raw: string?): string
	local s = safe_str(raw, "")
	if s == "" then
		return "-"
	end
	local orig_tail = string.match(s, "([^/]+)$") or s
	orig_tail = string.gsub(orig_tail, "^models/", "")
	local tail = string.gsub(orig_tail, "%-agy$", "")
	tail = string.gsub(tail, "^gemini%-%d+%.?%d*%-", "")
	tail = string.gsub(tail, "^gemini%-", "")
	if tail == "" then
		tail = orig_tail
	end
	if #tail > 24 then
		return string.sub(tail, 1, 23) .. "…"
	end
	return tail
end

local function status_tone(status: string): string
	if status == "working" then
		return "accent"
	elseif status == "waiting_input" then
		return "warning"
	elseif status == "killed" then
		return "muted"
	end
	return "success"
end

local function status_label(status: string): string
	if status == "working" then
		return t("board.status_working")
	elseif status == "waiting_input" then
		return t("board.status_waiting_input")
	elseif status == "killed" then
		return t("board.status_killed")
	end
	return t("board.status_waiting")
end

local function role_label(role: string): string
	local r = string.lower(role)
	if r == "coordinator" then
		return t("board.role_coordinator")
	elseif r == "monitor" then
		return t("board.role_monitor")
	end
	return t("board.role_worker")
end

local function truncate_text(s: string, limit: number): string
	if #s <= limit then
		return s
	end
	local cut = string.sub(s, 1, limit)
	-- Avoid splitting a UTF-8 continuation byte at the boundary.
	while #cut > 0 do
		local b = string.byte(cut, -1)
		if b >= 128 and b < 192 then
			cut = string.sub(cut, 1, -2)
		else
			if b >= 192 then
				cut = string.sub(cut, 1, -2)
			end
			break
		end
	end
	return cut .. "…"
end

local function build_highlight_spans(text: string, base_style: string?): { Span }
	local spans: { Span } = {}
	local n = #text
	local i = 1
	local buf_start = 1

	local function flush_plain(stop_at: number)
		if stop_at >= buf_start then
			table.insert(spans, ui.span(string.sub(text, buf_start, stop_at), base_style))
		end
	end

	while i <= n do
		local ch = string.sub(text, i, i)
		if ch == "@" then
			local m = string.match(text, "^(@[a-zA-Z0-9_%-]+)", i)
			if m then
				local prev_ok = (i == 1)
				if not prev_ok then
					local pb = string.sub(text, i - 1, i - 1)
					prev_ok = (string.match(pb, "[%s%(%[%{,:;]") ~= nil)
				end
				if prev_ok then
					flush_plain(i - 1)
					table.insert(spans, ui.span(m, "accent strong"))
					i += #m
					buf_start = i
					continue
				end
			end
		elseif ch == "[" and string.lower(string.sub(text, i, i + 5)) == "[done]" then
			flush_plain(i - 1)
			table.insert(spans, ui.span(string.sub(text, i, i + 5), "success strong"))
			i += 6
			buf_start = i
			continue
		end
		i += 1
	end
	flush_plain(n)
	if #spans == 0 then
		table.insert(spans, ui.span("", base_style))
	end
	return spans
end

-- ==========================================================================
-- Python & Runtime Data Path Resolution
-- ==========================================================================

local cached_python_exe: string? = nil

local function resolve_python_exe(): string
	if cached_python_exe ~= nil then
		return cached_python_exe
	end
	local env_py = tern.getenv("TERN_SWARM_PYTHON")
	if env_py and env_py ~= "" and tern.fs.exists(env_py) then
		cached_python_exe = env_py
		return env_py
	end
	local candidates: { string } = {}
	local localapp = tern.getenv("LOCALAPPDATA")
	if localapp and localapp ~= "" then
		local la = norm_slashes(localapp)
		table.insert(candidates, la .. "/Programs/Python/Python312/python.exe")
		table.insert(candidates, la .. "/Programs/Python/Python311/python.exe")
		table.insert(candidates, la .. "/Programs/Python/Python313/python.exe")
	end
	for _, c in candidates do
		if tern.fs.exists(c) then
			cached_python_exe = c
			return c
		end
	end
	cached_python_exe = "python"
	return "python"
end

local function reader_script_path(): string
	return norm_slashes(tern.plugin.dir) .. "/scripts/swarm_reader.py"
end

local function ensure_data_dir(): string
	local dir = norm_slashes(tern.plugin.data)
	if not tern.fs.exists(dir) then
		pcall(tern.fs.mkdir, dir)
	end
	return dir
end

local function discover_panes_file(): string
	return ensure_data_dir() .. "/discover_panes.json"
end

local function reader_state_file(): string
	return ensure_data_dir() .. "/reader_state.json"
end

local function run_reader(sub_args: { string }, cb: (ok: boolean, data: any, err: string?) -> ())
	local py = resolve_python_exe()
	local argv: { string } = { py, "-X", "utf8", "-B", reader_script_path() }
	for _, a in sub_args do
		table.insert(argv, a)
	end
	local ok_spawn, spawn_err = pcall(function()
		tern.process.run(argv, { cwd = tern.plugin.dir, timeout_ms = 10000 }, function(res: ProcessResult)
			local out = string.gsub(res.stdout or "", "^%s+", "")
			if out == "" then
				local detail = if res.stderr and res.stderr ~= "" then res.stderr else ("exit " .. tostring(res.status))
				cb(false, nil, detail)
				return
			end
			local ok_dec, decoded = pcall(tern.json.decode, out)
			if not ok_dec or type(decoded) ~= "table" then
				cb(false, nil, "JSON decode error: " .. truncate_text(out, 180))
				return
			end
			if res.status ~= 0 or decoded.ok == false then
				cb(false, decoded, safe_str(decoded.error, res.stderr or ("exit " .. tostring(res.status))))
				return
			end
			cb(true, decoded, nil)
		end)
	end)
	if not ok_spawn then
		cb(false, nil, tostring(spawn_err))
	end
end

-- ==========================================================================
-- Global Coordinator State
-- ==========================================================================

local running_blocks: { [number]: BoardBlockState } = {}
local pairs_by_agy: { [number]: PairRecord } = {}
local board_to_agy: { [number]: number } = {}
local dismissed_by_agy: { [number]: string } = {}
local claim_leases: { [number]: number } = {}
local closing_from_agy: { [number]: boolean } = {}
local pending_close_boards: { [number]: boolean } = {}
local cached_swarms: { SwarmSummary } = {}
local last_discover_panes: { [string]: any } = {}
local discover_in_flight = false
local poll_timer_handle: TimerHandle? = nil
local host_unloaded = false

local function prune_leases()
	local now = tern.now()
	for agy_id, until_ms in claim_leases do
		if now >= until_ms then
			claim_leases[agy_id] = nil
		end
	end
end

local function prune_dead_pairs()
	local live: { [number]: boolean } = {}
	for _, p in tern.pane.list() do
		live[p.pane] = true
	end
	for board_id, _ in running_blocks do
		if not live[board_id] then
			running_blocks[board_id] = nil
		end
	end
	for board_id, _ in pending_close_boards do
		if not live[board_id] then
			pending_close_boards[board_id] = nil
		end
	end
	for agy_id, pair in pairs_by_agy do
		if not live[agy_id] or not live[pair.board_pane] then
			board_to_agy[pair.board_pane] = nil
			pairs_by_agy[agy_id] = nil
		end
	end
	for board_id, agy_id in board_to_agy do
		if not live[board_id] or not live[agy_id] then
			board_to_agy[board_id] = nil
		end
	end
	for pane_str, _ in last_discover_panes do
		local pid = tonumber(pane_str)
		if not pid or not live[pid] then
			last_discover_panes[pane_str] = nil
		end
	end
end

local function has_any_working_block(): boolean
	for _, st in running_blocks do
		if st.snap and st.snap.counts and safe_num(st.snap.counts.working, 0) > 0 then
			return true
		end
	end
	return false
end

local function find_swarm_meta(list: { SwarmSummary }, swarm_id: string): SwarmSummary?
	if swarm_id == "" then
		return nil
	end
	for _, s in list do
		if s.id == swarm_id then
			return s
		end
	end
	return nil
end

local function get_members(snap: SwarmSnapshot?): { MemberItem }
	if not snap or type(snap.members) ~= "table" then
		return {}
	end
	return snap.members
end

local function get_messages(snap: SwarmSnapshot?): { MessageItem }
	if not snap or type(snap.messages) ~= "table" then
		return {}
	end
	return snap.messages
end

local function find_member_by_name(snap: SwarmSnapshot?, name: string?): MemberItem?
	if not snap or not name or name == "" then
		return nil
	end
	for _, m in get_members(snap) do
		if m.name == name then
			return m
		end
	end
	return nil
end

local function filtered_messages(state: BoardBlockState): { MessageItem }
	local out: { MessageItem } = {}
	for _, msg in get_messages(state.snap) do
		if state.chat_only and safe_str(msg.kind, "chat") == "brief" then
			continue
		end
		if state.member_filter and state.member_filter ~= "" then
			if safe_str(msg.agent, "") ~= state.member_filter then
				continue
			end
		elseif state.thread_filter_members then
			if not state.thread_filter_members[safe_str(msg.agent, "")] then
				continue
			end
		end
		table.insert(out, msg)
	end
	return out
end

local function sync_selected_message(state: BoardBlockState)
	local msgs = filtered_messages(state)
	if #msgs == 0 then
		state.selected_seq = nil
		return
	end
	if state.selected_seq ~= nil then
		for _, m in msgs do
			if m.seq == state.selected_seq then
				return
			end
		end
	end
	state.selected_seq = msgs[#msgs].seq
end

local function find_selected_message(state: BoardBlockState): MessageItem?
	local msgs = filtered_messages(state)
	if #msgs == 0 then
		return nil
	end
	if state.selected_seq ~= nil then
		for _, m in msgs do
			if m.seq == state.selected_seq then
				return m
			end
		end
	end
	return msgs[#msgs]
end

local function get_thread_member_set(plan: SwarmPlan?, thread: PlanThread, members: { MemberItem }): { [string]: boolean }
	local member_names: { [string]: boolean } = {}
	for _, m in members do
		member_names[m.name] = true
	end
	local matched: { [string]: boolean } = {}
	for _, raw_task in safe_table(thread.tasks) do
		local entry = safe_str(raw_task, "")
		if entry ~= "" then
			if member_names[entry] then
				matched[entry] = true
			else
				for mname, _ in member_names do
					if string.find(entry, mname, 1, true) ~= nil then
						matched[mname] = true
					end
				end
			end
		end
	end
	-- Also check plan.tasks descriptions if thread.tasks contains task labels instead of member names.
	if next(matched) == nil and plan and type(plan.tasks) == "table" then
		for _, raw_task in safe_table(thread.tasks) do
			local entry = safe_str(raw_task, "")
			if entry ~= "" then
				for mname, mdesc in plan.tasks do
					if safe_str(mdesc, "") == entry or string.find(safe_str(mdesc, ""), entry, 1, true) ~= nil then
						matched[mname] = true
					end
				end
			end
		end
	end
	return matched
end

-- ==========================================================================
-- Snapshot Fetcher & Adaptive Block Polling
-- ==========================================================================

local refresh_block: (state: BoardBlockState, keep_activity: boolean?) -> ()

local function stop_poll_timer()
	if poll_timer_handle ~= nil then
		pcall(function()
			poll_timer_handle:cancel()
		end)
		poll_timer_handle = nil
	end
end

local function schedule_poll_timer()
	if host_unloaded or poll_timer_handle ~= nil then
		return
	end
	if next(running_blocks) == nil then
		return
	end
	local interval = if has_any_working_block() then POLL_WORKING_MS else POLL_IDLE_MS
	poll_timer_handle = tern.timer(interval, function()
		poll_timer_handle = nil
		if host_unloaded then
			return
		end
		prune_dead_pairs()
		if next(running_blocks) == nil then
			return
		end
		for _, st in running_blocks do
			refresh_block(st, true)
		end
		schedule_poll_timer()
	end)
end

local function scroll_feed_to_end(state: BoardBlockState)
	pcall(state.cx.frame, state.cx, { { "scroll", FEED_SCROLL_ID, "end" } })
end

local function safe_render(state: BoardBlockState)
	pcall(function()
		state.cx:render()
	end)
end

refresh_block = function(state: BoardBlockState, keep_activity: boolean?)
	if host_unloaded then
		return
	end
	if state.in_flight then
		state.pending_refresh = true
		return
	end
	if not keep_activity then
		state.activity_loading = (state.activity_conv_id ~= nil and state.activity_conv_id ~= "")
	end
	state.in_flight = true
	if not state.snap then
		state.loading = true
	end

	local req_seq = state.req_seq + 1
	state.req_seq = req_seq
	state.active_req_seq = req_seq
	local req_swarm_id = state.swarm_id
	local args: { string } = { "snapshot", "--max-messages", tostring(MAX_MESSAGES) }
	if req_swarm_id ~= "" then
		table.insert(args, "--swarm-id")
		table.insert(args, req_swarm_id)
	end
	local want_worker = state.activity_conv_id
	if want_worker and want_worker ~= "" then
		table.insert(args, "--worker-id")
		table.insert(args, want_worker)
	end

	run_reader(args, function(ok, data, err)
		state.in_flight = false
		if req_seq ~= state.active_req_seq or req_swarm_id ~= state.swarm_id then
			if state.pending_refresh then
				state.pending_refresh = false
				refresh_block(state, true)
			end
			return
		end
		state.loading = false
		state.activity_loading = false

		if not ok or type(data) ~= "table" then
			state.error_msg = err or "reader error"
			safe_render(state)
			if state.pending_refresh then
				state.pending_refresh = false
				refresh_block(state, true)
			end
			return
		end

		state.error_msg = nil
		local snap = data :: SwarmSnapshot
		if type(snap.swarms) == "table" then
			local list: { SwarmSummary } = {}
			for _, item in snap.swarms do
				if type(item) == "table" and safe_str(item.id, "") ~= "" then
					table.insert(list, item)
				end
			end
			state.all_swarms = list
			if #list > 0 then
				cached_swarms = list
			end
		end

		if snap.found and snap.swarm then
			local prev_seq = state.last_board_seq
			local new_seq = safe_num(snap.swarm.board_seq, 0)
			if state.swarm_id == "" then
				state.swarm_id = safe_str(snap.swarm.id, "")
			end
			if safe_str(snap.swarm.cwd, "") ~= "" then
				state.cwd = safe_str(snap.swarm.cwd, state.cwd)
			end
			state.snap = snap
			state.last_board_seq = new_seq
			if want_worker and want_worker ~= "" and want_worker == state.activity_conv_id then
				state.activity_items = if type(snap.worker_activity) == "table" then snap.worker_activity else {}
			end
			sync_selected_message(state)
			if state.auto_follow and new_seq > prev_seq then
				state.pending_scroll_end = true
			end
		else
			state.snap = snap
			state.activity_items = {}
			state.selected_seq = nil
		end

		safe_render(state)
		if state.pending_scroll_end then
			state.pending_scroll_end = false
			scroll_feed_to_end(state)
		end

		if state.pending_refresh then
			state.pending_refresh = false
			refresh_block(state, true)
		end
	end)
end

-- ==========================================================================
-- Coordinator Discovery Logic (called from Window timers & events)
-- ==========================================================================

local function apply_discover_to_pairs(panes_map: { [string]: any })
	for agy_id, pair in pairs_by_agy do
		local info = panes_map[tostring(agy_id)]
		if type(info) == "table" then
			local has_swarm = safe_bool(info.has_swarm)
			local swarm_id = safe_str(info.swarm_id, "")
			local conv_id = safe_str(info.conversation_id, "")
			local is_agy = safe_bool(info.is_agy)
			local bstate = running_blocks[pair.board_pane]

			if has_swarm and swarm_id ~= "" then
				local swarm_changed = (pair.paired_swarm_id ~= swarm_id)
				pair.paired_swarm_id = swarm_id
				pair.had_real_swarm = true
				if bstate then
					local ui_changed = false
					if bstate.non_swarm_notice then
						bstate.non_swarm_notice = false
						ui_changed = true
					end
					if not bstate.locked_swarm and (swarm_changed or bstate.swarm_id ~= swarm_id) then
						bstate.swarm_id = swarm_id
						pair.board_swarm_id = swarm_id
						bstate.member_filter = nil
						bstate.thread_filter_id = nil
						bstate.thread_filter_title = nil
						bstate.thread_filter_members = nil
						bstate.activity_member = nil
						bstate.activity_conv_id = nil
						bstate.activity_items = nil
						bstate.last_board_seq = 0
						refresh_block(bstate, false)
					elseif ui_changed then
						safe_render(bstate)
					end
				end
			elseif pair.had_real_swarm and is_agy and conv_id ~= "" and conv_id ~= pair.paired_swarm_id then
				-- AGY pane switched away to a different non-swarm conversation.
				-- Keep the board open with a soft banner rather than abruptly closing.
				if bstate and not bstate.locked_swarm and not bstate.non_swarm_notice then
					bstate.non_swarm_notice = true
					safe_render(bstate)
				end
			end
		end
	end
end

local function build_open_actions(
	panes_map: { [string]: any },
	visible_panes: { [string]: any },
	force_open_map: { [string]: any },
	acp_trigger: boolean,
	focused_pane: number?,
	pane_cwds: { [string]: string },
	discover_ts_ms: number,
	live_boards: { [number]: boolean }
): { any }
	prune_leases()
	local now = tern.now()
	local actions: { any } = {}
	local queued_agy: { [number]: boolean } = {}

	-- Emit self-healing closes only for duplicate/orphaned boards belonging to this window's session.
	for bpane, _ in pending_close_boards do
		if live_boards[bpane] then
			pending_close_boards[bpane] = nil
			table.insert(actions, {
				op = "close",
				board_pane = bpane,
				reason = "duplicate_cleanup",
			})
		end
	end

	local function maybe_queue_open(agy_id: number, force: boolean, reason: string)
		if queued_agy[agy_id] then
			return
		end
		if pairs_by_agy[agy_id] ~= nil then
			return
		end
		if claim_leases[agy_id] ~= nil and now < claim_leases[agy_id] then
			return
		end
		if visible_panes[tostring(agy_id)] ~= true then
			return
		end
		local info = panes_map[tostring(agy_id)]
		local has_swarm = if type(info) == "table" then safe_bool(info.has_swarm) else false
		local swarm_id = if type(info) == "table" then safe_str(info.swarm_id, "") else ""
		if not force then
			if not has_swarm or swarm_id == "" then
				return
			end
			-- Require live swarm (active workers or updated within 15 min) for automatic splits.
			local is_live = if type(info) == "table" then safe_bool(info.is_live) else false
			if not is_live and type(info) == "table" then
				local active_at = safe_num(info.swarm_active_at_ms, 0)
				if active_at > 0 and discover_ts_ms > 0 and (discover_ts_ms - active_at) <= LIVE_WINDOW_MS then
					is_live = true
				end
			end
			if not is_live then
				return
			end
			if dismissed_by_agy[agy_id] == swarm_id then
				return
			end
		else
			dismissed_by_agy[agy_id] = nil
		end
		claim_leases[agy_id] = now + CLAIM_LEASE_MS
		queued_agy[agy_id] = true
		table.insert(actions, {
			op = "open",
			agy_pane = agy_id,
			swarm_id = swarm_id,
			cwd = pane_cwds[tostring(agy_id)] or "",
			reason = reason,
		})
	end

	-- Explicit `/swarm board` triggers (shell command_started)
	for pane_str, flag in force_open_map do
		if flag == true then
			local agy_id = tonumber(pane_str)
			if agy_id then
				maybe_queue_open(agy_id, true, "command_trigger")
			end
		end
	end

	-- ACP history delta trigger (`/swarm board`)
	if acp_trigger then
		local target: number? = nil
		if focused_pane ~= nil and visible_panes[tostring(focused_pane)] == true then
			target = focused_pane
		end
		if target == nil then
			for pane_str, info in panes_map do
				if type(info) == "table" and safe_bool(info.has_swarm) and visible_panes[pane_str] == true then
					target = tonumber(pane_str)
					break
				end
			end
		end
		if target == nil then
			for pane_str, info in panes_map do
				if type(info) == "table" and safe_bool(info.is_agy) and visible_panes[pane_str] == true then
					target = tonumber(pane_str)
					break
				end
			end
		end
		if target ~= nil then
			maybe_queue_open(target, true, "acp_board_trigger")
		end
	end

	-- Auto-open only for panes with an active swarm.
	for pane_str, info in panes_map do
		if type(info) == "table" and safe_bool(info.has_swarm) then
			local agy_id = tonumber(pane_str)
			if agy_id then
				maybe_queue_open(agy_id, false, "auto_swarm")
			end
		end
	end

	return actions
end

local function handle_discover_tick(ev: HostMessage, data: any)
	local raw_panes = safe_table(data.panes)
	local visible_panes = if type(data.visible_panes) == "table" then data.visible_panes else {}
	local force_open_map = if type(data.force_open_panes) == "table" then data.force_open_panes else {}
	local focused_pane = if type(data.focused_pane) == "number" then data.focused_pane else nil

	local live_boards: { [number]: boolean } = {}
	for _, bid in safe_table(data.board_panes) do
		if type(bid) == "number" then
			live_boards[bid] = true
		end
	end
	-- Always prune global state against tern.pane.list(), never a single window's session-local board_panes.
	prune_dead_pairs()

	if discover_in_flight then
		pcall(function()
			ev:reply({ ok = false, busy = true })
		end)
		return
	end

	local pane_cwds: { [string]: string } = {}
	for _, p in raw_panes do
		if type(p) == "table" and p.pane ~= nil then
			pane_cwds[tostring(p.pane)] = safe_str(p.cwd, "")
		end
	end

	local panes_path = discover_panes_file()
	local state_path = reader_state_file()
	local encoded = tern.json.encode(tern.json.array(raw_panes))
	local ok_write, write_err = pcall(tern.fs.write, panes_path, encoded)
	if not ok_write then
		pcall(function()
			ev:reply({ ok = false, error = "write discover_panes.json failed: " .. tostring(write_err) })
		end)
		return
	end

	discover_in_flight = true
	run_reader({ "discover", "--panes-file", panes_path, "--state-file", state_path }, function(ok, res, err)
		discover_in_flight = false
		if not ok or type(res) ~= "table" then
			pcall(function()
				ev:reply({ ok = false, error = err or "discover failed" })
			end)
			return
		end

		local panes_map = if type(res.panes) == "table" then res.panes else {}
		for k, v in panes_map do
			last_discover_panes[k] = v
		end
		prune_dead_pairs()
		if type(res.swarms) == "table" then
			local list: { SwarmSummary } = {}
			for _, item in res.swarms do
				if type(item) == "table" and safe_str(item.id, "") ~= "" then
					table.insert(list, item)
				end
			end
			cached_swarms = list
		end

		apply_discover_to_pairs(panes_map)
		local acp_trigger = safe_bool(res.acp_board_trigger)
		local discover_ts_ms = safe_num(res.ts_ms, 0)
		local actions = build_open_actions(panes_map, visible_panes, force_open_map, acp_trigger, focused_pane, pane_cwds, discover_ts_ms, live_boards)

		local pairs_out: { [string]: number } = {}
		for agy_id, pair in pairs_by_agy do
			pairs_out[tostring(agy_id)] = pair.board_pane
		end

		pcall(function()
			ev:reply({
				ok = true,
				ts_ms = res.ts_ms,
				acp_board_trigger = acp_trigger,
				panes = last_discover_panes,
				swarms = cached_swarms,
				pairs = pairs_out,
				actions = actions,
			})
		end)
	end)
end

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return nil
	end
	local kind = safe_str(data.kind, "")

	if kind == "discover_tick" then
		handle_discover_tick(ev, data)
		return nil
	elseif kind == "register_pair" then
		local agy_id = tonumber(data.agy_pane)
		local board_id = tonumber(data.board_pane)
		local swarm_id = safe_str(data.swarm_id, "")
		if agy_id and board_id then
			claim_leases[agy_id] = nil
			dismissed_by_agy[agy_id] = nil
			local existing = pairs_by_agy[agy_id]
			if existing and existing.board_pane ~= board_id and running_blocks[existing.board_pane] ~= nil then
				closing_from_agy[board_id] = true
				pending_close_boards[board_id] = true
				return { ok = true, duplicate_close = board_id }
			end
			pairs_by_agy[agy_id] = {
				agy_pane = agy_id,
				board_pane = board_id,
				paired_swarm_id = swarm_id,
				board_swarm_id = swarm_id,
				had_real_swarm = (swarm_id ~= ""),
				window_key = if type(data.window_key) == "string" then data.window_key else nil,
			}
			board_to_agy[board_id] = agy_id
			local bstate = running_blocks[board_id]
			if bstate then
				bstate.agy_pane = agy_id
				if bstate.swarm_id == "" and swarm_id ~= "" then
					bstate.swarm_id = swarm_id
					refresh_block(bstate, false)
				end
			end
		end
		return { ok = true }
	elseif kind == "release_lease" then
		local agy_id = tonumber(data.agy_pane)
		if agy_id then
			claim_leases[agy_id] = nil
		end
		return { ok = true }
	elseif kind == "pane_closed" then
		local closed_id = tonumber(data.pane)
		if not closed_id then
			return { ok = true }
		end
		-- Case 1: Paired AGY pane closed -> cascade close its right board without recording dismissal.
		local pair = pairs_by_agy[closed_id]
		if pair then
			local b_pane = pair.board_pane
			closing_from_agy[b_pane] = true
			pairs_by_agy[closed_id] = nil
			board_to_agy[b_pane] = nil
			claim_leases[closed_id] = nil
			return { ok = true, close_board_pane = b_pane }
		end
		-- Case 2: Board pane closed.
		local owner_agy = board_to_agy[closed_id]
		if owner_agy then
			board_to_agy[closed_id] = nil
			local opair = pairs_by_agy[owner_agy]
			local dismissed_swarm = if opair then opair.paired_swarm_id else ""
			if opair and opair.board_pane == closed_id then
				pairs_by_agy[owner_agy] = nil
			end
			if closing_from_agy[closed_id] then
				closing_from_agy[closed_id] = nil
			else
				dismissed_by_agy[owner_agy] = dismissed_swarm
			end
		elseif closing_from_agy[closed_id] then
			closing_from_agy[closed_id] = nil
		end
		running_blocks[closed_id] = nil
		return { ok = true }
	elseif kind == "manual_toggle" then
		local clicked_pane = tonumber(data.pane)
		local agy_id = tonumber(data.agy_pane)
		local cwd = safe_str(data.cwd, "")
		-- If currently focused on a board pane itself, close it (manual dismiss).
		if clicked_pane and (running_blocks[clicked_pane] ~= nil or board_to_agy[clicked_pane] ~= nil) then
			return { ok = true, op = "close", board_pane = clicked_pane }
		end
		-- If target AGY pane already has a paired board open, close it (manual dismiss).
		if agy_id and pairs_by_agy[agy_id] then
			return { ok = true, op = "close", board_pane = pairs_by_agy[agy_id].board_pane }
		end
		local info = if agy_id then last_discover_panes[tostring(agy_id)] else nil
		local swarm_id = if type(info) == "table" and safe_bool(info.has_swarm) then safe_str(info.swarm_id, "") else ""
		if agy_id then
			dismissed_by_agy[agy_id] = nil
			claim_leases[agy_id] = tern.now() + CLAIM_LEASE_MS
		end
		return { ok = true, op = "open", agy_pane = agy_id, swarm_id = swarm_id, cwd = cwd }
	elseif kind == "refresh_now" then
		for _, st in running_blocks do
			refresh_block(st, true)
		end
		return { ok = true }
	end

	return nil
end)

tern.on("unload", function()
	host_unloaded = true
	stop_poll_timer()
end)

-- ==========================================================================
-- UI Builders (`swarm-board.board`)
-- ==========================================================================

local function build_header(state: BoardBlockState): Node
	local snap = state.snap
	local swarm_title = t("board.title_empty")
	if snap and snap.swarm and safe_str(snap.swarm.title, "") ~= "" then
		swarm_title = safe_str(snap.swarm.title, swarm_title)
	elseif state.swarm_id ~= "" then
		local meta = find_swarm_meta(state.all_swarms, state.swarm_id)
		if meta and meta.title ~= "" then
			swarm_title = meta.title
		else
			swarm_title = string.sub(state.swarm_id, 1, 8)
		end
	end

	local counts = if snap and snap.counts then snap.counts else nil
	local working_n = if counts then safe_num(counts.working, 0) else 0
	local waiting_n = if counts then safe_num(counts.waiting, 0) + safe_num(counts.waiting_input, 0) else 0
	local killed_n = if counts then safe_num(counts.killed, 0) else 0

	local top_left: { Node } = {
		ui.node("text", {
			key = "title-text",
			role = "sb-header-title",
			spans = { ui.span(swarm_title, "strong") },
			wrap = "none",
		}),
	}
	if counts then
		table.insert(top_left, ui.badge(string.format("%d/%d/%d", working_n, waiting_n, killed_n), if working_n > 0 then "accent" else "muted"))
	end

	local top_right: { Node } = {
		ui.button(t("board.swarms"), {
			size = "sm",
			icon = "layers",
			on = state.switcher_open,
			variant = if state.switcher_open then "primary" else "quiet",
			actions = { click = "toggle_switcher" },
		}),
		ui.button(t("board.refresh"), {
			size = "sm",
			icon = "refresh",
			variant = "quiet",
			busy = state.loading or state.in_flight,
			actions = { click = "refresh" },
		}),
		ui.button(t("board.close"), {
			size = "sm",
			variant = "quiet",
			actions = { click = "close_board" },
		}),
	}

	local view_left: { Node } = {
		ui.button(t("board.view_board"), {
			size = "sm",
			on = (state.view_mode == "board"),
			variant = if state.view_mode == "board" then "primary" else "default",
			actions = { click = "view=board" },
		}),
		ui.button(t("board.view_threads"), {
			size = "sm",
			on = (state.view_mode == "threads"),
			variant = if state.view_mode == "threads" then "primary" else "default",
			actions = { click = "view=threads" },
		}),
		ui.button(t("board.active_only"), {
			size = "sm",
			on = state.active_only,
			variant = if state.active_only then "primary" else "default",
			actions = { click = "toggle_active" },
		}),
	}

	local controls_children: { Node } = {
		ui.node("row", { key = "header-views", role = "sb-header-views", gap = "xs", align = "center" }, view_left),
	}
	if state.agy_pane ~= nil then
		table.insert(controls_children, ui.badge(t("board.pair_pane", { pane = state.agy_pane }), "muted"))
	end

	return ui.node("col", { key = "header", role = "sb-header" }, {
		ui.node("row", { key = "header-top", role = "sb-header-top", justify = "between", align = "center" }, {
			ui.node("row", { key = "header-title-wrap", role = "sb-header-title-wrap", gap = "xs", align = "center" }, top_left),
			ui.node("row", { key = "header-right", role = "sb-header-right", gap = "xs", align = "center" }, top_right),
		}),
		ui.node("row", { key = "header-controls", role = "sb-header-controls", justify = "between", align = "center" }, controls_children),
	})
end

local function build_banners(state: BoardBlockState): { Node }
	local out: { Node } = {}

	if state.non_swarm_notice then
		table.insert(out, ui.node("row", { key = "notice-banner", role = "sb-banner", justify = "between", align = "center" }, {
			ui.node("text", {
				key = "notice-txt",
				spans = { ui.span(t("board.non_swarm_notice"), "warning") },
			}),
			ui.node("row", { key = "notice-acts", gap = "xs" }, {
				ui.button(t("board.keep"), { size = "sm", actions = { click = "notice_keep" } }),
				ui.button(t("board.switch_swarm"), { size = "sm", actions = { click = "notice_switch" } }),
				ui.button(t("board.close"), { size = "sm", actions = { click = "close_board" } }),
			}),
		}))
	end

	if state.locked_swarm then
		local meta = find_swarm_meta(state.all_swarms, state.swarm_id)
		local name = if meta and meta.title ~= ""
			then meta.title
			elseif state.snap and state.snap.swarm and safe_str(state.snap.swarm.title, "") ~= "" then safe_str(state.snap.swarm.title, "")
			else string.sub(state.swarm_id, 1, 8)
		table.insert(out, ui.node("row", { key = "lock-bar", role = "sb-lock-bar", justify = "between", align = "center" }, {
			ui.node("text", {
				key = "lock-txt",
				spans = { ui.span(t("board.locked_label", { name = name }), "accent") },
			}),
			ui.button(t("board.resume_follow"), { size = "sm", actions = { click = "resume_follow" } }),
		}))
	end

	local goal = if state.snap and state.snap.plan then state.snap.plan.goal else nil
	if goal and (safe_str(goal.title, "") ~= "" or safe_str(goal.line, "") ~= "") then
		local g_title = safe_str(goal.title, "")
		local g_line = safe_str(goal.line, "")
		local goal_kids: { Node } = {
			ui.node("text", {
				key = "goal-head",
				spans = {
					ui.span(t("board.goal_label") .. ": ", "muted strong"),
					ui.span(if g_title ~= "" then g_title else g_line, "strong"),
				},
			}),
		}
		if g_title ~= "" and g_line ~= "" then
			table.insert(goal_kids, ui.node("text", { key = "goal-line", spans = { ui.span(g_line, "muted") } }))
		end
		table.insert(out, ui.node("col", { key = "goal-bar", role = "sb-goal-bar" }, goal_kids))
	end

	if state.switcher_open then
		local items: { Node } = {
			ui.node("row", { key = "sw-head", justify = "between", align = "center" }, {
				ui.node("text", { key = "sw-title", spans = { ui.span(t("board.switcher_head"), "strong muted") } }),
				if state.locked_swarm
					then ui.button(t("board.resume_follow"), { size = "sm", variant = "quiet", actions = { click = "resume_follow" } })
					else ui.button(t("board.close"), { size = "sm", variant = "quiet", actions = { click = "toggle_switcher" } }),
			}),
		}
		if #state.all_swarms == 0 then
			table.insert(items, ui.node("text", {
				key = "sw-empty",
				spans = { ui.span(t("board.switcher_empty"), "muted") },
			}))
		else
			for idx, s in state.all_swarms do
				local is_cur = (s.id == state.swarm_id)
				local is_live = safe_bool(s.is_live)
				local label_title = if s.title ~= "" then s.title else string.sub(s.id, 1, 8)
				local w_cnt = safe_num(s.working_members, 0)
				local a_cnt = safe_num(s.active_members, 0)
				local seq_n = safe_num(s.board_seq, 0)
				local cwd_base = if safe_str(s.cwd, "") ~= "" then path_basename(safe_str(s.cwd, "")) else ""
				local sub_text = if cwd_base ~= ""
					then string.format("%s · %d/%d · #%d · %s", cwd_base, w_cnt, a_cnt, seq_n, string.sub(s.id, 1, 8))
					else string.format("%d/%d · #%d · %s", w_cnt, a_cnt, seq_n, string.sub(s.id, 1, 8))

				local name_row_kids: { Node } = {
					ui.node("text", {
						key = "sw-name-" .. tostring(idx),
						role = "sb-switcher-title",
						spans = { ui.span(label_title, if is_cur then "accent strong" else "strong") },
						wrap = "none",
					}),
					ui.badge(
						if is_live then t("board.switcher_live") else t("board.switcher_history"),
						if is_live then "success" else "muted"
					),
				}

				table.insert(items, ui.node("row", {
					key = "sw-" .. tostring(idx),
					role = "sb-switcher-item",
					mark = if is_cur then "current" else nil,
					justify = "between",
					align = "center",
				}, {
					ui.node("col", { key = "sw-meta-" .. tostring(idx), role = "sb-switcher-meta" }, {
						ui.node("row", { key = "sw-name-row-" .. tostring(idx), role = "sb-switcher-name-row", align = "center" }, name_row_kids),
						ui.node("text", {
							key = "sw-sub-" .. tostring(idx),
							role = "sb-switcher-sub",
							spans = { ui.span(sub_text, "mono dim") },
							wrap = "none",
						}),
					}),
					ui.node("row", { key = "sw-act-" .. tostring(idx), role = "sb-switcher-act", align = "center" }, {
						ui.button(if is_cur then t("board.switcher_current") else t("board.switch_swarm"), {
							size = "sm",
							variant = if is_cur then "primary" else "default",
							disabled = is_cur,
							actions = { click = "switch_swarm=" .. s.id },
						}),
					}),
				}))
			end
		end
		table.insert(out, ui.node("col", { key = "switcher", role = "sb-switcher" }, items))
	end

	return out
end

local function build_filter_bar(state: BoardBlockState): Node
	local pills: { Node } = {
		ui.button(t("board.filter_all"), {
			size = "sm",
			on = not state.chat_only,
			variant = if not state.chat_only then "primary" else "default",
			actions = { click = "chat_only=0" },
		}),
		ui.button(t("board.filter_chat"), {
			size = "sm",
			on = state.chat_only,
			variant = if state.chat_only then "primary" else "default",
			actions = { click = "chat_only=1" },
		}),
	}

	if state.member_filter and state.member_filter ~= "" then
		table.insert(pills, ui.node("row", { key = "filter-chip-wrap", role = "sb-filter-chip", align = "center" }, {
			ui.button("@" .. state.member_filter .. " ×", {
				size = "sm",
				on = true,
				variant = "primary",
				actions = { click = "clear_filter" },
			}),
		}))
	elseif state.thread_filter_id then
		table.insert(pills, ui.node("row", { key = "filter-chip-wrap", role = "sb-filter-chip", align = "center" }, {
			ui.button((state.thread_filter_title or state.thread_filter_id) .. " ×", {
				size = "sm",
				on = true,
				variant = "primary",
				actions = { click = "clear_filter" },
			}),
		}))
	end

	local right_pills: { Node } = {
		ui.button(if state.auto_follow then t("board.following") else t("board.paused_follow"), {
			size = "sm",
			on = state.auto_follow,
			variant = if state.auto_follow then "primary" else "default",
			actions = { click = "toggle_follow" },
		}),
	}

	return ui.node("row", { key = "filter-bar", role = "sb-filter-bar", justify = "between", align = "center" }, {
		ui.node("row", { key = "filter-left", role = "sb-filter-left", align = "center" }, pills),
		ui.node("row", { key = "filter-right", role = "sb-filter-right", align = "center" }, right_pills),
	})
end

local function build_activity_drawer(state: BoardBlockState, member: MemberItem): Node
	local rows: { Node } = {
		ui.node("row", { key = "act-head", justify = "between", align = "center" }, {
			ui.node("text", {
				key = "act-title",
				spans = { ui.span(t("board.activity_head", { name = member.name }), "strong accent") },
			}),
			ui.button(t("board.btn_hide_activity"), {
				size = "sm",
				variant = "quiet",
				actions = { click = "close_activity" },
			}),
		}),
	}

	if state.activity_loading then
		table.insert(rows, ui.node("text", {
			key = "act-load",
			spans = { ui.span(t("board.activity_loading"), "muted") },
		}))
	elseif not state.activity_items or #state.activity_items == 0 then
		table.insert(rows, ui.node("text", {
			key = "act-empty",
			spans = { ui.span(t("board.activity_empty"), "muted") },
		}))
	else
		for i, item in state.activity_items do
			local kind = safe_str(item.kind, "step")
			local st = safe_str(item.status, "")
			local tshort = safe_str(item.time_short, "")
			local tone = if kind == "running" or st == "RUNNING"
				then "accent"
				elseif kind == "error" or st == "ERROR" then "error"
				else "muted"
			table.insert(rows, ui.node("col", { key = "act-r-" .. tostring(i), role = "sb-activity-row" }, {
				ui.node("text", {
					key = "act-idx-" .. tostring(i),
					role = "sb-activity-time",
					spans = {
						ui.span(if tshort ~= "" then tshort else ("#" .. tostring(safe_num(item.step_index, i))), "mono dim"),
					},
					wrap = "none",
				}),
				ui.node("row", { key = "act-k-" .. tostring(i), role = "sb-activity-kind", align = "center" }, {
					ui.badge(activity_kind_label(kind), tone),
				}),
				ui.node("text", {
					key = "act-sum-" .. tostring(i),
					role = "sb-activity-sum",
					spans = { ui.span(safe_str(item.summary, ""), "") },
				}),
			}))
		end
	end

	return ui.node("col", { key = "activity-drawer", role = "sb-activity-drawer" }, rows)
end

local function build_members_section(state: BoardBlockState, snap: SwarmSnapshot): Node
	local all_members = get_members(snap)
	local board_seq = if snap.swarm then safe_num(snap.swarm.board_seq, 0) else 0
	local visible_members: { MemberItem } = {}
	for _, m in all_members do
		if not state.active_only or (not m.killed and m.status ~= "killed") then
			table.insert(visible_members, m)
		end
	end

	local cards: { Node } = {}
	local active_drawer_member: MemberItem? = nil

	for _, m in visible_members do
		local st = safe_str(m.status, "waiting")
		local is_selected = (state.member_filter == m.name)
		local is_drawer = (state.activity_member == m.name)
		if is_drawer then
			active_drawer_member = m
		end

		local mark: string? = nil
		if is_selected then
			mark = "selected"
		elseif st == "killed" then
			mark = "killed"
		elseif st == "working" then
			mark = "working"
		end

		local steps = safe_num(m.step_count, 0)
		local read_seq = safe_num(m.last_read_seq, 0)
		local model_short = short_model_name(m.model)

		if not state.members_collapsed then
			table.insert(cards, ui.node("col", {
				key = "mem-" .. m.name,
				role = "sb-member-card",
				mark = mark,
			}, {
				ui.node("row", { key = "mem-top-" .. m.name, role = "sb-member-top", justify = "between", align = "center" }, {
					ui.node("row", { key = "mem-name-" .. m.name, role = "sb-member-name", align = "center" }, {
						ui.button("@" .. m.name, {
							size = "sm",
							on = is_selected,
							variant = if is_selected then "primary" else "quiet",
							actions = { click = "filter_member=" .. m.name },
						}),
					}),
					ui.node("row", { key = "mem-badge-" .. m.name, role = "sb-member-badge", align = "center" }, {
						ui.badge(status_label(st), status_tone(st)),
					}),
				}),
				ui.node("text", {
					key = "mem-meta-" .. m.name,
					role = "sb-member-meta",
					spans = {
						ui.span(role_label(safe_str(m.role, "worker")), "muted"),
						ui.span(" · ", "dim"),
						ui.span(model_short, "mono dim"),
					},
					wrap = "none",
				}),
				ui.node("row", { key = "mem-foot-" .. m.name, role = "sb-member-foot", justify = "between", align = "center" }, {
					ui.node("row", { key = "mem-stat-" .. m.name, role = "sb-member-stat", align = "center" }, {
						ui.node("text", {
							key = "mem-stat-txt-" .. m.name,
							role = "sb-member-stat-txt",
							spans = {
								ui.span(t("board.read_seq_short", { read = read_seq, total = board_seq }), "mono dim"),
								if steps > 0 then ui.span(" · " .. t("board.steps_short", { count = steps }), "dim") else ui.span("", ""),
							},
							wrap = "none",
						}),
					}),
					ui.node("row", { key = "mem-act-" .. m.name, role = "sb-member-act", align = "center" }, {
						ui.button(if is_drawer then t("board.btn_hide_activity") else t("board.btn_activity"), {
							size = "sm",
							on = is_drawer,
							variant = if is_drawer then "primary" else "quiet",
							disabled = (safe_str(m.conversation_id, "") == ""),
							actions = { click = "toggle_activity=" .. m.name },
						}),
					}),
				}),
			}))
		end
	end

	local children: { Node } = {
		ui.node("row", { key = "mem-head-row", justify = "between", align = "center" }, {
			ui.node("text", {
				key = "mem-head-txt",
				spans = {
					ui.span(t("board.members_head"), "strong muted"),
					ui.span(string.format(" (%d/%d)", #visible_members, #all_members), "mono dim"),
				},
			}),
			ui.button(if state.members_collapsed then t("board.btn_unfold_members") else t("board.btn_fold_members"), {
				size = "sm",
				variant = "quiet",
				actions = { click = "toggle_members_fold" },
			}),
		}),
	}
	if not state.members_collapsed then
		table.insert(children, ui.node("col", { key = "members-grid", role = "sb-members-grid" }, cards))
	end

	if active_drawer_member then
		table.insert(children, build_activity_drawer(state, active_drawer_member))
	end

	return ui.node("col", { key = "members-section", role = "sb-section" }, children)
end

local function build_message_card(state: BoardBlockState, msg: MessageItem): Node
	local seq = safe_num(msg.seq, 0)
	local agent = safe_str(msg.agent, "?")
	local kind = safe_str(msg.kind, "chat")
	local is_done = safe_bool(msg.is_done)
	local is_sel = (state.selected_seq == seq)
	local is_exp = (state.expanded_seqs[seq] == true)
	local tshort = safe_str(msg.time_short, safe_str(msg.time, ""))
	local full_text = safe_str(msg.text, "")
	local preview_limit = if kind == "brief" then 160 else 260
	local raw_preview = safe_str(msg.preview, string.gsub(full_text, "%s+", " "))
	local preview_text = truncate_text(raw_preview, preview_limit)
	local can_expand = safe_bool(msg.truncated_preview) or (#full_text > #preview_text) or (string.find(full_text, "\n", 1, true) ~= nil)
	local line_count = safe_num(msg.line_count, 0)

	local mark: string? = nil
	if is_sel then
		mark = "selected"
	elseif is_done then
		mark = "done"
	elseif kind == "brief" then
		mark = "brief"
	end

	-- Pick recipient flow hint from mentions (~= sender).
	local first_target: string? = nil
	local extra_targets = 0
	for _, raw_m in safe_table(msg.mentions) do
		local mname = safe_str(raw_m, "")
		if mname ~= "" and mname ~= agent then
			if first_target == nil then
				first_target = mname
			else
				extra_targets += 1
			end
		end
	end

	local head_left: { Node } = {
		ui.node("text", {
			key = "mseq-" .. tostring(seq),
			role = "sb-msg-seq",
			spans = { ui.span("#" .. tostring(seq), "mono dim") },
			wrap = "none",
		}),
		ui.button("@" .. agent, {
			size = "sm",
			variant = if state.member_filter == agent then "primary" else "quiet",
			on = (state.member_filter == agent),
			actions = { click = "filter_member=" .. agent },
		}),
	}
	if first_target ~= nil then
		local flow_spans: { Span } = {
			ui.span("→ ", "dim"),
			ui.span("@" .. first_target, "accent"),
		}
		if extra_targets > 0 then
			table.insert(flow_spans, ui.span(string.format(" +%d", extra_targets), "mono dim"))
		end
		table.insert(head_left, ui.node("text", {
			key = "mflow-" .. tostring(seq),
			spans = flow_spans,
			wrap = "none",
		}))
	end
	table.insert(head_left, ui.badge(if kind == "brief" then t("board.kind_brief") else t("board.kind_chat"), if kind == "brief" then "muted" else "info"))
	if is_done then
		table.insert(head_left, ui.badge(t("board.done_tag"), "success"))
	end
	if can_expand and line_count >= 4 then
		table.insert(head_left, ui.node("text", {
			key = "mlines-" .. tostring(seq),
			spans = { ui.span(t("board.lines_short", { count = line_count }), "mono dim") },
			wrap = "none",
		}))
	end
	if tshort ~= "" then
		table.insert(head_left, ui.node("text", {
			key = "mtime-" .. tostring(seq),
			spans = { ui.span(tshort, "mono dim") },
			wrap = "none",
		}))
	end

	local body_node: Node
	if is_exp then
		body_node = ui.node("col", { key = "mbody-exp-" .. tostring(seq), role = "sb-msg-body-exp" }, {
			ui.md(full_text, { run = false, cwd = if state.cwd ~= "" then state.cwd else nil }),
		})
	else
		body_node = ui.node("text", {
			key = "mbody-prev-" .. tostring(seq),
			role = "sb-msg-body",
			spans = build_highlight_spans(preview_text, nil),
		})
	end

	local right_acts: { Node } = {}
	if can_expand or is_exp then
		table.insert(right_acts, ui.button(if is_exp then t("board.btn_collapse") else t("board.btn_expand"), {
			size = "sm",
			variant = "quiet",
			actions = { click = "toggle_msg=" .. tostring(seq) },
		}))
	end
	table.insert(right_acts, ui.button(t("board.btn_copy"), {
		size = "sm",
		variant = "quiet",
		actions = { click = "copy_msg=" .. tostring(seq) },
	}))

	local kids: { Node } = {
		ui.node("row", { key = "mhead-" .. tostring(seq), role = "sb-msg-head", justify = "between", align = "center" }, {
			ui.node("row", { key = "mhead-l-" .. tostring(seq), role = "sb-msg-head-left", align = "center" }, head_left),
			ui.node("row", { key = "mhead-r-" .. tostring(seq), role = "sb-msg-actions" }, right_acts),
		}),
		body_node,
	}

	local files = safe_table(msg.files)
	if #files > 0 then
		local chips: { Node } = {}
		for fidx, f in files do
			if type(f) == "table" and safe_str(f.path, "") ~= "" then
				local label = safe_str(f.label, safe_str(f.path, ""))
				local line_n = safe_num(f.line, 0)
				if line_n > 0 and string.find(label, ":", 1, true) == nil then
					label = label .. ":" .. tostring(line_n)
				end
				table.insert(chips, ui.button(label, {
					size = "sm",
					icon = "file",
					variant = "quiet",
					actions = { click = string.format("open_file=%d:%d", seq, fidx) },
				}))
			end
		end
		if #chips > 0 then
			table.insert(kids, ui.node("row", { key = "mfiles-" .. tostring(seq), role = "sb-file-chips", align = "center" }, chips))
		end
	end

	return ui.node("col", {
		key = "msg-" .. tostring(seq),
		role = "sb-msg-card",
		mark = mark,
	}, kids)
end

local function build_board_content(state: BoardBlockState, snap: SwarmSnapshot): { Node }
	local out: { Node } = {
		build_members_section(state, snap),
	}

	local msgs = filtered_messages(state)
	local total_msgs = safe_num(snap.total_messages, #get_messages(snap))
	local shown_all = #get_messages(snap)

	local feed_head_spans: { Span } = {
		ui.span(t("board.messages_head"), "strong muted"),
		ui.span(string.format(" (%d)", #msgs), "mono dim"),
	}
	if total_msgs > shown_all then
		table.insert(feed_head_spans, ui.span("  " .. t("board.more_messages_note", { shown = shown_all, total = total_msgs }), "dim"))
	end

	local feed_head_children: { Node } = {
		ui.node("text", { key = "feed-head", spans = feed_head_spans }),
	}
	if next(state.expanded_seqs) ~= nil then
		table.insert(feed_head_children, ui.button(t("board.btn_collapse_all"), {
			size = "sm",
			variant = "quiet",
			actions = { click = "collapse_all_msgs" },
		}))
	end

	local msg_nodes: { Node } = {}
	if #msgs == 0 then
		table.insert(msg_nodes, ui.node("empty", {
			key = "msgs-empty",
			icon = "info",
			title = t("board.no_messages"),
		}))
	else
		for _, m in msgs do
			table.insert(msg_nodes, build_message_card(state, m))
		end
	end

	table.insert(out, ui.node("col", { key = "feed-section", role = "sb-section" }, {
		ui.node("row", { key = "feed-head-row", justify = "between", align = "center" }, feed_head_children),
		ui.node("col", { key = "msg-list", role = "sb-msg-list" }, msg_nodes),
	}))

	return out
end

local function build_threads_content(state: BoardBlockState, snap: SwarmSnapshot): { Node }
	local members = get_members(snap)
	local messages = get_messages(snap)
	local board_seq = if snap.swarm then safe_num(snap.swarm.board_seq, 0) else 0
	local plan = snap.plan
	local threads = if plan and type(plan.threads) == "table" then plan.threads else {}

	local out: { Node } = {}
	if #threads > 0 then
		for idx, th in threads do
			local th_id = safe_str(th.id, "thread-" .. tostring(idx))
			local th_title = safe_str(th.title, th_id)
			local th_goal = safe_str(th.goal, "")
			local mset = get_thread_member_set(plan, th, members)

			local m_count = 0
			local task_rows: { Node } = {}
			local ordered_names: { string } = {}
			for mname, _ in mset do
				table.insert(ordered_names, mname)
			end
			table.sort(ordered_names)

			for _, mname in ordered_names do
				m_count += 1
				local mem = find_member_by_name(snap, mname)
				local mst = if mem then safe_str(mem.status, "waiting") else "waiting"
				local desc = if plan and type(plan.tasks) == "table" then safe_str(plan.tasks[mname], "") else ""
				if desc == "" then
					local read_seq = if mem then safe_num(mem.last_read_seq, 0) else 0
					local steps = if mem then safe_num(mem.step_count, 0) else 0
					desc = t("board.read_seq_short", { read = read_seq, total = board_seq })
					if steps > 0 then
						desc = desc .. " · " .. t("board.steps_short", { count = steps })
					end
				end
				table.insert(task_rows, ui.node("col", { key = "tht-" .. th_id .. "-" .. mname, role = "sb-thread-task-row" }, {
					ui.node("row", { key = "tht-who-" .. th_id .. "-" .. mname, role = "sb-thread-task-who", align = "center" }, {
						ui.node("text", {
							key = "tht-m-" .. th_id .. "-" .. mname,
							spans = { ui.span("@" .. mname, "strong accent") },
							wrap = "none",
						}),
						ui.badge(status_label(mst), status_tone(mst)),
					}),
					ui.node("text", {
						key = "tht-desc-" .. th_id .. "-" .. mname,
						role = "sb-thread-task-desc",
						spans = { ui.span(desc, "") },
					}),
				}))
			end

			if #task_rows == 0 then
				for tidx, raw_t in safe_table(th.tasks) do
					local tstr = safe_str(raw_t, "")
					if tstr ~= "" then
						table.insert(task_rows, ui.node("col", { key = "tht-raw-" .. th_id .. "-" .. tostring(tidx), role = "sb-thread-task" }, {
							ui.node("text", { key = "tht-rtxt-" .. th_id .. "-" .. tostring(tidx), spans = { ui.span(tstr, "") } }),
						}))
					end
				end
			end

			local msg_count = 0
			for _, m in messages do
				if mset[safe_str(m.agent, "")] then
					msg_count += 1
				end
			end

			local card_kids: { Node } = {
				ui.node("row", { key = "th-head-" .. th_id, role = "sb-thread-head", justify = "between", align = "center" }, {
					ui.node("row", { key = "th-hl-" .. th_id, role = "sb-thread-head-left", align = "center" }, {
						ui.node("text", {
							key = "th-title-" .. th_id,
							role = "sb-thread-title",
							spans = { ui.span(th_title, "strong") },
							wrap = "none",
						}),
						ui.badge(t("board.thread_members", { count = m_count }), "muted"),
						ui.badge(t("board.thread_msgs", { count = msg_count }), "info"),
					}),
					ui.node("row", { key = "th-hr-" .. th_id, role = "sb-thread-head-right", align = "center" }, {
						ui.button(t("board.btn_filter_thread"), {
							size = "sm",
							variant = "quiet",
							actions = { click = "open_thread=" .. th_id },
						}),
					}),
				}),
			}
			if th_goal ~= "" then
				table.insert(card_kids, ui.node("text", { key = "th-goal-" .. th_id, spans = { ui.span(th_goal, "muted") } }))
			end
			if #task_rows > 0 then
				table.insert(card_kids, ui.node("col", { key = "th-tasks-" .. th_id, role = "sb-thread-tasks" }, task_rows))
			end

			table.insert(out, ui.node("col", { key = "th-" .. th_id, role = "sb-thread-card" }, card_kids))
		end
		return out
	end

	-- Fallback grouping by member when plan.json has no threads.
	table.insert(out, ui.node("text", {
		key = "th-fallback-note",
		spans = { ui.span(t("board.no_threads"), "muted") },
	}))
	for _, mem in members do
		if state.active_only and (mem.killed or mem.status == "killed") then
			continue
		end
		local count = 0
		local latest = ""
		for _, m in messages do
			if safe_str(m.agent, "") == mem.name then
				count += 1
				latest = safe_str(m.preview, safe_str(m.text, ""))
			end
		end
		local st = safe_str(mem.status, "waiting")
		local fkids: { Node } = {
			ui.node("row", { key = "thg-head-" .. mem.name, role = "sb-thread-head", justify = "between", align = "center" }, {
				ui.node("row", { key = "thg-l-" .. mem.name, role = "sb-thread-head-left", align = "center" }, {
					ui.node("text", { key = "thg-n-" .. mem.name, spans = { ui.span("@" .. mem.name, "strong accent") }, wrap = "none" }),
					ui.badge(status_label(st), status_tone(st)),
					ui.badge(t("board.fallback_group_msgs", { count = count }), "muted"),
				}),
				ui.node("row", { key = "thg-r-" .. mem.name, role = "sb-thread-head-right", align = "center" }, {
					ui.button(t("board.btn_filter_thread"), {
						size = "sm",
						variant = "quiet",
						actions = { click = "open_member=" .. mem.name },
					}),
				}),
			}),
			ui.node("text", {
				key = "thg-last-" .. mem.name,
				spans = { ui.span(if latest ~= "" then truncate_text(latest, 140) else t("board.no_posts_yet"), "muted") },
			}),
		}
		table.insert(out, ui.node("col", { key = "thg-" .. mem.name, role = "sb-thread-card" }, fkids))
	end
	return out
end

local function build_dock(state: BoardBlockState): Node
	local spans: { Span }
	if state.view_mode == "threads" then
		spans = {
			ui.span("1/2", "key"), ui.span(" " .. t("board.hint_view") .. " · ", "muted"),
			ui.span("a", "key"), ui.span(" " .. t("board.hint_active") .. " · ", "muted"),
			ui.span("r", "key"), ui.span(" " .. t("board.hint_refresh") .. " · ", "muted"),
			ui.span("g", "key"), ui.span(" " .. t("board.hint_focus") .. " · ", "muted"),
			ui.span("Esc", "key"), ui.span(" " .. t("board.hint_esc") .. " · ", "muted"),
			ui.span("q", "key"), ui.span(" " .. t("board.hint_close"), "muted"),
		}
	else
		spans = {
			ui.span("j/k", "key"), ui.span(" " .. t("board.hint_nav") .. " · ", "muted"),
			ui.span("Enter", "key"), ui.span(" " .. t("board.hint_expand") .. " · ", "muted"),
			ui.span("c", "key"), ui.span(" " .. t("board.hint_chat") .. " · ", "muted"),
			ui.span("d", "key"), ui.span(" " .. t("board.hint_activity") .. " · ", "muted"),
			ui.span("1/2", "key"), ui.span(" " .. t("board.hint_view") .. " · ", "muted"),
			ui.span("Esc/q", "key"), ui.span(" " .. t("board.hint_close"), "muted"),
		}
	end
	return ui.node("row", { key = "dock", role = "sb-dock", justify = "between" }, {
		ui.node("text", {
			key = "dock-hints",
			role = "sb-dock-hints",
			spans = spans,
			wrap = "none",
		}),
	})
end

-- ==========================================================================
-- Interaction Helpers
-- ==========================================================================

local function move_selected_message(state: BoardBlockState, delta: number): boolean
	local msgs = filtered_messages(state)
	if #msgs == 0 then
		return false
	end
	local idx = #msgs
	if state.selected_seq ~= nil then
		for i, m in msgs do
			if m.seq == state.selected_seq then
				idx = i
				break
			end
		end
	end
	local next_idx = math.clamp(idx + delta, 1, #msgs)
	if msgs[next_idx].seq == state.selected_seq then
		return false
	end
	state.selected_seq = msgs[next_idx].seq
	pcall(state.cx.frame, state.cx, { { "reveal", FEED_SCROLL_ID .. ".feed-section.msg-list.msg-" .. tostring(state.selected_seq), "nearest" } })
	return true
end

local function toggle_activity_for_member(state: BoardBlockState, member_name: string)
	if state.activity_member == member_name then
		state.activity_member = nil
		state.activity_conv_id = nil
		state.activity_items = nil
		state.activity_loading = false
		return
	end
	local mem = find_member_by_name(state.snap, member_name)
	local conv_id = if mem then safe_str(mem.conversation_id, "") else ""
	if conv_id == "" then
		return
	end
	state.activity_member = member_name
	state.activity_conv_id = conv_id
	state.activity_items = {}
	state.activity_loading = true
	refresh_block(state, false)
end

local function focus_paired_agy(state: BoardBlockState, cx: BlockCx, window_key: string?)
	if state.agy_pane ~= nil then
		cx:open("tern-swarm-board:focus_agy?pane=" .. tostring(state.agy_pane), { window = window_key })
	end
end

local function close_this_board(cx: BlockCx, window_key: string?)
	cx:open("tern-swarm-board:close?pane=" .. tostring(cx.pane), { window = window_key })
end

local function resume_following(state: BoardBlockState)
	state.locked_swarm = false
	state.non_swarm_notice = false
	state.switcher_open = false
	if state.agy_pane ~= nil then
		local info = last_discover_panes[tostring(state.agy_pane)]
		if type(info) == "table" and safe_bool(info.has_swarm) and safe_str(info.swarm_id, "") ~= "" then
			local target_id = safe_str(info.swarm_id, "")
			if target_id ~= state.swarm_id then
				state.swarm_id = target_id
				state.member_filter = nil
				state.thread_filter_id = nil
				state.thread_filter_title = nil
				state.thread_filter_members = nil
				state.activity_member = nil
				state.activity_conv_id = nil
				state.activity_items = nil
				state.last_board_seq = 0
				refresh_block(state, false)
			end
		end
	end
end

local function switch_to_swarm(state: BoardBlockState, target_swarm_id: string)
	if target_swarm_id == "" then
		return
	end
	state.swarm_id = target_swarm_id
	state.locked_swarm = true
	state.non_swarm_notice = false
	state.switcher_open = false
	state.member_filter = nil
	state.thread_filter_id = nil
	state.thread_filter_title = nil
	state.thread_filter_members = nil
	state.activity_member = nil
	state.activity_conv_id = nil
	state.activity_items = nil
	state.expanded_seqs = {}
	state.selected_seq = nil
	state.last_board_seq = 0
	state.active_req_seq = state.req_seq + 1
	state.snap = nil
	refresh_block(state, false)
end

-- ==========================================================================
-- Block Registration (`swarm-board.board`)
-- ==========================================================================

tern.block.define("board", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): BoardBlockState
		local agy_pane_str = if args and type(args[1]) == "string" then args[1] else ""
		local agy_pane = tonumber(agy_pane_str)
		local swarm_id = if args and type(args[2]) == "string" then args[2] else ""
		local cwd = if args and type(args[3]) == "string" and args[3] ~= "" then args[3] else (cx.cwd or "")

		local saved_view = if type(saved) == "table" and (saved.view_mode == "board" or saved.view_mode == "threads")
			then saved.view_mode
			else "board"
		local saved_active = if type(saved) == "table" and type(saved.active_only) == "boolean"
			then saved.active_only
			else true
		local saved_chat = if type(saved) == "table" and type(saved.chat_only) == "boolean"
			then saved.chat_only
			else false
		local saved_follow = if type(saved) == "table" and type(saved.auto_follow) == "boolean"
			then saved.auto_follow
			else true
		local saved_members_collapsed = if type(saved) == "table" and type(saved.members_collapsed) == "boolean"
			then saved.members_collapsed
			else false

		local state: BoardBlockState = {
			cx = cx,
			agy_pane = agy_pane,
			swarm_id = swarm_id,
			cwd = cwd,
			view_mode = saved_view,
			active_only = saved_active,
			chat_only = saved_chat,
			members_collapsed = saved_members_collapsed,
			member_filter = nil,
			thread_filter_id = nil,
			thread_filter_title = nil,
			thread_filter_members = nil,
			auto_follow = saved_follow,
			locked_swarm = false,
			non_swarm_notice = false,
			switcher_open = false,
			activity_member = nil,
			activity_conv_id = nil,
			activity_items = nil,
			activity_loading = false,
			expanded_seqs = {},
			selected_seq = nil,
			last_board_seq = 0,
			pending_scroll_end = false,
			snap = nil,
			all_swarms = cached_swarms,
			loading = true,
			in_flight = false,
			pending_refresh = false,
			req_seq = 0,
			active_req_seq = 0,
			error_msg = nil,
		}

		running_blocks[cx.pane] = state
		-- Re-hydrate pairs on hot-reload; queue self-close if another live board already owns this AGY pane.
		if agy_pane then
			local existing = pairs_by_agy[agy_pane]
			if existing and existing.board_pane ~= cx.pane and running_blocks[existing.board_pane] ~= nil then
				closing_from_agy[cx.pane] = true
				pending_close_boards[cx.pane] = true
			else
				pairs_by_agy[agy_pane] = {
					agy_pane = agy_pane,
					board_pane = cx.pane,
					paired_swarm_id = swarm_id,
					board_swarm_id = swarm_id,
					had_real_swarm = (swarm_id ~= ""),
					window_key = nil,
				}
				board_to_agy[cx.pane] = agy_pane
			end
		end

		refresh_block(state, false)
		schedule_poll_timer()
		return state
	end,

	title = function(state: BoardBlockState): string
		if state.snap and state.snap.swarm and safe_str(state.snap.swarm.title, "") ~= "" then
			return t("board.title", { name = safe_str(state.snap.swarm.title, "") })
		end
		return t("board.title_empty")
	end,

	save = function(state: BoardBlockState): any
		return {
			view_mode = state.view_mode,
			active_only = state.active_only,
			chat_only = state.chat_only,
			auto_follow = state.auto_follow,
			members_collapsed = state.members_collapsed,
		}
	end,

	unmount = function(state: BoardBlockState)
		local bid = state.cx.pane
		if running_blocks[bid] == state then
			running_blocks[bid] = nil
		end
		pending_close_boards[bid] = nil
		if next(running_blocks) == nil then
			stop_poll_timer()
		end
	end,

	view = function(state: BoardBlockState): BlockView
		local root_children: { Node } = {
			build_header(state),
		}
		for _, b in build_banners(state) do
			table.insert(root_children, b)
		end

		local snap = state.snap
		if state.view_mode == "board" and snap and snap.found then
			table.insert(root_children, build_filter_bar(state))
		end

		local scroll_children: { Node } = {}
		if state.error_msg and state.error_msg ~= "" and not snap then
			table.insert(scroll_children, ui.node("empty", {
				key = "err-empty",
				icon = "alert",
				title = t("board.error_title"),
				text = state.error_msg,
			}))
		elseif not snap then
			table.insert(scroll_children, ui.progress(nil, t("board.loading")))
		elseif not snap.found then
			table.insert(scroll_children, ui.node("empty", {
				key = "no-swarm",
				icon = "sparkle",
				title = t("board.empty_title"),
				text = t("board.empty_desc"),
			}))
		elseif state.view_mode == "threads" then
			scroll_children = build_threads_content(state, snap)
		else
			scroll_children = build_board_content(state, snap)
		end

		table.insert(root_children, ui.node("col", { key = "body", role = "sb-body", grow = 1 }, {
			ui.node("scroll", {
				key = "feed-scroll",
				role = "sb-scroll",
				bar = "auto",
				grow = 1,
			}, scroll_children),
		}))

		return {
			main = ui.node("col", { key = "root", role = "sb-root", grow = 1 }, root_children),
			dock = build_dock(state),
		}
	end,

	event = function(state: BoardBlockState, ev: UiEvent, cx: BlockCx)
		if (ev.ev == "follow" or ev.ev == "scroll") and ev.id == FEED_SCROLL_ID then
			if ev.ev == "follow" then
				if ev.value == "0" then
					state.auto_follow = false
				elseif ev.value == "1" then
					state.auto_follow = true
				end
			elseif ev.ev == "scroll" then
				local val = ev.value
				if type(val) == "table" then
					local at_bottom = val.at_bottom
					if at_bottom == false then
						state.auto_follow = false
					elseif type(val.top) == "number" and type(val.height) == "number" and type(val.scroll_height) == "number" then
						state.auto_follow = (val.top + val.height >= val.scroll_height - 24)
					end
				elseif val == "0" then
					state.auto_follow = false
				end
			end
			return
		end

		if ev.ev ~= "action" then
			return
		end

		local act = ev.act or ""
		local val = ev.value

		if act == "view" and (val == "board" or val == "threads") then
			state.view_mode = val
		elseif act == "toggle_active" then
			state.active_only = not state.active_only
		elseif act == "toggle_members_fold" then
			state.members_collapsed = not state.members_collapsed
		elseif act == "collapse_all_msgs" then
			state.expanded_seqs = {}
		elseif act == "toggle_switcher" then
			state.switcher_open = not state.switcher_open
		elseif act == "refresh" then
			refresh_block(state, false)
		elseif act == "close_board" then
			close_this_board(cx, ev.window)
		elseif act == "notice_keep" then
			state.non_swarm_notice = false
			state.locked_swarm = true
		elseif act == "notice_switch" then
			state.switcher_open = true
		elseif act == "resume_follow" then
			resume_following(state)
		elseif act == "switch_swarm" and type(val) == "string" then
			switch_to_swarm(state, val)
		elseif act == "chat_only" then
			state.chat_only = (val == "1")
			sync_selected_message(state)
		elseif act == "clear_filter" then
			state.member_filter = nil
			state.thread_filter_id = nil
			state.thread_filter_title = nil
			state.thread_filter_members = nil
			sync_selected_message(state)
		elseif act == "toggle_follow" then
			state.auto_follow = not state.auto_follow
			if state.auto_follow then
				scroll_feed_to_end(state)
			end
		elseif act == "filter_member" and type(val) == "string" then
			if state.member_filter == val then
				state.member_filter = nil
			else
				state.member_filter = val
				state.thread_filter_id = nil
				state.thread_filter_title = nil
				state.thread_filter_members = nil
			end
			sync_selected_message(state)
		elseif act == "toggle_activity" and type(val) == "string" then
			toggle_activity_for_member(state, val)
		elseif act == "close_activity" then
			state.activity_member = nil
			state.activity_conv_id = nil
			state.activity_items = nil
			state.activity_loading = false
		elseif act == "toggle_msg" and type(val) == "string" then
			local seq = tonumber(val)
			if seq then
				state.selected_seq = seq
				state.expanded_seqs[seq] = not (state.expanded_seqs[seq] == true)
			end
		elseif act == "copy_msg" and type(val) == "string" then
			local seq = tonumber(val)
			if seq then
				for _, m in get_messages(state.snap) do
					if m.seq == seq then
						cx:copy(safe_str(m.text, ""))
						cx:toast("success", t("board.copied_toast", { seq = seq }))
						break
					end
				end
			end
		elseif act == "open_file" and type(val) == "string" then
			local seq_str, fidx_str = string.match(val, "^(%d+):(%d+)$")
			local seq = tonumber(seq_str)
			local fidx = tonumber(fidx_str)
			if seq and fidx then
				for _, m in get_messages(state.snap) do
					if m.seq == seq then
						local files = safe_table(m.files)
						local chip = files[fidx]
						if type(chip) == "table" and safe_str(chip.path, "") ~= "" then
							local fpath = safe_str(chip.path, "")
							local fline = safe_num(chip.line, 0)
							local url = "tern-swarm-board:open?path="
								.. url_encode(fpath)
								.. "&line="
								.. tostring(fline)
								.. "&cwd="
								.. url_encode(state.cwd)
							cx:open(url, { window = ev.window })
						end
						break
					end
				end
			end
		elseif act == "open_thread" and type(val) == "string" then
			local plan = if state.snap then state.snap.plan else nil
			local threads = if plan and type(plan.threads) == "table" then plan.threads else {}
			local members = get_members(state.snap)
			for idx, th in threads do
				local tid = safe_str(th.id, "thread-" .. tostring(idx))
				if tid == val then
					state.thread_filter_id = tid
					state.thread_filter_title = safe_str(th.title, tid)
					state.thread_filter_members = get_thread_member_set(plan, th, members)
					state.member_filter = nil
					state.view_mode = "board"
					sync_selected_message(state)
					break
				end
			end
		elseif act == "open_member" and type(val) == "string" then
			state.member_filter = val
			state.thread_filter_id = nil
			state.thread_filter_title = nil
			state.thread_filter_members = nil
			state.view_mode = "board"
			sync_selected_message(state)
		end
	end,

	key = function(state: BoardBlockState, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.name

		if k == "j" or k == "down" then
			return move_selected_message(state, 1)
		elseif k == "k" or k == "up" then
			return move_selected_message(state, -1)
		elseif k == "enter" or k == "space" then
			local sel = find_selected_message(state)
			if not sel then
				return false
			end
			state.expanded_seqs[sel.seq] = not (state.expanded_seqs[sel.seq] == true)
			return true
		elseif k == "1" then
			state.view_mode = "board"
			return true
		elseif k == "2" then
			state.view_mode = "threads"
			return true
		elseif k == "a" then
			state.active_only = not state.active_only
			return true
		elseif k == "c" then
			state.chat_only = not state.chat_only
			sync_selected_message(state)
			return true
		elseif k == "d" then
			local target_name: string? = nil
			local sel = find_selected_message(state)
			if sel and safe_str(sel.agent, "") ~= "" then
				target_name = safe_str(sel.agent, "")
			elseif state.member_filter and state.member_filter ~= "" then
				target_name = state.member_filter
			else
				for _, m in get_members(state.snap) do
					if not m.killed and safe_str(m.conversation_id, "") ~= "" then
						target_name = m.name
						break
					end
				end
			end
			if not target_name then
				return false
			end
			toggle_activity_for_member(state, target_name)
			return true
		elseif k == "f" then
			state.auto_follow = not state.auto_follow
			if state.auto_follow then
				scroll_feed_to_end(state)
			end
			return true
		elseif k == "y" then
			local sel = find_selected_message(state)
			if not sel then
				return false
			end
			cx:copy(safe_str(sel.text, ""))
			cx:toast("success", t("board.copied_toast", { seq = sel.seq }))
			return true
		elseif k == "r" or k == "f5" then
			refresh_block(state, false)
			return true
		elseif k == "g" then
			focus_paired_agy(state, cx, nil)
			return true
		elseif k == "escape" then
			if state.switcher_open then
				state.switcher_open = false
				return true
			elseif state.activity_member ~= nil then
				state.activity_member = nil
				state.activity_conv_id = nil
				state.activity_items = nil
				state.activity_loading = false
				return true
			elseif state.member_filter ~= nil or state.thread_filter_id ~= nil then
				state.member_filter = nil
				state.thread_filter_id = nil
				state.thread_filter_title = nil
				state.thread_filter_members = nil
				sync_selected_message(state)
				return true
			end
			-- Layered back never closes the board: fall back to focusing left AGY pane.
			focus_paired_agy(state, cx, nil)
			return true
		elseif k == "q" then
			close_this_board(cx, nil)
			return true
		end

		return false
	end,
})
