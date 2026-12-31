assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    agent_programs = { ["custom-agent.exe"] = "CustomApp" },
}))

local process = require("sess.agent.process_probe")
local registry = require("sess.agent.registry")

for _, id in ipairs({
    "agy",
    "amp",
    "claude",
    "cline",
    "codex",
    "copilot",
    "cursor",
    "devin",
    "droid",
    "gemini",
    "grok",
    "hermes",
    "kilo",
    "kimi",
    "kiro",
    "letta",
    "maki",
    "muse",
    "omp",
    "opencode",
    "pi",
    "qodercli",
    "qwen",
    "custom-agent.exe",
}) do
    fixture.equal(id, process.identify("/opt/bin/" .. id))
    fixture.equal(true, registry.is_restartable(id))
    fixture.equal(id == "cursor" and { "cursor-agent" } or { id }, registry.launcher_candidates(id))
end

local function assert_not_restartable(value)
    fixture.equal(false, registry.is_restartable(value))
    fixture.equal({}, registry.launcher_candidates(value))
end

for _, case in ipairs({
    { "antigravity", "agy" },
    { "claude-code", "claude" },
    { "codex-cli", "codex" },
    { "codex-x86_64-unknown-linux-musl", "codex" },
    { "cursor-agent", "cursor" },
    { "opencode-cli", "opencode" },
    { "qoder", "qodercli" },
    { "C:\\tools\\CODEX-CLI.EXE", "codex" },
    { "/opt/node_modules/@google/gemini-cli/dist/index.js", "gemini" },
    { "/opt/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js", "pi" },
}) do
    fixture.equal(case[2], process.command_agent({ "env", case[1] }))
    assert_not_restartable(case[1])
end

for _, value in ipairs({
    false,
    1,
    {},
    "",
    "sh",
    "CUSTOM-AGENT.EXE",
    "CustomApp",
    "customapp",
    "/tmp/custom-agent.exe",
    "../codex",
    "codex --resume",
    "codex\0",
    "codex.js",
    "cli.js",
}) do
    assert_not_restartable(value)
end
assert_not_restartable(nil)
