local bridge = require("dejaview.codediff")
local review = require("dejaview.review")
local api = vim.api
local M = {}

function M.notify(message, level)
	vim.notify(message, level or vim.log.levels.INFO, { title = "DéjàView" })
end

function M.guard(fn)
	return function(...)
		local ok, err = pcall(fn, ...)
		if not ok then
			M.notify(tostring(err), vim.log.levels.ERROR)
		end
	end
end

function M.clear(ctx)
	for _, buf in ipairs(ctx.buffers or {}) do
		if api.nvim_buf_is_valid(buf) then
			api.nvim_buf_clear_namespace(buf, ctx.ns, 0, -1)
		end
	end
	ctx.buffers = {}
end

function M.paint(ctx)
	local s = ctx.session
	if not s or ctx.tab ~= api.nvim_get_current_tabpage() then
		return
	end
	local badges = s.opts.signs and {}
	local hidden
	if badges or ctx.hide_reviewed then
		for _, f in ipairs(s.files) do
			local status = review.status(s, f)
			if ctx.hide_reviewed and status == "reviewed" then
				hidden = hidden or {}
				hidden[f.key] = true
			elseif badges then
				badges[f.key] = s.opts.signs[status]
			end
		end
	end
	bridge.decorate(ctx.tab, badges, hidden)
	M.clear(ctx)
	local f, panes = bridge.panes(ctx.tab)
	if not f then
		return
	end
	local rows = {}
	for _, c in ipairs(s.state.comments) do
		local at = s.locations[c.id]
		local pane = panes[c.side]
		local buf = pane.bufnr
		if
			c.key == f.key
			and at
			and not c.resolved
			and buf
			and api.nvim_buf_is_loaded(buf)
			and pane.path == (c.side == "old" and f.old_path or f.path)
			and at.last <= api.nvim_buf_line_count(buf)
			and vim.deep_equal(
				api.nvim_buf_get_lines(buf, at.first - 1, at.last, false),
				vim.list_slice(at.lines, at.first - at.start + 1, at.last - at.start + 1)
			)
		then
			local kind = s.opts.types[c.type] or { label = c.type, hl = "Comment" }
			if not rows[buf] then
				rows[buf] = {}
				table.insert(ctx.buffers, buf)
			end
			local line = rows[buf][at.first] or {}
			rows[buf][at.first] = line
			table.insert(line, { ("  [%s] %s"):format(kind.label, c.text:gsub("%s+", " ")), kind.hl })
			api.nvim_buf_set_extmark(buf, ctx.ns, at.first - 1, 0, {
				end_row = at.last,
				hl_group = kind.hl,
				hl_eol = true,
				priority = 10,
			})
		end
	end
	for buf, lines in pairs(rows) do
		for row, chunks in pairs(lines) do
			api.nvim_buf_set_extmark(buf, ctx.ns, row - 1, 0, { virt_text = chunks, virt_text_pos = "eol" })
		end
	end
end

function M.choose_type(opts, submit)
	local ids = vim.tbl_keys(opts.types)
	table.sort(ids)
	vim.ui.select(ids, {
		prompt = "Comment type",
		format_item = function(id)
			return opts.types[id].label .. "  " .. opts.types[id].description
		end,
	}, function(id)
		if id then
			submit(id)
		end
	end)
end

function M.compose(opts, kind, initial, submit)
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "markdown"
	api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(initial or "", "\n", { plain = true }))
	local width, height = math.max(1, math.min(76, vim.o.columns - 6)), math.max(1, math.min(8, vim.o.lines - 6))
	local title = (opts.types[kind] or {}).label or kind
	local win = api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		border = "rounded",
		style = "minimal",
		row = math.floor((vim.o.lines - height) / 2) - 1,
		col = math.floor((vim.o.columns - width) / 2),
		title = " " .. title .. " · Enter in normal mode to save ",
	})
	vim.wo[win].wrap = true
	local function close()
		vim.cmd.stopinsert()
		api.nvim_win_close(win, true)
	end
	local save = M.guard(function()
		local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
		submit(kind, text)
		close()
	end)
	local function map(mode, key, fn)
		if key then
			vim.keymap.set(mode, key, fn, { buffer = buf, silent = true })
		end
	end
	map({ "i", "n" }, opts.keys.submit, save)
	map("n", "<CR>", save)
	map("n", opts.keys.cancel, close)
	map("n", "<Esc>", close)
	if not initial then
		vim.cmd.startinsert()
	end
end

function M.pick(s, comments, callback)
	if #comments == 0 then
		return M.notify("No review comments here")
	end
	vim.ui.select(
		comments,
		{
			prompt = "Review comments",
			format_item = function(c)
				local a = s.locations[c.id]
				local status = (c.resolved and "resolved " or "") .. (not a and "outdated " or "")
				return ("%s%s:%d [%s] %s"):format(
					status,
					c.path,
					(a or c.anchor).first,
					c.type,
					c.text:gsub("%s+", " ")
				)
			end,
		},
		M.guard(function(c)
			if c then
				callback(c)
			end
		end)
	)
end

local previews = {}
function M.clean_previews()
	for _, remove in pairs(previews) do
		remove()
	end
end

-- Use CodeDiff's file mode for the two immutable snapshots. No temp files in
-- the checkout, no index manipulation, and no new review session for this tab.
local function show_delta(file, delta)
	if delta.before == delta.after then
		return M.notify(("%s: %s → %s"):format(file.path, delta.from, delta.to))
	end
	if delta.before:find("\0", 1, true) or delta.after:find("\0", 1, true) then
		return M.notify("Binary contents changed: " .. file.path)
	end
	local dir = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. ".XXXXXX"))
	local ext = file.path:match("(%.[%w_-]+)$") or ".txt"
	local paths = { dir .. "/reviewed" .. ext, dir .. "/" .. delta.side .. ext }
	local function remove()
		previews[dir] = nil
		for _, path in ipairs(paths) do
			vim.uv.fs_unlink(path)
		end
		vim.uv.fs_rmdir(dir)
	end
	previews[dir] = remove
	local ok, err = pcall(function()
		for i, contents in ipairs({ delta.before, delta.after }) do
			assert(vim.fn.writefile(vim.split(contents, "\n", { plain = true }), paths[i], "b") == 0)
		end
		local parent = api.nvim_get_current_tabpage()
		vim.cmd({ cmd = "CodeDiff", args = { "file", paths[1], paths[2] } })
		local tab = api.nvim_get_current_tabpage()
		assert(parent ~= tab, "CodeDiff did not open a snapshot view")
		api.nvim_create_autocmd("User", {
			pattern = "CodeDiffClose",
			callback = function(ev)
				if ev.data.tabpage == tab then
					remove()
					return true
				end
			end,
		})
		for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
			local buf = api.nvim_win_get_buf(win)
			vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "wipe", false
			vim.bo[buf].readonly, vim.bo[buf].modifiable = true, false
		end
		M.notify(("%s · %s since last review (%s → %s)"):format(file.path, delta.side, delta.from, delta.to))
	end)
	if not ok then
		remove()
		error(err, 0)
	end
end

function M.since(ctx, file, deltas)
	if #deltas == 0 then
		if not ctx.session.state.marks[file.key] then
			bridge.select(ctx.tab, file)
			return M.notify("No checkpoint yet; showing the full diff")
		end
		return M.notify("No changes since last review")
	end
	if #deltas == 1 then
		return show_delta(file, deltas[1])
	end
	local labels = { old = "Diff base", new = "Target", upstream = "Upstream tip" }
	vim.ui.select(
		deltas,
		{
			prompt = "Changes since last review",
			format_item = function(d)
				return labels[d.side]
			end,
		},
		M.guard(function(d)
			if d then
				show_delta(file, d)
			end
		end)
	)
end

return M
