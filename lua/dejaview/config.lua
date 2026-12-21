local M = {}
local defaults = {
	auto_refresh = true,
	advance = true,
	context = 3,
	max_file_bytes = 8 * 1024 * 1024,
	signs = {
		unseen = { "○", "Comment" },
		reviewed = { "✓", "DiagnosticOk" },
		changed = { "↻", "DiagnosticWarn" },
		upstream = { "↑", "DiagnosticInfo" },
		both = { "↕", "DiagnosticWarn" },
	},
	types = {
		fix = { label = "Fix", hl = "DiagnosticError", description = "Must fix before merge." },
		suggestion = { label = "Suggestion", hl = "DiagnosticHint", description = "Consider this improvement." },
		question = { label = "Question", hl = "DiagnosticInfo", description = "Answer before making changes." },
		nit = { label = "Nit", hl = "DiagnosticWarn", description = "Optional polish." },
		praise = { label = "Praise", hl = "DiagnosticOk", description = "Positive feedback, no action required." },
	},
	keys = {
		toggle = "<localleader>rr",
		hide = "<localleader>rh",
		next = "]r",
		prev = "[r",
		since = "<localleader>rs",
		comment = "<localleader>rc",
		comments = "<localleader>rl",
		resolve = "<localleader>rx",
		edit = "<localleader>re",
		delete = "<localleader>rd",
		export = "<localleader>ry",
		share = false,
		refresh = "<localleader>ru",
		submit = "<C-s>",
		cancel = "q",
	},
	export = { format = "markdown", include_resolved = false, copy_path = true, formats = {} },
}

function M.build(opts)
	local config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
	for _, name in ipairs({ "context", "max_file_bytes" }) do
		local n = config[name]
		assert(type(n) == "number" and n >= 0 and n % 1 == 0, "Invalid " .. name)
	end
	for id, item in pairs(config.types) do
		if item == false then
			config.types[id] = nil
		else
			assert(type(id) == "string" and id:match("^[%w_-]+$") and type(item) == "table", "Invalid comment type")
			item.label, item.hl, item.description = item.label or id, item.hl or "Comment", item.description or ""
		end
	end
	assert(next(config.types), "At least one comment type is required")
	return config
end

return M
