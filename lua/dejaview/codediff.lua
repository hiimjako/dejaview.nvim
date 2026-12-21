-- Keep compatibility with CodeDiff's explorer internals confined to this file.
local M = {}
local api = vim.api
local signs = api.nvim_create_namespace("dejaview.files")
local function cd()
	return require("codediff")
end
local function panel(tab)
	return require("codediff.ui.lifecycle").get_panel(tab)
end

-- CodeDiff 4.2 resolves A...B to a hash *before* CodeDiffOpen. Carry A through
-- the asynchronous open on the per-request pathspec's metatable. CodeDiff
-- deep-copies that list, but passes only its numeric elements to Git. Never
-- guess the ref from a SHA or from the last command (two opens can overlap).
local installed = false
function M.install()
	if installed then
		return
	end
	local explorer = require("codediff.commands.handlers.explorer")
	local open = assert(explorer.run_merge_base, "Unsupported CodeDiff version")
	explorer.run_merge_base = function(base, target, opts, paths)
		local tagged = setmetatable(vim.list_slice(paths or {}), { review_base = base })
		return open(base, target, opts, tagged)
	end
	-- Filter only the input to tree rebuilds (including CodeDiff's list/tree
	-- switch). The session needs the full status to detect changes to hidden files.
	local tree = require("codediff.ui.explorer.tree")
	local rebuild = tree.rebuild
	tree.rebuild = function(view)
		local hidden = view.dejaview_hidden
		if not hidden then
			return rebuild(view)
		end
		local status = view.data.status_result
		local filtered = { conflicts = status.conflicts }
		for _, group in ipairs({ "unstaged", "staged" }) do
			filtered[group] = vim.tbl_filter(function(entry)
				return not hidden[group .. ":" .. entry.path]
			end, status[group])
		end
		local data = vim.tbl_extend("force", view.data, { status_result = filtered })
		return rebuild(vim.tbl_extend("force", view, { data = data }))
	end
	installed = true
end

function M.context(tab)
	local session = cd().get_session(tab)
	if not session or not session.git_root or session.mode ~= "explorer" then
		return
	end
	local data = panel(tab).data
	local refs = data.source_revisions
	local tag = getmetatable(data.pathspec)
	local base = tag and tag.review_base
	local spec = {
		base = base or (refs and refs.original) or "HEAD",
		target = refs and refs.modified or "WORKING",
		merge = base ~= nil,
		scoped = data.pathspec and #data.pathspec > 0,
		kind = base and "merge-base" or (refs and "direct" or "status"),
	}
	return session.git_root, spec
end

-- The explorer pins the merge-base at startup. Move that pin on a real
-- merge/rebase, not merely because the upstream tip advanced.
function M.sync(tab, refs, force)
	local data = panel(tab).data
	if refs.merge_base and data.source_revisions.original ~= refs.merge_base then
		data.source_revisions.original = refs.merge_base
	end
	local expected_left = refs.merge_base or refs.base_oid
	local expected_right = refs.right == refs.target_sha and refs.target_oid or refs.right
	local stale = data.source_revisions
		and (data.base_revision ~= expected_left or data.target_revision ~= expected_right)
	if stale or force then
		cd().refresh(tab)
	end
	return not stale
end

local function file(entry)
	if not entry or not entry.path or entry.type or entry.group == "conflicts" then
		return
	end
	return {
		path = entry.path,
		old_path = entry.old_path,
		group = entry.group,
		status = entry.status,
		key = entry.group .. ":" .. entry.path,
	}
end

function M.files(tab)
	local out = {}
	local data = panel(tab).data
	for _, entry in ipairs(cd().get_files(tab)) do
		local f = file(entry)
		if f then
			-- A staged rename followed by local edits compares the new index path.
			if not data.source_revisions and f.group == "unstaged" then
				f.old_path = nil
			end
			out[#out + 1] = f
		end
	end
	return out
end

-- CodeDiff's own file navigation walks expanded nodes, not Git status order.
function M.visible_files(tab, by_key)
	local out = {}
	local tree = panel(tab).view.tree
	for _, entry in ipairs(require("codediff.ui.explorer").get_all_files(tree)) do
		local f = file(entry.data)
		if f and by_key[f.key] then
			out[#out + 1] = by_key[f.key]
		end
	end
	return out
end

function M.range_keys(tab, first, last)
	local view = panel(tab).view
	assert(api.nvim_get_current_buf() == view.bufnr, "Select files in the CodeDiff explorer")
	local keys = {}
	for row = first, last do
		local node = view.tree:get_node(row)
		local f = file(node and node.data)
		if f then
			keys[#keys + 1] = f.key
		end
	end
	return keys
end

function M.current(tab, pane_only)
	local p = panel(tab)
	local view = p and p.view
	if not view then
		return
	end
	if api.nvim_get_current_buf() == view.bufnr then
		if pane_only then
			return
		end
		local node = view.tree:get_node(api.nvim_win_get_cursor(0)[1])
		return file(node and node.data)
	end
	local s = cd().get_session(tab)
	local buf = api.nvim_get_current_buf()
	if s.modified.bufnr == buf then
		return file(p.data.current_selection), "new"
	end
	if s.original.bufnr == buf then
		return file(p.data.current_selection), "old"
	end
end

function M.panes(tab)
	local session = cd().get_session(tab)
	if not session then
		return
	end
	return file(panel(tab).data.current_selection), { old = session.original, new = session.modified }
end

local function focus_file(view, f)
	if not f or not view.winid or not api.nvim_win_is_valid(view.winid) then
		return
	end
	for i = 1, api.nvim_buf_line_count(view.bufnr) do
		local node = view.tree:get_node(i)
		local row = file(node and node.data)
		if row and row.key == f.key then
			api.nvim_win_set_cursor(view.winid, { i, 0 })
			return
		end
	end
end

function M.select(tab, f, side, line)
	local opts = { tabpage = tab, group = f.group, path = f.path }
	if line then
		opts.side, opts.line = side == "old" and "original" or "modified", line
		if not cd().jump_to(opts) then
			return false
		end
	elseif not cd().select_file(f.path, opts) then
		return false
	end
	focus_file(panel(tab).view, f)
	return true
end

function M.map(tab, mode, lhs, callback, description)
	cd().set_keymap(tab, mode, lhs, callback, { desc = "Review: " .. description })
end

function M.map_range(tab, lhs)
	vim.keymap.set("x", lhs, ":ReviewToggle<CR>", {
		buffer = panel(tab).view.bufnr,
		silent = true,
		desc = "Review: toggle selected files",
	})
end

function M.decorate(tab, badges, hidden)
	local view = panel(tab).view
	if not view or not api.nvim_buf_is_valid(view.bufnr) then
		return
	end
	if not vim.deep_equal(view.dejaview_hidden, hidden) then
		local current = M.current(tab)
		view.dejaview_hidden = hidden
		require("codediff.ui.explorer.tree").rebuild(view)
		if view.is_hidden then
			view.tree:render()
		end
		focus_file(view, current)
	end
	local buf = view.bufnr
	api.nvim_buf_clear_namespace(buf, signs, 0, -1)
	if not badges then
		return
	end
	if view.winid and api.nvim_win_is_valid(view.winid) then
		vim.wo[view.winid].signcolumn = "yes:1"
	end
	for row = 1, api.nvim_buf_line_count(buf) do
		local node = view.tree:get_node(row)
		local f = file(node and node.data)
		local badge = f and badges[f.key]
		if badge then
			api.nvim_buf_set_extmark(buf, signs, row - 1, 0, { sign_text = badge[1], sign_hl_group = badge[2] })
		end
	end
end

function M.watch(tab, changed)
	local buf = panel(tab).view.bufnr
	api.nvim_buf_attach(buf, false, {
		on_lines = function()
			return changed()
		end,
	})
end

return M
