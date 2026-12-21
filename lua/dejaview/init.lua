local api = vim.api
local bridge = require("dejaview.codediff")
local git = require("dejaview.git")
local store = require("dejaview.store")
local review = require("dejaview.review")
local ui = require("dejaview.ui")
local M = {}
local contexts, opts = {}, nil

local function active()
	return assert(contexts[api.nvim_get_current_tabpage()], "Open a Git explorer with :CodeDiff first")
end

local function current(ctx, pane_only)
	local f, side = bridge.current(ctx.tab, pane_only)
	assert(f, pane_only and "Place the cursor on a diff line" or "Select a file first")
	return f, side
end

local function same(ctx)
	return contexts[ctx.tab] == ctx and api.nvim_tabpage_is_valid(ctx.tab)
end

local function paint(ctx)
	if same(ctx) then
		ui.paint(ctx)
	end
end

local function navigate(ctx, direction, from)
	local s = ctx.session
	local files = bridge.visible_files(ctx.tab, s.by_key)
	local start = direction > 0 and 0 or 1
	for i, f in ipairs(files) do
		if f.key == from then
			start = i
			break
		end
	end
	for step = 1, #files do
		local f = files[(start - 1 + direction * step) % #files + 1]
		if f.key ~= from and review.status(s, f) ~= "reviewed" then
			assert(bridge.select(ctx.tab, f), "CodeDiff could not select " .. f.path)
			return
		end
	end
	ui.notify("No other visible unreviewed files")
end

local refresh
local function queue(ctx, force)
	if not same(ctx) then
		return
	end
	ctx.requested = ctx.requested or force or false
	if ctx.queued or ctx.busy then
		return
	end
	ctx.queued = true
	vim.defer_fn(
		ui.guard(function()
			ctx.queued = false
			if same(ctx) and ctx.tab == api.nvim_get_current_tabpage() then
				refresh(ctx, ctx.requested)
			end
		end),
		80
	)
end

-- A late Git response must not recreate cleaned data or act in a different
-- tab. Serialize user edits, and coalesce render notifications during a scan.
refresh = function(ctx, force, selected, action)
	if ctx.busy then
		if action then
			assert(not ctx.waiting, "A review action is already queued")
			ctx.waiting = function()
				refresh(ctx, force, selected, action)
			end
		else
			ctx.requested = ctx.requested or force or false
		end
		return
	end
	ctx.busy, ctx.requested = true, nil
	local epoch = ctx.epoch
	local keys = selected and (selected.keys or { selected.key }) or {}
	local function alive()
		return same(ctx) and epoch == ctx.epoch
	end
	local function validate()
		assert(alive() and ctx.tab == api.nvim_get_current_tabpage(), "Review is no longer active")
		if selected then
			local now = selected.first and bridge.range_keys(ctx.tab, selected.first, selected.last)
				or { current(ctx).key }
			assert(vim.deep_equal(now, keys), "File selection changed; retry")
		end
	end
	git.async(function()
		local files = bridge.files(ctx.tab)
		local previous = ctx.session
		local s = review.load(ctx.root, ctx.spec, files, opts, ctx.cache, keys)
		s.epoch = epoch
		if not alive() then
			return
		end
		if not bridge.sync(ctx.tab, s.refs, force) then
			ctx.retries = (ctx.retries or 0) + 1
			if ctx.retries < 6 then
				ctx.requested = false
			else
				error("CodeDiff refs changed; reopen the comparison", 0)
			end
			if action then
				error("Updating CodeDiff revisions; retry once refreshed", 0)
			end
			return
		end
		ctx.retries = 0
		if not vim.deep_equal(files, bridge.files(ctx.tab)) then
			ctx.requested = false
			if action then
				error("File list changed; retry after refresh", 0)
			end
			return
		end
		if s.state.revision and not vim.deep_equal(s.state.refs, s.refs) then
			store.save(s, vim.deepcopy(s.state))
		end
		ctx.session = s
		if action then
			validate()
			assert(not previous or previous.id == s.id, "Review target changed. Check the comparison and retry.")
			for _, key in ipairs(keys) do
				assert(s.by_key[key], "File is no longer in the diff")
			end
			-- Restore changed rows before navigating, while a file about to be
			-- marked is still in the tree to anchor auto-advance.
			if ctx.hide_reviewed then
				paint(ctx)
			end
			action(s, validate, keys)
		end
	end, function(err)
		if not alive() then
			return
		end
		ctx.busy = false
		if err and not action then
			ctx.session = nil
			ui.clear(ctx)
			bridge.decorate(ctx.tab, nil)
		end
		if err and (action or ctx.error ~= err) then
			ui.notify(err, vim.log.levels.ERROR)
		end
		ctx.error = err
		ui.guard(paint)(ctx)
		if ctx.waiting then
			local next_action = ctx.waiting
			ctx.waiting = nil
			next_action()
		elseif ctx.requested ~= nil then
			queue(ctx, ctx.requested)
		end
	end)
end

function M.refresh()
	refresh(active(), true)
end

function M.hide()
	local ctx = active()
	ctx.hide_reviewed = not ctx.hide_reviewed
	paint(ctx)
	ui.notify(ctx.hide_reviewed and "Hiding reviewed files" or "Showing reviewed files")
end

function M.toggle(first, last)
	local ctx = active()
	local selected
	if first then
		local keys = bridge.range_keys(ctx.tab, first, last)
		assert(#keys > 0, "Select at least one file")
		selected = { first = first, last = last, keys = keys }
	else
		selected = current(ctx)
	end
	refresh(ctx, false, selected, function(s, validate, keys)
		local marked = review.toggle(s, keys, function(checked)
			validate()
			local shown, panes = bridge.panes(ctx.tab)
			local contents = shown and checked[shown.key]
			if contents then
				local file = s.by_key[shown.key]
				for side, pane in pairs(panes) do
					local source = s.versions[file.key][side]
					local buf = pane.bufnr
					if source.id ~= "-" then
						local path = side == "old" and file.old_path or file.path
						assert(
							pane.path == path
								and buf
								and api.nvim_buf_is_loaded(buf)
								and not vim.bo[buf].modified
								and vim.deep_equal(
									review.lines(contents[side]),
									api.nvim_buf_get_lines(buf, 0, -1, false)
								),
							"CodeDiff is loading or differs from the saved version. Save or refresh before marking reviewed."
						)
					end
				end
			end
		end)
		local count = 0
		for _, f in ipairs(s.files) do
			if review.status(s, f) == "reviewed" then
				count = count + 1
			end
		end
		local target = #keys == 1 and s.by_key[keys[1]].path or #keys .. " files"
		ui.notify(("%s %s (%d/%d)"):format(marked and "Reviewed" or "Unmarked", target, count, #s.files))
		if marked and opts.advance and count < #s.files then
			navigate(ctx, 1, keys[#keys])
		end
	end)
end

local function move(direction)
	local ctx = active()
	local f = bridge.current(ctx.tab)
	refresh(ctx, false, f, function()
		navigate(ctx, direction, f and f.key)
	end)
end
function M.next()
	move(1)
end
function M.prev()
	move(-1)
end

function M.since()
	local ctx = active()
	local file = current(ctx)
	refresh(ctx, false, file, function(s, validate)
		local changes = review.deltas(s, file)
		validate()
		ui.since(ctx, file, changes)
	end)
end

local function update(ctx, s, comment, action, kind, text)
	assert(same(ctx) and ctx.epoch == s.epoch and ctx.session and ctx.session.id == s.id, "Review closed or changed")
	review.update(s, comment, action, kind, text)
	ctx.session = s
	paint(ctx)
end

function M.comment(kind, text, first, last)
	local ctx = active()
	local file, side = current(ctx, true)
	local buf = api.nvim_get_current_buf()
	first = first or api.nvim_win_get_cursor(0)[1]
	last = last or first
	if kind then
		assert(opts.types[kind], "Unknown comment type: " .. kind)
	end
	refresh(ctx, false, file, function(s, validate)
		local c = review.draft(s, file, side, first, last, api.nvim_buf_get_lines(buf, 0, -1, false))
		validate()
		local function submit(id, body)
			update(ctx, s, c, "add", id, body)
		end
		local function compose(id)
			if text then
				submit(id, text)
			else
				ui.compose(opts, id, nil, submit)
			end
		end
		if kind then
			compose(kind)
		else
			ui.choose_type(opts, ui.guard(compose))
		end
	end)
end

local function act(ctx, s, c, action)
	if action == "jump" then
		local a = s.locations[c.id]
		if not a then
			ui.notify("Outdated · original context:\n" .. table.concat(c.anchor.lines, "\n") .. "\n\n" .. c.text)
		else
			assert(bridge.select(ctx.tab, s.by_key[c.key], c.side, a.first), "Cannot jump to comment")
			ui.notify(c.text)
		end
	elseif action == "edit" then
		ui.compose(opts, c.type, c.text, function(kind, text)
			update(ctx, s, c, "edit", kind, text)
		end)
	elseif action == "delete" then
		if vim.fn.confirm("Delete review comment?", "&Yes\n&No", 2) == 1 then
			update(ctx, s, c, action)
		end
	elseif action == "resolve" then
		update(ctx, s, c, action)
	end
end

function M.comments()
	local ctx = active()
	refresh(ctx, false, nil, function(s)
		ui.pick(s, review.comments(s), function(c)
			vim.ui.select(
				{ "jump", "edit", "resolve", "delete" },
				{
					prompt = c.text,
					format_item = function(action)
						if action == "resolve" and c.resolved then
							return "reopen"
						end
						if action == "jump" and not s.locations[c.id] then
							return "show original"
						end
						return action
					end,
				},
				ui.guard(function(action)
					if action then
						act(ctx, s, c, action)
					end
				end)
			)
		end)
	end)
end

local function at_cursor(action)
	local ctx = active()
	local f, side = current(ctx, true)
	local line = api.nvim_win_get_cursor(0)[1]
	refresh(ctx, false, f, function(s)
		local matches = vim.tbl_filter(function(c)
			local a = s.locations[c.id]
			return c.key == f.key and c.side == side and a and line >= a.first and line <= a.last
		end, s.state.comments)
		local run = function(c)
			act(ctx, s, c, action)
		end
		if #matches == 1 then
			run(matches[1])
		else
			ui.pick(s, matches, run)
		end
	end)
end
function M.edit()
	at_cursor("edit")
end
function M.delete()
	at_cursor("delete")
end
function M.resolve()
	at_cursor("resolve")
end

function M.get_review(include_resolved)
	local s = assert(active().session, "Review is still loading")
	return review.report(s, include_resolved)
end

local function copy(text)
	vim.fn.setreg('"', text)
	if vim.fn.has("clipboard") == 1 then
		vim.fn.setreg("+", text)
	end
end

function M.export(destination, format, force)
	local ctx = active()
	refresh(ctx, false, nil, function(s)
		local config = opts.export
		local name = format or config.format
		local exporter = config.formats[name] or (name == "markdown" and require("dejaview.markdown"))
		assert(exporter, "Unknown export format: " .. name)
		local report = review.report(s, config.include_resolved)
		local body = exporter.render(report)
		local path = store.export(s, exporter.extension, body, destination, force)
		if config.copy_path then
			copy(path)
		end
		ui.notify("Review exported: " .. path)
		if config.on_export then
			config.on_export(path, report)
		end
	end)
end

local destinations = { "agent", "github", "gitea", "file" }
local labels = {
	agent = "Agent · copy Markdown",
	github = "GitHub · pending PR review",
	gitea = "Gitea · pending PR review",
	file = "File · export to disk",
}

function M.share(target)
	local ctx = active()
	if not target then
		return vim.ui.select(
			destinations,
			{
				prompt = "Share review",
				format_item = function(item)
					return labels[item]
				end,
			},
			ui.guard(function(choice)
				if choice and same(ctx) and ctx.tab == api.nvim_get_current_tabpage() then
					M.share(choice)
				end
			end)
		)
	end
	assert(labels[target], "Choose agent, github, gitea or file")
	if target == "file" then
		return M.export()
	end
	refresh(ctx, false, nil, function(s, validate)
		if target == "agent" then
			local report = review.report(s, opts.export.include_resolved)
			copy(require("dejaview.markdown").render(report))
			ui.notify("Review Markdown copied · " .. #report.comments .. " comments")
		else
			require("dejaview.forge").draft(target, s, validate)
		end
	end)
end

function M.clean(force)
	if
		not force
		and vim.fn.confirm("Delete ALL local reviews, snapshots and managed exports?", "&Delete\n&Cancel", 2) ~= 1
	then
		return
	end
	local count = store.clean()
	ui.clean_previews()
	for _, ctx in pairs(contexts) do
		ctx.epoch = ctx.epoch + 1
		ctx.session, ctx.busy, ctx.waiting, ctx.cache = nil, false, nil, {}
		ui.clear(ctx)
		bridge.decorate(ctx.tab, nil)
		queue(ctx, false)
	end
	ui.notify(("Deleted %d review files"):format(count))
end

local function attach(tab)
	local root, spec = bridge.context(tab)
	if not root then
		return
	end
	local ctx = {
		tab = tab,
		root = root,
		spec = spec,
		epoch = 0,
		cache = {},
		ns = api.nvim_create_namespace("dejaview." .. tab),
	}
	contexts[tab] = ctx
	for name, key in pairs(opts.keys) do
		if key and M[name] then
			bridge.map(tab, "n", key, ui.guard(M[name]), name)
		end
	end
	if opts.keys.toggle then
		bridge.map_range(tab, opts.keys.toggle)
	end
	if opts.keys.comment then
		bridge.map(
			tab,
			"x",
			opts.keys.comment,
			ui.guard(function()
				local a, b = vim.fn.line("v"), vim.fn.line(".")
				vim.cmd("normal! " .. string.char(27))
				M.comment(nil, nil, math.min(a, b), math.max(a, b))
			end),
			"comment selection"
		)
	end
	bridge.watch(tab, function()
		if contexts[tab] ~= ctx then
			return true
		end
		if ctx.redraw then
			return
		end
		ctx.redraw = true
		vim.schedule(ui.guard(function()
			ctx.redraw = false
			if not same(ctx) then
				return
			end
			if ctx.session and not vim.deep_equal(bridge.files(tab), ctx.session.files) then
				queue(ctx, false)
			end
			paint(ctx)
		end))
	end)
	refresh(ctx, false)
end

local function events()
	local group = api.nvim_create_augroup("DejaView", { clear = true })
	api.nvim_create_autocmd("User", {
		group = group,
		pattern = { "CodeDiffOpen", "CodeDiffClose", "CodeDiffRender", "CodeDiffFileSelect" },
		callback = ui.guard(function(ev)
			local tab = ev.data and ev.data.tabpage
			local ctx = contexts[tab]
			if ev.match == "CodeDiffOpen" then
				if ev.data.mode == "explorer" then
					attach(tab)
				end
			elseif ctx and ev.match == "CodeDiffClose" then
				contexts[tab] = nil
				ui.clear(ctx)
			elseif ctx then
				paint(ctx)
				if ev.match == "CodeDiffRender" and opts.auto_refresh then
					queue(ctx, false)
				end
			end
		end),
	})
	api.nvim_create_autocmd({ "TabLeave", "TabEnter", "FocusGained", "BufWritePost", "CursorHold" }, {
		group = group,
		callback = ui.guard(function(ev)
			local ctx = contexts[api.nvim_get_current_tabpage()]
			if not ctx then
				return
			end
			if ev.event == "TabLeave" then
				ui.clear(ctx)
			elseif opts.auto_refresh then
				-- A short 'updatetime' must not spawn a Git scan on every pause.
				local now = vim.uv.now()
				if ev.event ~= "CursorHold" or not ctx.last_check or now - ctx.last_check > 3000 then
					ctx.last_check = now
					queue(ctx, true)
				end
			else
				paint(ctx)
			end
		end),
	})
end

function M.setup(options)
	opts = require("dejaview.config").build(options)
	bridge.install()
	events()
	api.nvim_create_user_command(
		"ReviewToggle",
		ui.guard(function(args)
			if args.range > 0 then
				M.toggle(args.line1, args.line2)
			else
				M.toggle()
			end
		end),
		{ range = true, desc = "Review: toggle files" }
	)
	for _, action in ipairs({ "Hide", "Next", "Prev", "Since", "Comments", "Edit", "Resolve", "Delete", "Refresh" }) do
		local fn = M[action:lower()]
		api.nvim_create_user_command(
			"Review" .. action,
			ui.guard(function()
				fn()
			end),
			{ desc = "Review: " .. action }
		)
	end
	api.nvim_create_user_command(
		"ReviewComment",
		ui.guard(function(args)
			M.comment(args.fargs[1], nil, args.line1, args.line2)
		end),
		{
			nargs = "?",
			range = true,
			complete = function()
				return vim.tbl_keys(opts.types)
			end,
		}
	)
	api.nvim_create_user_command(
		"ReviewExport",
		ui.guard(function(args)
			M.export(args.fargs[1], nil, args.bang)
		end),
		{ nargs = "?", bang = true, complete = "file" }
	)
	api.nvim_create_user_command(
		"ReviewShare",
		ui.guard(function(args)
			M.share(args.fargs[1])
		end),
		{
			nargs = "?",
			complete = function()
				return destinations
			end,
		}
	)
	api.nvim_create_user_command(
		"ReviewClean",
		ui.guard(function(args)
			M.clean(args.bang)
		end),
		{ bang = true }
	)
end

return M
