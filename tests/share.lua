-- Only replace the external clients and the two UI prompts; Git and CodeDiff run normally.
return function(report, equal, errors)
	return function(provider, scenario)
		local github = provider == "github"
		local r = report()
		local url = "https://" .. r.repository .. (github and "/pull/7" or "/pulls/7")
		local pr = {
			state = "open",
			number = 7,
			html_url = url,
			merge_base = r.refs.left,
			head = { sha = r.refs.target_sha, ref = "topic" },
			base = { sha = r.refs.base_sha, ref = "main" },
		}
		local system, confirm, open = vim.system, vim.fn.confirm, vim.ui.open
		local confirmed, posted, opened
		vim.fn.confirm = function(prompt, buttons, default)
			assert(prompt:find(url, 1, true) and default == 2)
			equal(buttons, "&Draft\n&Cancel")
			confirmed = true
			return scenario == "cancel" and 2 or 1
		end
		vim.ui.open = function(uri)
			opened = uri
			return true
		end
		vim.system = function(cmd, opts, callback)
			if cmd[1] ~= "gh" and cmd[1] ~= "tea" then
				return system(cmd, opts, callback)
			end
			equal(cmd[1], github and "gh" or "tea")
			local args = table.concat(cmd, " ")
			local function reply(data, stderr)
				vim.schedule(function()
					callback({ code = 0, stdout = vim.json.encode(data), stderr = stderr or "" })
				end)
			end
			if cmd[2] == "login" then
				return reply({ { name = "other", url = "https://other" }, { name = "test", url = "https://host" } })
			end
			assert(args:find(github and "--hostname github.com" or "--login test", 1, true), args)
			if args:find("version", 1, true) then
				return reply({ version = scenario == "Drafts require Gitea" and "28.3.0" or "28.4.0" })
			end
			assert(args:find("repos/org/name/pulls", 1, true), args)
			if opts.stdin then
				assert(confirmed and not posted and not scenario, "Unexpected write")
				assert(args:find("/pulls/7/reviews", 1, true) and args:find("POST", 1, true))
				assert(args:find(github and "--input -" or "--data @-", 1, true))
				posted = vim.json.decode(opts.stdin)
				return reply({ state = "PENDING" })
			end
			assert(not args:find("POST", 1, true))
			if args:find("/reviews?", 1, true) then
				return reply(scenario == "pending review already exists" and { { state = "PENDING" } } or {})
			elseif args:find("/pulls/7", 1, true) then
				if scenario == "PR changed" then
					pr.head.sha = "moved"
				end
				return reply(pr)
			elseif scenario == "No open PR" then
				if github then
					pr.head.sha = "another commit"
				else
					pr.head.ref = "unrelated-branch-at-same-commit"
				end
			elseif scenario == "Multiple matching PRs" then
				return reply({ pr, pr })
			elseif not github and args:find("page=1$") then
				return reply({}, 'Link: <...>; rel="next"')
			end
			return reply({ pr })
		end
		vim.cmd("ReviewShare " .. provider)
		local done = vim.wait(4500, function()
			return opened or #errors > 0 or (scenario == "cancel" and confirmed)
		end, 15)
		vim.system, vim.fn.confirm, vim.ui.open = system, confirm, open
		assert(done, "Timed out sharing with " .. provider)
		if scenario then
			assert(not opened and not posted)
			if scenario ~= "cancel" then
				local err = table.remove(errors)
				assert(err:find(scenario, 1, true), err)
			end
		else
			assert(not errors[1], errors[1])
			equal(opened, url .. "/files")
			equal(posted.commit_id, r.refs.target_sha)
			return posted
		end
	end
end
