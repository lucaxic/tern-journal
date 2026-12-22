local cfg = require("./config")
local text = require("./journal_text")
local fs = tern.fs
local M = {}

-- nil raw means a new file. An unreadable file never produces a snapshot.
export type Snapshot = { path: string, raw: string? }

function M.read(path: string): (Snapshot?, string?)
	if not fs.exists(path) then
		return { path = path, raw = nil }, nil
	end
	local ok, raw = pcall(fs.read, path)
	if not ok then
		return nil, tostring(raw)
	end
	return { path = path, raw = raw }, nil
end

function M.unchanged(base: Snapshot, path: string): (boolean, string?)
	if path ~= base.path then
		return false, nil
	end
	local current, err = M.read(path)
	return current ~= nil and current.raw == base.raw, err
end

function M.save(base: Snapshot, path: string, contents: string): (boolean, string?, string?)
	local needs_write = base.raw ~= contents and (base.raw ~= nil or not text.is_blank(contents))
	if needs_write and base.raw == nil and path == base.path then
		local parent = cfg.parent_dir(path)
		if parent and not fs.exists(parent) then
			local ok, reason = pcall(fs.mkdir, parent)
			if not ok then
				return false, "mkdir_failed", tostring(reason)
			end
		end
	end
	-- Check immediately before the non-atomic write.
	local same, read_err = M.unchanged(base, path)
	if not same then
		return false, if read_err then "read_failed" else "conflict", read_err or path
	end
	if needs_write then
		local ok, reason = pcall(fs.write, path, contents)
		if not ok then
			return false, "save_failed", tostring(reason)
		end
		base.raw = contents
	end
	return true, nil, nil
end

return M
