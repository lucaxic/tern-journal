local i18n = tern.i18n

local function read_vim_mode(cx): boolean?
	local ok, val = pcall(function()
		return cx.settings:get("files.vim_mode")
	end)
	if ok and type(val) == "boolean" then
		return val
	end
	return nil
end

local function notify_host(cx, payload: { [string]: any })
	local vm = read_vim_mode(cx)
	if vm ~= nil then
		payload.vim_mode = vm
	end
	pcall(function()
		cx.hosts:send("local", payload)
	end)
end

local function is_journal_pane(info: any): boolean
	if not info or info.kind ~= "plugin" then
		return false
	end
	return info.title == "Journal" or info.title == i18n.t("manifest.blocks.stream.title")
end

tern.on("window_start", function(cx)
	notify_host(cx, { op = "vim_mode" })
end)

-- Auto-sync when user switches focus back to a Journal pane
tern.on("focus", function(ev, cx)
	local info = cx.session:pane(ev.pane)
	if is_journal_pane(info) then
		notify_host(cx, { op = "sync", pane = ev.pane })
	end
end)

local function find_open_journal(cx): number?
	for _, p in cx.session:panes() do
		if not p.parked and is_journal_pane(p) then
			return p.pane
		end
	end
	return nil
end

local function focus_existing_journal(cx): boolean
	local pane = find_open_journal(cx)
	if pane then
		cx.layout:focus(pane)
		notify_host(cx, { op = "sync", pane = pane })
		return true
	end
	return false
end

local function register_commands()
	tern.command({
		id = "open",
		title = i18n.t("cmd.open_title"),
		description = i18n.t("cmd.open_desc"),
		icon = "note",
		run = function(cx)
			if focus_existing_journal(cx) then
				return
			end
			local pane = cx:new_block("journal.stream", {}, "tab")
			if not pane then
				cx:toast("error", i18n.t("toast.open_failed"), i18n.t("toast.open_failed_hint"))
			end
		end,
	})

	tern.command({
		id = "settings",
		title = i18n.t("cmd.settings_title"),
		description = i18n.t("cmd.settings_desc"),
		icon = "gear",
		run = function(cx)
			local pane = find_open_journal(cx)
			if pane then
				cx.layout:focus(pane)
				notify_host(cx, { op = "open_prefs", pane = pane })
				return
			end
			local created = cx:new_block("journal.stream", {}, "tab")
			if not created then
				cx:toast("error", i18n.t("toast.open_failed"), i18n.t("toast.open_failed_hint"))
				return
			end
			tern.timer(80, function(next_cx)
				if next_cx then
					notify_host(next_cx, { op = "open_prefs", pane = created })
				end
			end)
		end,
	})

end

register_commands()

-- Re-register palette commands dynamically whenever Tern's UI language changes
tern.on("locale", function()
	register_commands()
end)
