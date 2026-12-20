local M = { extension = "md" }

local function fence(text)
	local count = 2
	for ticks in text:gmatch("`+") do
		count = math.max(count, #ticks)
	end
	return string.rep("`", count + 1)
end

local function code(text)
	if not text:find("`", 1, true) then
		return "`" .. text .. "`"
	end
	local marker = fence(text)
	return marker .. " " .. text .. " " .. marker
end

function M.render(report)
	local r = report.refs
	local out = {
		"# Code review",
		"",
		"- Repository: " .. code(report.repository),
		"- Base: " .. code(r.base) .. " at " .. code(r.base_sha),
		"- Target: " .. code(r.target) .. " at " .. code(r.target_sha),
	}
	local function add(line)
		out[#out + 1] = line
	end
	if r.branch then
		add("- Checkout: " .. code(r.branch))
	end
	if r.merge_base then
		add("- Merge base: " .. code(r.merge_base))
	end
	if r.right == "WORKING" or r.right == ":0" then
		add("- Includes local changes not represented by the target SHA.")
	end
	local reviewed = 0
	for _, f in ipairs(report.files) do
		if f.status == "reviewed" then
			reviewed = reviewed + 1
		end
	end
	add(("- Reviewed files: %d/%d"):format(reviewed, #report.files))
	add("")
	for _, key in ipairs(vim.fn.sort(vim.tbl_keys(report.types))) do
		local kind = report.types[key]
		add("- **" .. kind.label:upper() .. "**: " .. (kind.description or ""))
	end
	if #report.comments == 0 then
		add("No matching comments.")
	end
	for i, c in ipairs(report.comments) do
		local a = c.location or c.anchor
		local range = tostring(a.first) .. (a.first == a.last and "" or "-" .. a.last)
		local state = (c.resolved and " [RESOLVED]" or "") .. (c.outdated and " [OUTDATED]" or "")
		add("")
		add(
			("## %d. [%s]%s %s (%s%s)"):format(
				i,
				report.types[c.type].label:upper(),
				state,
				code(c.path .. ":" .. range),
				c.side,
				r.kind == "status" and ", " .. c.group or ""
			)
		)
		add("")
		if c.outdated then
			add("Original context only; verify before applying. Recorded against " .. code(c.source) .. ".")
			add("")
		end
		add(c.text)
		add("")
		local snippet = {}
		for j, text in ipairs(a.lines) do
			local n = a.start + j - 1
			snippet[j] = ("%s %4d | %s"):format(n >= a.first and n <= a.last and ">" or " ", n, text)
		end
		local block = table.concat(snippet, "\n")
		local marker = fence(block)
		add(marker .. "text")
		add(block)
		add(marker)
	end
	return table.concat(out, "\n") .. "\n"
end

return M
