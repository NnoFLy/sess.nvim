require("sess.ui.command").setup()

vim.api.nvim_create_user_command("SessPickerResume", function()
    local actions = package.loaded["telescope._extensions.sess.actions"]
    if actions then
        actions.resume()
    else
        require("sess.log").info("No failed Sess picker search to resume")
    end
end, { desc = "Resume a failed Sess picker search" })
