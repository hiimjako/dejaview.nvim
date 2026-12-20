local git = require("dejaview.git")
local store = require("dejaview.store")
local M = {}

function M.lines(bytes)
	assert(not bytes:find("\0", 1, true), "Binary data has no line comments")
	local text = bytes:gsub("\r\n", "\n"):gsub("\n$", "")
	return vim.split(text, "\n", { plain = true })
end

local function anchor(lines, first, last, context)
	assert(first > 0 and last >= first and last <= #lines, "Invalid comment range")
	local start = math.max(1, first - context)
	return {
		start = start,
		first = first,
		last = last,
		lines = vim.list_slice(lines, start, math.min(#lines, last + context)),
	}
end

-- A changed line is not the same comment target. Relocate an exact selection
-- only when unique, or when the surrounding lines break a tie unambiguously.
function M.locate(a, lines)
	local offset, span = a.first - a.start, a.last - a.first
	local best, score = nil, -1
	for i = 1, #lines - span do
		if lines[i] == a.lines[offset + 1] then
			local same = true
			for k = 1, span do
				if lines[i + k] ~= a.lines[offset + k + 1] then
					same = false
					break
				end
			end
			if same then
				local n = 0
				for k, line in ipairs(a.lines) do
					if lines[i - offset + k - 1] == line then
						n = n + 1
					end
				end
				if n > score then
					best, score = i, n
				elseif n == score then
					best = nil
				end
			end
		end
	end
	if best and (not a.repeated or (score == #a.lines and score > span + 1)) then
		return anchor(lines, best, best + span, math.max(offset, #a.lines - offset - span - 1))
	end
end

function M.status(session, file)
	local mark = session.state.marks[file.key]
	if not mark then
		return "unseen"
	end
	local now = session.versions[file.key]
	if not now or now.old.unavailable or now.new.unavailable then
		return "changed"
	end
	if now.upstream and now.upstream.unavailable then
		return "upstream"
	end
	local upstream = now.upstream and now.upstream.id ~= mark.upstream.id
	local changed = now.old.id ~= mark.old.id or now.new.id ~= mark.new.id or mark.old_path ~= file.old_path
	if upstream then
		return changed and "both" or "upstream"
	end
	return changed and "changed" or "reviewed"
end

local function locate_comments(s)
	local seen = {}
	for _, c in ipairs(s.state.comments) do
		local version = s.versions[c.key]
		local source = version and version[c.side]
		if source and not source.unavailable and source.id ~= "-" then
			if source.id == c.source then
				s.locations[c.id] = c.anchor
			else
				if seen[source.id] == nil then
					local bytes = git.read(s.root, source, s.opts.max_file_bytes)
					seen[source.id] = not bytes:find("\0", 1, true) and M.lines(bytes) or false
				end
				local lines = seen[source.id]
				if lines then
					s.locations[c.id] = M.locate(c.anchor, lines)
				end
			end
		end
	end
end

function M.load(root, spec, files, opts, cache, extra)
	local repo = git.repository(root)
	local refs = git.resolve(root, spec)
	local id = git.key(repo, refs)
	local state = store.load(id)
	local s = {
		scoped = spec.scoped,
		id = id,
		root = root,
		repository = repo,
		refs = refs,
		opts = opts,
		files = files,
		state = state,
		locations = {},
		by_key = {},
	}
	local needed, tracked = {}, {}
	for _, key in ipairs(extra or {}) do
		needed[key] = true
	end
	for _, c in ipairs(state.comments) do
		needed[c.key] = true
	end
	for _, f in ipairs(files) do
		s.by_key[f.key] = f
		if state.marks[f.key] or needed[f.key] then
			tracked[#tracked + 1] = f
		end
	end
	s.versions = git.inspect(root, refs, tracked, opts, cache)
	locate_comments(s)
	return s
end

local function checkpoint(s, file, snapshots, worktree)
	local mark = { refs = s.refs, old_path = file.old_path, at = os.time() }
	local contents = {}
	for side, source in pairs(s.versions[file.key]) do
		if source.unavailable then
			error(source.unavailable, 0)
		end
		local snapshot = vim.fn.sha256(source.id)
		local function capture()
			local bytes = source.oid and snapshots[snapshot] or git.read(s.root, source, s.opts.max_file_bytes)
			assert(not bytes:find("\0", 1, true), "Binary snapshots are not supported")
			snapshots[snapshot] = bytes
			contents[side] = bytes
		end
		if source.path then
			worktree[#worktree + 1] = capture
		else
			capture()
		end
		mark[side] = { id = source.id, snapshot = snapshot, mode = source.mode }
	end
	return mark, contents
end

function M.toggle(s, keys, validate)
	local state, snapshots, contents = vim.deepcopy(s.state), {}, {}
	local worktree = {}
	for _, key in ipairs(keys) do
		local file = s.by_key[key]
		if M.status(s, file) ~= "reviewed" then
			state.marks[key], contents[key] = checkpoint(s, file, snapshots, worktree)
		end
	end
	-- Recheck every mutable path after the last asynchronous Git read.
	for _, capture in ipairs(worktree) do
		capture()
	end
	local marked = next(contents) ~= nil
	if not marked then
		for _, key in ipairs(keys) do
			state.marks[key] = nil
		end
	end
	validate(contents)
	store.save(s, state, snapshots)
	return marked
end

function M.deltas(s, file)
	local mark = s.state.marks[file.key]
	if not mark then
		return {}
	end
	local changes = {}
	for _, side in ipairs({ "new", "old", "upstream" }) do
		local now = s.versions[file.key][side]
		if now and (now.unavailable or now.id ~= mark[side].id) then
			local before = store.snapshot(mark[side].snapshot)
			local after = git.read(s.root, now, s.opts.max_file_bytes)
			changes[#changes + 1] = {
				side = side,
				before = before,
				after = after,
				from = mark[side].mode or "absent",
				to = now.mode or "absent",
			}
		end
	end
	return changes
end

function M.draft(s, file, side, first, last, lines)
	file = s.by_key[file.key]
	local source = s.versions[file.key][side]
	assert(source.id ~= "-", "Cannot comment on the absent side of a diff")
	local bytes = git.read(s.root, source, s.opts.max_file_bytes)
	local original = M.lines(bytes)
	assert(vim.deep_equal(original, lines), "Displayed buffer differs from the saved version. Save or refresh first.")
	local a = anchor(original, first, last, s.opts.context)
	local needle = "\n" .. table.concat(original, "\n", first, last) .. "\n"
	local haystack = "\n" .. table.concat(original, "\n") .. "\n"
	local pos = haystack:find(needle, 1, true)
	a.repeated = haystack:find(needle, pos + 1, true) ~= nil
	return {
		id = vim.fn.sha256(tostring(vim.uv.hrtime()) .. ":" .. vim.uv.os_getpid()),
		key = file.key,
		path = side == "old" and file.old_path or file.path,
		group = file.group,
		side = side,
		source = source.id,
		refs = s.refs,
		created = os.time(),
		resolved = false,
		anchor = a,
	}
end

function M.update(s, comment, action, kind, text)
	local state = vim.deepcopy(s.state)
	local idx
	for i, c in ipairs(state.comments) do
		if c.id == comment.id then
			idx = i
			break
		end
	end
	if action == "add" or action == "edit" then
		assert(s.opts.types[kind], "Unknown comment type: " .. tostring(kind))
		assert(type(text) == "string" and vim.trim(text) ~= "", "Empty comment")
		local c = vim.deepcopy(comment)
		c.type, c.text = kind, vim.trim(text)
		state.comments[idx or #state.comments + 1] = c
	elseif action == "resolve" then
		state.comments[idx].resolved = not comment.resolved
	elseif action == "delete" then
		table.remove(state.comments, assert(idx))
	else
		error("Unknown comment action: " .. action)
	end
	store.save(s, state)
	if action == "add" then
		s.locations[comment.id] = comment.anchor
	end
end

function M.comments(s)
	if not s.scoped then
		return s.state.comments
	end
	return vim.tbl_filter(function(c)
		return s.by_key[c.key] ~= nil
	end, s.state.comments)
end

-- Exporters receive review data, not UI buffers, storage internals or render callbacks.
function M.report(s, include_resolved)
	local report = { repository = s.repository, refs = vim.deepcopy(s.refs), files = {}, comments = {}, types = {} }
	for _, f in ipairs(s.files) do
		report.files[#report.files + 1] = {
			path = f.path,
			old_path = f.old_path,
			group = f.group,
			status = M.status(s, f),
			change = f.status,
		}
	end
	for _, c in ipairs(M.comments(s)) do
		if not c.resolved or include_resolved then
			local item = vim.deepcopy(c)
			item.location = vim.deepcopy(s.locations[c.id])
			item.outdated = not item.location
			report.comments[#report.comments + 1] = item
			report.types[c.type] = vim.deepcopy(s.opts.types[c.type] or { label = c.type, description = "" })
		end
	end
	return report
end

return M
