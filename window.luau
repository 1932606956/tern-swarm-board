--!strict
-- AGY Swarm Board — Tern Window Runtime:
-- 1. NO global shortcuts (`keys` omitted on all `tern.command` calls).
-- 2. Periodically sends candidate panes to Host (`discover_tick`) and obeys auto-open
--    actions only when the target AGY pane is visible (not parked/floating/zoomed/inactive tab).
-- 3. Opens read-only right split (`dir = "right"`, `ratio = 0.42`, `focus = false`).
-- 4. Provides per-window focused-pane statusbar widget (`swarm-board/status`) + `chrome.status`.
-- 5. Cascades AGY pane close -> close paired board pane via Host coordinator.
-- 6. Claims `tern-swarm-board:*` links (E-SafeNet decrypted glimpse fallback -> `cx.docs:open`).

local t = tern.i18n.t

local BLOCK_KIND = "swarm-board.board"
local ESF_PREVIEW_KIND = "esafenet-diff.preview"
local ESAFENET_MAGIC = "E-SafeNet\0\0\0LOCK"
local POLL_MS = 2500

local NON_AGY_STEMS: { [string]: boolean } = {
	omp = true,
	claude = true,
	codex = true,
	copilot = true,
	vibe = true,
}

local SKIP_PREVIEW_EXT: { [string]: boolean } = {
	png = true, jpg = true, jpeg = true, gif = true, webp = true, bmp = true, ico = true,
	mp4 = true, mov = true, webm = true, mkv = true, avi = true,
	mp3 = true, wav = true, flac = true, ogg = true, m4a = true,
	zip = true, tar = true, gz = true, ["7z"] = true, rar = true,
	exe = true, dll = true, pdb = true, obj = true, lib = true, so = true, dylib = true,
	pdf = true, ttf = true, otf = true, woff = true, woff2 = true,
	sqlite = true, db = true,
}

-- ==========================================================================
-- Window State
-- ==========================================================================

local unloaded = false
local poll_handle: TimerHandle? = nil
local discover_in_flight = false
local pane_status: { [string]: any } = {}
local agy_to_board: { [string]: number } = {}
local pending_force_open: { [string]: boolean } = {}
local last_cx: WindowCx? = nil

-- ==========================================================================
-- Helpers
-- ==========================================================================

local function norm_slashes(p: string): string
	return (string.gsub(p, "\\", "/"))
end

local function first_token(raw: string): (string, string)
	local s = string.gsub(raw or "", "^%s+", "")
	if s == "" then
		return "", ""
	end
	local q = string.sub(s, 1, 1)
	if q == "\"" or q == "'" then
		local close_idx = string.find(s, q, 2, true)
		if close_idx then
			return string.sub(s, 2, close_idx - 1), string.sub(s, close_idx + 1)
		end
		return string.sub(s, 2), ""
	end
	local sp = string.find(s, "%s")
	if sp then
		return string.sub(s, 1, sp - 1), string.sub(s, sp + 1)
	end
	return s, ""
end

local function program_stem(raw: string): string
	local tok = first_token(raw)
	if tok == "" then
		return ""
	end
	tok = string.gsub(tok, "^[\"']", "")
	tok = string.gsub(tok, "[\"']$", "")
	local base = string.match(norm_slashes(tok), "([^/]+)$") or tok
	base = string.lower(base)
	base = string.gsub(base, "%.exe$", "")
	base = string.gsub(base, "%.cmd$", "")
	base = string.gsub(base, "%.com$", "")
	base = string.gsub(base, "%.bat$", "")
	return base
end

local function is_agy_command(line: string): boolean
	local tok, rest = first_token(line)
	local stem = program_stem(tok)
	if stem == "agy" then
		return true
	end
	if stem == "tern" then
		local r = string.lower(rest)
		local has_acp = (string.match(r, "%f[%w%-]acp%f[^%w%-]") ~= nil)
		local has_typed_agy = (string.match(r, "%-%-typed=agy%f[^%w%-_]") ~= nil)
			or (string.match(r, "%-%-typed%s+agy%f[^%w%-_]") ~= nil)
		return has_acp and has_typed_agy
	end
	return false
end

local function url_decode(s: string): string
	local plus_fixed = string.gsub(s, "%+", " ")
	return (string.gsub(plus_fixed, "%%(%x%x)", function(hex)
		local n = tonumber(hex, 16)
		return if n then string.char(n) else ""
	end))
end

local function parse_query_param(url: string, key: string): string?
	local q = string.match(url, "%?(.+)$")
	if not q then
		return nil
	end
	for part in string.gmatch(q, "[^&]+") do
		local k, v = string.match(part, "^([^=]+)=(.*)$")
		if k == key and v then
			return url_decode(v)
		end
	end
	return nil
end

local function safe_num(v: any, fallback: number): number
	if type(v) == "number" then
		return v
	end
	local n = tonumber(v)
	return if n then n else fallback
end

local function safe_str(v: any, fallback: string): string
	if type(v) == "string" then
		return v
	end
	if v == nil or v == tern.json.null then
		return fallback
	end
	return tostring(v)
end

local function is_abs_path(p: string): boolean
	if string.match(p, "^[A-Za-z]:[\\/]") ~= nil then
		return true
	end
	if string.sub(p, 1, 1) == "/" or string.sub(p, 1, 2) == "\\\\" then
		return true
	end
	return false
end

local function resolve_target_path(raw_path: string, cwd: string?): string
	if is_abs_path(raw_path) then
		return raw_path
	end
	if cwd and cwd ~= "" then
		local base = norm_slashes(cwd)
		if string.sub(base, -1) == "/" then
			base = string.sub(base, 1, -2)
		end
		local rel = string.gsub(norm_slashes(raw_path), "^%./", "")
		return base .. "/" .. rel
	end
	return raw_path
end

local function is_esafenet_encrypted(path: string): boolean
	if path == "" then
		return false
	end
	local ext = string.match(string.lower(path), "%.([a-z0-9_]+)$")
	if ext and SKIP_PREVIEW_EXT[ext] then
		return false
	end
	local ok, raw = pcall(function()
		return tern.fs.read(path, 4 * 1024 * 1024)
	end)
	if not ok or type(raw) ~= "string" or #raw < 32 then
		return false
	end
	local head = string.sub(raw, 1, 128)
	return string.find(head, ESAFENET_MAGIC, 1, true) ~= nil
end

local function has_esafenet_preview_block(cx: WindowCx): boolean
	local ok, btypes = pcall(function()
		return cx.session:block_types()
	end)
	if not ok or type(btypes) ~= "table" then
		return false
	end
	for _, bt in btypes do
		if bt.kind == ESF_PREVIEW_KIND then
			return true
		end
	end
	return false
end

local function is_board_pane_info(p: PaneInfo): boolean
	return p.block == BLOCK_KIND or p.program == BLOCK_KIND
end

local function is_pane_visible_for_split(cx: WindowCx, pane_id: number): boolean
	local info = cx.session:pane(pane_id)
	if not info then
		return false
	end
	if info.parked == true or info.floating == true then
		return false
	end
	local tab_id = info.tab or cx.session:tab_of(pane_id)
	if tab_id == nil then
		return false
	end
	local focused = cx.session:focused()
	if focused ~= nil then
		local active_tab = cx.session:tab_of(focused)
		if active_tab ~= nil and active_tab ~= tab_id then
			return false
		end
	end
	local ok_layout, layout = pcall(function()
		return cx.session:layout(tab_id)
	end)
	if ok_layout and type(layout) == "table" and layout.zoomed == true then
		return false
	end
	return true
end

local function find_board_pane_beside(cx: WindowCx, agy_pane: number): number?
	local target_tab = cx.session:tab_of(agy_pane)
	local mapped = agy_to_board[tostring(agy_pane)]
	if mapped ~= nil then
		local minfo = cx.session:pane(mapped)
		if minfo and is_board_pane_info(minfo) then
			if target_tab == nil or cx.session:tab_of(mapped) == target_tab then
				return mapped
			end
		end
	end
	-- Enforce at most one live swarm-board.board pane per tab even when mapped is nil.
	if target_tab ~= nil then
		for _, p in cx.session:panes() do
			if is_board_pane_info(p) and cx.session:tab_of(p.pane) == target_tab then
				return p.pane
			end
		end
	end
	return nil
end

local function open_board_split(cx: WindowCx, agy_pane: number?, swarm_id: string, cwd: string)
	if agy_pane ~= nil then
		if find_board_pane_beside(cx, agy_pane) ~= nil then
			return
		end
		local pane = cx:new_block(BLOCK_KIND, { tostring(agy_pane), swarm_id, cwd }, "beside", {
			target = agy_pane,
			dir = "right",
			ratio = 0.42,
			focus = false,
		})
		if pane == nil then
			pcall(function()
				cx.hosts:send(nil, { kind = "release_lease", agy_pane = agy_pane }, { timeout_ms = 2000 })
			end)
			cx:toast("error", t("window.host_not_loaded"), t("window.host_not_loaded_sub"))
			return
		end
		agy_to_board[tostring(agy_pane)] = pane
		pcall(function()
			cx.hosts:send(nil, {
				kind = "register_pair",
				agy_pane = agy_pane,
				board_pane = pane,
				swarm_id = swarm_id,
				cwd = cwd,
			}, { timeout_ms = 3000 })
		end)
		return
	end

	-- Fallback when no specific AGY pane is focused.
	local pane = cx:new_block(BLOCK_KIND, { "", swarm_id, cwd }, "beside", {
		dir = "right",
		ratio = 0.42,
		focus = false,
	})
	if pane == nil then
		cx:toast("error", t("window.host_not_loaded"), t("window.host_not_loaded_sub"))
	end
end

local function target_pane_for_command(cx: WindowCx): (number?, string)
	local focused = cx.session:focused()
	if focused ~= nil then
		local info = cx.session:pane(focused)
		if info then
			return focused, info.cwd or ""
		end
	end
	for _, p in cx.session:panes() do
		if not is_board_pane_info(p) and p.cwd and p.cwd ~= "" then
			return p.pane, p.cwd
		end
	end
	return nil, ""
end

local function collect_candidates(cx: WindowCx): ({ any }, { [string]: boolean }, { number })
	local agent_hints: { [number]: boolean } = {}
	local non_agy_panes: { [number]: boolean } = {}
	local ok_agents, agents = pcall(function()
		return cx.agents:list()
	end)
	if ok_agents and type(agents) == "table" then
		for _, ag in agents do
			local cmd = ag.command or ""
			local has_omp_file = (type(ag.omp_session_file) == "string" and ag.omp_session_file ~= "")
			if has_omp_file or NON_AGY_STEMS[program_stem(cmd)] then
				non_agy_panes[ag.pane] = true
			elseif is_agy_command(cmd) then
				agent_hints[ag.pane] = true
			end
		end
	end

	local focused = cx.session:focused()
	local candidates: { any } = {}
	local visible_map: { [string]: boolean } = {}
	local live_boards: { number } = {}

	for _, p in cx.session:panes() do
		if is_board_pane_info(p) then
			table.insert(live_boards, p.pane)
			continue
		end
		if p.exited ~= nil then
			continue
		end
		local cwd = p.cwd or ""
		if cwd == "" then
			continue
		end
		local running_line = if p.running and type(p.running.line) == "string" then p.running.line else ""
		local prog = p.program or ""
		local title = p.title or ""

		-- Hard-exclude non-AGY agents (OMP, Claude, Codex, Copilot, Vibe) so paths/args containing "agy" never misfire.
		if non_agy_panes[p.pane] or NON_AGY_STEMS[program_stem(prog)] or NON_AGY_STEMS[program_stem(running_line)] then
			continue
		end

		local is_agy_hint = (agent_hints[p.pane] == true)
			or (program_stem(prog) == "agy")
			or is_agy_command(running_line)

		table.insert(candidates, {
			pane = p.pane,
			cwd = cwd,
			title = title,
			program = prog,
			kind = p.kind or "terminal",
			running_line = running_line,
			is_agy_hint = is_agy_hint,
			focused = (focused ~= nil and p.pane == focused),
		})
		if is_pane_visible_for_split(cx, p.pane) then
			visible_map[tostring(p.pane)] = true
		end
	end

	return candidates, visible_map, live_boards
end

-- ==========================================================================
-- Periodic Discovery Tick
-- ==========================================================================

local function run_discover_tick(cx: WindowCx?)
	local wcx = cx or last_cx
	if unloaded or not wcx or discover_in_flight then
		return
	end
	last_cx = wcx

	local candidates, visible_map, live_boards = collect_candidates(wcx)
	if #candidates == 0 and #live_boards == 0 and next(pending_force_open) == nil then
		return
	end

	local forces_snapshot = pending_force_open
	pending_force_open = {}
	discover_in_flight = true

	pcall(function()
		wcx.hosts:send(nil, {
			kind = "discover_tick",
			panes = candidates,
			visible_panes = visible_map,
			board_panes = live_boards,
			force_open_panes = forces_snapshot,
			focused_pane = wcx.session:focused(),
		}, { timeout_ms = 8000 }):next(function(res: any, _err: string?, ncx: WindowCx?)
			discover_in_flight = false
			if unloaded then
				return
			end
			if type(res) ~= "table" or res.ok ~= true then
				-- Restore force triggers if host was temporarily busy.
				if type(res) == "table" and res.busy == true then
					for k, v in forces_snapshot do
						if v then
							pending_force_open[k] = true
						end
					end
				end
				return
			end

			if type(res.panes) == "table" then
				pane_status = res.panes
			end
			if type(res.pairs) == "table" then
				agy_to_board = res.pairs
			end

			local act_cx = ncx or last_cx
			if act_cx and type(res.actions) == "table" then
				for _, act in res.actions do
					if type(act) == "table" and act.op == "open" then
						local agy_id = tonumber(act.agy_pane)
						if agy_id and is_pane_visible_for_split(act_cx, agy_id) then
							open_board_split(act_cx, agy_id, safe_str(act.swarm_id, ""), safe_str(act.cwd, ""))
						elseif agy_id then
							pcall(function()
								act_cx.hosts:send(nil, { kind = "release_lease", agy_pane = agy_id }, { timeout_ms = 2000 })
							end)
						end
					elseif type(act) == "table" and act.op == "close" then
						local bpane = tonumber(act.board_pane)
						if bpane then
							pcall(function()
								act_cx.layout:close(bpane)
							end)
						end
					end
				end
			end

			pcall(tern.chrome.refresh)
		end)
	end)
end

local function cancel_poll_loop()
	if poll_handle ~= nil then
		pcall(function()
			poll_handle:cancel()
		end)
		poll_handle = nil
	end
end

local function schedule_poll_loop()
	if unloaded or poll_handle ~= nil then
		return
	end
	poll_handle = tern.timer(POLL_MS, function(tcx: WindowCx?)
		poll_handle = nil
		if unloaded then
			return
		end
		run_discover_tick(tcx)
		schedule_poll_loop()
	end)
end

-- ==========================================================================
-- Statusbar Widget (`swarm-board/status`) & Plugin Segment
-- ==========================================================================

local function compute_chip_for_pane(pane: StatusPaneInfo?): (string, string, string, string?, { WidgetCardRow }?)
	if not pane then
		return t("widget.chip_empty"), "sparkle", "muted", nil, nil
	end
	local info = pane_status[tostring(pane.pane)]
	if type(info) ~= "table" or info.has_swarm ~= true then
		return t("widget.chip_empty"), "sparkle", "muted", nil, nil
	end

	local working = safe_num(info.working_members, 0)
	local waiting = safe_num(info.waiting_members, 0)
	local active = safe_num(info.active_members, 0)
	local killed = safe_num(info.killed_members, 0)
	local seq = safe_num(info.board_seq, 0)
	local title = safe_str(info.title, "Swarm")
	local match_src = safe_str(info.match_source, "")

	local text = if working > 0
		then t("widget.chip_active", { working = working, active = active, seq = seq })
		else t("widget.chip_idle", { active = active, seq = seq })
	local tone = if working > 0 then "accent" else "info"
	local tip = t("widget.tooltip_active", { title = title })

	local card: { WidgetCardRow } = {
		{
			id = "head",
			label = title,
			text = string.format("%d/%d/%d · #%d", working, waiting, killed, seq),
			tone = if working > 0 then "accent" else "ok",
			actions = {
				{ id = "toggle", label = t("widget.card_btn_toggle") },
				{ id = "refresh", label = t("widget.card_btn_refresh") },
			},
		},
		{ label = t("widget.card_working"), text = tostring(working), tone = if working > 0 then "accent" else "muted" },
		{ label = t("widget.card_waiting"), text = tostring(waiting), tone = "muted" },
		{ label = t("widget.card_killed"), text = tostring(killed), tone = "muted" },
		{ label = t("widget.card_seq"), text = "#" .. tostring(seq), tone = "muted" },
	}
	if match_src ~= "" then
		local match_label = if match_src == "hook"
			then t("widget.match_hook")
			elseif match_src == "title_cwd" then t("widget.match_title_cwd")
			elseif match_src == "cwd_swarm" then t("widget.match_cwd_swarm")
			else match_src
		table.insert(card, { label = t("widget.card_match"), text = match_label, tone = "muted" })
	end
	return text, "sparkle", tone, tip, card
end

tern.chrome.widget("status", {
	name = t("widget.name"),
	description = t("widget.description"),
	icon = "sparkle",
	styles = { "text" },
	render = function(pane: StatusPaneInfo?): WidgetView?
		local info = if pane then pane_status[tostring(pane.pane)] else nil
		if type(info) ~= "table" or info.has_swarm ~= true then
			return nil
		end
		local text, icon, tone, tip, card = compute_chip_for_pane(pane)
		return {
			text = text,
			icon = icon,
			tone = tone,
			title = tip,
			command = "plugin.swarm-board.toggle",
			card = card,
		}
	end,
})

tern.chrome.status(function(pane: StatusPaneInfo): { StatusSegment }?
	local info = pane_status[tostring(pane.pane)]
	if type(info) ~= "table" or info.has_swarm ~= true then
		return nil
	end
	local text, icon, tone = compute_chip_for_pane(pane)
	return {
		{
			text = text,
			icon = icon,
			tone = tone,
			command = "plugin.swarm-board.toggle",
		},
	}
end)

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx): boolean?
	if ev.widget ~= "status" then
		return false
	end
	if ev.act == "toggle" then
		cx:action("plugin.swarm-board.toggle")
		return true
	elseif ev.act == "refresh" then
		cx:action("plugin.swarm-board.refresh")
		return true
	end
	return false
end)

-- ==========================================================================
-- Link Routing (`tern-swarm-board:*`)
-- ==========================================================================

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local url = link.url
	if string.sub(url, 1, 17) ~= "tern-swarm-board:" then
		return nil
	end
	local rest = string.sub(url, 18)
	local action = string.match(rest, "^([^%?]+)") or rest

	if action == "close" then
		local pane_str = parse_query_param(url, "pane")
		local target = tonumber(pane_str) or link.pane
		pcall(function()
			cx.layout:close(target)
		end)
		return { handled = true }
	elseif action == "focus_agy" then
		local pane_str = parse_query_param(url, "pane")
		local target = tonumber(pane_str)
		if target then
			local info = cx.session:pane(target)
			if not info then
				cx:toast("warning", t("window.toast_pane_missing"))
			elseif info.parked == true then
				pcall(function()
					cx.layout:unpark(target, { focus = true })
				end)
			else
				pcall(function()
					cx.layout:focus(target)
				end)
			end
		end
		return { handled = true }
	elseif action == "open" then
		local raw_path = parse_query_param(url, "path") or ""
		local line_num = safe_num(parse_query_param(url, "line"), 0)
		local cwd = parse_query_param(url, "cwd")
		if raw_path ~= "" then
			local full_path = resolve_target_path(raw_path, cwd)
			if is_esafenet_encrypted(full_path) and has_esafenet_preview_block(cx) then
				local p = cx:new_block(ESF_PREVIEW_KIND, { full_path, tostring(line_num), "code" }, "glimpse")
				if p ~= nil then
					pcall(function()
						cx.layout:focus(p)
					end)
					return { handled = true }
				end
			end
			local ok_open, open_err = pcall(function()
				cx.docs:open(full_path, {
					how = "glimpse",
					line = if line_num > 0 then line_num else nil,
				})
			end)
			if not ok_open then
				cx:toast("error", t("window.toast_open_failed"), tostring(open_err))
			end
		end
		return { handled = true }
	end

	return { handled = true }
end)

-- ==========================================================================
-- Window Events
-- ==========================================================================

tern.on("window_start", function(cx: WindowCx)
	last_cx = cx
	run_discover_tick(cx)
	schedule_poll_loop()
end)

tern.on("focus", function(_ev: FocusEvent, cx: WindowCx)
	last_cx = cx
	run_discover_tick(cx)
end)

tern.on("title", function(_ev: any, cx: WindowCx)
	last_cx = cx
	run_discover_tick(cx)
end)

tern.on("cwd", function(_ev: CwdEvent, cx: WindowCx)
	last_cx = cx
	run_discover_tick(cx)
end)

tern.on("agent_state", function(_ev: AgentStateEvent, cx: WindowCx)
	last_cx = cx
	run_discover_tick(cx)
end)

tern.on("command_started", function(ev: CommandStartedEvent, cx: WindowCx)
	last_cx = cx
	local line = string.gsub(ev.line or "", "^%s+", "")
	if string.match(string.lower(line), "^/?swarm%s+board") ~= nil then
		pending_force_open[tostring(ev.pane)] = true
		run_discover_tick(cx)
	end
end)

tern.on("pane_closed", function(ev: PaneLifecycleEvent, cx: WindowCx)
	last_cx = cx
	local closed_id = ev.pane
	pane_status[tostring(closed_id)] = nil
	pending_force_open[tostring(closed_id)] = nil
	if agy_to_board[tostring(closed_id)] ~= nil then
		agy_to_board[tostring(closed_id)] = nil
	end
	pcall(function()
		cx.hosts:send(nil, { kind = "pane_closed", pane = closed_id }, { timeout_ms = 3000 }):next(function(res: any, _err: string?, ncx: WindowCx?)
			local act_cx = ncx or last_cx
			if act_cx and type(res) == "table" and type(res.close_board_pane) == "number" then
				local bpane = res.close_board_pane
				pcall(function()
					act_cx.layout:close(bpane)
				end)
			end
		end)
	end)
end)

tern.on("unload", function()
	unloaded = true
	cancel_poll_loop()
end)

-- ==========================================================================
-- Palette Commands (NO global `keys`!)
-- ==========================================================================

local function trigger_toggle(cx: WindowCx)
	last_cx = cx
	local pane_id, cwd = target_pane_for_command(cx)
	local pinfo = if pane_id then cx.session:pane(pane_id) else nil
	local agy_pane: number? = if pinfo and not is_board_pane_info(pinfo) then pane_id else nil
	pcall(function()
		cx.hosts:send(nil, {
			kind = "manual_toggle",
			pane = pane_id,
			agy_pane = agy_pane,
			cwd = cwd,
		}, { timeout_ms = 3000 }):next(function(res: any, _err: string?, ncx: WindowCx?)
			local act_cx = ncx or last_cx
			if not act_cx or type(res) ~= "table" then
				return
			end
			if res.op == "close" and type(res.board_pane) == "number" then
				pcall(function()
					act_cx.layout:close(res.board_pane)
				end)
			elseif res.op == "open" then
				local aid = tonumber(res.agy_pane)
				open_board_split(act_cx, aid, safe_str(res.swarm_id, ""), safe_str(res.cwd, cwd))
			end
		end)
	end)
end

local function register_commands()
	tern.command({
		id = "toggle",
		title = t("window.cmd_toggle_title"),
		description = t("window.cmd_toggle_desc"),
		icon = "sparkle",
		run = function(cx: WindowCx)
			trigger_toggle(cx)
		end,
	})

	tern.command({
		id = "open_beside",
		title = t("window.cmd_beside_title"),
		description = t("window.cmd_beside_desc"),
		icon = "columns",
		run = function(cx: WindowCx)
			last_cx = cx
			local pane_id, cwd = target_pane_for_command(cx)
			local pinfo = if pane_id then cx.session:pane(pane_id) else nil
			local agy_pane: number? = if pinfo and not is_board_pane_info(pinfo) then pane_id else nil
			if agy_pane and find_board_pane_beside(cx, agy_pane) ~= nil then
				pcall(function()
					cx.layout:focus(agy_to_board[tostring(agy_pane)])
				end)
				return
			end
			local info = if agy_pane then pane_status[tostring(agy_pane)] else nil
			local swarm_id = if type(info) == "table" and info.has_swarm == true then safe_str(info.swarm_id, "") else ""
			open_board_split(cx, agy_pane, swarm_id, cwd)
		end,
	})

	tern.command({
		id = "refresh",
		title = t("window.cmd_refresh_title"),
		description = t("window.cmd_refresh_desc"),
		icon = "refresh",
		run = function(cx: WindowCx)
			last_cx = cx
			run_discover_tick(cx)
			pcall(function()
				cx.hosts:send(nil, { kind = "refresh_now" }, { timeout_ms = 3000 })
			end)
			cx:toast("info", t("window.toast_refreshed"))
		end,
	})
end

register_commands()

tern.on("locale", function(_ev: LocaleEvent, _cx: WindowCx)
	register_commands()
	pcall(tern.chrome.refresh)
end)
