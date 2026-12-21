-- Run with `nvim --headless -u NONE -i NONE -n -l tests/run.lua` from the plugin root.
local api = vim.api
local root = vim.fn.getcwd()
local dependency = vim.env.CODEDIFF_PATH or (vim.fn.stdpath("data") .. "/lazy/codediff.nvim")
local tmp = vim.fn.tempname()
assert(vim.fn.mkdir(tmp, "p", 448) == 1)
vim.env.XDG_STATE_HOME = tmp .. "/state"
vim.env.XDG_CACHE_HOME = tmp .. "/cache"
vim.env.XDG_DATA_HOME = tmp .. "/data"
vim.env.GIT_CONFIG_GLOBAL, vim.env.GIT_CONFIG_NOSYSTEM = "/dev/null", "1"
local dir = vim.fn.stdpath("state") .. "/dejaview"
assert(vim.fs.relpath(tmp, dir), "Tests require an isolated state directory")
vim.opt.runtimepath:prepend(dependency)
vim.opt.runtimepath:prepend(root)
vim.o.columns, vim.o.lines, vim.o.swapfile = 150, 42, false
vim.cmd("runtime plugin/codediff.lua")
local cd = require("codediff")
cd.setup({ explorer = { auto_refresh = false, view_mode = "tree" } })
local plugin = require("dejaview")
local review = require("dejaview.review")
local store = require("dejaview.store")
local backend = require("dejaview.git")
local exported, errors = nil, {}
local clipboard
local function copy(lines)
	clipboard = table.concat(lines, "\n")
end
vim.g.clipboard =
	{ name = "test", copy = { ["+"] = copy, ["*"] = copy }, paste = { ["+"] = function() end, ["*"] = function() end } }
local notify = vim.notify
vim.notify = function(msg, level, opts)
	if level == vim.log.levels.ERROR then
		errors[#errors + 1] = msg
	end
	if level ~= vim.log.levels.INFO and level ~= vim.log.levels.ERROR then
		notify(msg, level, opts)
	end
end
plugin.setup({
	max_file_bytes = 128,
	keys = { hide = "rh" },
	types = { security = { label = "Security" } },
	export = {
		copy_path = false,
		on_export = function(path)
			exported = path
		end,
	},
})
local function equal(actual, expected)
	assert(vim.deep_equal(actual, expected), "Expected " .. vim.inspect(expected) .. " but got " .. vim.inspect(actual))
end
local function wait(label, condition)
	local ok = vim.wait(4500, function()
		local success, done = pcall(condition)
		return success and done or #errors > 0
	end, 15)
	assert(ok and #errors == 0, label .. ": " .. table.concat(errors, "; ") .. "\n" .. vim.fn.execute("messages"))
end
local function git(...)
	local res = vim.system(vim.list_extend({ "git" }, { ... })):wait()
	assert(res.code == 0, res.stderr)
	return vim.trim(res.stdout)
end
local function write(file, lines)
	assert(vim.fn.writefile(lines, file) == 0)
end
local function report()
	return plugin.get_review(true)
end
local function status(name)
	for _, f in ipairs(report().files) do
		if f.path == name then
			return f.status
		end
	end
end
local function sidebar()
	local tab = api.nvim_get_current_tabpage()
	return api.nvim_win_call(cd.get_session().explorer.winid, function()
		return require("dejaview.codediff").range_keys(tab, 1, api.nvim_buf_line_count(0))
	end)
end
local function ready(path)
	wait("file " .. path, function()
		local s = cd.get_session()
		return s.modified.path == path
			and vim.api.nvim_buf_is_loaded(s.modified.bufnr)
			and status(path)
			and #s.changes > 0
	end)
end
local function open(args)
	vim.cmd("CodeDiff " .. args)
	wait("review " .. args, function()
		return report().refs and #report().files > 0
	end)
end
local function close()
	vim.cmd("tabclose")
	vim.cmd("silent! %bwipeout!")
end
local function comment(kind, body, line, side)
	local pane = cd.get_session()[side or "modified"]
	api.nvim_set_current_win(pane.winid)
	api.nvim_win_set_cursor(pane.winid, { line, 0 })
	local count = #report().comments
	plugin.comment(kind, body, line, line)
	wait("comment saved", function()
		return #report().comments == count + 1
	end)
end
local function toggle(path, expected)
	vim.cmd("ReviewToggle")
	wait("mark " .. path, function()
		return status(path) == expected
	end)
end
local function toggle_error(command, message)
	vim.cmd(command)
	assert(vim.wait(4000, function()
		return #errors > 0
	end))
	assert(table.remove(errors):find(message, 1, true))
end
local function export()
	exported = nil
	vim.cmd("ReviewExport")
	wait("export", function()
		return exported
	end)
	return table.concat(vim.fn.readfile(exported), "\n")
end
local share = dofile(root .. "/tests/share.lua")(report, equal, errors)
local function run()
	equal(backend.identity(root, "https://u:secret@HOST/org/name.git?token=oops"), "host/org/name")
	equal(backend.identity(root, "git@host:org/name.git"), "host/org/name")
	equal(backend.identity(root, "https://u:secret@HOST"), "host/")
	equal(backend.identity(root, "https://u:secret@HOST?auth=token"), "host/")
	equal(backend.identity(root, "ssh://git@host:22/org/name.git"), "host/org/name")
	local anchor = { start = 1, first = 2, last = 3, lines = { "a", "foo", "bar", "end" } }
	equal(review.locate(anchor, { "top", "a", "foo", "bar", "end" }).first, 3)
	equal(review.locate(anchor, { "foo", "bar", "foo", "bar" }), nil)
	equal(review.locate(anchor, { "foo", "changed" }), nil)
	local repeated =
		{ start = 1, first = 2, last = 2, repeated = true, lines = { "function a()", "return nil", "end" } }
	equal(review.locate(repeated, { "function b()", "return nil", "end" }), nil)
	local repo = tmp .. "/repo"
	git("init", "-q", "-b", "main", repo)
	api.nvim_set_current_dir(repo)
	git("config", "user.name", "Test")
	git("config", "user.email", "test@example.invalid")
	git("remote", "add", "origin", "git@host:org/name.git")
	for _, f in ipairs({ "a.lua", "b.lua", "c.lua" }) do
		write(f, { "first", "old", "last" })
	end
	git("add", ".")
	git("commit", "-qm", "base")
	local base = git("rev-parse", "HEAD")
	git("tag", "-a", "initial", "-m", "Initial release")
	git("update-ref", "refs/remotes/origin/main", base)
	git("checkout", "-qb", "topic")
	for _, f in ipairs({ "a.lua", "b.lua", "c.lua" }) do
		write(f, { "first", "new", "last" })
	end
	git("commit", "-qam", "topic")
	local target = git("rev-parse", "HEAD")
	open("origin/main...")
	ready("a.lua")
	equal(report().refs.base, "origin/main")
	equal(report().refs.target, "WORKING")
	equal(report().refs.merge_base, base)
	equal(report().repository, "host/org/name")
	assert(vim.fn.maparg("]r", "n") ~= "", "Review mappings missing in CodeDiff")
	vim.cmd("ReviewHide")
	toggle("a.lua", "reviewed")
	ready("b.lua")
	equal(sidebar(), { "unstaged:b.lua", "unstaged:c.lua" })
	comment("fix", "Check new", 2)
	vim.cmd("ReviewResolve")
	wait("resolved", function()
		return report().comments[1].resolved
	end)
	assert(not export():find("Check new", 1, true))
	share("gitea", "No unresolved comments")
	plugin.resolve()
	wait("reopened", function()
		return not report().comments[1].resolved
	end)
	local select = vim.ui.select
	vim.ui.select = function(items, _, choose)
		equal(items[1], "agent")
		choose("agent")
	end
	vim.cmd("ReviewShare")
	vim.ui.select = select
	wait("agent Markdown", function()
		return clipboard and clipboard:find("Check new", 1, true)
	end)
	equal(vim.trim(clipboard), export())
	equal(vim.trim(vim.fn.getreg('"')), vim.trim(clipboard))
	git("config", "url.https://mirror/.insteadOf", "git@host:")
	share("gitea", "Git rewrote or changed origin")
	git("config", "--unset", "url.https://mirror/.insteadOf")
	share("gitea", "Drafts require Gitea")
	share("gitea", "No open PR")
	local draft = share("gitea")
	equal(draft.event, "PENDING")
	equal(draft.comments, { { path = "b.lua", new_position = 2, body = "**Fix:** Check new" } })
	toggle("b.lua", "reviewed")
	ready("c.lua")
	toggle("c.lua", "reviewed")
	local id = backend.key(report().repository, report().refs)
	local old = store.load(id)
	close()
	local clone = tmp .. "/other clone"
	git("clone", "-q", repo, clone)
	api.nvim_set_current_dir(clone)
	git("remote", "set-url", "origin", "https://user:token@host/org/name")
	open("origin/main...")
	ready("a.lua")
	equal(status("a.lua"), "reviewed")
	equal(#sidebar(), 3)
	equal(#report().comments, 1)
	vim.cmd("ReviewHide")
	write("b.lua", { "updated before auto-refresh" })
	vim.cmd("ReviewNext")
	ready("b.lua")
	equal(sidebar(), { "unstaged:b.lua" })
	close()
	api.nvim_set_current_dir(repo)
	git("checkout", "-q", "main")
	write("a.lua", { "upstream", "old", "last" })
	git("commit", "-qam", "upstream")
	git("update-ref", "refs/remotes/origin/main", "HEAD")
	git("checkout", "-q", "topic")
	write("b.lua", { "prefix", "first", "new", "last" })
	open("origin/main...")
	ready("a.lua")
	equal(status("a.lua"), "upstream")
	equal(status("b.lua"), "changed")
	equal(status("c.lua"), "reviewed")
	equal(report().comments[1].location.first, 3)
	share("gitea", "Uncommitted changes")
	assert(not pcall(store.save, { id = id, state = old }, vim.deepcopy(old)), "Stale writer must not overwrite review")
	local function delta(left, right)
		local tab = api.nvim_get_current_tabpage()
		plugin.since()
		wait("delta", function()
			local s = cd.get_session()
			return s.mode == "standalone" and #s.changes > 0
		end)
		local s = cd.get_session()
		equal(api.nvim_buf_get_lines(s.original.bufnr, 0, -1, false), left)
		equal(api.nvim_buf_get_lines(s.modified.bufnr, 0, -1, false), right)
		assert(not vim.bo[s.modified.bufnr].modifiable)
		vim.cmd("tabclose")
		wait("back to review", function()
			return api.nvim_get_current_tabpage() == tab
		end)
	end
	delta({ "first", "old", "last" }, { "upstream", "old", "last" })
	vim.cmd("ReviewNext")
	ready("b.lua")
	delta({ "first", "new", "last" }, { "prefix", "first", "new", "last" })
	local md = export()
	assert(md:find("b.lua:3", 1, true) and md:find("Check new", 1, true) and md:find("3 | new", 1, true))
	close()
	write("b.lua", { "prefix", "first", "replaced", "last" })
	git("commit", "-qam", "change b")
	open("origin/main...")
	equal(report().refs.target_sha, git("rev-parse", "HEAD"))
	equal(status("c.lua"), "reviewed")
	equal(report().comments[1].outdated, true)
	share("gitea", "Outdated comment")
	md = export()
	assert(md:find("OUTDATED", 1, true) and md:find("2 | new", 1, true))
	close()
	open("origin/main...")
	ready("a.lua")
	git("merge", "-q", "-s", "ours", "--no-edit", "main")
	vim.cmd("ReviewRefresh")
	local upstream = git("rev-parse", "main")
	wait("move merge base in open tab", function()
		return report().refs.merge_base == upstream and cd.get_session().original.revision == upstream
	end)
	equal(status("a.lua"), "both")
	equal(status("c.lua"), "reviewed")
	close()
	open("origin/main... -- c.lua")
	equal(status("c.lua"), "reviewed")
	equal(#report().comments, 0)
	assert(not export():find("Check new", 1, true))
	close()
	open("--inline initial @")
	ready("a.lua")
	equal(report().refs.branch, "topic")
	equal(report().refs.base_sha, base)
	toggle("a.lua", "reviewed")
	close()
	git("remote", "set-url", "origin", "git@github.com:org/name.git")
	open(base .. " " .. target)
	ready("a.lua")
	equal(report().refs.target_sha, target)
	equal(status("a.lua"), "unseen")
	equal(#report().comments, 0)
	comment("security", "Check original", 2, "original")
	assert(export():find("[SECURITY]", 1, true))
	toggle("a.lua", "reviewed")
	close()
	open(base .. " " .. target)
	equal(status("a.lua"), "reviewed")
	equal(report().comments[1].side, "old")
	ready("a.lua")
	api.nvim_set_current_win(cd.get_session().modified.winid)
	vim.cmd("1,2ReviewComment question")
	wait("comment editor", function()
		return vim.bo.filetype == "markdown"
	end)
	api.nvim_buf_set_lines(0, 0, -1, false, { "Why?", "More context." })
	vim.cmd.stopinsert()
	vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mx", false)
	wait("range comment", function()
		return #report().comments == 2
	end)
	equal(report().comments[2].location.last, 2)
	equal(report().comments[2].text, "Why?\nMore context.")
	comment("nit", "Unchanged context", 3, "original")
	share("github", "No open PR")
	share("github", "Multiple matching PRs")
	share("github", "cancel")
	share("github", "pending review already exists")
	share("github", "PR changed")
	draft = share("github")
	equal(draft.event, nil)
	equal(draft.comments[3].side, "RIGHT")
	equal(draft.comments[3].line, 3)
	equal(draft.comments[1], { path = "a.lua", side = "LEFT", line = 2, body = "**Security:** Check original" })
	equal(draft.comments[2], {
		path = "a.lua",
		side = "RIGHT",
		start_side = "RIGHT",
		start_line = 1,
		line = 2,
		body = "**Question:** Why?\nMore context.",
	})
	close()
	write("a.lua", { "first", "staged", "last" })
	git("add", "a.lua")
	open("--staged")
	ready("a.lua")
	share("github", "Open the PR diff")
	write("a.lua", { "first", "staged again", "last" })
	git("add", "a.lua")
	toggle_error("ReviewToggle", "differs from the saved version")
	equal(status("a.lua"), "unseen")
	close()
	git("restore", "--staged", "--worktree", "a.lua")
	git("mv", "b.lua", "renamed.lua")
	write("renamed.lua", { "first", "modified again", "last" })
	open("")
	wait("unstaged rename", function()
		return cd.select_file("renamed.lua", { group = "unstaged" })
	end)
	ready("renamed.lua")
	wait("index ready", function()
		return cd.get_session().original.revision == ":0"
	end)
	comment("nit", "Index comment", 1, "original")
	equal(report().comments[1].path, "renamed.lua")
	toggle("renamed.lua", "reviewed")
	vim.cmd("ReviewHide")
	equal(sidebar(), { "staged:renamed.lua" })
	close()
	git("restore", "--staged", "--worktree", "b.lua", "renamed.lua")
	write("test file.lua", { "untracked" })
	open("")
	wait("untracked file", function()
		return cd.get_session().modified.path == "test file.lua"
	end)
	toggle("test file.lua", "reviewed")
	close()
	write("test file.lua", { string.rep("x", 129) })
	open("")
	equal(status("test file.lua"), "changed")
	assert(export():find("Code review", 1, true))
	close()
	vim.fn.delete("test file.lua")
	open(base .. " " .. target)
	local session = { id = backend.key(report().repository, report().refs) }
	session.state = store.load(session.id)
	write(dir .. "/unrelated", { "keep" })
	local custom = tmp .. "/manual.md"
	exported = nil
	plugin.export(custom)
	wait("custom export", function()
		return exported ~= nil
	end)
	vim.cmd("ReviewClean!")
	wait("cleaned", function()
		return #report().comments == 0 and status("a.lua") == "unseen"
	end)
	assert(not pcall(store.export, session, "md", "stale review"), "Export raced with cleanup")
	equal(vim.fn.readdir(dir), { "unrelated" })
	assert(vim.uv.fs_stat(custom))
	close()
	equal(git("status", "--porcelain"), "")

	-- The tree puts b/nested.lua first, but Git lists it between a.lua and c.lua.
	vim.fn.mkdir("b")
	git("mv", "b.lua", "b/nested.lua")
	git("commit", "-qm", "nest b")
	for _, path in ipairs({ "a.lua", "b/nested.lua", "c.lua" }) do
		write(path, { "edited" })
	end
	open("")
	ready("b/nested.lua")
	local explorer = cd.get_session().explorer.winid
	api.nvim_set_current_win(explorer)
	local row = api.nvim_win_get_cursor(explorer)[1]
	toggle("b/nested.lua", "reviewed")
	equal(api.nvim_win_get_cursor(explorer)[1], row + 1)
	ready("a.lua")
	vim.cmd("ReviewPrev")
	ready("c.lua")
	vim.cmd("ReviewNext")
	ready("a.lua")

	local function toggle_pair(expected)
		api.nvim_set_current_win(explorer)
		api.nvim_win_set_cursor(explorer, { row + 1, 0 })
		-- Select upwards through both files and the directory heading.
		api.nvim_feedkeys(vim.keycode("V2k<LocalLeader>rr"), "mx", false)
		wait("visual toggle " .. expected, function()
			return status("b/nested.lua") == expected and status("a.lua") == expected
		end)
		equal(status("c.lua"), "unseen")
	end
	toggle_pair("reviewed")
	ready("c.lua")
	equal(api.nvim_win_get_cursor(explorer)[1], row + 2)
	toggle_pair("unseen")

	-- Identical working files still need independent checks after Git returns.
	local inspect = backend.inspect
	backend.inspect = function(...)
		local versions = inspect(...)
		write("a.lua", { "changed during review" })
		return versions
	end
	toggle_error("%ReviewToggle", "File changed")
	backend.inspect = inspect
	equal(status("b/nested.lua"), "unseen")
	write("a.lua", { "edited" })
	toggle_pair("reviewed")
	ready("c.lua")
	api.nvim_set_current_win(explorer)
	api.nvim_feedkeys("rh", "mx", false)
	equal(sidebar(), { "unstaged:c.lua" })
	equal(api.nvim_win_get_cursor(explorer)[1], 2)
	equal(#report().files, 3)
	api.nvim_feedkeys("i", "mx", false)
	equal(sidebar(), { "unstaged:c.lua" })
	api.nvim_feedkeys("i", "mx", false)
	toggle("c.lua", "reviewed")
	equal(sidebar(), {})
	write("b/nested.lua", { "updated" })
	api.nvim_exec_autocmds("FocusGained", {})
	wait("modified file reappears", function()
		return status("b/nested.lua") == "changed" and vim.deep_equal(sidebar(), { "unstaged:b/nested.lua" })
	end)
	vim.cmd("ReviewHide")
	equal(sidebar(), { "unstaged:b/nested.lua", "unstaged:a.lua", "unstaged:c.lua" })
	close()
	write("b/nested.lua", { "edited" })

	write("c.lua", { string.rep("x", 129) })
	open("")
	ready("b/nested.lua")
	equal(status("a.lua"), "reviewed")
	toggle("b/nested.lua", "unseen")
	api.nvim_set_current_win(cd.get_session().explorer.winid)
	toggle_error("%ReviewToggle", "max_file_bytes")
	equal(status("b/nested.lua"), "unseen")
	equal(status("a.lua"), "reviewed")
	close()
	assert(#errors == 0, table.concat(errors, "; "))
end
local ok, failure = xpcall(run, debug.traceback)
api.nvim_set_current_dir(root)
vim.fn.delete(tmp, "rf")
if not ok then
	error(failure)
end
print("dejaview: all checks passed")
