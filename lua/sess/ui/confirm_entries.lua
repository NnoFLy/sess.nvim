local page_size = 10

local function listing(lines, entries, first, last)
    for i = first, last do
        lines[#lines + 1] = entries[i]
    end
    return table.concat(lines, "\n")
end

local function review(title, entries)
    local first = 1
    while true do
        local last = math.min(first + page_size - 1, #entries)
        local buttons = { "&Back to decision" }
        local steps = {}
        if last < #entries then
            buttons[#buttons + 1] = "&Next"
            steps[#buttons] = page_size
        end
        if first > 1 then
            buttons[#buttons + 1] = "&Previous"
            steps[#buttons] = -page_size
        end
        local heading = ("%s (%d–%d of %d)"):format(title, first, last, #entries)
        local choice = vim.fn.confirm(
            listing({ heading }, entries, first, last),
            table.concat(buttons, "\n"),
            1
        )
        if not steps[choice] then
            return
        end
        first = first + steps[choice]
    end
end

-- Review contains only navigation. Leaving it always prompts for a fresh decision.
return function(message, title, entries, buttons, cancel)
    local last = math.min(page_size, #entries)
    local preview = listing({ message, title }, entries, 1, last)
    local review_choice
    if last < #entries then
        preview = preview .. ("\n… and %d more"):format(#entries - last)
        buttons = buttons .. "\n&Review all"
        review_choice = cancel + 1
    end

    while true do
        local choice = vim.fn.confirm(preview, buttons, cancel)
        if not review_choice or choice ~= review_choice then
            return choice
        end
        review(title, entries)
    end
end
