local ui = tern.ui
local i18n = tern.i18n
local cfg = require("./config")
local vim_editor = require("./vim_editor")
local journal_text = require("./journal_text")
local storage = require("./storage")

local PAGE_SIZE = 10
local FALLBACK_POLL_MS = 60000

local function today_str(): string
	return os.date("%Y-%m-%d") :: string
end

local function shift_date(d: string, delta_days: number): string
	local ts = cfg.date_to_ts(d)
	if not ts then
		return d
	end
	return os.date("%Y-%m-%d", ts + delta_days * 86400) :: string
end

local function shift_month(ym: string, delta_months: number): string
	local ys, ms = string.match(ym, "^(%d%d%d%d)%-(%d%d)$")
	local y = tonumber(ys)
	local m = tonumber(ms)
	if not y or not m then
		return ym
	end
	local total = (y * 12 + (m - 1)) + delta_months
	local ny = math.floor(total / 12)
	local nm = (total % 12) + 1
	return string.format("%04d-%02d", ny, nm)
end

local function build_month_grid(ym: string): (string, { { date: string, day: number, in_month: boolean, weekend: boolean } })
	local ys, ms = string.match(ym, "^(%d%d%d%d)%-(%d%d)$")
	local y = tonumber(ys)
	local m = tonumber(ms)
	if not y or not m or m < 1 or m > 12 then
		local now = today_str()
		y = tonumber(string.sub(now, 1, 4)) :: number
		m = tonumber(string.sub(now, 6, 7)) :: number
	end

	local month_name = i18n.t("cal.m" .. tostring(m))
	local title = i18n.t("cal.month_title", {
		month_name = month_name,
		month = tostring(m),
		year = tostring(y),
	})
	local first_ts = os.time({ year = y, month = m, day = 1, hour = 12, min = 0, sec = 0 })
	local first_t = os.date("*t", first_ts) :: any
	local mon_offset = (first_t.wday + 5) % 7

	local last_ts = os.time({ year = y, month = m + 1, day = 0, hour = 12, min = 0, sec = 0 })
	local last_t = os.date("*t", last_ts) :: any
	local days_in_month = last_t.day :: number

	local total_cells = math.ceil((mon_offset + days_in_month) / 7) * 7
	local start_ts = first_ts - mon_offset * 86400

	local cells = {}
	for i = 0, total_cells - 1 do
		local ts = start_ts + i * 86400
		local dt = os.date("*t", ts) :: any
		local d_str = string.format("%04d-%02d-%02d", dt.year, dt.month, dt.day)
		local col = (i % 7) + 1
		table.insert(cells, {
			date = d_str,
			day = dt.day :: number,
			in_month = (dt.year == y and dt.month == m),
			weekend = (col >= 6),
		})
	end

	return title, cells
end

type TodoItem = journal_text.TodoItem

-- Per-pane state, directory index and disk synchronization.
type PrefsEditing = {
	row: string,
	chars: { string },
	pos: number,
}

type JournalState = {
	pane: number,
	cx: any,
	diary_dir: string,
	format: string,
	today: string,
	all_dates: { string },
	date_paths: { [string]: string },
	todo_items: { [string]: { TodoItem } }, -- nil = not indexed, empty = no open tasks
	total_open_todos: number,
	snapshots: { [string]: storage.Snapshot },
	read_errors: { [string]: string },
	save_error: string?,
	last_saved: { [string]: string },
	editing_date: string?,
	editor_session: vim_editor.EditorSession?,
	editor_dirty: boolean,
	editor_save_timer: any?,
	focused_date: string?,
	confirm_delete_date: string?,
	confirm_delete_timer: any?,
	cal_month: string,
	show_calendar: boolean,
	show_prefs: boolean,
	prefs_editing: PrefsEditing?,
	limit: number,
	fallback_timer: any?,
	alive: boolean,
}

local active_blocks: { [number]: JournalState } = {}

local function cancel_editor_save(state: JournalState)
	if state.editor_save_timer then
		pcall(function()
			state.editor_save_timer:cancel()
		end)
		state.editor_save_timer = nil
	end
end

local function stop_timers(state: JournalState)
	cancel_editor_save(state)
	if state.confirm_delete_timer then
		pcall(function()
			state.confirm_delete_timer:cancel()
		end)
		state.confirm_delete_timer = nil
	end
	if state.fallback_timer then
		pcall(function()
			state.fallback_timer:cancel()
		end)
		state.fallback_timer = nil
	end
end

local function path_for_date(state: JournalState, d: string): string
	return state.date_paths[d] or cfg.diary_file_path(state.diary_dir, d, state.format)
end

local function todo_count(state: JournalState, d: string): number
	local items = state.todo_items[d]
	return if items then #items else 0
end

local function todos_equal(a: { TodoItem }?, b: { TodoItem }?): boolean
	local la = if a then #a else 0
	local lb = if b then #b else 0
	if la ~= lb then
		return false
	end
	if a and b then
		for i = 1, la do
			if a[i].line_idx ~= b[i].line_idx or a[i].text ~= b[i].text then
				return false
			end
		end
	end
	return true
end

local function update_date_todos(state: JournalState, d: string, text: string?)
	local items = if text then journal_text.extract_open_todos(text) else nil
	state.total_open_todos += (if items then #items else 0) - todo_count(state, d)
	state.todo_items[d] = items
end

-- The disk snapshot is also the preview source. Only the editor owns unsaved text.
local function load_date_content(state: JournalState, d: string): boolean
	if state.editing_date == d then
		return false
	end
	local path = path_for_date(state, d)
	local snapshot, err = storage.read(path)
	local previous_error = state.read_errors[d]
	if not snapshot or (snapshot.raw == nil and state.date_paths[d]) then
		state.read_errors[d] = err or path
		return previous_error ~= state.read_errors[d]
	end
	state.read_errors[d] = nil
	local previous = state.snapshots[d]
	if previous and previous.path == path and previous.raw == snapshot.raw then
		return previous_error ~= nil
	end
	state.last_saved[d] = nil
	if state.confirm_delete_date == d then
		state.confirm_delete_date = nil
	end
	state.snapshots[d] = snapshot
	update_date_todos(state, d, journal_text.normalize_newlines(snapshot.raw or ""))
	return true
end

-- Strictly chronological reverse-time feed (newest date first: a > b).
-- Picking a date in the calendar includes it at its true chronological slot and scrolls to it.
local function visible_dates(state: JournalState): ({ string }, number)
	local all_pool: { string } = {}
	local seen: { [string]: boolean } = {}

	local function add_unique(d: string?)
		if d and d ~= "" and not seen[d] then
			seen[d] = true
			table.insert(all_pool, d)
		end
	end

	add_unique(state.today)
	add_unique(state.focused_date)
	add_unique(state.editing_date)
	for _, d in state.all_dates do
		add_unique(d)
	end

	table.sort(all_pool, function(a, b)
		return a > b
	end)

	local out: { string } = {}
	local picked_included = (state.focused_date == nil)
	local remaining = 0
	for i, d in all_pool do
		if i <= state.limit or d == state.editing_date then
			table.insert(out, d)
			if d == state.focused_date then
				picked_included = true
			end
		elseif d == state.focused_date and not picked_included then
			table.insert(out, d)
			picked_included = true
		else
			remaining += 1
		end
	end

	return out, remaining
end

-- Discover paths first so each file is read once, either for display or just for its tasks.
local function scan_diary_dir(state: JournalState, refresh: boolean): boolean
	local paths: { [string]: string } = {}
	local dates: { string } = {}
	local parse = cfg.build_relpath_parser(state.format)
	for _, rel in cfg.list_files_recursive(state.diary_dir, cfg.format_max_depth(state.format)) do
		local d = parse(rel)
		if d and not paths[d] then
			paths[d] = cfg.join_path(state.diary_dir, rel)
			table.insert(dates, d)
		end
	end
	table.sort(dates, function(a, b) return a > b end)

	local changed = #dates ~= #state.all_dates
	for d, old_path in state.date_paths do
		if paths[d] ~= old_path then
			changed = true
			if d ~= state.editing_date then
				update_date_todos(state, d, nil)
				state.snapshots[d] = nil
				state.read_errors[d] = nil
				state.last_saved[d] = nil
				if state.confirm_delete_date == d then
					state.confirm_delete_date = nil
				end
			end
		end
	end
	state.all_dates = dates
	state.date_paths = paths

	local visible: { [string]: boolean } = {}
	local page = visible_dates(state)
	for _, d in page do
		visible[d] = true
		if refresh or not state.snapshots[d] then
			changed = load_date_content(state, d) or changed
		end
	end
	for d in state.snapshots do
		if not visible[d] then
			state.snapshots[d] = nil
		end
	end
	for _, d in dates do
		if not visible[d] and not state.todo_items[d] then
			local ok, raw = pcall(tern.fs.read, paths[d])
			if ok then
				update_date_todos(state, d, journal_text.normalize_newlines(raw))
				changed = changed or todo_count(state, d) > 0
			end
		end
	end
	return changed
end

local function refresh_from_disk(state: JournalState): boolean
	local today = today_str()
	local changed = state.today ~= today
	state.today = today
	if state.diary_dir == "" then
		return changed
	end
	return scan_diary_dir(state, true) or changed
end

local function apply_resolved_config(state: JournalState)
	local resolved = cfg.resolve_config()
	local changed = (resolved.diary_dir ~= state.diary_dir) or (resolved.format ~= state.format)

	state.diary_dir = resolved.diary_dir
	state.format = resolved.format

	if changed then
		table.clear(state.todo_items)
		state.total_open_todos = 0
		table.clear(state.snapshots)
		state.confirm_delete_date = nil
		table.clear(state.read_errors)
		table.clear(state.last_saved)
		table.clear(state.date_paths)
		table.clear(state.all_dates)
	end
	refresh_from_disk(state)
end

local function broadcast_config_change()
	for _, st in active_blocks do
		if st.alive then
			apply_resolved_config(st)
			st.cx:render()
		end
	end
end

local function schedule_fallback_tick(state: JournalState)
	if state.fallback_timer then
		pcall(function()
			state.fallback_timer:cancel()
		end)
		state.fallback_timer = nil
	end
	state.fallback_timer = tern.timer(FALLBACK_POLL_MS, function()
		if not state.alive then
			return
		end
		if refresh_from_disk(state) then
			state.cx:render()
		end
		schedule_fallback_tick(state)
	end)
end

local function save_date_content(state: JournalState, d: string, text: string, cx: any, overwrite: boolean?): (boolean, string?)
	local path = path_for_date(state, d)
	local base = state.snapshots[d]
	local err = state.read_errors[d]
	if overwrite then
		-- Accept the current disk revision for this click only. A failed write keeps the old baseline.
		base, err = storage.read(path)
	end
	if not base or err then
		cx:toast("error", i18n.t("toast.read_failed", { date = d }), err or path)
		return false, "read_failed"
	end
	local ok, reason, detail = storage.save(base, path, text)
	if not ok then
		cx:toast("error", i18n.t("toast." .. reason, { date = d }), detail)
		return false, reason
	end
	state.snapshots[d] = base
	if base.raw ~= nil then
		if not state.date_paths[d] then
			scan_diary_dir(state, false)
		end
		state.last_saved[d] = os.date("%H:%M:%S") :: string
	end
	return true, nil
end

local function start_text_edit(state: JournalState, row_id: string, initial: string)
	local chars = vim_editor.line_to_chars(initial)
	state.prefs_editing = {
		row = row_id,
		chars = chars,
		pos = #chars,
	}
end

tern.on("locale", function()
	for _, st in active_blocks do
		if st.alive then
			st.cx:render()
		end
	end
end)

tern.on("message", function(ev)
	local data = ev.data
	if type(data) ~= "table" then
		return { ok = false }
	end
	if type(data.vim_mode) == "boolean" then
		vim_editor.set_vim_enabled(data.vim_mode)
	end
	if data.op == "sync" then
		local target_pane = tonumber(data.pane)
		for pane_id, st in active_blocks do
			if st.alive and (not target_pane or pane_id == target_pane) then
				if refresh_from_disk(st) then
					st.cx:render()
				end
			end
		end
		return { ok = true }
	elseif data.op == "vim_mode" then
		return { ok = true }
	elseif data.op == "open_prefs" then
		local target_pane = tonumber(data.pane)
		for pane_id, st in active_blocks do
			if st.alive and (not target_pane or pane_id == target_pane) then
				st.show_prefs = true
				st.prefs_editing = nil
				st.cx:render()
			end
		end
		return { ok = true }
	end
	return { ok = false }
end)

-- Editor lifecycle: focus, pending edits and debounced writes.
local function editor_node_id(d: string): string
	return "main.body.stream.day-" .. d .. ".ed-" .. d
end

local function flush_editor_save(state: JournalState, cx: any, overwrite: boolean?): boolean
	cancel_editor_save(state)
	local d = state.editing_date
	local sess = state.editor_session
	if d and sess and state.editor_dirty then
		local saved, reason = save_date_content(state, d, vim_editor.file_text(sess), cx or state.cx, overwrite)
		state.editor_dirty = not saved
		state.save_error = reason
		return saved
	end
	return true
end

local function close_block(state: JournalState)
	if not state.alive then
		return
	end
	flush_editor_save(state, state.cx)
	state.alive = false
	stop_timers(state)
end

tern.on("unload", function()
	for _, st in active_blocks do
		close_block(st)
	end
	table.clear(active_blocks)
end)

local function reveal_day_card(state: JournalState, d: string)
	local target_id = "main.body.stream.day-" .. d
	tern.timer(16, function()
		if state.alive then
			pcall(function()
				state.cx:frame({ { "reveal", target_id, "start" } })
			end)
		end
	end)
end

local function record_editor_change(state: JournalState, d: string, sess: vim_editor.EditorSession, cx: any)
	state.editor_dirty = true
	update_date_todos(state, d, sess.cached_text)
	if state.save_error then
		return -- Keep editing the draft without repeating the same failed write on every pause.
	end
	cancel_editor_save(state)
	state.editor_save_timer = tern.timer(320, function()
		state.editor_save_timer = nil
		if state.alive then
			flush_editor_save(state, cx or state.cx)
			state.cx:render()
		end
	end)
end

-- Sync Tern TSP focus with Vim mode: attach OS IME only in INSERT (or non-Vim),
-- detach OS IME in NORMAL/VISUAL so keys bypass Chinese IME composition (Zed-style).
local function sync_editor_ime_focus(state: JournalState, d: string, cx: any)
	local sess = state.editor_session
	if not sess then
		return
	end
	local target: any = if vim_editor.wants_ime_focus(sess) then editor_node_id(d) else tern.json.null
	pcall(function()
		(cx or state.cx):frame({ { "focus", target } })
	end)
end

local function enter_day_editor(state: JournalState, d: string, cx: any)
	if state.editing_date == d and state.editor_session then
		sync_editor_ime_focus(state, d, cx)
		return
	end
	if state.editing_date and not flush_editor_save(state, cx) then
		return
	end
	if not state.snapshots[d] or state.read_errors[d] then
		load_date_content(state, d)
	end
	local snapshot = state.snapshots[d]
	if not snapshot or state.read_errors[d] then
		cx:toast("error", i18n.t("toast.read_failed", { date = d }), state.read_errors[d])
		return
	end
	state.editing_date = d
	state.editor_session = vim_editor.new_session(snapshot.raw or "")
	state.editor_dirty = false
	tern.timer(16, function()
		if state.alive and state.editing_date == d then
			sync_editor_ime_focus(state, d, state.cx)
		end
	end)
end

local function exit_day_editor(state: JournalState, cx: any): boolean
	if not state.editing_date then
		return true
	end
	if not flush_editor_save(state, cx) then
		return false
	end
	state.save_error = nil
	state.editing_date = nil
	state.editor_session = nil
	state.editor_dirty = false
	pcall(function()
		(cx or state.cx):frame({ { "focus", tern.json.null } })
	end)
	return true
end

-- Preferences are shared: no pane may carry a draft into a different folder.
local function change_preference(row: string, value: string?)
	for _, st in active_blocks do
		if st.alive and not exit_day_editor(st, st.cx) then
			return
		end
	end
	if row == "dir" then
		cfg.set_dir(value)
	elseif row == "format" then
		cfg.set_format(value)
	end
	broadcast_config_change()
end

local function commit_text_edit(state: JournalState)
	local ed = state.prefs_editing
	if ed then
		state.prefs_editing = nil
		change_preference(ed.row, table.concat(ed.chars))
	end
end

-- View builders: Markdown preview, day cards, calendar and preferences.
local function build_preview_body(state: JournalState, d: string, content: string): any
	local day_dir = cfg.parent_dir(path_for_date(state, d)) or state.diary_dir
	local chunks = journal_text.split_preview_chunks(content)
	local children: { any } = {}

	for idx, ch in chunks do
		if ch.kind == "task" and ch.line_idx then
			local done = ch.done == true
			local indent_lvl = math.clamp(ch.indent or 0, 0, 6)
			local act_key = string.format("%s:%d", d, ch.line_idx)
			local cls = "jprev-task"
				.. (done and " done" or "")
				.. (indent_lvl > 0 and (" ind-" .. tostring(indent_lvl)) or "")

			local item_label: any
			if ch.text ~= "" then
				item_label = ui.node("md", {
					key = "md",
					role = "plugin.journal.taskmd",
					text = ch.text,
					cwd = day_dir,
					run = false,
				})
			else
				item_label = ui.el("span", { key = "empty", class = "jprev-task-empty", text = " " })
			end

			table.insert(
				children,
				ui.el("div", {
					key = string.format("tk-%d-%d", ch.line_idx, idx),
					class = cls,
				}, {
					ui.el("span", {
						key = "cb",
						class = "jprev-cb" .. (done and " on" or ""),
						actions = { click = "toggle_task:" .. act_key },
					}, {
						ui.node("icon", { key = "ck", name = "check" }),
					}),
					ui.el("div", {
						key = "txt",
						class = "jprev-task-body",
						actions = { dblclick = "edit_day:" .. d },
					}, { item_label }),
				})
			)
		else
			table.insert(
				children,
				ui.node("md", {
					key = "md-" .. tostring(idx),
					role = "plugin.journal.md",
					text = ch.text,
					cwd = day_dir,
					run = false,
					actions = { dblclick = "edit_day:" .. d },
				})
			)
		end
	end

	if #children == 0 then
		table.insert(
			children,
			ui.el("div", {
				key = "empty-hit",
				class = "jprev-empty",
				text = "\u{00A0}",
				actions = { dblclick = "edit_day:" .. d },
			})
		)
	end

	return ui.el("div", {
		key = "prev-" .. d,
		class = "jprev-area",
		actions = { dblclick = "edit_day:" .. d },
	}, children)
end

local function build_day_card(state: JournalState, d: string, parent_prefix: string, top_card: boolean): any
	local is_today = (d == state.today)
	local is_focused = (state.focused_date == d)
	local is_editing = (state.editing_date == d) and (state.editor_session ~= nil)
	local exists = state.date_paths[d] ~= nil
	local wday = cfg.weekday_label(d)

	local head_spans: { any } = {
		ui.span(d, "strong"),
	}
	if wday ~= "" then
		table.insert(head_spans, ui.span(" · " .. wday, "muted"))
	end
	if is_today then
		table.insert(head_spans, ui.span("  " .. i18n.t("rel.today"), "accent strong"))
	end

	local read_failed = state.read_errors[d] ~= nil
	local save_error = if is_editing then state.save_error else nil
	local conflict = save_error == "conflict"
	local meta_text = ""
	if is_editing then
		meta_text = i18n.t(if conflict then "card.conflict" elseif save_error then "card.unsaved" else "card.editing")
	elseif not read_failed and state.last_saved[d] then
		meta_text = i18n.t("card.saved_at", { time = state.last_saved[d] })
	elseif not read_failed and not exists then
		meta_text = i18n.t("card.uncreated")
	end

	local card_key = "day-" .. d
	local card_id = parent_prefix .. "." .. card_key
	local end_id = card_id .. ".actions"

	local end_buttons: { any } = {}
	if read_failed or save_error then
		local action = if read_failed then "read" elseif conflict then "overwrite" else "retry_save"
		table.insert(end_buttons, ui.button(nil, {
			key = action,
			icon = if conflict then "save" else "repeat",
			title = i18n.t(if conflict then "card.overwrite" else "card.retry"),
			size = "sm",
			variant = if conflict then "danger" else "quiet",
			actions = { click = action .. ":" .. d },
		}))
	end
	local confirming_del = (state.confirm_delete_date == d)
	table.insert(
		end_buttons,
		ui.button(nil, {
			key = "open-" .. d,
			icon = "file",
			variant = "quiet",
			size = "sm",
			title = i18n.t("card.open_file"),
			disabled = not exists,
			actions = { click = "open:" .. d },
		})
	)
	table.insert(
		end_buttons,
		ui.button(confirming_del and i18n.t("card.delete_confirm") or nil, {
			key = "del-" .. d,
			icon = "trash",
			variant = confirming_del and "danger" or "quiet",
			size = "sm",
			title = i18n.t(confirming_del and "card.delete_confirm_hint" or "card.delete_file"),
			disabled = not exists or read_failed,
			actions = { click = "delete:" .. d },
		})
	)
	if (not state.show_calendar) and top_card then
		table.insert(
			end_buttons,
			ui.button(nil, {
				key = "showcal-" .. d,
				icon = "sidebar",
				variant = "quiet",
				size = "sm",
				title = i18n.t("cal.show"),
				actions = { click = "toggle_cal" },
			})
		)
		table.insert(
			end_buttons,
			ui.button(nil, {
				key = "prefs-" .. d,
				icon = "gear",
				variant = "quiet",
				size = "sm",
				title = i18n.t("cal.settings"),
				actions = { click = "toggle_prefs" },
			})
		)
	end

	local end_bar = ui.node("row", { key = "actions", gap = "xs", align = "center" }, end_buttons)

	local content_node: any
	if read_failed then
		content_node = ui.el("div", { key = "read-error", class = "jread-error", text = i18n.t("card.read_failed") })
	elseif is_editing and state.editor_session then
		local ed_props = vim_editor.editor_props(state.editor_session, {
			key = "ed-" .. d,
			role = "plugin.journal.editor",
			aria = i18n.t("card.doc_label", { date = d }),
			actions = if save_error then nil else { outside = "exit_edit:" .. d },
		})
		content_node = ui.node("editor", ed_props)
	else
		local raw = state.snapshots[d].raw or ""
		content_node = build_preview_body(state, d, journal_text.normalize_newlines(raw))
	end

	local body_children: { any } = {
		end_bar,
		content_node,
	}

	return ui.node("card", {
		key = card_key,
		role = "plugin.journal.day",
		head = head_spans,
		meta = meta_text ~= "" and meta_text or nil,
		["end"] = end_id,
		tone = is_editing and "info" or (is_today and "accent" or "neutral"),
		selected = is_focused,
		collapsible = true,
	}, body_children)
end

local function build_sidebar(state: JournalState): any
	local month_title, cells = build_month_grid(state.cal_month)
	local selected_date = state.focused_date or state.today
	local at_today = (state.focused_date == nil) and (state.cal_month == string.sub(state.today, 1, 7))

	local head_left = ui.el("div", { key = "head-l", class = "jcal-head-l" }, {
		ui.el("button", {
			key = "hide",
			class = "jcal-icon-btn jcal-hide",
			title = i18n.t("cal.hide"),
			actions = { click = "toggle_cal" },
		}, {
			ui.node("icon", { key = "ic", name = "dock-right" }),
		}),
		ui.el("span", { key = "title", class = "jcal-title", text = month_title }),
	})

	local head_nav = ui.el("div", { key = "nav", class = "jcal-nav" }, {
		ui.el("button", {
			key = "prev",
			class = "jcal-icon-btn jcal-prev",
			title = i18n.t("cal.prev_month"),
			actions = { click = "prev_month" },
		}, {
			ui.node("icon", { key = "ic", name = "chev-r" }),
		}),
		ui.el("button", {
			key = "today-dot",
			class = "jcal-icon-btn jcal-today-btn" .. (at_today and " is-today" or ""),
			title = i18n.t("cal.go_today", { date = state.today }),
			actions = { click = "today" },
		}, {
			ui.el("span", { key = "dot", class = "jcal-today-dot" }),
		}),
		ui.el("button", {
			key = "next",
			class = "jcal-icon-btn jcal-next",
			title = i18n.t("cal.next_month"),
			actions = { click = "next_month" },
		}, {
			ui.node("icon", { key = "ic", name = "chev-r" }),
		}),
		ui.el("button", {
			key = "cfg-btn",
			class = "jcal-icon-btn jcal-cfg-btn" .. (state.show_prefs and " on" or ""),
			title = i18n.t("cal.settings"),
			actions = { click = "toggle_prefs" },
		}, {
			ui.node("icon", { key = "ic", name = "gear" }),
		}),
	})

	local cal_head = ui.el("div", { key = "head", class = "jcal-head" }, { head_left, head_nav })

	local wd_nodes: { any } = {}
	for i = 1, 7 do
		table.insert(
			wd_nodes,
			ui.el("span", {
				key = "wd-" .. tostring(i),
				class = "jcal-wd" .. (i >= 6 and " wkend" or ""),
				text = i18n.t("cal.w" .. tostring(i)),
			})
		)
	end
	local cal_wds = ui.el("div", { key = "wds", class = "jcal-wds" }, wd_nodes)

	local day_nodes: { any } = {}
	for _, cell in cells do
		local open_n = todo_count(state, cell.date)
		local classes = { "jcal-day" }
		if not cell.in_month then
			table.insert(classes, "outside")
		end
		if cell.weekend then
			table.insert(classes, "wkend")
		end
		if open_n > 0 then
			table.insert(classes, "has-todo")
		end
		if cell.date == state.today then
			table.insert(classes, "today")
		end
		if cell.date == selected_date then
			table.insert(classes, "sel")
		end

		local inner: { any } = {
			ui.el("span", { key = "n", class = "jcal-n", text = tostring(cell.day) }),
		}
		if state.date_paths[cell.date] then
			table.insert(
				inner,
				ui.el("span", {
					key = "dot",
					class = "jcal-dot" .. (open_n > 0 and " todo" or ""),
				})
			)
		end

		local tip = if open_n > 0
			then i18n.t("cal.day_open_todos", { date = cell.date, count = open_n })
			else cell.date

		table.insert(
			day_nodes,
			ui.el("button", {
				key = "d-" .. cell.date,
				class = table.concat(classes, " "),
				title = tip,
				actions = { click = "pick:" .. cell.date },
			}, inner)
		)
	end
	local cal_days = ui.el("div", { key = "days", class = "jcal-days" }, day_nodes)

	local cal = ui.el("div", { key = "jcal", class = "jcal" }, {
		cal_head,
		cal_wds,
		cal_days,
	})

	local sidebar_children: { any } = {
		ui.node("card", {
			key = "cal-card",
			role = "plugin.journal.calcard",
		}, { cal }),
	}

	if state.total_open_todos > 0 then
		local groups: { any } = {}
		local todo_dates: { string } = {}
		local seen_td: { [string]: boolean } = {}
		if todo_count(state, state.today) > 0 then
			table.insert(todo_dates, state.today)
			seen_td[state.today] = true
		end
		for _, d in state.all_dates do
			if todo_count(state, d) > 0 and not seen_td[d] then
				table.insert(todo_dates, d)
				seen_td[d] = true
			end
		end

		for _, d in todo_dates do
			local items = state.todo_items[d]
			if items and #items > 0 then
				local rows: { any } = {}
				for _, item in items do
					local act_key = string.format("%s:%d", d, item.line_idx)
					table.insert(
						rows,
						ui.el("div", { key = "t-" .. act_key, class = "jtodo-row" }, {
							ui.el("span", {
								key = "cb",
								class = "jtodo-cb",
								title = d,
								actions = { click = "check_todo:" .. act_key },
							}, {
								ui.el("span", { key = "box", class = "jtodo-box" }),
							}),
							ui.el("span", {
								key = "lbl",
								class = "jtodo-lbl",
								text = item.text,
								title = item.text,
								actions = { click = "pick:" .. d },
							}),
						})
					)
				end

				table.insert(
					groups,
					ui.el("div", { key = "g-" .. d, class = "jtodo-group" }, {
						ui.el("div", {
							key = "gd",
							class = "jtodo-date",
							text = d,
							actions = { click = "pick:" .. d },
						}),
						ui.el("div", { key = "gl", class = "jtodo-items" }, rows),
					})
				)
			end
		end

		local todo_panel = ui.el("div", { key = "jtodo", class = "jtodo" }, {
			ui.el("div", { key = "head", class = "jtodo-head" }, {
				ui.el("span", { key = "t", class = "jtodo-title", text = i18n.t("todo.title") }),
				ui.el("span", { key = "c", class = "jtodo-count", text = tostring(state.total_open_todos) }),
			}),
			ui.el("div", { key = "list", class = "jtodo-list" }, groups),
		})

		table.insert(
			sidebar_children,
			ui.node("card", {
				key = "todo-card",
				role = "plugin.journal.todocard",
			}, { todo_panel })
		)
	end

	return ui.node("col", {
		key = "sidebar",
		role = "plugin.journal.sidebar",
		gap = "md",
		basis = "content",
	}, sidebar_children)
end

local function build_prefs_drawer(state: JournalState): any
	local editing_prop: any = nil
	local ed = state.prefs_editing
	if ed then
		editing_prop = {
			row = ed.row,
			draft = table.concat(ed.chars),
			cursor = vim_editor.utf16_units_of_chars(ed.chars, ed.pos),
		}
	end

	local changed_count = 0
	if state.diary_dir ~= "" then
		changed_count += 1
	end
	if state.format ~= cfg.DEFAULT_FORMAT then
		changed_count += 1
	end

	return ui.node("prefs", {
		key = "prefs",
		title = i18n.t("prefs.title"),
		pages = {
			{
				id = "general",
				label = i18n.t("prefs.page"),
				icon = "sliders",
				changed = if changed_count > 0 then changed_count else nil,
			},
		},
		page = "general",
		editing = editing_prop,
		sections = {
			{
				id = "storage",
				rows = {
					{
						id = "dir",
						label = i18n.t("prefs.dir_label"),
						hint = if state.diary_dir ~= ""
							then i18n.t("prefs.dir_count", { count = #state.all_dates })
							else nil,
						warning = if state.diary_dir == "" then i18n.t("prefs.dir_warning") else nil,
						changed = state.diary_dir ~= "",
						control = {
							k = "text",
							value = state.diary_dir,
							placeholder = i18n.t("prefs.dir_placeholder"),
							mono = true,
						},
					},
					{
						id = "format",
						label = i18n.t("prefs.format_label"),
						hint = i18n.t("prefs.format_hint"),
						changed = state.format ~= cfg.DEFAULT_FORMAT,
						defaultLabel = cfg.DEFAULT_FORMAT,
						control = {
							k = "text",
							value = state.format,
							placeholder = "YYYY-MM-DD",
							mono = true,
						},
					},
				},
			},
		},
	})
end

tern.block.define("stream", {
	font = "sans",
	features = { "edit", "undo" },

	init = function(cx, _args, saved): JournalState
		local resolved = cfg.resolve_config()
		local today = today_str()

		local show_cal = true
		local focused: string? = nil
		if type(saved) == "table" then
			if type(saved.show_calendar) == "boolean" then
				show_cal = saved.show_calendar
			end
			if type(saved.focused_date) == "string" and saved.focused_date ~= "" then
				focused = saved.focused_date
			end
		end

		local state: JournalState = {
			pane = cx.pane,
			cx = cx,
			diary_dir = resolved.diary_dir,
			format = resolved.format,
			today = today,
			all_dates = {},
			date_paths = {},
			todo_items = {},
			total_open_todos = 0,
			snapshots = {},
			read_errors = {},
			save_error = nil,
			last_saved = {},
			editing_date = nil,
			editor_session = nil,
			editor_dirty = false,
			editor_save_timer = nil,
			focused_date = focused,
			confirm_delete_date = nil,
			confirm_delete_timer = nil,
			cal_month = string.sub(focused or today, 1, 7),
			show_calendar = show_cal,
			show_prefs = false,
			prefs_editing = nil,
			limit = PAGE_SIZE,
			fallback_timer = nil,
			alive = true,
		}

		active_blocks[cx.pane] = state
		refresh_from_disk(state)
		schedule_fallback_tick(state)
		return state
	end,

	title = function(_state: JournalState): string
		return i18n.t("manifest.blocks.stream.title")
	end,

	save = function(state: JournalState)
		return {
			show_calendar = state.show_calendar,
			focused_date = state.focused_date,
		}
	end,

	unmount = function(state: JournalState)
		close_block(state)
		active_blocks[state.pane] = nil
	end,

	view = function(state: JournalState, cx)
		state.cx = cx

		local stream_col: any
		if state.diary_dir == "" then
			stream_col = ui.node("col", {
				key = "stream-empty",
				role = "plugin.journal.stream",
				grow = 1,
			}, {
				ui.node("empty", {
					key = "empty",
					icon = "folder",
					title = i18n.t("empty.title"),
					text = i18n.t("empty.text"),
				}, {
					ui.button(i18n.t("empty.open_settings"), {
						key = "open-prefs",
						icon = "gear",
						variant = "primary",
						actions = { click = "open_prefs" },
					}),
				}),
			})
		else
			local dates, remaining = visible_dates(state)
			local stream_prefix = "main.body.stream"
			local stream_children: { any } = {}
			for i, d in dates do
				if not state.snapshots[d] and not state.read_errors[d] then
					load_date_content(state, d)
				end
				table.insert(stream_children, build_day_card(state, d, stream_prefix, i == 1))
			end

			if remaining > 0 then
				table.insert(
					stream_children,
					ui.node("row", { key = "more-row", justify = "center" }, {
						ui.button(i18n.t("stream.load_more", { count = remaining }), {
							key = "load-more",
							variant = "default",
							size = "sm",
							actions = { click = "load_more" },
						}),
					})
				)
			end

			stream_col = ui.node("col", {
				key = "stream",
				role = "plugin.journal.stream",
				gap = "md",
				grow = 1,
			}, stream_children)
		end

		local body_children: { any } = { stream_col }
		local narrow = (cx.cols or 120) < 92
		if state.show_calendar and not narrow then
			table.insert(body_children, build_sidebar(state))
		end

		local body = ui.node("row", {
			key = "body",
			role = "plugin.journal.body",
			gap = "lg",
			align = "stretch",
			grow = 1,
		}, body_children)

		local view_out: { [string]: any } = {
			main = ui.node("col", {
				key = "root",
				role = "plugin.journal.root",
				gap = "md",
			}, {
				body,
			}),
		}

		if state.show_prefs then
			view_out.layer = ui.node("col", {
				key = "prefs-layer",
				role = "plugin.journal.prefslayer",
			}, {
				build_prefs_drawer(state),
			})
		end

		return view_out
	end,

	key = function(state: JournalState, key: any, cx): boolean?
		state.cx = cx
		-- Active day source editor (Vim or standard insert depending on files.vim_mode)
		if not state.show_prefs and state.editing_date and state.editor_session then
			local active_d = state.editing_date
			local prev_ime = vim_editor.wants_ime_focus(state.editor_session)
			local res = vim_editor.handle_key(state.editor_session, key)
			if res.changed then
				record_editor_change(state, active_d, state.editor_session, cx)
			end
			if res.exit then
				exit_day_editor(state, cx)
				return nil
			end
			local next_ime = vim_editor.wants_ime_focus(state.editor_session)
			if prev_ime ~= next_ime then
				sync_editor_ime_focus(state, active_d, cx)
			end
			if res.handled then
				return nil
			end
			return false
		end

		if not state.show_prefs then
			return false
		end

		local ed = state.prefs_editing
		local name = key.name

		if ed then
			local chars = ed.chars
			local pos = ed.pos

			if name == "escape" then
				state.prefs_editing = nil
				return nil
			elseif name == "enter" then
				commit_text_edit(state)
				return nil
			elseif name == "backspace" then
				if key.ctrl or key.meta then
					-- Clear from start to cursor
					for _ = 1, pos do
						table.remove(chars, 1)
					end
					ed.pos = 0
				elseif pos > 0 then
					table.remove(chars, pos)
					ed.pos = pos - 1
				end
				return nil
			elseif name == "delete" then
				if pos < #chars then
					table.remove(chars, pos + 1)
				end
				return nil
			elseif name == "left" then
				if key.ctrl or key.meta then
					ed.pos = 0
				elseif pos > 0 then
					ed.pos = pos - 1
				end
				return nil
			elseif name == "right" then
				if key.ctrl or key.meta then
					ed.pos = #chars
				elseif pos < #chars then
					ed.pos = pos + 1
				end
				return nil
			elseif name == "home" then
				ed.pos = 0
				return nil
			elseif name == "end" then
				ed.pos = #chars
				return nil
			elseif name == "paste" and type(key.text) == "string" then
				local clean = string.gsub(key.text, "[\r\n]+", "")
				for _, ch in vim_editor.line_to_chars(clean) do
					pos += 1
					table.insert(chars, pos, ch)
				end
				ed.pos = pos
				return nil
			elseif type(key.text) == "string" and key.text ~= "" and not key.ctrl and not key.meta then
				for _, ch in vim_editor.line_to_chars(key.text) do
					pos += 1
					table.insert(chars, pos, ch)
				end
				ed.pos = pos
				return nil
			end
			return nil
		end

		if name == "escape" then
			if state.prefs_editing then
				state.prefs_editing = nil
			else
				state.show_prefs = false
			end
			return nil
		end

		return false
	end,

	event = function(state: JournalState, ev: any, cx)
		state.cx = cx
		local ev_kind = ev.ev
		local id = type(ev.id) == "string" and ev.id or ""

		-- Native prefs drawer events (id == "layer.prefs")
		if string.match(id, "^layer%.prefs") then
			if ev_kind == "action" then
				if ev.act == "close" then
					if ev.value and state.prefs_editing and state.prefs_editing.row == ev.value then
						state.prefs_editing = nil
					else
						if state.prefs_editing then
							commit_text_edit(state)
						end
						state.prefs_editing = nil
						state.show_prefs = false
					end
				end
				return
			elseif ev_kind == "activate" and type(ev.item) == "string" then
				if state.prefs_editing and state.prefs_editing.row ~= ev.item then
					commit_text_edit(state)
				end
				if ev.item == "dir" then
					start_text_edit(state, "dir", state.diary_dir)
				elseif ev.item == "format" then
					start_text_edit(state, "format", state.format)
				end
				return
			elseif ev_kind == "change" and type(ev.item) == "string" then
				state.prefs_editing = nil
				local item = ev.item
				local val = ev.value -- nil / tern.json.null on Reset
				local is_reset = (val == nil or val == tern.json.null)
				change_preference(item, if is_reset then nil else tostring(val))
				return
			elseif ev_kind == "select" then
				if state.prefs_editing and type(ev.item) == "string" and ev.item ~= state.prefs_editing.row then
					commit_text_edit(state)
				end
				return
			end
		end

		if ev_kind == "focus" then
			local d = string.match(id, "ed%-(%d%d%d%d%-%d%d%-%d%d)$")
			if d and state.editing_date == d then
				sync_editor_ime_focus(state, d, cx)
			end
			return
		end

		if ev_kind == "edit" or ev_kind == "undo" then
			local d = string.match(id, "ed%-(%d%d%d%d%-%d%d%-%d%d)$")
			local sess = state.editor_session
			if d and state.editing_date == d and sess then
				local changed = if ev_kind == "undo" then vim_editor.undo(sess) else vim_editor.apply_native_edit(
					sess,
					tonumber(ev.from) or 0,
					tonumber(ev.to) or 0,
					tostring(ev.text or ""),
					tonumber(ev.cursor) or 0,
					tonumber(ev.len) or 0
				)
				if changed then
					record_editor_change(state, d, sess, cx)
				end
			end
			return
		end

		if ev_kind == "action" and type(ev.act) == "string" then
			local act = ev.act
			local d = state.editing_date
			if d and state.save_error and act == "retry_save:" .. d then
				flush_editor_save(state, cx)
			elseif d and state.save_error == "conflict" and act == "overwrite:" .. d then
				flush_editor_save(state, cx, true)
			elseif act == "today" then
				local today = today_str()
				if state.editing_date ~= today and not exit_day_editor(state, cx) then
					return
				end
				state.today = today
				state.focused_date = nil
				state.cal_month = string.sub(state.today, 1, 7)
				load_date_content(state, state.today)
				reveal_day_card(state, state.today)
			elseif act == "prev_month" then
				state.cal_month = shift_month(state.cal_month, -1)
			elseif act == "next_month" then
				state.cal_month = shift_month(state.cal_month, 1)
			elseif act == "toggle_cal" then
				state.show_calendar = not state.show_calendar
			elseif act == "toggle_prefs" then
				if state.show_prefs and state.prefs_editing then
					commit_text_edit(state)
				end
				state.prefs_editing = nil
				state.show_prefs = not state.show_prefs
			elseif act == "open_prefs" then
				state.prefs_editing = nil
				state.show_prefs = true
			elseif act == "load_more" then
				state.limit += PAGE_SIZE
			else
				local read_d = string.match(act, "^read:(%d%d%d%d%-%d%d%-%d%d)$")
				if read_d then
					load_date_content(state, read_d)
					return
				end
				local edit_d = string.match(act, "^edit_day:(%d%d%d%d%-%d%d%-%d%d)$")
				if edit_d then
					enter_day_editor(state, edit_d, cx)
					return
				end
				local exit_d = string.match(act, "^exit_edit:(%d%d%d%d%-%d%d%-%d%d)$")
				if exit_d then
					if state.editing_date == exit_d then
						exit_day_editor(state, cx)
					end
					return
				end
				local op, task_date, task_line = string.match(act, "^([%a_]+):(%d%d%d%d%-%d%d%-%d%d):(%d+)$")
				if op == "toggle_task" or op == "check_todo" then
					local line_num = tonumber(task_line)
					if not line_num or line_num < 1 then
						return
					end
					local force_done = op == "check_todo"
					local sync_editor = state.editing_date == task_date
					if sync_editor and not flush_editor_save(state, cx) then
						return
					end
					if not state.snapshots[task_date] or state.read_errors[task_date] then
						local indexed = state.todo_items[task_date]
						load_date_content(state, task_date)
						if state.read_errors[task_date] then
							cx:toast("error", i18n.t("toast.read_failed", { date = task_date }), state.read_errors[task_date])
							return
						end
						if not todos_equal(indexed, state.todo_items[task_date]) then
							cx:toast("warning", i18n.t("toast.conflict", { date = task_date }))
							return
						end
					end
					local raw = state.snapshots[task_date].raw or ""
					local updated = journal_text.toggle_todo_at_line(journal_text.normalize_newlines(raw), line_num, force_done)
					if updated and save_date_content(state, task_date, updated, cx) then
						update_date_todos(state, task_date, updated)
						if sync_editor and state.editor_session then
							vim_editor.set_from_file(state.editor_session, updated)
						end
					end
					return
				end
				local picked = string.match(act, "^pick:(%d%d%d%d%-%d%d%-%d%d)$")
				if picked then
					if state.editing_date ~= picked and not exit_day_editor(state, cx) then
						return
					end
					state.focused_date = (picked == state.today) and nil or picked
					state.cal_month = string.sub(picked, 1, 7)
					reveal_day_card(state, picked)
					return
				end
				local open_d = string.match(act, "^open:(%d%d%d%d%-%d%d%-%d%d)$")
				if open_d then
					local path = path_for_date(state, open_d)
					if tern.fs.exists(path) then
						cx:open(path)
					else
						cx:toast("info", i18n.t("toast.entry_not_created"))
					end
					return
				end
				local del_d = string.match(act, "^delete:(%d%d%d%d%-%d%d%-%d%d)$")
				if del_d then
					if state.confirm_delete_timer then
						pcall(function()
							state.confirm_delete_timer:cancel()
						end)
						state.confirm_delete_timer = nil
					end
					if state.confirm_delete_date ~= del_d then
						state.confirm_delete_date = del_d
						state.confirm_delete_timer = tern.timer(3500, function()
							state.confirm_delete_timer = nil
							if state.alive and state.confirm_delete_date == del_d then
								state.confirm_delete_date = nil
								state.cx:render()
							end
						end)
						return
					end
					state.confirm_delete_date = nil
					local path = path_for_date(state, del_d)
					local base = state.snapshots[del_d]
					if not base or not base.raw or state.read_errors[del_d] then
						cx:toast("error", i18n.t("toast.read_failed", { date = del_d }), path)
						return
					end
					if state.editing_date == del_d and not flush_editor_save(state, cx) then
						return
					end
					local same, err = storage.unchanged(base, path)
					if not same then
						cx:toast("error", i18n.t(if err then "toast.read_failed" else "toast.conflict", { date = del_d }), err or path)
						return
					end
					local ok_rm, err_rm = pcall(tern.fs.remove, path)
					if not ok_rm then
						cx:toast("error", i18n.t("toast.delete_failed", { date = del_d }), tostring(err_rm))
						return
					end
					if state.editing_date == del_d then
						exit_day_editor(state, cx)
					end
					state.snapshots[del_d] = { path = path, raw = nil }
					state.last_saved[del_d] = nil
					state.date_paths[del_d] = nil
					if state.focused_date == del_d then
						state.focused_date = nil
					end
					update_date_todos(state, del_d, nil)
					scan_diary_dir(state, false)
					cx:toast("info", i18n.t("toast.deleted", { date = del_d }))
					return
				end
			end
		end
	end,
})
