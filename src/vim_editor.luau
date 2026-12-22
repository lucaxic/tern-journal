-- Self-contained Vim / standard text editor state machine for Tern `editor` nodes.
-- Uses an explicit `{ lines = { string }, row = 1..N, col = 0..len }` 2D grid model
-- (zero off-by-one newline bugs; decoupled so it can be swapped cleanly when Tern
-- adds native Vim support to plugin `editor` nodes).

export type VimMode = "normal" | "insert" | "visual" | "visual_line"

export type Snapshot = {
	lines: { string },
	row: number,
	col: number,
}

export type EditorSession = {
	vim_enabled: boolean,
	mode: VimMode,
	lines: { string }, -- always at least 1 line (`{ "" }` for empty buffer), no '\n' inside elements
	row: number, -- 1-based line index (1 .. #lines)
	col: number, -- 0-based UTF-8 character index in `lines[row]`
	preferred_col: number?, -- remembered target column for vertical j/k motion
	anchor_row: number?, -- visual selection anchor (1-based row)
	anchor_col: number?, -- visual selection anchor (0-based char col)
	pending: string, -- "", "d", "c", "y", "g", ">", "<", "r", "Z"
	count_str: string, -- numeric prefix before operator
	op_count_str: string, -- numeric prefix after operator (e.g. `d2w`, `2d3j`)
	undo_stack: { Snapshot },
	redo_stack: { Snapshot },
	cached_text: string,
}

export type KeyResult = {
	handled: boolean,
	changed: boolean,
	exit: boolean,
}

local journal_text = require("./journal_text")
local M = {}

local yank_text = ""
local yank_linewise = false

-- Read Tern's own `files.vim_mode` setting directly from settings.json (cross-platform)
local function read_tern_vim_setting(): boolean?
	local candidates: { string } = {}
	local appdata = tern.getenv("APPDATA")
	if appdata and appdata ~= "" then
		table.insert(candidates, appdata .. "\\Tern\\settings.json")
	end
	local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
	if home and home ~= "" then
		if appdata == nil or appdata == "" then
			table.insert(candidates, home .. "\\AppData\\Roaming\\Tern\\settings.json")
		end
		table.insert(candidates, home .. "/Library/Application Support/Tern/settings.json")
		local xdg = tern.getenv("XDG_CONFIG_HOME")
		if xdg and xdg ~= "" then
			table.insert(candidates, xdg .. "/tern/settings.json")
		else
			table.insert(candidates, home .. "/.config/tern/settings.json")
		end
	end

	for _, path in candidates do
		if tern.fs.exists(path) then
			local ok_r, raw = pcall(tern.fs.read, path)
			if ok_r and type(raw) == "string" then
				local ok_j, parsed = pcall(tern.json.decode, raw)
				if ok_j and type(parsed) == "table" and type(parsed.files) == "table" then
					if type(parsed.files.vim_mode) == "boolean" then
						return parsed.files.vim_mode
					end
				end
			end
		end
	end
	return nil
end

local cached_vim_mode: boolean? = nil

function M.set_vim_enabled(enabled: boolean)
	cached_vim_mode = enabled
end

function M.is_vim_enabled(): boolean
	local from_disk = read_tern_vim_setting()
	if from_disk ~= nil then
		cached_vim_mode = from_disk
		return from_disk
	end
	if cached_vim_mode ~= nil then
		return cached_vim_mode
	end
	return false
end

-- UTF-8 character array helpers per line (fast and exact for CJK + Emoji + ASCII)
local function char_byte_len(b: number): number
	if b < 0x80 then
		return 1
	elseif b < 0xE0 then
		return 2
	elseif b < 0xF0 then
		return 3
	else
		return 4
	end
end

local function line_to_chars(line: string): { string }
	local out: { string } = {}
	local i = 1
	local n = #line
	while i <= n do
		local b = string.byte(line, i) :: number
		local len = math.min(char_byte_len(b), n - i + 1)
		table.insert(out, string.sub(line, i, i + len - 1))
		i += len
	end
	return out
end

local function line_char_len(line: string): number
	local count = 0
	local i = 1
	local n = #line
	while i <= n do
		local b = string.byte(line, i) :: number
		i += char_byte_len(b)
		count += 1
	end
	return count
end

-- Byte index (1-based) of 0-based `char_col` in `line` (returns `#line + 1` when `char_col >= char_len`)
local function char_col_to_byte(line: string, char_col: number): number
	if char_col <= 0 then
		return 1
	end
	local i = 1
	local n = #line
	local c = 0
	while i <= n and c < char_col do
		local b = string.byte(line, i) :: number
		i += char_byte_len(b)
		c += 1
	end
	return math.min(i, n + 1)
end

local function utf16_units_of_str(s: string, max_byte_exclusive: number?): number
	local limit = if max_byte_exclusive then math.min(max_byte_exclusive - 1, #s) else #s
	local i = 1
	local u16 = 0
	while i <= limit do
		local b = string.byte(s, i) :: number
		local len = char_byte_len(b)
		u16 += if len == 4 then 2 else 1
		i += len
	end
	return u16
end

function M.utf16_len(s: string): number
	return utf16_units_of_str(s, nil)
end

-- Convert `(row, col)` in `lines` to UTF-16 offset in `table.concat(lines, "\n")`
local function grid_to_utf16(lines: { string }, row: number, col: number): number
	local u16 = 0
	local r_clamped = math.clamp(row, 1, #lines)
	for r = 1, r_clamped - 1 do
		u16 += utf16_units_of_str(lines[r], nil) + 1 -- +1 for '\n'
	end
	local cur_line = lines[r_clamped] or ""
	local b_pos = char_col_to_byte(cur_line, col)
	u16 += utf16_units_of_str(cur_line, b_pos)
	return u16
end

local function utf16_to_grid(lines: { string }, target_u16: number): (number, number)
	if target_u16 <= 0 then
		return 1, 0
	end
	local acc = 0
	for r = 1, #lines do
		local ln = lines[r]
		local ln_u16 = utf16_units_of_str(ln, nil)
		if target_u16 <= acc + ln_u16 then
			local rem = target_u16 - acc
			local i = 1
			local n = #ln
			local col = 0
			local u = 0
			while i <= n and u < rem do
				local b = string.byte(ln, i) :: number
				local len = char_byte_len(b)
				local step = if len == 4 then 2 else 1
				if u + step > rem then
					break
				end
				u += step
				i += len
				col += 1
			end
			return r, col
		end
		acc += ln_u16 + 1 -- '\n'
	end
	local last_r = #lines
	return last_r, line_char_len(lines[last_r] or "")
end

-- File buffers omit one final newline; inserted text preserves every line break.
local function split_to_lines(raw: string): { string }
	local clean = journal_text.normalize_newlines(raw)
	if string.sub(clean, -1) == "\n" then
		clean = string.sub(clean, 1, -2)
	end
	return string.split(clean, "\n")
end

local function sync_cached_text(sess: EditorSession)
	if #sess.lines == 0 then
		sess.lines = { "" }
	end
	sess.cached_text = table.concat(sess.lines, "\n")
end

M.line_to_chars = line_to_chars

function M.utf16_units_of_chars(chars: { string }, count: number): number
	local units = 0
	local n = math.min(count, #chars)
	for i = 1, n do
		units += if #chars[i] == 4 then 2 else 1
	end
	return units
end

function M.file_text(sess: EditorSession): string
	local buf = sess.cached_text
	if buf == "" then
		return ""
	end
	return if string.sub(buf, -1) == "\n" then buf else (buf .. "\n")
end

function M.set_from_file(sess: EditorSession, raw: string)
	sess.lines = split_to_lines(raw)
	sess.row = math.clamp(sess.row, 1, #sess.lines)
	local max_c = line_char_len(sess.lines[sess.row])
	if sess.mode == "normal" then
		sess.col = if max_c > 0 then math.clamp(sess.col, 0, max_c - 1) else 0
	else
		sess.col = math.clamp(sess.col, 0, max_c)
	end
	sync_cached_text(sess)
end

local function clamp_col_for_mode(line: string, col: number, mode: VimMode): number
	local len = line_char_len(line)
	if mode == "insert" then
		return math.clamp(col, 0, len)
	end
	if len == 0 then
		return 0
	end
	return math.clamp(col, 0, len - 1)
end

local function first_non_blank_col(line: string): number
	local chars = line_to_chars(line)
	for idx, ch in chars do
		if ch ~= " " and ch ~= "\t" then
			return idx - 1
		end
	end
	return 0
end

local function is_word_str(ch: string): boolean
	local b = string.byte(ch, 1)
	if not b then
		return false
	end
	if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
		return true
	end
	return b >= 0x80
end

local function char_kind(ch: string?): number
	if not ch or ch == "" or ch == " " or ch == "\t" then
		return 0
	end
	if is_word_str(ch) then
		return 1
	end
	return 2
end

-- Undo / Redo snapshots
local function push_undo(sess: EditorSession)
	local top = sess.undo_stack[#sess.undo_stack]
	if top and #top.lines == #sess.lines then
		local same = true
		for i = 1, #sess.lines do
			if top.lines[i] ~= sess.lines[i] then
				same = false
				break
			end
		end
		if same then
			return
		end
	end
	table.insert(sess.undo_stack, {
		lines = table.clone(sess.lines),
		row = sess.row,
		col = sess.col,
	})
	if #sess.undo_stack > 150 then
		table.remove(sess.undo_stack, 1)
	end
	table.clear(sess.redo_stack)
end

local function restore_snapshot(sess: EditorSession, source: { Snapshot }, dest: { Snapshot }): boolean
	local snap = table.remove(source)
	if not snap then
		return false
	end
	-- Swap ownership: neither line array is shared with an active snapshot.
	table.insert(dest, { lines = sess.lines, row = sess.row, col = sess.col })
	sess.lines = snap.lines
	sess.row = math.clamp(snap.row, 1, #sess.lines)
	sess.col = clamp_col_for_mode(sess.lines[sess.row], snap.col, sess.mode)
	sess.preferred_col = nil
	sync_cached_text(sess)
	return true
end

function M.undo(sess: EditorSession): boolean
	return restore_snapshot(sess, sess.undo_stack, sess.redo_stack)
end

function M.redo(sess: EditorSession): boolean
	return restore_snapshot(sess, sess.redo_stack, sess.undo_stack)
end

-- Returns true when the editor node should hold Tern's TSP focus (and thus OS IME attachment).
-- Like Zed's Vim mode: only INSERT mode (or non-Vim mode) attaches the OS IME;
-- NORMAL / VISUAL keep TSP focus unbound (`nil`), so physical keys (`j`, `k`, `d`, `o`, `i`...)
-- bypass Chinese/Japanese IME composition completely!
function M.wants_ime_focus(sess: EditorSession): boolean
	return (not sess.vim_enabled) or (sess.mode == "insert")
end

-- Map common Chinese full-width punctuation to ASCII Vim keys as an extra fallback
local FULLWIDTH_KEY_MAP: { [string]: string } = {
	["¥"] = "$",
	["（"] = "(",
	["）"] = ")",
	["【"] = "[",
	["】"] = "]",
	["《"] = "<",
	["》"] = ">",
	["："] = ":",
	["；"] = ";",
	["，"] = ",",
	["。"] = ".",
	["？"] = "?",
	["！"] = "!",
	["“"] = '"',
	["”"] = '"',
	["‘"] = "'",
	["’"] = "'",
	["、"] = "\\",
}

function M.new_session(initial_text: string, vim_enabled: boolean?): EditorSession
	local use_vim = if vim_enabled ~= nil then vim_enabled else M.is_vim_enabled()
	local lines = split_to_lines(initial_text)
	-- Trim accidental trailing blank lines on initial Normal focus so cursor starts on actual content
	local start_row = #lines
	if use_vim then
		while start_row > 1 and lines[start_row] == "" do
			start_row -= 1
		end
	end
	local mode: VimMode = if use_vim then "normal" else "insert"
	local start_col = if use_vim
		then first_non_blank_col(lines[start_row])
		else line_char_len(lines[start_row])

	local sess: EditorSession = {
		vim_enabled = use_vim,
		mode = mode,
		lines = lines,
		row = start_row,
		col = start_col,
		preferred_col = nil,
		anchor_row = nil,
		anchor_col = nil,
		pending = "",
		count_str = "",
		op_count_str = "",
		undo_stack = {},
		redo_stack = {},
		cached_text = table.concat(lines, "\n"),
	}
	return sess
end

function M.editor_props(sess: EditorSession, extra: { [string]: any }?): { [string]: any }
	local cursor_u16 = grid_to_utf16(sess.lines, sess.row, sess.col)
	local anchor_u16: number? = nil

	if sess.vim_enabled and (sess.mode == "visual" or sess.mode == "visual_line") and sess.anchor_row and sess.anchor_col then
		if sess.mode == "visual_line" then
			local r1 = math.min(sess.anchor_row, sess.row)
			local r2 = math.max(sess.anchor_row, sess.row)
			anchor_u16 = grid_to_utf16(sess.lines, r1, 0)
			cursor_u16 = grid_to_utf16(sess.lines, r2, line_char_len(sess.lines[r2]))
		else
			local ar, ac = sess.anchor_row, sess.anchor_col
			local cr, cc = sess.row, sess.col
			local a_before = (ar < cr) or (ar == cr and ac <= cc)
			if a_before then
				anchor_u16 = grid_to_utf16(sess.lines, ar, ac)
				cursor_u16 = grid_to_utf16(sess.lines, cr, math.min(cc + 1, line_char_len(sess.lines[cr])))
			else
				anchor_u16 = grid_to_utf16(sess.lines, ar, math.min(ac + 1, line_char_len(sess.lines[ar])))
				cursor_u16 = grid_to_utf16(sess.lines, cr, cc)
			end
		end
	end

	local mode_label: string? = nil
	if sess.vim_enabled then
		if sess.mode == "normal" then
			mode_label = "NORMAL"
		elseif sess.mode == "insert" then
			mode_label = "INSERT"
		elseif sess.mode == "visual" then
			mode_label = "VISUAL"
		elseif sess.mode == "visual_line" then
			mode_label = "V-LINE"
		end
	end

	local props: { [string]: any } = {
		text = sess.cached_text,
		cursor = cursor_u16,
		anchor = anchor_u16,
		mode = mode_label,
		lang = "markdown",
	}
	if extra then
		for k, v in extra do
			props[k] = v
		end
	end
	return props
end

function M.apply_native_edit(
	sess: EditorSession,
	from_u16: number,
	to_u16: number,
	insert_text: string,
	cursor_u16: number,
	expected_u16_len: number
): boolean
	if M.utf16_len(sess.cached_text) ~= expected_u16_len then
		return false
	end
	local r1, c1 = utf16_to_grid(sess.lines, from_u16)
	local r2, c2 = utf16_to_grid(sess.lines, to_u16)
	local changed = (r1 ~= r2) or (c1 ~= c2) or (insert_text ~= "")
	if changed then
		push_undo(sess)
		local b1 = char_col_to_byte(sess.lines[r1], c1)
		local b2 = char_col_to_byte(sess.lines[r2], c2)
		local prefix = string.sub(sess.lines[r1], 1, b1 - 1)
		local suffix = string.sub(sess.lines[r2], b2)
		local mid = string.split(prefix .. journal_text.normalize_newlines(insert_text) .. suffix, "\n")
		for _ = r2, r1, -1 do
			table.remove(sess.lines, r1)
		end
		for idx, ln in mid do
			table.insert(sess.lines, r1 + idx - 1, ln)
		end
		sync_cached_text(sess)
	end
	local nr, nc = utf16_to_grid(sess.lines, cursor_u16)
	sess.row = nr
	sess.col = clamp_col_for_mode(sess.lines[nr], nc, sess.mode)
	sess.preferred_col = nil
	return changed
end

-- Exact word motions on 2D `(row, col)` grid
local function step_word_forward(lines: { string }, row: number, col: number, to_end: boolean): (number, number)
	local r = row
	local chars = line_to_chars(lines[r])
	local c = col

	if to_end then
		c += 1
		while true do
			while c < #chars and char_kind(chars[c + 1]) == 0 do
				c += 1
			end
			if c < #chars then
				break
			end
			if r >= #lines then
				return r, math.max(0, #chars - 1)
			end
			r += 1
			chars = line_to_chars(lines[r])
			c = 0
		end
		local k = char_kind(chars[c + 1])
		while c + 1 < #chars and char_kind(chars[c + 2]) == k do
			c += 1
		end
		return r, c
	else
		if c < #chars then
			local k = char_kind(chars[c + 1])
			if k ~= 0 then
				while c < #chars and char_kind(chars[c + 1]) == k do
					c += 1
				end
			end
		end
		while true do
			while c < #chars and char_kind(chars[c + 1]) == 0 do
				c += 1
			end
			if c < #chars then
				return r, c
			end
			if r >= #lines then
				return r, math.max(0, #chars - 1)
			end
			r += 1
			chars = line_to_chars(lines[r])
			c = 0
			if #chars == 0 then
				return r, 0
			end
		end
	end
end

local function step_word_backward(lines: { string }, row: number, col: number): (number, number)
	local r = row
	local chars = line_to_chars(lines[r])
	local c = col - 1

	while true do
		while c >= 0 and char_kind(chars[c + 1]) == 0 do
			c -= 1
		end
		if c >= 0 then
			break
		end
		if r <= 1 then
			return 1, 0
		end
		r -= 1
		chars = line_to_chars(lines[r])
		c = #chars - 1
		if #chars == 0 then
			return r, 0
		end
	end

	local k = char_kind(chars[c + 1])
	while c > 0 and char_kind(chars[c]) == k do
		c -= 1
	end
	return r, c
end

-- Exact linewise delete (`dd`, `2dd`, `dj`, `dk`, Visual-Line `d`)
local function delete_rows(sess: EditorSession, r1: number, r2: number, into_insert: boolean): boolean
	local lo = math.clamp(math.min(r1, r2), 1, #sess.lines)
	local hi = math.clamp(math.max(r1, r2), 1, #sess.lines)
	push_undo(sess)

	local yanked: { string } = {}
	for r = lo, hi do
		table.insert(yanked, sess.lines[r])
	end
	yank_text = table.concat(yanked, "\n")
	yank_linewise = true

	if into_insert then
		local indent = string.match(sess.lines[lo], "^([ \t]*)") or ""
		for _ = hi, lo, -1 do
			table.remove(sess.lines, lo)
		end
		table.insert(sess.lines, lo, indent)
		sess.row = lo
		sess.col = line_char_len(indent)
		sess.mode = "insert"
	else
		for _ = hi, lo, -1 do
			table.remove(sess.lines, lo)
		end
		if #sess.lines == 0 then
			sess.lines = { "" }
		end
		sess.row = math.clamp(lo, 1, #sess.lines)
		sess.col = clamp_col_for_mode(sess.lines[sess.row], first_non_blank_col(sess.lines[sess.row]), "normal")
	end

	sess.preferred_col = nil
	sync_cached_text(sess)
	return true
end

local function yank_rows(sess: EditorSession, r1: number, r2: number)
	local lo = math.clamp(math.min(r1, r2), 1, #sess.lines)
	local hi = math.clamp(math.max(r1, r2), 1, #sess.lines)
	local yanked: { string } = {}
	for r = lo, hi do
		table.insert(yanked, sess.lines[r])
	end
	yank_text = table.concat(yanked, "\n")
	yank_linewise = true
end

local function indent_rows(sess: EditorSession, r1: number, r2: number, outdent: boolean): boolean
	local lo = math.clamp(math.min(r1, r2), 1, #sess.lines)
	local hi = math.clamp(math.max(r1, r2), 1, #sess.lines)
	push_undo(sess)
	for r = lo, hi do
		local ln = sess.lines[r]
		if outdent then
			if string.sub(ln, 1, 1) == "\t" then
				sess.lines[r] = string.sub(ln, 2)
			elseif string.sub(ln, 1, 2) == "  " then
				sess.lines[r] = string.sub(ln, 3)
			elseif string.sub(ln, 1, 1) == " " then
				sess.lines[r] = string.sub(ln, 2)
			end
		else
			sess.lines[r] = "  " .. ln
		end
	end
	sess.row = lo
	sess.col = clamp_col_for_mode(sess.lines[lo], first_non_blank_col(sess.lines[lo]), sess.mode)
	sess.preferred_col = nil
	sync_cached_text(sess)
	return true
end

local function toggle_todo_on_row(sess: EditorSession, r: number): boolean
	local ln = sess.lines[r]
	if not ln then
		return false
	end
	local updated = journal_text.toggle_task(ln)
	if not updated then
		return false
	end
	push_undo(sess)
	sess.lines[r] = updated
	sync_cached_text(sess)
	return true
end

local function delete_span_same_line(sess: EditorSession, row: number, col_from: number, col_to_excl: number, into_insert: boolean): boolean
	local ln = sess.lines[row]
	local b1 = char_col_to_byte(ln, col_from)
	local b2 = char_col_to_byte(ln, col_to_excl)
	yank_text = string.sub(ln, b1, b2 - 1)
	yank_linewise = false
	push_undo(sess)
	sess.lines[row] = string.sub(ln, 1, b1 - 1) .. string.sub(ln, b2)
	sess.row = row
	if into_insert then
		sess.mode = "insert"
		sess.col = col_from
	else
		sess.col = clamp_col_for_mode(sess.lines[row], col_from, "normal")
	end
	sess.preferred_col = nil
	sync_cached_text(sess)
	return true
end

local function delete_grid_range(
	sess: EditorSession,
	r1: number,
	c1: number,
	r2: number,
	c2_excl: number,
	into_insert: boolean
): boolean
	if r1 == r2 then
		return delete_span_same_line(sess, r1, c1, c2_excl, into_insert)
	end
	push_undo(sess)
	local b1 = char_col_to_byte(sess.lines[r1], c1)
	local b2 = char_col_to_byte(sess.lines[r2], c2_excl)
	local parts: { string } = { string.sub(sess.lines[r1], b1) }
	for r = r1 + 1, r2 - 1 do
		table.insert(parts, sess.lines[r])
	end
	table.insert(parts, string.sub(sess.lines[r2], 1, b2 - 1))
	yank_text = table.concat(parts, "\n")
	yank_linewise = false

	local merged = string.sub(sess.lines[r1], 1, b1 - 1) .. string.sub(sess.lines[r2], b2)
	for _ = r2, r1, -1 do
		table.remove(sess.lines, r1)
	end
	table.insert(sess.lines, r1, merged)
	sess.row = r1
	if into_insert then
		sess.mode = "insert"
		sess.col = c1
	else
		sess.col = clamp_col_for_mode(merged, c1, "normal")
	end
	sess.preferred_col = nil
	sync_cached_text(sess)
	return true
end

local function effective_key_char(key: any): string
	local ch = if type(key.text) == "string" then key.text else ""
	if ch ~= "" then
		local mapped = FULLWIDTH_KEY_MAP[ch]
		if mapped then
			return mapped
		end
		return ch
	end
	local nm = if type(key.name) == "string" then key.name else ""
	if #nm == 1 and not key.ctrl and not key.meta and not key.alt then
		return if key.shift then string.upper(nm) else nm
	end
	return ""
end

-- Insert mode handler
local function handle_insert_key(sess: EditorSession, key: any): KeyResult
	local name = key.name
	local ctrl = key.ctrl == true
	local meta = key.meta == true
	local alt = key.alt == true
	local shift = key.shift == true

	if name == "escape" or (ctrl and name == "[") then
		if sess.vim_enabled then
			sess.mode = "normal"
			sess.anchor_row = nil
			sess.anchor_col = nil
			sess.pending = ""
			sess.count_str = ""
			sess.op_count_str = ""
			if sess.col > 0 then
				sess.col -= 1
			end
			sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.col, "normal")
			sess.preferred_col = nil
			return { handled = true, changed = false, exit = false }
		else
			return { handled = true, changed = false, exit = true }
		end
	end

	if (ctrl or meta) and name == "s" then
		return { handled = true, changed = false, exit = true }
	end

	if name == "enter" and (ctrl or meta) then
		local chg = toggle_todo_on_row(sess, sess.row)
		return { handled = true, changed = chg, exit = false }
	end

	if (ctrl or meta) and name == "z" then
		local chg = if shift then M.redo(sess) else M.undo(sess)
		return { handled = true, changed = chg, exit = false }
	end
	if (ctrl or meta) and name == "y" then
		local chg = M.redo(sess)
		return { handled = true, changed = chg, exit = false }
	end

	if name == "paste" and type(key.text) == "string" and key.text ~= "" then
		push_undo(sess)
		local ln = sess.lines[sess.row]
		local b = char_col_to_byte(ln, sess.col)
		local before = string.sub(ln, 1, b - 1)
		local after = string.sub(ln, b)
		local pasted_lines = string.split(journal_text.normalize_newlines(key.text), "\n")
		if #pasted_lines == 1 then
			sess.lines[sess.row] = before .. pasted_lines[1] .. after
			sess.col += line_char_len(pasted_lines[1])
		else
			sess.lines[sess.row] = before .. pasted_lines[1]
			for idx = 2, #pasted_lines - 1 do
				table.insert(sess.lines, sess.row + idx - 1, pasted_lines[idx])
			end
			local last_piece = pasted_lines[#pasted_lines]
			local new_r = sess.row + #pasted_lines - 1
			table.insert(sess.lines, new_r, last_piece .. after)
			sess.row = new_r
			sess.col = line_char_len(last_piece)
		end
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	end

	if name == "enter" then
		push_undo(sess)
		local ln = sess.lines[sess.row]
		local b = char_col_to_byte(ln, sess.col)
		local before = string.sub(ln, 1, b - 1)
		local after = string.sub(ln, b)

		-- Empty list/task prefix + Enter clears the prefix on current line
		local is_empty_list = (
			string.match(before, "^[ \t]*[-*+][ \t]+%[[ xX]%][ \t]*$") ~= nil
			or string.match(before, "^[ \t]*[-*+][ \t]+$") ~= nil
			or string.match(before, "^[ \t]*%d+%.?[ \t]+$") ~= nil
		)
		if is_empty_list and after == "" then
			sess.lines[sess.row] = ""
			sess.col = 0
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		end

		local prefix = ""
		local ind1, bul1 = string.match(before, "^([ \t]*)([-*+])[ \t]+%[[ xX]%][ \t]+")
		if ind1 and bul1 then
			prefix = ind1 .. bul1 .. " [ ] "
		else
			local ind2, bul2 = string.match(before, "^([ \t]*)([-*+])[ \t]+")
			if ind2 and bul2 then
				prefix = ind2 .. bul2 .. " "
			else
				prefix = string.match(before, "^([ \t]+)") or ""
			end
		end

		sess.lines[sess.row] = before
		table.insert(sess.lines, sess.row + 1, prefix .. after)
		sess.row += 1
		sess.col = line_char_len(prefix)
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	end

	if name == "tab" then
		local ln = sess.lines[sess.row]
		if shift or string.match(ln, "^[ \t]*[-*+][ \t]+") or string.match(ln, "^[ \t]*%d+[%.%)][ \t]+") then
			local old_len = line_char_len(ln)
			push_undo(sess)
			if shift then
				if string.sub(ln, 1, 1) == "\t" then
					sess.lines[sess.row] = string.sub(ln, 2)
				elseif string.sub(ln, 1, 2) == "  " then
					sess.lines[sess.row] = string.sub(ln, 3)
				elseif string.sub(ln, 1, 1) == " " then
					sess.lines[sess.row] = string.sub(ln, 2)
				end
			else
				sess.lines[sess.row] = "  " .. ln
			end
			local new_len = line_char_len(sess.lines[sess.row])
			sess.col = math.max(0, sess.col + (new_len - old_len))
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		end
		push_undo(sess)
		local b = char_col_to_byte(ln, sess.col)
		sess.lines[sess.row] = string.sub(ln, 1, b - 1) .. "  " .. string.sub(ln, b)
		sess.col += 2
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	end

	if name == "backspace" then
		if sess.col > 0 then
			push_undo(sess)
			local ln = sess.lines[sess.row]
			local b1 = char_col_to_byte(ln, sess.col - 1)
			local b2 = char_col_to_byte(ln, sess.col)
			sess.lines[sess.row] = string.sub(ln, 1, b1 - 1) .. string.sub(ln, b2)
			sess.col -= 1
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		elseif sess.row > 1 then
			push_undo(sess)
			local prev_ln = sess.lines[sess.row - 1]
			local prev_len = line_char_len(prev_ln)
			sess.lines[sess.row - 1] = prev_ln .. sess.lines[sess.row]
			table.remove(sess.lines, sess.row)
			sess.row -= 1
			sess.col = prev_len
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	end

	if name == "delete" then
		local ln = sess.lines[sess.row]
		local len = line_char_len(ln)
		if sess.col < len then
			push_undo(sess)
			local b1 = char_col_to_byte(ln, sess.col)
			local b2 = char_col_to_byte(ln, sess.col + 1)
			sess.lines[sess.row] = string.sub(ln, 1, b1 - 1) .. string.sub(ln, b2)
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		elseif sess.row < #sess.lines then
			push_undo(sess)
			sess.lines[sess.row] = ln .. sess.lines[sess.row + 1]
			table.remove(sess.lines, sess.row + 1)
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	end

	if name == "left" then
		if sess.col > 0 then
			sess.col -= 1
		elseif sess.row > 1 then
			sess.row -= 1
			sess.col = line_char_len(sess.lines[sess.row])
		end
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif name == "right" then
		local len = line_char_len(sess.lines[sess.row])
		if sess.col < len then
			sess.col += 1
		elseif sess.row < #sess.lines then
			sess.row += 1
			sess.col = 0
		end
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif name == "up" then
		if not sess.preferred_col then
			sess.preferred_col = sess.col
		end
		if sess.row > 1 then
			sess.row -= 1
			sess.col = math.min(sess.preferred_col, line_char_len(sess.lines[sess.row]))
		end
		return { handled = true, changed = false, exit = false }
	elseif name == "down" then
		if not sess.preferred_col then
			sess.preferred_col = sess.col
		end
		if sess.row < #sess.lines then
			sess.row += 1
			sess.col = math.min(sess.preferred_col, line_char_len(sess.lines[sess.row]))
		end
		return { handled = true, changed = false, exit = false }
	elseif name == "home" then
		sess.col = 0
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif name == "end" then
		sess.col = line_char_len(sess.lines[sess.row])
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	end

	if not ctrl and not meta and not alt and type(key.text) == "string" and key.text ~= "" then
		push_undo(sess)
		local ln = sess.lines[sess.row]
		local b = char_col_to_byte(ln, sess.col)
		sess.lines[sess.row] = string.sub(ln, 1, b - 1) .. key.text .. string.sub(ln, b)
		sess.col += line_char_len(key.text)
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	end

	return { handled = false, changed = false, exit = false }
end

local function consume_total_count(sess: EditorSession): (number, boolean)
	local has_explicit = (sess.count_str ~= "") or (sess.op_count_str ~= "")
	local c1 = if sess.count_str ~= "" then (tonumber(sess.count_str) or 1) else 1
	local c2 = if sess.op_count_str ~= "" then (tonumber(sess.op_count_str) or 1) else 1
	sess.count_str = ""
	sess.op_count_str = ""
	return math.clamp(c1 * c2, 1, 999), has_explicit
end

local function reset_pending(sess: EditorSession)
	sess.pending = ""
	sess.count_str = ""
	sess.op_count_str = ""
end

-- Normal & Visual mode handler
local function handle_normal_or_visual_key(sess: EditorSession, key: any): KeyResult
	local name = key.name
	local ch = effective_key_char(key)
	local ctrl = key.ctrl == true
	local meta = key.meta == true

	if sess.pending ~= "r" and #ch > 1 then
		return { handled = true, changed = false, exit = false }
	end

	-- Esc always clears pending / visual and stays in NORMAL
	if name == "escape" or (ctrl and name == "[") then
		reset_pending(sess)
		if sess.mode == "visual" or sess.mode == "visual_line" then
			sess.mode = "normal"
			sess.anchor_row = nil
			sess.anchor_col = nil
			sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.col, "normal")
		end
		return { handled = true, changed = false, exit = false }
	end

	if (ctrl or meta) and name == "s" then
		reset_pending(sess)
		return { handled = true, changed = false, exit = true }
	end

	if name == "enter" and (ctrl or meta) then
		reset_pending(sess)
		local changed = toggle_todo_on_row(sess, sess.row)
		return { handled = true, changed = changed, exit = false }
	end

	-- `r<char>` replace single character
	if sess.pending == "r" then
		reset_pending(sess)
		local ln = sess.lines[sess.row]
		local len = line_char_len(ln)
		if ch ~= "" and not ctrl and not meta and len > 0 and sess.col < len then
			push_undo(sess)
			local b1 = char_col_to_byte(ln, sess.col)
			local b2 = char_col_to_byte(ln, sess.col + 1)
			sess.lines[sess.row] = string.sub(ln, 1, b1 - 1) .. ch .. string.sub(ln, b2)
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	end

	-- Digits accumulate count (`2dd`, `d2w`, `3j`, `10G`)
	if not ctrl and not meta and string.match(ch, "^%d$") then
		if sess.pending == "" then
			if ch ~= "0" or sess.count_str ~= "" then
				sess.count_str ..= ch
				return { handled = true, changed = false, exit = false }
			end
		else
			if ch ~= "0" or sess.op_count_str ~= "" then
				sess.op_count_str ..= ch
				return { handled = true, changed = false, exit = false }
			end
		end
	end

	-- `ZZ` / `ZQ` exit back to preview
	if sess.pending == "Z" then
		reset_pending(sess)
		if ch == "Z" or ch == "Q" then
			return { handled = true, changed = false, exit = true }
		end
		return { handled = true, changed = false, exit = false }
	end

	-- `g` prefix (`gg`, `gx`)
	if sess.pending == "g" then
		local cnt, has_cnt = consume_total_count(sess)
		sess.pending = ""
		if ch == "g" then
			sess.row = if has_cnt then math.clamp(cnt, 1, #sess.lines) else 1
			sess.col = clamp_col_for_mode(sess.lines[sess.row], first_non_blank_col(sess.lines[sess.row]), sess.mode)
			sess.preferred_col = nil
			return { handled = true, changed = false, exit = false }
		elseif ch == "x" then
			local changed = toggle_todo_on_row(sess, sess.row)
			return { handled = true, changed = changed, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	end

	-- `>>` / `<<`
	if sess.pending == ">" or sess.pending == "<" then
		local op = sess.pending
		local cnt, _ = consume_total_count(sess)
		sess.pending = ""
		if ch == op then
			indent_rows(sess, sess.row, sess.row + cnt - 1, op == "<")
			return { handled = true, changed = true, exit = false }
		elseif ch == "j" or name == "down" then
			indent_rows(sess, sess.row, sess.row + cnt, op == "<")
			return { handled = true, changed = true, exit = false }
		elseif ch == "k" or name == "up" then
			indent_rows(sess, sess.row - cnt, sess.row, op == "<")
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	end

	-- Pending operator `d`, `c`, `y`
	if sess.pending == "d" or sess.pending == "c" or sess.pending == "y" then
		local op = sess.pending
		local cnt, has_cnt = consume_total_count(sess)
		sess.pending = ""
		local into_ins = (op == "c")

		-- Linewise double operator (`dd`, `cc`, `yy`) or vertical motion (`dj`, `dk`, `dG`)
		if ch == op then
			local r2 = math.min(#sess.lines, sess.row + cnt - 1)
			if op == "y" then
				yank_rows(sess, sess.row, r2)
				return { handled = true, changed = false, exit = false }
			end
			delete_rows(sess, sess.row, r2, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "j" or name == "down" then
			local r2 = math.min(#sess.lines, sess.row + cnt)
			if op == "y" then
				yank_rows(sess, sess.row, r2)
				return { handled = true, changed = false, exit = false }
			end
			delete_rows(sess, sess.row, r2, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "k" or name == "up" then
			local r1 = math.max(1, sess.row - cnt)
			if op == "y" then
				yank_rows(sess, r1, sess.row)
				return { handled = true, changed = false, exit = false }
			end
			delete_rows(sess, r1, sess.row, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "G" then
			local target_r = if has_cnt then math.clamp(cnt, 1, #sess.lines) else #sess.lines
			if op == "y" then
				yank_rows(sess, sess.row, target_r)
				return { handled = true, changed = false, exit = false }
			end
			delete_rows(sess, sess.row, target_r, into_ins)
			return { handled = true, changed = true, exit = false }
		end

		-- Characterwise motions (`dw`, `cw`, `de`, `db`, `d$`, `d0`, `d^`, `dl`, `dh`)
		local ln = sess.lines[sess.row]
		local len = line_char_len(ln)
		if ch == "$" or name == "end" then
			if op == "y" then
				local b1 = char_col_to_byte(ln, sess.col)
				yank_text = string.sub(ln, b1)
				yank_linewise = false
				return { handled = true, changed = false, exit = false }
			end
			delete_span_same_line(sess, sess.row, sess.col, len, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "0" or name == "home" then
			if op == "y" then
				local b2 = char_col_to_byte(ln, sess.col)
				yank_text = string.sub(ln, 1, b2 - 1)
				yank_linewise = false
				return { handled = true, changed = false, exit = false }
			end
			delete_span_same_line(sess, sess.row, 0, sess.col, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "^" then
			local fnb = first_non_blank_col(ln)
			local lo = math.min(fnb, sess.col)
			local hi = math.max(fnb, sess.col)
			if op == "y" then
				yank_text = string.sub(ln, char_col_to_byte(ln, lo), char_col_to_byte(ln, hi) - 1)
				yank_linewise = false
				return { handled = true, changed = false, exit = false }
			end
			delete_span_same_line(sess, sess.row, lo, hi, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "w" then
			-- Standard Vim: `cw` acts like `ce` (doesn't eat trailing whitespace after word)
			local use_end = (op == "c")
			local tr, tc = sess.row, sess.col
			for _ = 1, cnt do
				tr, tc = step_word_forward(sess.lines, tr, tc, use_end)
			end
			local end_col = if use_end then tc + 1 else tc
			if tr == sess.row and end_col <= sess.col then
				end_col = len
			end
			if op == "y" then
				if tr == sess.row then
					yank_text = string.sub(ln, char_col_to_byte(ln, sess.col), char_col_to_byte(ln, end_col) - 1)
					yank_linewise = false
				end
				return { handled = true, changed = false, exit = false }
			end
			delete_grid_range(sess, sess.row, sess.col, tr, end_col, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "e" then
			local tr, tc = sess.row, sess.col
			for _ = 1, cnt do
				tr, tc = step_word_forward(sess.lines, tr, tc, true)
			end
			if op == "y" then
				if tr == sess.row then
					yank_text = string.sub(ln, char_col_to_byte(ln, sess.col), char_col_to_byte(ln, tc + 1) - 1)
					yank_linewise = false
				end
				return { handled = true, changed = false, exit = false }
			end
			delete_grid_range(sess, sess.row, sess.col, tr, tc + 1, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "b" then
			local tr, tc = sess.row, sess.col
			for _ = 1, cnt do
				tr, tc = step_word_backward(sess.lines, tr, tc)
			end
			if op == "y" then
				if tr == sess.row then
					yank_text = string.sub(ln, char_col_to_byte(ln, tc), char_col_to_byte(ln, sess.col) - 1)
					yank_linewise = false
				end
				return { handled = true, changed = false, exit = false }
			end
			delete_grid_range(sess, tr, tc, sess.row, sess.col, into_ins)
			return { handled = true, changed = true, exit = false }
		elseif ch == "l" or name == "right" then
			local hi = math.min(len, sess.col + cnt)
			if op ~= "y" then
				delete_span_same_line(sess, sess.row, sess.col, hi, into_ins)
				return { handled = true, changed = true, exit = false }
			end
		elseif ch == "h" or name == "left" then
			local lo = math.max(0, sess.col - cnt)
			if op ~= "y" then
				delete_span_same_line(sess, sess.row, lo, sess.col, into_ins)
				return { handled = true, changed = true, exit = false }
			end
		end

		return { handled = true, changed = false, exit = false }
	end

	-- Visual / Visual-Line operators (`d`, `x`, `c`, `y`, `>`, `<`)
	if (sess.mode == "visual" or sess.mode == "visual_line") and sess.anchor_row and sess.anchor_col then
		if ch == "d" or ch == "x" or ch == "c" or ch == "y" then
			reset_pending(sess)
			local is_line = (sess.mode == "visual_line")
			local ar, ac = sess.anchor_row, sess.anchor_col
			local cr, cc = sess.row, sess.col
			sess.mode = "normal"
			sess.anchor_row = nil
			sess.anchor_col = nil
			if is_line then
				if ch == "y" then
					yank_rows(sess, ar, cr)
					sess.row = math.min(ar, cr)
					sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.col, "normal")
					return { handled = true, changed = false, exit = false }
				end
				delete_rows(sess, ar, cr, ch == "c")
				return { handled = true, changed = true, exit = false }
			else
				local a_before = (ar < cr) or (ar == cr and ac <= cc)
				local r1, c1, r2, c2 = if a_before then ar else cr, if a_before then ac else cc, if a_before then cr else ar, if a_before then cc else ac
				local end_excl = math.min(c2 + 1, line_char_len(sess.lines[r2]))
				if ch == "y" then
					if r1 == r2 then
						local ln = sess.lines[r1]
						yank_text = string.sub(ln, char_col_to_byte(ln, c1), char_col_to_byte(ln, end_excl) - 1)
					end
					yank_linewise = false
					sess.row, sess.col = r1, clamp_col_for_mode(sess.lines[r1], c1, "normal")
					return { handled = true, changed = false, exit = false }
				end
				delete_grid_range(sess, r1, c1, r2, end_excl, ch == "c")
				return { handled = true, changed = true, exit = false }
			end
		elseif ch == ">" or ch == "<" then
			reset_pending(sess)
			local ar = sess.anchor_row
			local cr = sess.row
			sess.mode = "normal"
			sess.anchor_row = nil
			sess.anchor_col = nil
			indent_rows(sess, ar, cr, ch == "<")
			return { handled = true, changed = true, exit = false }
		end
	end

	-- Undo / Redo (`u`, `Ctrl+R`)
	if ctrl and name == "r" then
		reset_pending(sess)
		local changed = M.redo(sess)
		return { handled = true, changed = changed, exit = false }
	end
	if not ctrl and not meta and ch == "u" and sess.mode == "normal" then
		reset_pending(sess)
		local changed = M.undo(sess)
		return { handled = true, changed = changed, exit = false }
	end

	-- Motions
	local cnt, has_cnt = consume_total_count(sess)
	if ch == "h" or name == "left" or (name == "backspace" and sess.mode == "normal") then
		sess.col = math.max(0, sess.col - cnt)
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "l" or name == "right" or name == "space" then
		local max_c = math.max(0, line_char_len(sess.lines[sess.row]) - 1)
		sess.col = math.min(max_c, sess.col + cnt)
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "j" or name == "down" then
		if not sess.preferred_col then
			sess.preferred_col = sess.col
		end
		sess.row = math.min(#sess.lines, sess.row + cnt)
		sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.preferred_col, sess.mode)
		return { handled = true, changed = false, exit = false }
	elseif ch == "k" or name == "up" then
		if not sess.preferred_col then
			sess.preferred_col = sess.col
		end
		sess.row = math.max(1, sess.row - cnt)
		sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.preferred_col, sess.mode)
		return { handled = true, changed = false, exit = false }
	elseif name == "enter" and sess.mode == "normal" then
		sess.row = math.min(#sess.lines, sess.row + cnt)
		sess.col = first_non_blank_col(sess.lines[sess.row])
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "w" then
		for _ = 1, cnt do
			sess.row, sess.col = step_word_forward(sess.lines, sess.row, sess.col, false)
		end
		sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.col, sess.mode)
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "e" then
		for _ = 1, cnt do
			sess.row, sess.col = step_word_forward(sess.lines, sess.row, sess.col, true)
		end
		sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.col, sess.mode)
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "b" then
		for _ = 1, cnt do
			sess.row, sess.col = step_word_backward(sess.lines, sess.row, sess.col)
		end
		sess.col = clamp_col_for_mode(sess.lines[sess.row], sess.col, sess.mode)
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "0" or name == "home" then
		sess.col = 0
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "^" then
		sess.col = first_non_blank_col(sess.lines[sess.row])
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "$" or name == "end" then
		local len = line_char_len(sess.lines[sess.row])
		sess.col = math.max(0, len - 1)
		sess.preferred_col = 999999
		return { handled = true, changed = false, exit = false }
	elseif ch == "G" then
		sess.row = if has_cnt then math.clamp(cnt, 1, #sess.lines) else #sess.lines
		sess.col = clamp_col_for_mode(sess.lines[sess.row], first_non_blank_col(sess.lines[sess.row]), sess.mode)
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "g" then
		sess.pending = "g"
		return { handled = true, changed = false, exit = false }
	end

	-- Visual mode toggles (`v`, `V`)
	if ch == "v" then
		if sess.mode == "visual" then
			sess.mode = "normal"
			sess.anchor_row = nil
			sess.anchor_col = nil
		else
			sess.mode = "visual"
			if not sess.anchor_row then
				sess.anchor_row = sess.row
				sess.anchor_col = sess.col
			end
		end
		return { handled = true, changed = false, exit = false }
	elseif ch == "V" then
		if sess.mode == "visual_line" then
			sess.mode = "normal"
			sess.anchor_row = nil
			sess.anchor_col = nil
		else
			sess.mode = "visual_line"
			if not sess.anchor_row then
				sess.anchor_row = sess.row
				sess.anchor_col = sess.col
			end
		end
		return { handled = true, changed = false, exit = false }
	end

	if sess.mode ~= "normal" then
		return { handled = true, changed = false, exit = false }
	end

	-- Insert transitions (`i`, `a`, `I`, `A`, `o`, `O`)
	if ch == "i" then
		sess.mode = "insert"
		return { handled = true, changed = false, exit = false }
	elseif ch == "a" then
		local len = line_char_len(sess.lines[sess.row])
		sess.col = math.min(len, sess.col + 1)
		sess.mode = "insert"
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "I" then
		sess.col = first_non_blank_col(sess.lines[sess.row])
		sess.mode = "insert"
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "A" then
		sess.col = line_char_len(sess.lines[sess.row])
		sess.mode = "insert"
		sess.preferred_col = nil
		return { handled = true, changed = false, exit = false }
	elseif ch == "o" then
		push_undo(sess)
		local indent = string.match(sess.lines[sess.row], "^([ \t]*)") or ""
		table.insert(sess.lines, sess.row + 1, indent)
		sess.row += 1
		sess.col = line_char_len(indent)
		sess.mode = "insert"
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	elseif ch == "O" then
		push_undo(sess)
		local indent = string.match(sess.lines[sess.row], "^([ \t]*)") or ""
		table.insert(sess.lines, sess.row, indent)
		sess.col = line_char_len(indent)
		sess.mode = "insert"
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	end

	-- Immediate Normal-mode edits (`x`, `X`, `D`, `C`, `s`, `S`, `J`, `p`, `P`)
	local ln = sess.lines[sess.row]
	local len = line_char_len(ln)
	if ch == "x" or name == "delete" then
		if len > 0 and sess.col < len then
			local hi = math.min(len, sess.col + cnt)
			delete_span_same_line(sess, sess.row, sess.col, hi, false)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	elseif ch == "X" then
		if sess.col > 0 then
			local lo = math.max(0, sess.col - cnt)
			delete_span_same_line(sess, sess.row, lo, sess.col, false)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	elseif ch == "D" then
		if sess.col < len then
			delete_span_same_line(sess, sess.row, sess.col, len, false)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	elseif ch == "C" then
		delete_span_same_line(sess, sess.row, sess.col, len, true)
		return { handled = true, changed = true, exit = false }
	elseif ch == "s" then
		local hi = math.min(len, sess.col + cnt)
		delete_span_same_line(sess, sess.row, sess.col, hi, true)
		return { handled = true, changed = true, exit = false }
	elseif ch == "S" then
		delete_rows(sess, sess.row, math.min(#sess.lines, sess.row + cnt - 1), true)
		return { handled = true, changed = true, exit = false }
	elseif ch == "J" then
		if sess.row < #sess.lines then
			push_undo(sess)
			local next_trimmed = string.gsub(sess.lines[sess.row + 1], "^[ \t]+", "")
			local sep = if ln == "" or next_trimmed == "" then "" else " "
			local join_col = len
			sess.lines[sess.row] = ln .. sep .. next_trimmed
			table.remove(sess.lines, sess.row + 1)
			sess.col = clamp_col_for_mode(sess.lines[sess.row], join_col, "normal")
			sess.preferred_col = nil
			sync_cached_text(sess)
			return { handled = true, changed = true, exit = false }
		end
		return { handled = true, changed = false, exit = false }
	elseif (ch == "p" or ch == "P") and yank_text ~= "" then
		push_undo(sess)
		if yank_linewise then
			local paste_lines = split_to_lines(yank_text)
			local insert_at = if ch == "p" then (sess.row + 1) else sess.row
			for idx, pl in paste_lines do
				table.insert(sess.lines, insert_at + idx - 1, pl)
			end
			sess.row = insert_at
			sess.col = clamp_col_for_mode(sess.lines[sess.row], first_non_blank_col(sess.lines[sess.row]), "normal")
		else
			local paste_col = if ch == "p" and len > 0 then math.min(len, sess.col + 1) else sess.col
			local b = char_col_to_byte(ln, paste_col)
			local combined = string.sub(ln, 1, b - 1) .. yank_text .. string.sub(ln, b)
			local pieces = split_to_lines(combined)
			sess.lines[sess.row] = pieces[1]
			for idx = 2, #pieces do
				table.insert(sess.lines, sess.row + idx - 1, pieces[idx])
			end
			if #pieces == 1 then
				sess.col = clamp_col_for_mode(sess.lines[sess.row], paste_col + math.max(0, line_char_len(yank_text) - 1), "normal")
			end
		end
		sess.preferred_col = nil
		sync_cached_text(sess)
		return { handled = true, changed = true, exit = false }
	elseif ch == "d" or ch == "c" or ch == "y" or ch == ">" or ch == "<" or ch == "r" or ch == "Z" then
		sess.pending = ch
		sess.op_count_str = ""
		return { handled = true, changed = false, exit = false }
	end

	return { handled = true, changed = false, exit = false }
end

function M.handle_key(sess: EditorSession, key: any): KeyResult
	if not sess.vim_enabled or sess.mode == "insert" then
		return handle_insert_key(sess, key)
	end
	return handle_normal_or_visual_key(sess, key)
end

return M
