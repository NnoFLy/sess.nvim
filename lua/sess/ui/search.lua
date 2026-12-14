local path = require("sess.ui.path")

local M = {}

local allowed_fields = {
    name = true,
    cwd = true,
    mark = true,
    pinned = true,
    last = true,
    current = true,
    active = true,
    agent = true,
    status = true,
    info = true,
}

local sort_order = { "default", "recent", "pinned", "activity", "name" }
local sort_modes = {}
for _, mode in ipairs(sort_order) do
    sort_modes[mode] = true
end

local function text(value)
    return value == nil and "" or tostring(value)
end

local function lower(value)
    return text(value):lower()
end

local function add(values, value)
    value = text(value)
    if value ~= "" then
        values[#values + 1] = value
    end
end

local function session_values(session, options)
    options = options or {}
    local metadata = session and session.metadata or {}
    local fields = {
        name = { text(metadata.name or session and session.name) },
        cwd = { text(metadata.cwd or session and session.path) },
        mark = {},
        pinned = {},
        last = {},
        current = {},
        active = {},
        agent = {},
        status = {},
        info = {},
    }

    add(fields.mark, options.mark)
    if metadata.pinned then
        add(fields.pinned, "pinned")
        add(fields.status, "pinned")
    end
    if options.previous then
        add(fields.last, "last")
        add(fields.status, "last")
    end
    if options.current then
        add(fields.current, "current")
        add(fields.status, "current")
    elseif options.active then
        add(fields.active, "active")
        add(fields.status, "active")
    else
        add(fields.status, "inactive")
    end

    local activity = options.current and 1 or 5
    local agents = {}
    for _, agent in ipairs(options.agents or {}) do
        agents[#agents + 1] = {
            agent = table.concat({ text(agent.id), text(agent.name), text(agent.info) }, " "),
            status = agent.status or "unknown",
        }
        add(fields.agent, agent.id)
        add(fields.agent, agent.name)
        add(fields.agent, agent.info)
        add(fields.status, agent.status or "unknown")
        add(fields.info, agent.info)
        if not options.current then
            local status = lower(agent.status)
            local rank = status == "working" and 2
                or status == "blocked" and 3
                or status == "idle" and 4
                or 5
            activity = math.min(activity, rank)
        end
    end

    local values = {}
    for field, entries in pairs(fields) do
        values[field] = table.concat(entries, " ")
    end
    values._agents = agents
    values._activity = activity
    values._last_used_at = metadata.last_used_at or 0
    values._pinned = metadata.pinned == true
    values._id = session and session.id or ""
    return values
end

function M.allowed_fields()
    return vim.deepcopy(allowed_fields)
end

function M.sort_modes()
    return vim.deepcopy(sort_order)
end

function M.next_sort(mode)
    for index, current in ipairs(sort_order) do
        if current == mode then
            return sort_order[index % #sort_order + 1]
        end
    end
    return sort_order[1]
end

function M.validate(options)
    options = options or {}
    if options.fields ~= nil then
        if type(options.fields) ~= "table" then
            return false, "search.fields must be a list"
        end
        local seen = {}
        for index, field in ipairs(options.fields) do
            if type(field) ~= "string" or not allowed_fields[field] then
                return false,
                    "search.fields["
                        .. index
                        .. "] must be one of name, cwd, mark, pinned, last, current, active, agent, status, or info"
            end
            if seen[field] then
                return false, "search.fields must not contain duplicates"
            end
            seen[field] = true
        end
    end
    if options.filters ~= nil and type(options.filters) ~= "boolean" then
        return false, "search.filters must be a boolean"
    end
    if options.sort ~= nil and (type(options.sort) ~= "string" or not sort_modes[options.sort]) then
        return false, 'search.sort must be "default", "recent", "pinned", "activity", or "name"'
    end
    for _, key in ipairs({ "show_count", "show_sort" }) do
        if options[key] ~= nil and type(options[key]) ~= "boolean" then
            return false, "search." .. key .. " must be a boolean"
        end
    end
    if options.cycle_sort ~= nil then
        local value = options.cycle_sort
        local valid = value == false or value == true or (type(value) == "string" and value ~= "")
        if type(value) == "table" then
            if next(value) == nil then
                return false, "search.cycle_sort mappings must not be empty"
            end
            valid = true
            for mode, key in pairs(value) do
                if mode ~= "i" and mode ~= "n" then
                    return false, "search.cycle_sort keys must be i or n"
                end
                if key ~= false and (type(key) ~= "string" or key == "") then
                    return false, "search.cycle_sort mappings must be non-empty strings or false"
                end
            end
        end
        if not valid then
            return false, "search.cycle_sort must be a boolean, key, or mode mapping"
        end
    end
    return true
end

function M.fields_for_session(session, options)
    return session_values(session, options)
end

function M.ordinal(fields)
    local order = {
        "name",
        "cwd",
        "mark",
        "pinned",
        "last",
        "current",
        "active",
        "agent",
        "status",
        "info",
    }
    local values = {}
    for _, field in ipairs(order) do
        values[#values + 1] = text(fields[field])
    end
    return table.concat(values, " ")
end

local function configured_fields(options)
    local fields = options and options.fields
    if type(fields) ~= "table" or #fields == 0 then
        return {
            "name",
            "cwd",
            "mark",
            "pinned",
            "last",
            "current",
            "active",
            "agent",
            "status",
            "info",
        }
    end
    return fields
end

-- Parse only fields supported by this provider. Preserve unsupported tokens
-- as search text, and keep paths (including spaces) out of the filter grammar.
function M.parse(prompt, options, provider_fields)
    prompt = text(prompt)
    if options and options.filters == false or path.is_path(prompt) and not provider_fields then
        return {}, prompt
    end
    local filters, words = {}, {}
    for word in prompt:gmatch("%S+") do
        local label, query = word:match("^([%a_]+)=(.+)$")
        local field = label == "path" and "cwd" or label
        if not provider_fields and word:match("^@[a-z0-9]$") then
            label, field, query = "mark", "mark", word
        end
        if field and (provider_fields or allowed_fields)[field] then
            filters[#filters + 1] = { field = field, label = label, query = query }
        else
            words[#words + 1] = word
        end
    end
    return filters, #filters == 0 and prompt or table.concat(words, " ")
end

-- Keep status rendering independent from Telescope internals. A nil count is
-- intentional for lightweight pickers and means that no count is available.
function M.feedback(prompt, options, count)
    options = options or {}
    local parts = {}
    local filters = M.parse(prompt, options)
    for _, filter in ipairs(filters) do
        parts[#parts + 1] = filter.label .. "=" .. filter.query
    end
    if options.show_count ~= false and count ~= nil then
        parts[#parts + 1] = tostring(count) .. " matches"
    end
    if options.show_sort ~= false and options.sort and options.sort ~= "default" then
        parts[#parts + 1] = "sort:" .. options.sort
    end
    return #parts > 0 and table.concat(parts, "  ") or nil, filters
end

local function field_matches(fields, field, query)
    return lower(fields[field]):find(lower(query), 1, true) ~= nil
end

local session_status =
    { current = true, active = true, inactive = true, last = true, pinned = true }

local function same_agent_matches(fields, filters)
    local has_tool, has_agent_status = false, false
    local agent_filters = {}
    for _, filter in ipairs(filters) do
        if filter.field == "agent" then
            has_tool = true
            agent_filters[#agent_filters + 1] = filter
        elseif filter.field == "status" and not session_status[lower(filter.query)] then
            has_agent_status = true
            agent_filters[#agent_filters + 1] = filter
        end
    end
    if not has_tool or not has_agent_status then
        return true
    end
    for _, agent in ipairs(fields._agents or {}) do
        local matches = true
        for _, filter in ipairs(agent_filters) do
            if not field_matches(agent, filter.field, filter.query) then
                matches = false
                break
            end
        end
        if matches then
            return true
        end
    end
    return false
end

local function fuzzy_matches(value, query)
    value = lower(value)
    local start = 1
    for _, character in ipairs(vim.fn.split(query, "\\zs")) do
        local _, finish = value:find(character, start, true)
        if not finish then
            return false
        end
        start = finish + 1
    end
    return true
end

local function plain_matches(fields, query, options)
    query = lower(query)
    for _, field in ipairs(configured_fields(options)) do
        if field_matches(fields, field, query) or fuzzy_matches(fields[field], query) then
            return true
        end
    end
    return false
end

local function entry_fields(entry)
    return entry and entry.search_fields
        or entry and entry.value and entry.value.search_fields
        or {}
end

local function unescape(value)
    return path.unescape(text(value))
end

local function path_prompt(value)
    value = unescape(value)
    return value:match("^~/") ~= nil
        or value:match("^/") ~= nil
        or value:match("^%./") ~= nil
        or value:match("^%.%./") ~= nil
end

-- Directory enumeration performs the authoritative prefix match. Running the
-- normal fuzzy sorter on the same prompt makes aliases such as ./ and ~/ look
-- like ordinary search text, which can hide valid siblings and reorder them.
local function directory_score(prompt, entry)
    local value = entry and entry.value
    if not value or value.directory ~= true or not path_prompt(prompt) then
        return nil
    end

    local typed = unescape(prompt)
    local candidate = unescape(value.prompt)
    if candidate:sub(1, #typed) == typed then
        return 0
    end
    -- Telescope path mode enumerates fuzzy basename matches as well as exact
    -- prefixes. Keep those rows eligible while preserving prefix priority.
    return fuzzy_matches(candidate, typed) and 1 or -1
end

local function base_score(base, prompt, entry)
    if not base then
        return 1
    end
    local scorer = base.scoring_function or base.score
    if type(scorer) ~= "function" then
        return 1
    end

    -- Telescope calls scoring_function as (sorter, prompt, ordinal, entry).
    -- Keep the complete ordinal available to the configured sorter. Small
    -- custom sorters using (prompt, entry) are supported without invoking them
    -- twice, since scoring functions may have observable side effects.
    local ordinal = entry and entry.ordinal or ""
    local parameters = debug.getinfo(scorer, "u")
    local parameter_count = parameters and parameters.nparams or 0
    local ok, score
    if parameter_count >= 4 then
        ok, score = pcall(scorer, base, prompt, ordinal, entry)
    elseif parameter_count == 3 then
        ok, score = pcall(scorer, base, prompt, ordinal)
    else
        ok, score = pcall(scorer, prompt, entry)
    end
    if not ok or type(score) ~= "number" then
        return 1
    end
    return score
end

local function rank_penalty(fields, query)
    query = lower(query)
    if query == "" then
        return 0
    end

    local name = lower(fields.name)
    local mark = lower(fields.mark)
    if name == query then
        return 0
    elseif name:sub(1, #query) == query then
        return 10
    elseif name:find(query, 1, true) then
        -- A name match must beat a path match even when the name contains the
        -- query instead of starting with it. Telescope's base sorter scores
        -- the combined ordinal and can otherwise prefer a path match.
        return 20
    elseif fuzzy_matches(name, query) then
        return 30
    elseif mark == query then
        return 40
    elseif mark:sub(1, #query) == query then
        return 50
    end
    return 1000
end

function M.new_sorter(base, options)
    options = options or {}
    local sorter = {}
    for key, value in pairs(base or {}) do
        sorter[key] = value
    end
    -- Telescope sorters expose lifecycle methods through their metatable.
    -- Copying fields alone leaves picker:find() unable to call _init/_destroy,
    -- which is especially visible when opening the active picker.
    local metatable = getmetatable(base)
    if metatable then
        setmetatable(sorter, metatable)
    end
    sorter._sess_search_sorter = true
    sorter.scoring_function = function(first, second, third, fourth)
        local prompt, entry
        if type(first) == "table" then
            -- Telescope's scoring_function receives the sorter as its first
            -- argument, followed by the prompt, ordinal, and entry.
            prompt, entry = second, fourth
        else
            -- Keep direct calls useful for integrations and unit tests.
            prompt, entry = first, second
        end
        local directory_result = directory_score(prompt, entry)
        if directory_result ~= nil then
            return directory_result
        end

        local fields = entry_fields(entry)
        local provider = entry and entry.provider_fields
        if provider then
            local filters, query = M.parse(prompt, nil, provider)
            for _, filter in ipairs(filters) do
                if not field_matches(fields, filter.field, filter.query) then
                    return -1
                end
            end
            local ordinal = lower(entry.ordinal)
            query = lower(query)
            for word in query:gmatch("%S+") do
                if not ordinal:find(word, 1, true) and not fuzzy_matches(ordinal, word) then
                    return -1
                end
            end
            return rank_penalty(fields, query)
        end
        local filters, query = M.parse(prompt, options)
        if not same_agent_matches(fields, filters) then
            return -1
        end
        for _, filter in ipairs(filters) do
            if not field_matches(fields, filter.field, filter.query) then
                return -1
            end
        end
        for word in query:gmatch("%S+") do
            if not plain_matches(fields, word, options) then
                return -1
            end
        end
        local score = query == "" and 0 or base_score(base, query, entry)
        if score < 0 then
            return -1
        end
        return score + rank_penalty(fields, query)
    end
    return sorter
end

local function session_rank(session)
    local fields = session.search_fields or {}
    return fields._activity or 5
end

local function recent_value(session)
    local value = session.search_fields and session.search_fields._last_used_at
        or session.metadata and session.metadata.last_used_at
        or 0
    return tonumber(value) or 0
end

function M.sort_results(results, mode)
    mode = sort_modes[mode] and mode or "default"
    if mode == "default" then
        return results
    end
    local indexed = {}
    for index, result in ipairs(results or {}) do
        indexed[index] = { value = result, index = index }
    end
    table.sort(indexed, function(left, right)
        local a, b = left.value, right.value
        if mode == "name" then
            local an = lower(a.metadata and a.metadata.name or a.name)
            local bn = lower(b.metadata and b.metadata.name or b.name)
            if an ~= bn then
                return an < bn
            end
        elseif mode == "activity" then
            local ar = session_rank(a)
            local br = session_rank(b)
            if ar ~= br then
                return ar < br
            end
        elseif mode == "pinned" then
            local ap = a.metadata and a.metadata.pinned == true
            local bp = b.metadata and b.metadata.pinned == true
            if ap ~= bp then
                return ap
            end
        end
        if mode == "recent" or mode == "pinned" then
            local ar, br = recent_value(a), recent_value(b)
            if ar ~= br then
                return ar > br
            end
        end
        return left.index < right.index
    end)
    local sorted = {}
    for index, item in ipairs(indexed) do
        sorted[index] = item.value
    end
    return sorted
end

function M.sort_sessions(sessions, mode, options_for)
    local decorated = {}
    for index, session in ipairs(sessions or {}) do
        -- Sorting only adds a temporary top-level field. Reusing nested
        -- metadata avoids copying every active session on every poll.
        local value = {}
        for key, child in pairs(session) do
            value[key] = child
        end
        value.search_fields = session_values(session, options_for and options_for(session) or {})
        decorated[index] = value
    end
    local sorted = M.sort_results(decorated, mode)
    for _, session in ipairs(sorted) do
        session.search_fields = nil
    end
    return sorted
end

return M
