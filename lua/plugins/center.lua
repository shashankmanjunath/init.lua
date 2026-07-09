return {
	"shortcuts/no-neck-pain.nvim",
	version = "*",
	config = function()
		local center = require("no-neck-pain")

		center.setup({
			width = 150,
		})

		-- Center current buffer
		vim.keymap.set("n", "<leader>nc", "<cmd>NoNeckPain<CR>")
	end,
}
