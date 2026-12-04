return {
	"Julian/lean.nvim",
	event = { "BufReadPre *.lean", "BufNewFile *.lean" },
	dependencies = {
		"nvim-lua/plenary.nvim",
		"neovim/nvim-lspconfig",
		"hrsh7th/cmp-nvim-lsp",
		"nvim-telescope/telescope.nvim",
		"L3MON4D3/LuaSnip",
	},
	init = function()
		---@type lean.Config
		vim.g.lean_config = {
			mappings = true,
		}
	end,
	config = function()
		vim.lsp.config("leanls", {
			capabilities = require("cmp_nvim_lsp").default_capabilities(),
		})
		require("luasnip.loaders.from_vscode").lazy_load()

		-- Replace default <LocalLeader>r with <LocalLeader>R so <leader>r stays bound to Telescope find_files
		for _, mapping in ipairs(require("lean").mappings) do
			if mapping[1] == "<LocalLeader>r" then
				mapping[1] = "<LocalLeader>R"
				break
			end
		end
	end,
}
