local M = {}

function M.normalize_newlines(s: string): string
	if not string.find(s, "\r", 1, true) then
		return s
	end
	return (string.gsub(s, "\r\n?", "\n"))
end

-- Capture the checkbox byte position so toggling preserves all other Markdown.
local function match_task(line: string): (string?, number?, string?)
	local lead, pos, box = string.match(line, "^(%s*)[-*+]%s+%[()([ xX])%]")
	if not lead then
		lead, pos, box = string.match(line, "^(%s*)%d+[%.%)]%s+%[()([ xX])%]")
	end
	return lead, pos, box
end

function M.toggle_task(line: string, force_done: boolean?): string?
	local _, pos, box = match_task(line)
	if not pos or (force_done and box ~= " ") then
		return nil
	end
	local next_box = if box == " " then "x" else " "
	return string.sub(line, 1, pos - 1) .. next_box .. string.sub(line, pos + 1)
end

function M.toggle_todo_at_line(s: string, target_line: number, force_done: boolean): string?
	if target_line < 1 then
		return nil
	end
	local start = 1
	for _ = 2, target_line do
		local nl = string.find(s, "\n", start, true)
		if not nl then
			return nil
		end
		start = nl + 1
	end
	local stop = string.find(s, "\n", start, true) or (#s + 1)
	local updated = M.toggle_task(string.sub(s, start, stop - 1), force_done)
	if updated then
		return string.sub(s, 1, start - 1) .. updated .. string.sub(s, stop)
	end
	return nil
end

-- Both the sidebar and preview count source lines, including fenced code.
local function markdown_lines(s: string)
	local next_line = string.gmatch(if string.sub(s, -1) == "\n" then s else s .. "\n", "(.-)\n")
	local fence: string? = nil
	local line_no = 0
	return function()
		local line = next_line()
		if not line then
			return nil
		end
		line_no += 1
		local marker = string.match(line, "^%s*(```)") or string.match(line, "^%s*(~~~)")
		if marker then
			if not fence then
				fence = marker
			elseif fence == marker then
				fence = nil
			end
		elseif not fence then
			local lead, pos, box = match_task(line)
			if pos then
				return line_no, line, lead, box, string.match(line, "^%s*(.*)", pos + 2)
			end
		end
		return line_no, line
	end
end

export type TodoItem = {
	line_idx: number,
	text: string,
}

local function strip_inline_md(s: string): string
	local out = string.match(s, "^%s*(.-)%s*$") or ""
	out = string.gsub(out, "%[%[([^%]|]+)|([^%]]+)%]%]", "%2")
	out = string.gsub(out, "%[%[([^%]]+)%]%]", "%1")
	out = string.gsub(out, "%[([^%]]+)%]%([^%)]+%)", "%1")
	out = string.gsub(out, "`([^`]+)`", "%1")
	out = string.gsub(out, "%*%*([^%*]+)%*%*", "%1")
	return out
end

function M.extract_open_todos(s: string): { TodoItem }
	local items: { TodoItem } = {}
	if not string.find(s, "[ ]", 1, true) then
		return items
	end
	for line_no, _, _, box, body in markdown_lines(s) do
		if box == " " then
			local label = strip_inline_md(body)
			table.insert(items, { line_idx = line_no, text = if label == "" then "(TODO)" else label })
		end
	end
	return items
end

export type PreviewChunk = {
	kind: "md" | "task",
	text: string,
	line_idx: number?,
	done: boolean?,
	indent: number?,
}

function M.is_blank(s: string): boolean
	return string.match(s, "^%s*$") ~= nil
end

function M.split_preview_chunks(s: string): { PreviewChunk }
	local chunks: { PreviewChunk } = {}
	local md_buf: { string } = {}

	local function flush_md()
		if #md_buf > 0 then
			local joined = table.concat(md_buf, "\n")
			if not M.is_blank(joined) then
				table.insert(chunks, { kind = "md", text = joined })
			end
			table.clear(md_buf)
		end
	end

	for line_no, line, lead, box, item_md in markdown_lines(s) do
		if lead then
			flush_md()
			local spaces = 0
			for i = 1, #lead do
				spaces += if string.byte(lead, i) == 9 then 2 else 1
			end
			table.insert(chunks, {
				kind = "task",
				text = item_md,
				line_idx = line_no,
				done = (box ~= " "),
				indent = math.floor(spaces / 2),
			})
		else
			table.insert(md_buf, line)
		end
	end
	flush_md()
	return chunks
end

return M
