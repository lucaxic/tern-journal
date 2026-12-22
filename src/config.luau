export type JournalConfig = {
	diary_dir: string,
	format: string,
}

local DEFAULT_FORMAT = "YYYY-MM-DD"
local i18n = tern.i18n

local function path_sep(): string
	return tern.runtime.os == "windows" and "\\" or "/"
end

local function clean_win_prefix(p: string?): string?
	if not p or p == "" then
		return nil
	end
	local out = string.gsub(p, "^\\\\%?\\", "")
	return out
end

local function home_dir(): string?
	return tern.getenv("HOME") or tern.getenv("USERPROFILE")
end

local function expand_home(p: string): string
	if p == "~" then
		return home_dir() or p
	end
	local rest = string.match(p, "^~[/\\](.*)$")
	if rest then
		local h = home_dir()
		if h and h ~= "" then
			local sep = path_sep()
			local clean_h = string.gsub(h, "[/\\]+$", "")
			local clean_r = if sep == "\\" then string.gsub(rest, "/", "\\") else string.gsub(rest, "\\", "/")
			return clean_h .. sep .. clean_r
		end
	end
	return p
end

local function normalize_dir_path(p: string): string
	local s = string.match(p, "^%s*(.-)%s*$") or ""
	if s == "" then
		return ""
	end
	s = clean_win_prefix(s) or s
	s = expand_home(s)
	local sep = path_sep()
	if sep == "\\" then
		s = string.gsub(s, "/", "\\")
	else
		s = string.gsub(s, "\\", "/")
	end
	if not string.match(s, "^[A-Za-z]:[/\\]$") and s ~= "/" then
		s = string.gsub(s, "[/\\]+$", "")
	end
	return s
end

local function join_path(a: string, b: string): string
	if a == "" then
		return b
	end
	local sep = path_sep()
	local clean_a = string.gsub(a, "[/\\]+$", "")
	local clean_b = string.gsub(b, "^[/\\]+", "")
	if sep == "\\" then
		clean_b = string.gsub(clean_b, "/", "\\")
	else
		clean_b = string.gsub(clean_b, "\\", "/")
	end
	return clean_a .. sep .. clean_b
end

local function parent_dir(p: string): string?
	local clean = string.gsub(p, "[/\\]+$", "")
	local parent = string.match(clean, "^(.*)[/\\][^/\\]+$")
	if not parent or parent == "" or parent == clean then
		return nil
	end
	if string.match(parent, "^[A-Za-z]:$") then
		return parent .. "\\"
	end
	return parent
end

local function kv_get_str(key: string): string?
	local ok, val = pcall(tern.kv.get, key)
	if ok and type(val) == "string" then
		local trimmed = string.match(val, "^%s*(.-)%s*$") or ""
		if trimmed ~= "" then
			return trimmed
		end
	end
	return nil
end

local function normalize_format(fmt: string?): string
	if not fmt then
		return DEFAULT_FORMAT
	end
	local s = string.match(fmt, "^%s*(.-)%s*$") or ""
	s = string.gsub(s, "\\", "/")
	s = string.gsub(s, "^/+", "")
	s = string.gsub(s, "%.md$", "")
	if s == "" then
		return DEFAULT_FORMAT
	end
	return s
end

local function resolve_config(): JournalConfig
	return {
		diary_dir = normalize_dir_path(kv_get_str("dir") or ""),
		format = normalize_format(kv_get_str("format")),
	}
end

local function set_dir(dir: string?)
	local clean = if dir then normalize_dir_path(dir) else ""
	pcall(tern.kv.set, "dir", if clean == "" then nil else clean)
end

local function set_format(fmt: string?)
	local clean = normalize_format(fmt)
	pcall(tern.kv.set, "format", if clean == DEFAULT_FORMAT then nil else clean)
end

local function date_to_ts(d: string): number?
	local y, m, day = string.match(d, "^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not y then
		return nil
	end
	return os.time({
		year = tonumber(y) :: number,
		month = tonumber(m) :: number,
		day = tonumber(day) :: number,
		hour = 12,
		min = 0,
		sec = 0,
	})
end

local function weekday_label(d: string): string
	local ts = date_to_ts(d)
	if not ts then
		return ""
	end
	local t = os.date("*t", ts) :: any
	local idx = tonumber(t.wday)
	if not idx or idx < 1 or idx > 7 then
		return ""
	end
	return i18n.t("wday.d" .. tostring(idx))
end

-- Single-pass scanner so replacing MM never touches 'M' inside placeholders, and no control bytes leak
local function format_date_relpath(iso_date: string, fmt: string): string
	local y, m, d = string.match(iso_date, "^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not y or not m or not d then
		return iso_date .. ".md"
	end
	local yy = string.sub(y, 3, 4)
	local m_num = tostring(tonumber(m) or 1)
	local d_num = tostring(tonumber(d) or 1)

	local parts: { string } = {}
	local i = 1
	local n = #fmt
	while i <= n do
		if string.sub(fmt, i, i + 3) == "YYYY" then
			table.insert(parts, y)
			i += 4
		elseif string.sub(fmt, i, i + 1) == "YY" then
			table.insert(parts, yy)
			i += 2
		elseif string.sub(fmt, i, i + 1) == "MM" then
			table.insert(parts, m)
			i += 2
		elseif string.sub(fmt, i, i + 1) == "DD" then
			table.insert(parts, d)
			i += 2
		elseif string.sub(fmt, i, i) == "M" then
			table.insert(parts, m_num)
			i += 1
		elseif string.sub(fmt, i, i) == "D" then
			table.insert(parts, d_num)
			i += 1
		else
			table.insert(parts, string.sub(fmt, i, i))
			i += 1
		end
	end

	return table.concat(parts) .. ".md"
end

local function escape_lua_pattern(s: string): string
	return (string.gsub(s, "([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function build_relpath_parser(fmt: string): (string) -> string?
	local norm_fmt = string.gsub(fmt, "\\", "/")
	local tokens: { string } = {}
	local pat_parts: { string } = { "^" }

	local i = 1
	local n = #norm_fmt
	while i <= n do
		local rest = string.sub(norm_fmt, i)
		if string.sub(rest, 1, 4) == "YYYY" then
			table.insert(tokens, "YYYY")
			table.insert(pat_parts, "(%d%d%d%d)")
			i += 4
		elseif string.sub(rest, 1, 2) == "YY" then
			table.insert(tokens, "YY")
			table.insert(pat_parts, "(%d%d)")
			i += 2
		elseif string.sub(rest, 1, 2) == "MM" then
			table.insert(tokens, "MM")
			table.insert(pat_parts, "(%d%d)")
			i += 2
		elseif string.sub(rest, 1, 2) == "DD" then
			table.insert(tokens, "DD")
			table.insert(pat_parts, "(%d%d)")
			i += 2
		elseif string.sub(rest, 1, 1) == "M" then
			table.insert(tokens, "M")
			table.insert(pat_parts, "(%d%d?)")
			i += 1
		elseif string.sub(rest, 1, 1) == "D" then
			table.insert(tokens, "D")
			table.insert(pat_parts, "(%d%d?)")
			i += 1
		else
			local ch = string.sub(norm_fmt, i, i)
			table.insert(pat_parts, escape_lua_pattern(ch))
			i += 1
		end
	end
	table.insert(pat_parts, "%.md$")
	local full_pat = table.concat(pat_parts)

	return function(rel_path: string): string?
		local norm_rel = string.gsub(rel_path, "\\", "/")
		local caps = { string.match(norm_rel, full_pat) }
		if #caps == 0 or #caps ~= #tokens then
			return nil
		end
		local year: number? = nil
		local month: number? = nil
		local day: number? = nil

		for idx, tok in tokens do
			local v = tonumber(caps[idx])
			if not v then
				return nil
			end
			if tok == "YYYY" then
				if year and year ~= v then
					return nil
				end
				year = v
			elseif tok == "YY" then
				local full_y = 2000 + v
				if year and year ~= full_y then
					return nil
				end
				year = full_y
			elseif tok == "MM" or tok == "M" then
				if month and month ~= v then
					return nil
				end
				month = v
			elseif tok == "DD" or tok == "D" then
				if day and day ~= v then
					return nil
				end
				day = v
			end
		end

		if not year or not month or not day then
			return nil
		end
		if month < 1 or month > 12 or day < 1 or day > 31 then
			return nil
		end
		return string.format("%04d-%02d-%02d", year, month, day)
	end
end

local function format_max_depth(fmt: string): number
	local norm = string.gsub(fmt, "\\", "/")
	local _, slashes = string.gsub(norm, "/", "")
	return slashes + 1
end

local function diary_file_path(diary_dir: string, iso_date: string, fmt: string): string
	return join_path(diary_dir, format_date_relpath(iso_date, fmt))
end

local function list_files_recursive(base_dir: string, max_depth: number): { string }
	local results: { string } = {}
	if base_dir == "" or not tern.fs.exists(base_dir) then
		return results
	end

	local function walk(cur_abs: string, rel_prefix: string, depth: number)
		local ok, entries = pcall(tern.fs.list, cur_abs)
		if not ok or type(entries) ~= "table" then
			return
		end
		for _, name in entries do
			if string.sub(name, 1, 1) ~= "." then
				local child_abs = join_path(cur_abs, name)
				local child_rel = if rel_prefix == "" then name else (rel_prefix .. "/" .. name)
				if string.match(string.lower(name), "%.md$") then
					table.insert(results, child_rel)
				elseif depth < max_depth then
					walk(child_abs, child_rel, depth + 1)
				end
			end
		end
	end

	walk(base_dir, "", 1)
	return results
end

return {
	DEFAULT_FORMAT = DEFAULT_FORMAT,
	join_path = join_path,
	parent_dir = parent_dir,
	resolve_config = resolve_config,
	set_dir = set_dir,
	set_format = set_format,
	date_to_ts = date_to_ts,
	weekday_label = weekday_label,
	build_relpath_parser = build_relpath_parser,
	format_max_depth = format_max_depth,
	diary_file_path = diary_file_path,
	list_files_recursive = list_files_recursive,
}
