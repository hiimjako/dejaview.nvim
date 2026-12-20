local M = {}
local uv = vim.uv
local dir = vim.fn.stdpath("state") .. "/dejaview"

local function mkdir(path)
	vim.fn.mkdir(path, "p", 448)
	local stat = uv.fs_lstat(path)
	assert(stat and stat.type == "directory", "Invalid review directory: " .. path)
end

local function read(path)
	local stat, err, code = uv.fs_lstat(path)
	if code == "ENOENT" then
		return nil
	end
	assert(stat and stat.type == "file", err or "Invalid review file: " .. path)
	local fd = assert(uv.fs_open(path, "r", 0))
	local data, failure = uv.fs_read(fd, stat.size, 0)
	uv.fs_close(fd)
	assert(data and #data == stat.size, failure or "Incomplete read: " .. path)
	return data
end

local function write(path, data, exclusive)
	local fd, tmp = uv.fs_mkstemp(path .. ".XXXXXX")
	assert(fd, tmp)
	local size, err = uv.fs_write(fd, data, 0)
	local closed, close_err = uv.fs_close(fd)
	if size == #data and closed then
		local ok
		if exclusive then
			ok, err = uv.fs_link(tmp, path)
			uv.fs_unlink(tmp)
		else
			ok, err = uv.fs_rename(tmp, path)
		end
		if ok then
			return path
		end
	end
	uv.fs_unlink(tmp)
	error(err or close_err or "Incomplete write: " .. path, 0)
end

-- All mutations, including cleanup, share a short non-yielding critical section.
local function locked(fn)
	mkdir(dir)
	local lock = dir .. "/.lock"
	local acquired, err = uv.fs_mkdir(lock, 448)
	if not acquired then
		error("Review store busy; retry or check for a stale lock: " .. err, 0)
	end
	local ok, result = pcall(fn)
	assert(uv.fs_rmdir(lock))
	if not ok then
		error(result, 0)
	end
	return result
end

local function path(id)
	assert(id:match("^%x+$"))
	return dir .. "/" .. id .. ".mpack"
end

function M.load(id)
	local raw = read(path(id))
	if not raw then
		return { version = 1, marks = {}, comments = {} }
	end
	local ok, state = pcall(vim.mpack.decode, raw)
	if
		not (
			ok
			and type(state) == "table"
			and state.version == 1
			and type(state.marks) == "table"
			and type(state.comments) == "table"
		)
	then
		error("Unreadable or incompatible review; refusing to overwrite " .. path(id), 0)
	end
	return state
end

local function blob(id)
	assert(#id == 64 and id:match("^%x+$"))
	return dir .. "/" .. id .. ".snapshot"
end

function M.snapshot(id)
	return assert(read(blob(id)), "Missing review snapshot")
end

local function check_revision(session)
	if M.load(session.id).revision ~= session.state.revision then
		error("Review changed in another session. Refresh and retry.", 0)
	end
end

function M.save(session, state, snapshots)
	locked(function()
		check_revision(session)
		for id, bytes in pairs(snapshots or {}) do
			local file = blob(id)
			if not uv.fs_lstat(file) then
				write(file, bytes)
			end
		end
		state.revision = vim.fn.sha256(tostring(uv.hrtime()) .. ":" .. uv.os_getpid())
		state.repository, state.refs = session.repository, session.refs
		write(path(session.id), vim.mpack.encode(state))
	end)
	session.state = state
end

function M.export(session, ext, body, destination, force)
	assert(ext:match("^%w+$") and type(body) == "string", "Invalid exporter result")
	return locked(function()
		check_revision(session)
		if destination then
			local target = vim.fn.fnamemodify(destination, ":p")
			local parent = assert(uv.fs_realpath(vim.fs.dirname(target)))
			assert(
				not vim.fs.relpath(assert(uv.fs_realpath(dir)), parent),
				"Choose a destination outside the review store"
			)
			return write(target, body, not force)
		end
		return write(dir .. "/" .. session.id .. ".export." .. ext, body)
	end)
end

function M.clean()
	return locked(function()
		local count = 0
		-- Only unlink files owned by the plugin. Never recurse or follow symlinks.
		for name in vim.fs.dir(dir) do
			local id, suffix = name:match("^(%x+)%.(.+)$")
			if id and #id == 64 and (suffix == "mpack" or suffix == "snapshot" or suffix:match("^export%.%w+$")) then
				assert(uv.fs_unlink(dir .. "/" .. name))
				count = count + 1
			end
		end
		return count
	end)
end

return M
