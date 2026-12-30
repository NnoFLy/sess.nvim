local M = {}

function M.editing_window(tab)
    if tab.windows[tab.current] then
        return tab.current
    end
    local layout = tab.layout
    while layout[1] ~= "leaf" do
        layout = layout[2][1]
    end
    return layout[2]
end

return M
