local git = require("dejaview.git")
local review = require("dejaview.review")
local store = require("dejaview.store")
local ui = require("dejaview.ui")
local M = {}

local function request(cmd, body)
	local result = coroutine.yield({
		cmd = cmd,
		opts = { stdin = body and vim.json.encode(body), timeout = 20000, env = { GH_PROMPT_DISABLED = "1" } },
	})
	-- CLI diagnostics may contain credentials, server responses or the review itself.
	local ok, data = pcall(vim.json.decode, result.stdout or "")
	if result.code ~= 0 or not ok or type(data) ~= "table" then
		if body then
			error("Draft creation not confirmed. Check the PR before retrying.", 0)
		end
		error(cmd[1] .. " lookup failed. Check CLI login, repository access and connectivity.", 0)
	end
	return data, (result.stderr or ""):find('rel="next"', 1, true) ~= nil
end

local function client(provider, host)
	if provider == "github" then
		assert(host == "github.com", "GitHub requires a github.com origin")
		return function(path, body)
			local cmd = { "gh", "api", "--hostname", host, path }
			if body then
				vim.list_extend(cmd, { "--method", "POST", "--input", "-" })
			end
			local data = request(cmd, body)
			return data, #data == 50
		end
	end

	-- Do not fall back to tea's default account for an unrelated origin.
	local login
	for _, account in ipairs(request({ "tea", "login", "list", "--output", "json" })) do
		if account.url:gsub("/+$", ""):lower() == "https://" .. host then
			assert(not login, "Multiple tea logins for " .. host)
			login = account.name
		end
	end
	assert(login, "Configure a tea login for https://" .. host)
	local function api(path, body)
		local cmd = { "tea", "api", "--login", login, "--include" }
		if body then
			vim.list_extend(cmd, { "--method", "POST", "--data", "@-" })
		end
		cmd[#cmd + 1] = path
		return request(cmd, body)
	end
	-- Earlier Gitea versions notified participants even on PENDING (go-gitea/gitea#40260).
	local version = api("version").version
	assert(version:match("^%d+%.%d+%.%d+$") and vim.version.ge(version, "28.4.0"), "Drafts require Gitea 28.4.0+")
	return api
end

local function each(api, path, visit)
	for page = 1, 100 do
		local rows, more = api(path .. "per_page=50&limit=50&page=" .. page)
		assert(vim.islist(rows), "Unexpected pull request API response")
		for _, row in ipairs(rows) do
			visit(row)
		end
		if not more then
			return
		end
	end
	error("Too many pages to safely identify the review", 0)
end

-- A context line selected in the left pane belongs to RIGHT on GitHub.
-- Never stretch one range across two hunks, sides or non-contiguous lines.
local function position(patch, c, loc)
	local old, new, side, first
	for line in patch:gmatch("[^\n]+") do
		local mark = line:sub(1, 1)
		if mark == "@" then
			local a, b = line:match("^@@ %-(%d+),?%d* %+(%d+),?%d* @@")
			old, new, first = tonumber(a), tonumber(b), nil
		elseif old and (mark == " " or mark == "+" or mark == "-") then
			local n = c.side == "old" and old or new
			local on_side = mark == " " or mark == (c.side == "old" and "-" or "+")
			if on_side and n >= loc.first and n <= loc.last then
				local dest = mark == "-" and "old" or "new"
				local at = mark == "-" and old or new
				if n == loc.first then
					side, first = dest, at
				end
				assert(first and side == dest and at - first == n - loc.first, "Split the comment range on " .. c.path)
				if n == loc.last then
					return side, first, at
				end
			end
			old = old + (mark == "+" and 0 or 1)
			new = new + (mark == "-" and 0 or 1)
		end
	end
	error("Outside the PR diff: " .. c.path .. ":" .. loc.first, 0)
end

local function committed_patch(s, file)
	local refs = s.refs
	if refs.right == "WORKING" then
		local committed = { left = refs.left, right = refs.target_sha }
		local blob = git.inspect(s.root, committed, { file }, s.opts)[file.key].new
		local saved = s.versions[file.key].new
		local function read(source)
			return git.read(s.root, source, s.opts.max_file_bytes)
		end
		assert(blob.mode == saved.mode and read(blob) == read(saved), "Uncommitted changes: " .. file.path)
	end
	local patch = git.patch(s.root, refs, file)
	assert(not patch:find("\ndiff --git ", 1, true), "Ambiguous rename: " .. file.path)
	return patch
end

local function payload(s, github)
	local refs = s.refs
	assert(
		refs.kind ~= "status" and refs.right ~= ":0" and refs.left ~= refs.target_sha,
		"Open the PR diff, e.g. :CodeDiff origin/main...HEAD"
	)
	if not refs.merge_base then
		assert(git.merge_base(s.root, refs.base_sha, refs.target_sha) == refs.left, "Use the PR merge base (A...B)")
	end
	local comments = {}
	local patches, lineage = {}, { [refs.target_sha] = true }
	for _, c in ipairs(review.comments(s)) do
		if not c.resolved then
			local loc =
				assert(s.locations[c.id], "Outdated comment on " .. c.path .. "; resolve it or share with an agent")
			local before = c.refs.target_sha
			if not lineage[before] then
				assert(
					git.is_ancestor(s.root, before, refs.target_sha),
					"History changed; recreate comment on " .. c.path
				)
				lineage[before] = true
			end
			local file = s.by_key[c.key]
			patches[c.key] = patches[c.key] or committed_patch(s, file)
			local side, first, last = position(patches[c.key], c, loc)
			local kind = s.opts.types[c.type]
			local label = kind and kind.label or c.type
			local item = { path = file.path, body = "**" .. label .. ":** " .. c.text }
			if github then
				item.side, item.line = side == "old" and "LEFT" or "RIGHT", last
				if first ~= last then
					item.start_side, item.start_line = item.side, first
				end
			else
				item[side .. "_position"] = last
				if first ~= last then
					item.body = ("Lines %d–%d · %s"):format(first, last, item.body)
				end
			end
			comments[#comments + 1] = item
		end
	end
	assert(#comments > 0, "No unresolved comments to share")
	-- GitHub requires the event to be omitted, not set to COMMENT.
	local body = { commit_id = refs.target_sha, comments = comments }
	if not github then
		body.event = "PENDING"
	end
	return body
end

function M.draft(provider, s, validate)
	local host, repo = s.repository:match("^([%w.-]+:?%d*)/([%w_.-]+/[%w_.-]+)$")
	assert(host and not repo:find("..", 1, true), "Expected a hosted owner/repository origin")
	local github = provider == "github"
	local body = payload(s, github)
	git.check_origin(s.root, s.repository)
	local base_branch = git.branch(s.root, s.refs.base)
	local head_branch = git.branch(s.root, s.refs.target == "WORKING" and "HEAD" or s.refs.target)
	validate()
	local api = client(provider, host)
	local base = "repos/" .. repo .. "/pulls"
	local function matches(pr)
		return pr.state == "open"
			and pr.head.sha == s.refs.target_sha
			and pr.base.sha == s.refs.base_sha
			and (not base_branch or pr.base.ref == base_branch)
			and (not head_branch or pr.head.ref == head_branch)
			and (github or pr.merge_base == s.refs.left)
	end
	local found
	each(api, base .. "?state=open&", function(pr)
		if matches(pr) then
			assert(not found, "Multiple matching PRs; no draft created")
			found = pr
		end
	end)
	assert(found, "No open PR matches the reviewed commits. Check the refs or use :ReviewShare agent")
	local number = assert(tonumber(found.number))
	local url = "https://" .. s.repository .. (github and "/pull/" or "/pulls/") .. number
	local endpoint = base .. "/" .. number
	local function check(pr)
		assert(
			matches(pr)
				and pr.html_url:lower() == url:lower()
				and pr.base.ref == found.base.ref
				and pr.head.ref == found.head.ref,
			"PR changed or belongs to another repository"
		)
		validate()
		store.check_revision(s)
	end
	check(found)
	local prompt = ("Create a pending review on %s?\n%s → %s · %s · %d inline comments\nNothing will be submitted."):format(
		url,
		found.head.ref,
		found.base.ref,
		s.refs.target_sha:sub(1, 12),
		#body.comments
	)
	if vim.fn.confirm(prompt, "&Draft\n&Cancel", 2) ~= 1 then
		return
	end
	each(api, endpoint .. "/reviews?", function(existing)
		assert(existing.state ~= "PENDING", "A pending review already exists. Check " .. url)
	end)
	git.check_origin(s.root, s.repository)
	check(api(endpoint))
	local draft = api(endpoint .. "/reviews", body)
	assert(draft.state == "PENDING", "Unexpected review state. Check " .. url .. " before retrying")
	ui.notify("Pending review created: " .. url)
	local opened, err = vim.ui.open(url .. "/files")
	if not opened then
		ui.notify("Could not open browser: " .. tostring(err), vim.log.levels.WARN)
	end
end

return M
