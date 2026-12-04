-- return {
--   "OXY2DEV/markview.nvim",
--   lazy = false,
--
--   -- Completion for `blink.cmp`
--   -- dependencies = { "saghen/blink.cmp" },
-- }
return {
	"iamcco/markdown-preview.nvim",
	cmd = { "MarkdownPreviewToggle", "MarkdownPreview", "MarkdownPreviewStop" },
	build = "cd app && yarn install",
	init = function()
		vim.g.mkdp_filetypes = { "markdown" }
	end,
	ft = { "markdown" },
	lazy = false,
}
-- return {}
