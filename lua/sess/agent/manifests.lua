-- Built-in screen manifests are intentionally data-only. The matcher validates
-- this shape before using it, so a bad record cannot execute Lua code.
local idle_input = {
    id = "idle-input",
    state = "idle",
    priority = 5,
    region = "last_non_empty",
    any = {
        { regex = "^%s*❯[ \t]" },
        { regex = "^%s*›[ \t]" },
    },
    evidence = false,
}

local function with_footer(prompt, footer)
    return {
        { regex = prompt .. "$" },
        { regex = prompt .. "\n[ \t]*" .. footer .. "[^\n]*$" },
    }
end

local function progress_line(pattern)
    -- The frontier matches after a newline or at the start of the region.
    return { regex = "%f[^\n%z][ \t]*" .. pattern }
end

-- The first block of UTF-8 braille patterns contains the progress spinners.
local spinner = "\226\160[\128-\191][ \t]*"
local common_working = {
    progress_line("working%.%.%."),
    progress_line("esc to interrupt"),
    progress_line("press esc to interrupt"),
    progress_line("──[ \t]*working[ \t]*──"),
    progress_line(spinner .. "working"),
    progress_line("──[ \t]*" .. spinner .. "working"),
}

local compatibility_rules = {
    {
        id = "approval",
        state = "blocked",
        priority = 100,
        region = "current_prompt",
        any = {
            { contains = "action required" },
            { contains = "allow command?" },
            { contains = "do you want to proceed" },
            { contains = "do you want to allow" },
            { contains = "would you like to proceed" },
            { contains = "would you like to run this command" },
            { contains = "esc to cancel" },
            { contains = "enter to confirm" },
            { contains = "enter to select" },
            { contains = "[y/n]" },
            { contains = "waiting for permission" },
        },
    },
    {
        id = "working",
        state = "working",
        priority = 50,
        region = "bottom_non_empty",
        any = common_working,
    },
    {
        id = "idle-prompt",
        state = "idle",
        priority = 10,
        region = "current_prompt",
        any = {
            { contains = "❯" },
            { contains = "›" },
        },
    },
    idle_input,
}

local codex_footer = "[ \t]+gpt%-[a-z0-9._-]+[^\n]- · [^\n]+"
local codex_rules = {
    {
        id = "approval",
        state = "blocked",
        priority = 100,
        region = "current_prompt",
        any = {
            { contains = "action required" },
            { contains = "allow command?" },
            { contains = "would you like to run this command" },
            { contains = "do you want to proceed" },
            { contains = "do you want to allow" },
            { contains = "esc to cancel" },
            { contains = "enter to confirm" },
            { contains = "enter to select" },
            { contains = "[y/n]" },
            { contains = "waiting for permission" },
            { all = { { contains = "1. yes" }, { contains = "2. no" } } },
        },
    },
    {
        id = "working",
        state = "working",
        priority = 50,
        region = "bottom_non_empty",
        any = {
            progress_line("working%.%.%."),
            progress_line("•[^\n]* · esc to interrupt"),
            progress_line(spinner .. "working"),
        },
    },
    {
        id = "idle-prompt",
        state = "idle",
        priority = 10,
        region = "current_prompt",
        any = {
            { contains = "❯" },
            { contains = "›" },
        },
    },
    {
        id = "idle-composer",
        state = "idle",
        priority = 10,
        region = "current_prompt",
        -- Codex can show a suggestion or draft on the prompt line. Match the
        -- model status line below it, where the prompt region keeps indentation.
        any = {
            { any = with_footer("^" .. codex_footer, "⚠") },
            { any = with_footer("\n" .. codex_footer, "⚠") },
        },
        evidence = false,
    },
    idle_input,
}

local claude_rules = {
    {
        id = "claude-approval",
        state = "blocked",
        priority = 100,
        region = "current_prompt",
        any = {
            { contains = "action required" },
            { contains = "allow command?" },
            { contains = "do you want to proceed" },
            { contains = "do you want to allow" },
            { contains = "would you like to proceed" },
            { contains = "would you like to run this command" },
            { contains = "would you like to make this edit" },
            { contains = "esc to cancel" },
            { contains = "enter to confirm" },
            { contains = "enter to select" },
            { contains = "[y/n]" },
            { contains = "waiting for permission" },
            { all = { { contains = "1. yes" }, { contains = "2. no" } } },
        },
    },
    {
        id = "claude-working",
        state = "working",
        priority = 50,
        region = "bottom_non_empty",
        any = {
            progress_line("✳[ \t]*thinking%.%.%."),
            progress_line("✳[^\n]*esc to interrupt"),
            progress_line("esc to interrupt"),
            progress_line("thinking%.%.%."),
            progress_line("working%.%.%."),
        },
    },
    {
        id = "claude-idle-prompt",
        state = "idle",
        priority = 10,
        region = "current_prompt",
        contains = "❯",
    },
    {
        id = "claude-input-box",
        state = "idle",
        priority = 10,
        region = "bottom_non_empty",
        any = with_footer(
            "────[^\n]*\n[ \t]*❯[^\n]*\n[ \t]*────[^\n]*",
            "%? for shortcuts"
        ),
        evidence = false,
    },
    idle_input,
}

local opencode_rules = {
    {
        id = "opencode-approval",
        state = "blocked",
        priority = 100,
        region = "current_prompt",
        any = {
            { contains = "action required" },
            { contains = "allow command?" },
            { contains = "do you want to proceed" },
            { contains = "do you want to allow" },
            { contains = "would you like to proceed" },
            { contains = "would you like to run this command" },
            { contains = "esc to cancel" },
            { contains = "waiting for permission" },
            { contains = "permission required" },
            { contains = "enter to confirm" },
            { contains = "enter to select" },
            { contains = "[y/n]" },
            { all = { { contains = "allow" }, { contains = "deny" } } },
        },
    },
    {
        id = "opencode-working",
        state = "working",
        priority = 50,
        region = "bottom_non_empty",
        any = {
            progress_line("working%.%.%."),
            progress_line("esc to interrupt"),
            progress_line("thinking%.%.%."),
            progress_line("running%.%.%."),
        },
    },
    {
        id = "opencode-interrupt-footer",
        state = "working",
        priority = 50,
        region = "bottom_non_empty",
        regex = "╹▀▀[^\n]*\n[^\n]*esc[ \t]+interrupt[^\n]*$",
        evidence = false,
    },
    {
        id = "opencode-idle-prompt",
        state = "idle",
        priority = 10,
        region = "current_prompt",
        any = {
            { contains = "›" },
            { contains = "❯" },
        },
    },
    {
        id = "opencode-input-box",
        state = "idle",
        priority = 10,
        region = "bottom_non_empty",
        any = with_footer("┃[^\n]*\n[ \t]*┃[^\n]*\n[ \t]*╹▀▀[^\n]*", "ctrl%+p commands"),
        evidence = false,
    },
    idle_input,
}

local gemini_rules = {
    {
        id = "gemini-input-box",
        state = "idle",
        priority = 10,
        region = "bottom_non_empty",
        any = {
            { any = with_footer("│[ \t]*>[ \t]+[^\n]*│[ \t]*", "auto %(") },
            { any = with_footer("▄▄[^\n]*\n[ \t]*>[^\n]*\n[ \t]*▀▀[^\n]*", "auto %(") },
            { any = with_footer("────[^\n]*\n[ \t]*>[ \t][^\n]*", "auto %(") },
        },
        evidence = false,
    },
    {
        id = "gemini-input-placeholder",
        state = "idle",
        priority = 10,
        region = "last_non_empty",
        regex = "^%s*>[ \t]+type your message or @path/to/file%s*$",
    },
    unpack(compatibility_rules),
}

local pi_rules = {
    {
        id = "approval",
        state = "blocked",
        priority = 100,
        region = "current_prompt",
        any = {
            { contains = "action required" },
            { contains = "allow command?" },
            { contains = "do you want to proceed" },
            { contains = "do you want to allow" },
            { contains = "would you like to proceed" },
            { contains = "would you like to run this command" },
            { contains = "esc to cancel" },
            { contains = "enter to confirm" },
            { contains = "enter to select" },
            { contains = "[y/n]" },
            { contains = "waiting for permission" },
        },
    },
    {
        id = "working",
        state = "working",
        priority = 50,
        region = "bottom_non_empty",
        any = common_working,
    },
    {
        id = "idle-prompt",
        state = "idle",
        priority = 10,
        region = "current_prompt",
        any = {
            { contains = "❯" },
            { contains = "›" },
            { contains = "ready for your next prompt" },
        },
    },
    idle_input,
}

return {
    amp = { version = 1, default = "unknown", rules = compatibility_rules },
    agy = { version = 1, default = "unknown", rules = compatibility_rules },
    claude = { version = 1, default = "unknown", rules = claude_rules },
    cline = { version = 1, default = "unknown", rules = compatibility_rules },
    codex = { version = 1, default = "unknown", rules = codex_rules },
    copilot = { version = 1, default = "unknown", rules = compatibility_rules },
    cursor = { version = 1, default = "unknown", rules = compatibility_rules },
    devin = { version = 1, default = "unknown", rules = compatibility_rules },
    droid = { version = 1, default = "unknown", rules = compatibility_rules },
    gemini = { version = 1, default = "unknown", rules = gemini_rules },
    grok = { version = 1, default = "unknown", rules = compatibility_rules },
    hermes = { version = 1, default = "unknown", rules = compatibility_rules },
    kilo = { version = 1, default = "unknown", rules = compatibility_rules },
    kimi = { version = 1, default = "unknown", rules = compatibility_rules },
    kiro = { version = 1, default = "unknown", rules = compatibility_rules },
    letta = { version = 1, default = "unknown", rules = compatibility_rules },
    maki = { version = 1, default = "unknown", rules = compatibility_rules },
    muse = { version = 1, default = "unknown", rules = compatibility_rules },
    omp = { version = 1, default = "idle", rules = pi_rules },
    opencode = { version = 1, default = "unknown", rules = opencode_rules },
    pi = { version = 1, default = "idle", rules = pi_rules },
    qodercli = { version = 1, default = "unknown", rules = compatibility_rules },
    qwen = { version = 1, default = "unknown", rules = compatibility_rules },
}
