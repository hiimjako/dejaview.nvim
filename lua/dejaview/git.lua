local M = {}
local uv = vim.uv

-- Resume subprocesses on the main loop, never inside a libuv callback.
function M.async(task, done)
	local thread = coroutine.create(task)
	local function step(result)
		local ok, value = coroutine.resume(thread, result)
		if not ok then
			done(tostring(value))
		elseif coroutine.status(thread) == "dead" then
			done(nil, value)
		else
			local started, err = pcall(vim.system, value.cmd, value.opts, vim.schedule_wrap(step))
			if not started then
				done(tostring(err))
			end
		end
	end
	step()
end

local function run(root, args, stdin, optional)
	local result = coroutine.yield({
		cmd = vim.list_extend({ "git", "--no-optional-locks", "-C", root }, args),
		opts = { stdin = stdin, timeout = 10000, env = { GIT_TERMINAL_PROMPT = "0", GIT_NO_LAZY_FETCH = "1" } },
	})
	if result.code ~= 0 then
		if optional and result.code == 1 then
			return nil
		end
		error("git " .. args[1] .. ": " .. (vim.trim(result.stderr or ""):match(".+") or "failed or timed out"), 0)
	end
	return result.stdout
end

-- Treat HTTPS and scp-style fetch URLs for the same project as one identity.
-- Never persist userinfo, tokens or query strings. Keep path case and non-default ports.
function M.identity(root, url)
	if not url or url == "" then
		return "local:" .. (uv.fs_realpath(root) or root)
	end
	local scheme, host, path = url:match("^([%w+.-]+)://([^/?#]*)(.*)$")
	if not scheme and url:find("://", 1, true) then
		return "remote:" .. vim.fn.sha256(url)
	end
	if not scheme and not url:match("^%a:[/\\]") then
		host, path = url:match("^([^/]+):(.+)$")
	end
	if host and scheme ~= "file" then
		host = host:gsub("^.*@", ""):lower()
		if scheme == "ssh" then
			host = host:gsub(":22$", "")
		end
		if scheme == "https" then
			host = host:gsub(":443$", "")
		end
		path = path:gsub("[?#].*$", ""):gsub("^/+", ""):gsub("/+$", ""):gsub("%.git$", "")
		return host .. "/" .. path
	end
	path = path or url
	if not path:match("^/") and not path:match("^%a:[/\\]") then
		path = root .. "/" .. path
	end
	return "file:" .. (uv.fs_realpath(path) or vim.fs.normalize(path))
end

function M.repository(root)
	local url = run(root, { "config", "--get", "remote.origin.url" }, nil, true)
	return M.identity(root, url and vim.trim(url))
end

function M.check_origin(root, expected)
	local url = run(root, { "remote", "get-url", "origin" })
	assert(M.identity(root, vim.trim(url)) == expected, "Git rewrote or changed origin; check the destination")
end

local function revision(root, name)
	local rows = run(root, { "rev-parse", "--revs-only", "--end-of-options", name, name .. "^{commit}" })
	local raw, commit = rows:match("^(%x+)\n(%x+)\n$")
	assert(commit, "Cannot resolve commit: " .. name)
	return commit, raw
end

local function relative(ref)
	return ref == "@" or ref:match("^@[%^~{]") or ref:match("^HEAD[%^~@:]") or ref == "HEAD"
end

function M.branch(root, ref)
	local full =
		run(root, { "rev-parse", "--symbolic-full-name", "--verify", "--quiet", "--end-of-options", ref }, nil, true)
	full = vim.trim(full or "")
	return full:match("^refs/heads/(.+)$") or full:match("^refs/remotes/origin/(.+)$")
end

function M.is_ancestor(root, before, after)
	assert(before:match("^%x+$") and after:match("^%x+$"), "Invalid review commit")
	return run(root, { "merge-base", "--is-ancestor", before, after }, nil, true) ~= nil
end

function M.merge_base(root, base, target)
	return vim.trim(run(root, { "merge-base", base, target }))
end

function M.resolve(root, spec)
	local moving = spec.target == "WORKING" or spec.target == ":0"
	local contextual = moving or relative(spec.target) or relative(spec.base)
	local head
	if spec.kind == "status" then
		local commit = run(root, { "rev-parse", "--verify", "--quiet", "HEAD" }, nil, true)
		head = commit and vim.trim(commit) or "unborn"
	elseif moving then
		head = revision(root, "HEAD")
	end
	local branch
	if contextual then
		local name = run(root, { "symbolic-ref", "-q", "--short", "HEAD" }, nil, true)
		branch = name and vim.trim(name) or ("detached:" .. (head or revision(root, "HEAD")))
	end
	local base, raw_base = head, head
	if spec.base ~= "HEAD" or not head then
		base, raw_base = revision(root, spec.base)
	end
	local target, raw_target = head, head
	if not moving then
		target, raw_target = revision(root, spec.target)
	end
	local left = base
	if spec.merge then
		left = M.merge_base(root, base, target)
	end
	return {
		base = spec.base,
		target = spec.target,
		kind = spec.kind,
		branch = branch,
		base_sha = base,
		target_sha = target,
		base_oid = raw_base,
		target_oid = raw_target,
		merge_base = spec.merge and left or nil,
		left = left,
		right = moving and spec.target or target,
	}
end

function M.key(repo, refs)
	return vim.fn.sha256(table.concat({ repo, refs.kind, refs.base, refs.target, refs.branch or "" }, "\n"))
end

local function check_path(path)
	if path == "" or path:find("[\r\n%z]") or path:match("^/") or ("/" .. path .. "/"):find("/../", 1, true) then
		error("Unsupported Git path: " .. vim.inspect(path), 0)
	end
end

local function worktree(root, path, limit, cache)
	local abs = root .. "/" .. path
	local stat, err, code = uv.fs_lstat(abs)
	if not stat then
		if code == "ENOENT" or code == "ENOTDIR" then
			return { id = "-" }
		end
		error(err, 0)
	end
	local parent = assert(uv.fs_realpath(vim.fs.dirname(abs)))
	if not vim.fs.relpath(assert(uv.fs_realpath(root)), parent) then
		error("Path outside worktree: " .. path, 0)
	end
	local stamp = { stat.ino, stat.mode, stat.size, stat.mtime, stat.ctime }
	if cache and cache[path] and vim.deep_equal(cache[path].stamp, stamp) then
		return cache[path].source
	end
	local bytes, mode
	if stat.type == "link" then
		bytes, mode = assert(uv.fs_readlink(abs)), "120000"
	elseif stat.type == "file" then
		if stat.size > limit then
			return { unavailable = "File exceeds max_file_bytes: " .. path }
		end
		local fd = assert(uv.fs_open(abs, "r", 0))
		local actual = uv.fs_fstat(fd)
		if not actual or actual.ino ~= stat.ino or actual.dev ~= stat.dev or actual.type ~= "file" then
			uv.fs_close(fd)
			error("File changed during review: " .. path, 0)
		end
		bytes, err = uv.fs_read(fd, stat.size, 0)
		uv.fs_close(fd)
		assert(bytes and #bytes == stat.size, err or "Incomplete read: " .. path)
		mode = bit.band(stat.mode, 73) == 0 and "100644" or "100755"
	else
		return { unavailable = "Not a regular file or symlink: " .. path }
	end
	local source = { id = mode .. ":" .. vim.fn.sha256(vim.base64.encode(bytes)), mode = mode, path = path }
	if cache then
		cache[path] = { stamp = stamp, source = source }
	end
	return source, bytes
end

-- Ask once per tree, not once per file. ls-tree also provides modes on Git
-- versions before 2.51, where cat-file lacks %(objectmode).
local function inspect_tree(root, rev, paths, limit)
	local index = rev == ":0"
	local args = index and { "--literal-pathspecs", "ls-files", "-s", "-z", "--" }
		or { "--literal-pathspecs", "ls-tree", "-z", "-l", "--full-tree", rev, "--" }
	local batch, size = vim.list_slice(args), 0
	local function flush()
		local output = run(root, batch)
		for row in output:gmatch("[^%z]+") do
			local meta, path = row:match("^(.-)\t(.*)$")
			local source = paths[path]
			if source then
				local mode, oid, length
				if index then
					mode, oid = meta:match("^(%d+) (%x+) 0$")
				else
					mode, oid, length = meta:match("^(%d+) blob (%x+)%s+(%d+)$")
				end
				if not oid or mode == "160000" then
					source.unavailable = "Not a Git blob: " .. path
				elseif length and tonumber(length) > limit then
					source.unavailable = "Git blob exceeds max_file_bytes: " .. path
				else
					source.oid, source.mode, source.size, source.id = oid, mode, tonumber(length), mode .. ":" .. oid
				end
			end
		end
		batch, size = vim.list_slice(args), 0
	end
	for path in pairs(paths) do
		batch[#batch + 1] = path
		size = size + #path + 1
		if size >= 24000 then
			flush()
		end
	end
	if size > 0 then
		flush()
	end
end

function M.inspect(root, refs, files, opts, cache)
	local trees, result = {}, {}
	local function lookup(rev, path)
		check_path(path)
		if rev == "WORKING" then
			return (worktree(root, path, opts.max_file_bytes, cache))
		end
		if rev == "unborn" then
			return { id = "-" }
		end
		trees[rev] = trees[rev] or {}
		trees[rev][path] = trees[rev][path] or { id = "-" }
		return trees[rev][path]
	end
	for _, file in ipairs(files) do
		local left, right = refs.left, refs.right
		if refs.kind == "status" then
			if file.group == "staged" then
				right = ":0"
			else
				left = ":0"
			end
		end
		local before = file.old_path or file.path
		local entry = { old = lookup(left, before), new = lookup(right, file.path) }
		if refs.merge_base then
			entry.upstream = lookup(refs.base_sha, before)
		end
		result[file.key] = entry
	end
	for rev, paths in pairs(trees) do
		inspect_tree(root, rev, paths, opts.max_file_bytes)
	end
	return result
end

function M.patch(root, refs, file)
	local args = {
		"--literal-pathspecs",
		"diff",
		"--no-ext-diff",
		"--no-textconv",
		"--no-color",
		"--find-renames",
		"--unified=3",
		refs.left,
		refs.target_sha,
		"--",
		file.path,
		file.old_path,
	}
	return run(root, args)
end

function M.read(root, source, limit)
	if source.unavailable then
		error(source.unavailable, 0)
	end
	if source.id == "-" then
		return ""
	end
	if source.oid then
		local size = source.size or tonumber(run(root, { "cat-file", "-s", source.oid }))
		if size > limit then
			error("Git blob exceeds max_file_bytes", 0)
		end
		return run(root, { "cat-file", "blob", source.oid })
	end
	local now, bytes = worktree(root, source.path, limit)
	if now.id ~= source.id then
		error("File changed. Refresh before continuing.", 0)
	end
	return bytes
end

return M
