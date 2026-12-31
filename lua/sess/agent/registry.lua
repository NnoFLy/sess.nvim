local M = {}

-- By default the agent ID is also its launcher. Nonempty lists override it.
local launchers = {
    agy = {},
    amp = {},
    claude = {},
    cline = {},
    codex = {},
    copilot = {},
    cursor = { "cursor-agent" }, -- `cursor` itself can launch the GUI editor.
    devin = {},
    droid = {},
    gemini = {},
    grok = {},
    hermes = {},
    kilo = {},
    kimi = {},
    kiro = {},
    letta = {},
    maki = {},
    muse = {},
    omp = {},
    opencode = {},
    pi = {},
    qodercli = {},
    qwen = {},
}

-- These identify running agents but are not trusted as fresh-launch commands.
local detection_aliases = {
    antigravity = "agy",
    ["claude-code"] = "claude",
    ["codex-cli"] = "codex",
    ["opencode-cli"] = "opencode",
    qoder = "qodercli",
}

local package_entries = {
    ["/node_modules/@google/gemini-cli/dist/index.js"] = "gemini",
    ["/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"] = "pi",
    ["/node_modules/@earendil-works/pi-coding-agent/dist/cli.js"] = "pi",
    ["/node_modules/@mariozechner/pi-coding-agent/dist/bundle/cli.js"] = "pi",
    ["/node_modules/@mariozechner/pi-coding-agent/dist/cli.js"] = "pi",
}

for _, target in ipairs({
    "aarch64-apple-darwin",
    "x86_64-apple-darwin",
    "aarch64-unknown-linux-musl",
    "x86_64-unknown-linux-musl",
    "aarch64-pc-windows-msvc",
    "x86_64-pc-windows-msvc",
}) do
    detection_aliases["codex-" .. target] = "codex"
end
for id, aliases in pairs(launchers) do
    for _, alias in ipairs(aliases) do
        detection_aliases[alias] = id
    end
end

local function configured_agent(basename)
    return require("sess.api.opts").agent_program(basename) ~= nil
end

function M.identify_token(value)
    local path = "/" .. value:gsub("\\", "/"):lower()
    for entry, id in pairs(package_entries) do
        if path:sub(-#entry) == entry then
            return id
        end
    end
    local command = path:match("([^/]+)$") or path
    if configured_agent(command) then
        return command
    end
    for _, extension in ipairs({ "%.cmd$", "%.exe$", "%.bat$", "%.js$", "%.mjs$", "%.cjs$" }) do
        command = command:gsub(extension, "")
    end
    return launchers[command] and command or detection_aliases[command]
end

function M.is_restartable(id)
    return type(id) == "string" and (launchers[id] ~= nil or configured_agent(id))
end

-- Only canonical registered IDs are accepted; never normalize a saved value as a process token.
function M.launcher_candidates(id)
    if not M.is_restartable(id) then
        return {}
    end
    local candidates = launchers[id]
    if candidates and #candidates > 0 and not configured_agent(id) then
        return vim.list_slice(candidates)
    end
    return { id }
end

return M
