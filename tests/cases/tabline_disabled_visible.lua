vim.o.tabline = "existing custom tabline"
vim.o.showtabline = 2
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    tabline = { enabled = false },
}))
fixture.equal(
    { enabled = false, show_agent_status = false, status_style = "full" },
    require("sess.api.opts").get().tabline
)
fixture.equal("existing custom tabline", vim.o.tabline)
fixture.equal(2, vim.o.showtabline)
