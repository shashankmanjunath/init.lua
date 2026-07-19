return {
  "jalvesaq/zotcite",
  dependencies = {
    "nvim-telescope/telescope.nvim",
  },
  lazy = false,
  keys = {
    { "<leader>zc", "<cmd>Zseek<CR>", desc = "Toggle zotero search" },
  },
  config = function()
    require("zotcite").setup({
      filetypes = {
        "pandoc",
        "rmd",
        "vimwiki",
        "latex",
      },
    })
  end,
}
