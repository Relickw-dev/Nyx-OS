-- /lib/manual_catalog.lua | Shared NyxOS command and subsystem documentation catalog.

local MANUAL_DOCS = {
    clear = {
        category = "SHELL & OUTPUT",
        usage = "clear",
        summary = "Clear active TTY.",
        description = "Clears the current terminal. Foreground-only; no pipelines or background.",
        examples = { "clear" },
    },
    echo = {
        category = "SHELL & OUTPUT",
        usage = "echo [-n] [--] [text...]",
        summary = "Write text to stdout.",
        description = "Joins args with spaces. -n omits newline; -- ends option parsing.",
        examples = { "echo Hello NyxOS", "echo -n ready" },
    },
    printf = {
        category = "SHELL & OUTPUT",
        usage = "printf <format> [args...]",
        summary = "Write formatted output.",
        description = "Validated Lua string.format subset with bounded format, width, precision, and output.",
        examples = { 'printf "PID=%d" 12', 'printf "load=%.1f%%" 1.5' },
    },
    type = {
        category = "SHELL & OUTPUT",
        usage = "type <command...>",
        summary = "Classify command resolution.",
        description = "Shows if a name resolves to a builtin, session command, /bin app, or VFS path.",
        examples = { "type echo", "type fg grep" },
    },
    pwd = {
        category = "FILES & DIRECTORIES",
        usage = "pwd",
        summary = "Print working directory.",
        description = "Prints the current process working directory.",
        examples = { "pwd" },
    },
    cd = {
        category = "FILES & DIRECTORIES",
        usage = "cd [path]",
        summary = "Change working directory.",
        description = "Changes shell working directory. Defaults to VFS root (/).",
        examples = { "cd /home", "cd ..", "cd" },
    },
    ls = {
        category = "FILES & DIRECTORIES",
        usage = "ls [path]",
        summary = "List directory entries.",
        description = "Lists a VFS directory (default: current). Directories end with /.",
        examples = { "ls", "ls /etc", "ls /mnt" },
    },
    cat = {
        category = "FILES & DIRECTORIES",
        usage = "cat [path]",
        summary = "Stream file or stdin.",
        description = "Streams a VFS file to stdout, or copies stdin to stdout when no path is given.",
        examples = { "cat /etc/modules.json", "echo hello | cat" },
    },
    mkdir = {
        category = "FILES & DIRECTORIES",
        usage = "mkdir <dir>",
        summary = "Create a directory.",
        description = "Creates one VFS directory. Protected paths require the fs_sys capability.",
        examples = { "mkdir /home/projects", "mkdir ./tmp" },
    },
    rm = {
        category = "FILES & DIRECTORIES",
        usage = "rm [-r|-R|--recursive] [--] <path...>",
        summary = "Remove files or directories.",
        description = "Deletes VFS paths. Directories require -r/-R/--recursive. Root (/) is protected.",
        examples = { "rm /tmp/old.txt", "rm -r /tmp/build", "rm -- -old-name" },
        notes = { "Recursive deletion is destructive; verify paths before using -r." },
    },
    write = {
        category = "FILES & DIRECTORIES",
        usage = "write <path> <text...>",
        summary = "Write text to a file.",
        description = "Overwrites target VFS file with space-joined args and a trailing newline.",
        examples = { 'write /tmp/hello.txt "Hello NyxOS"' },
    },
    mount = {
        category = "FILES & DIRECTORIES",
        usage = "mount",
        summary = "List mounted filesystems.",
        description = "Shows filesystem type and mount path for each active VFS mount.",
        examples = { "mount" },
    },
    ps = {
        category = "PROCESSES & DIAGNOSTICS",
        usage = "ps",
        summary = "List running processes.",
        description = "Shows PID, priority, state, CPU time, and process name.",
        examples = { "ps" },
    },
    kill = {
        category = "PROCESSES & DIAGNOSTICS",
        usage = "kill [-9|-TERM|-STOP|-CONT] <pid>",
        summary = "Send a signal to a PID.",
        description = "Default: SIGTERM. Accepts KILL, INT, TERM, STOP, CONT (optional SIG prefix or numeric). Subject to kernel ownership policy.",
        examples = { "kill 12", "kill -STOP 12", "kill -CONT 12", "kill -9 12" },
    },
    dmesg = {
        category = "PROCESSES & DIAGNOSTICS",
        usage = "dmesg [count]",
        summary = "Show recent kernel logs.",
        description = "Displays the newest kernel log entries (default: 15).",
        examples = { "dmesg", "dmesg 40" },
    },
    stats = {
        category = "PROCESSES & DIAGNOSTICS",
        usage = "stats",
        summary = "Show kernel statistics.",
        description = "Streams /proc/stats. Subject to procfs capability policy.",
        examples = { "stats", "stats | grep process" },
    },
    locks = {
        category = "PROCESSES & DIAGNOSTICS",
        usage = "locks",
        summary = "List active kernel locks.",
        description = "Shows lock names, owner PIDs, and waiting process counts.",
        examples = { "locks" },
    },
    libs = {
        category = "PROCESSES & DIAGNOSTICS",
        usage = "libs",
        summary = "List cached shared libraries.",
        description = "Shows shared libraries loaded in the kernel cache.",
        examples = { "libs" },
    },
    mod = {
        category = "SERVICES & HARDWARE",
        usage = "mod",
        summary = "List kernel service providers.",
        description = "Shows services in the kernel registry and their owner PID.",
        examples = { "mod" },
    },
    svc = {
        category = "SERVICES & HARDWARE",
        usage = "svc [list|start <name>|stop <name>|restart <name>]",
        summary = "Control supervised services.",
        description = "Talks to PID 1 supervisor via IPC. No args or list shows state/health; start, stop, restart manage a service.",
        examples = { "svc", "svc list", "svc restart tty", "svc start hwmond" },
    },
    hw = {
        category = "SERVICES & HARDWARE",
        usage = "hw [list|inspect <name>]",
        summary = "List or inspect hardware.",
        description = "Queries HAL. list shows platform profile and devices; inspect lists a device's methods.",
        examples = { "hw", "hw list", "hw inspect left" },
    },
    uname = {
        category = "SYSTEM CONTROL",
        usage = "uname",
        summary = "Print NyxOS version.",
        description = "Displays the running NyxOS version string.",
        examples = { "uname" },
    },
    uptime = {
        category = "SYSTEM CONTROL",
        usage = "uptime",
        summary = "Show system uptime.",
        description = "Displays elapsed uptime in seconds.",
        examples = { "uptime" },
    },
    crash = {
        category = "SYSTEM CONTROL",
        usage = "crash",
        summary = "Test shell crash recovery.",
        description = "Raises a simulated error to test PID 1 shell supervision.",
        examples = { "crash" },
        notes = { "Recovery test command only." },
    },
    reboot = {
        category = "SYSTEM CONTROL",
        usage = "reboot",
        summary = "Reboot the system.",
        description = "Reboots via the NyxOS power API. Save work first.",
        examples = { "reboot" },
    },
    shutdown = {
        category = "SYSTEM CONTROL",
        usage = "shutdown",
        summary = "Shut down the system.",
        description = "Powers off via the NyxOS power API. Save work first.",
        examples = { "shutdown" },
    },
    history = {
        category = "SHELL SESSION",
        usage = "history [limit|-c]",
        summary = "Show or clear history.",
        description = "Shows session history. Numeric limit displays newest entries; -c clears history.",
        examples = { "history", "history 20", "history -c" },
        notes = { "Session-local; not shared across TTYs." },
    },
    jobs = {
        category = "SHELL SESSION",
        usage = "jobs",
        summary = "List session background jobs.",
        description = "Shows running, stopped, and recent jobs with ID, state, elapsed time, and PIDs.",
        examples = { "grep function /boot/kernel.lua &", "jobs" },
        notes = { "Job IDs are local to this shell session." },
    },
    fg = {
        category = "SHELL SESSION",
        usage = "fg [%job]",
        summary = "Bring job to foreground.",
        description = "Routes job I/O to TTY, resumes stopped processes, and waits. Defaults to latest active job.",
        examples = { "fg %1", "fg" },
    },
    bg = {
        category = "SHELL SESSION",
        usage = "bg [%job]",
        summary = "Resume job in background.",
        description = "Resumes a stopped job keeping output in the background sink. Defaults to latest active job.",
        examples = { "bg %1", "bg" },
        notes = { "Append & to launch a new command in background." },
    },
    wait = {
        category = "SHELL SESSION",
        usage = "wait [%job]",
        summary = "Wait for tracked jobs.",
        description = "Waits for the selected job (or all tracked jobs) and prints completion results.",
        examples = { "wait %1", "wait" },
    },
    keytest = {
        category = "SHELL SESSION",
        usage = "keytest",
        summary = "Show TTY key events.",
        description = "Displays incoming key events. Press q or Ctrl+C to exit.",
        examples = { "keytest" },
        notes = { "Requires standalone foreground prompt." },
    },
    sudo = {
        category = "SHELL SESSION",
        usage = "sudo <bin-command> [args...]",
        summary = "Run approved /bin apps.",
        description = "Launches /bin apps using per-command capability allowlists; does not grant unrestricted root.",
        examples = { "sudo nyx-debug", "sudo sysmon" },
        notes = { "nyx-debug is restricted to TTY4." },
    },
    edit = {
        category = "APPLICATIONS (/bin)",
        usage = "edit <path>[:line] | edit +<line> <path>",
        summary = "Open TUI text editor.",
        description = "Edits VFS files with syntax highlighting, undo/redo, initial line jump, and safe save.",
        examples = { "edit /etc/modules.json", "edit /boot/kernel.lua:120", "edit +50 /boot/kernel.lua" },
    },
    grep = {
        category = "APPLICATIONS (/bin)",
        usage = "grep [-ivnc] <pattern> [file...]",
        summary = "Search files or stdin.",
        description = "Streams matching lines. -i ignore case, -v invert, -n line numbers, -c count.",
        examples = { 'grep "function" /boot/kernel.lua', "cat file.lua | grep -n require", "grep -iv error /tmp/log.txt" },
    },
    top = {
        category = "APPLICATIONS (/bin)",
        usage = "top",
        summary = "Live process monitor.",
        description = "Displays live process and scheduler stats in a TTY view.",
        examples = { "top" },
    },
    sysmon = {
        category = "APPLICATIONS (/bin)",
        usage = "sysmon",
        summary = "Open system monitor.",
        description = "Interactive TTY diagnostics for system, services, hardware, processes, resources, and VFS.",
        examples = { "sysmon", "sudo sysmon" },
    },
    ["nyx-debug"] = {
        category = "APPLICATIONS (/bin)",
        usage = "sudo nyx-debug",
        summary = "Run diagnostic suite.",
        description = "Runs isolated child-process tests with declared capabilities and per-test timeouts.",
        examples = { "sudo nyx-debug" },
        notes = { "TTY4 foreground-only; no pipelines or background." },
    },
    man = {
        category = "APPLICATIONS (/bin)",
        usage = "man [topic]",
        summary = "Browse NyxOS manual.",
        description = "Interactive viewer for commands and guides with category filtering and search.",
        examples = { "man", "man grep", "man filesystem", "man services" },
        notes = { "Foreground-only; no pipelines or background." },
    },
}

local MANUAL_SECTIONS = {
    "SHELL & OUTPUT",
    "FILES & DIRECTORIES",
    "PROCESSES & DIAGNOSTICS",
    "SERVICES & HARDWARE",
    "SYSTEM CONTROL",
    "SHELL SESSION",
}

local MANUAL_GUIDES = {
    shell = {
        title = "Shell",
        category = "GUIDES",
        summary = "Resolution, operators, and job control.",
        blocks = {
            { kind = "heading", text = "RESOLUTION" },
            { kind = "text", text = "Resolves shared builtins, session commands, /bin apps, explicit VFS paths, and current-dir fallback." },
            { kind = "heading", text = "OPERATORS" },
            { kind = "code", text = "cmd | next   Pipe stdout" },
            { kind = "code", text = "cmd > file   Overwrite VFS file" },
            { kind = "code", text = "cmd >> file  Append to VFS file" },
            { kind = "code", text = "cmd &        Run in background" },
            { kind = "heading", text = "JOB CONTROL" },
            { kind = "text", text = "jobs lists session jobs; fg attaches to TTY; bg resumes in background; wait waits for completion." },
            { kind = "note", text = "TUI apps are foreground-only. Ctrl+Z suspend is not supported." },
        },
    },
    filesystem = {
        title = "Filesystem",
        category = "GUIDES",
        summary = "VFS paths, file ops, and mounts.",
        blocks = {
            { kind = "heading", text = "VFS OPERATIONS" },
            { kind = "text", text = "Navigate with pwd/cd, list with ls, read with cat, overwrite with write, create dirs with mkdir, delete with rm." },
            { kind = "code", text = "mkdir /home/projects" },
            { kind = "code", text = "rm /tmp/old.txt" },
            { kind = "code", text = "rm -r /tmp/build" },
            { kind = "text", text = "Directories require rm -r. VFS root (/) is protected." },
            { kind = "heading", text = "MOUNTS" },
            { kind = "text", text = "mount lists active VFS mounts (including peripheral storage). Always use VFS mount paths, not host paths." },
            { kind = "note", text = "Protected system paths enforce kernel filesystem capabilities." },
        },
    },
    processes = {
        title = "Processes",
        category = "GUIDES",
        summary = "Inspection, signals, and jobs.",
        blocks = {
            { kind = "heading", text = "INSPECTION" },
            { kind = "text", text = "ps lists PID, priority, state, CPU time, and name; top shows live scheduler data. Some details require capabilities." },
            { kind = "heading", text = "SIGNALS" },
            { kind = "code", text = "kill 12        # SIGTERM (default)" },
            { kind = "code", text = "kill -STOP 12  # Pause" },
            { kind = "code", text = "kill -CONT 12  # Resume" },
            { kind = "code", text = "kill -9 12     # SIGKILL" },
            { kind = "text", text = "Kernel signal and ownership policies apply." },
            { kind = "heading", text = "SHELL JOBS" },
            { kind = "text", text = "Append & to launch in background. jobs/fg/bg/wait track only this shell session." },
            { kind = "note", text = "Job state is per-shell and not shared across TTYs." },
        },
    },
    services = {
        title = "Services",
        category = "GUIDES",
        summary = "Kernel providers vs supervised services.",
        blocks = {
            { kind = "heading", text = "PROVIDERS" },
            { kind = "text", text = "mod lists kernel registry providers and owner PIDs (in-process APIs, not IPC)." },
            { kind = "heading", text = "SUPERVISOR" },
            { kind = "code", text = "svc list" },
            { kind = "code", text = "svc restart tty" },
            { kind = "code", text = "svc start hwmond" },
            { kind = "text", text = "svc talks to PID 1 over IPC to inspect or start/stop/restart services under manifest policy." },
            { kind = "note", text = "mod reports kernel registry providers; svc manages PID 1 supervised services." },
            { kind = "note", text = "Service configuration is declarative JSON in /etc/modules.json. The legacy executable /etc/modules.lua is never run; migrate its settings and remove it. An un-migrated legacy file triggers the recovery manifest instead of silently resetting service configuration." },
        },
    },
    application_ui = {
        title = "Application UI",
        category = "GUIDES",
        summary = "Shared command bar rules for TUI apps.",
        blocks = {
            { kind = "heading", text = "COMMAND BAR" },
            { kind = "text", text = "Use ui:drawCommandBar() from /lib/ui.lua with keymap hints instead of custom footers. Always black text on white background." },
            { kind = "code", text = 'ui:drawCommandBar(h, { { id = "quit", action = "app.quit", label = "Quit", shortcut = keymap:getHint("app.quit"), priority = 100 } })' },
            { kind = "heading", text = "LAYOUT & CONTROLS" },
            { kind = "text", text = "Accepts label, compactLabel, shortcut, and priority; degrades full -> compact -> keys -> +N overflow. Set clickable=true only when handling hitboxes; use static=true for status items. Custom renderers can use layoutCommandBar()." },
            { kind = "note", text = "Use printable ASCII only (1 byte = 1 cell). Keep prompts and modals outside the command bar." },
        },
    },
    hardware = {
        title = "Hardware",
        category = "GUIDES",
        summary = "HAL device discovery and monitoring.",
        blocks = {
            { kind = "heading", text = "HAL" },
            { kind = "code", text = "hw list" },
            { kind = "code", text = "hw inspect left" },
            { kind = "text", text = "list displays platform profile and detected devices; inspect lists a device's exposed methods." },
            { kind = "heading", text = "MONITORING" },
            { kind = "text", text = "sysmon shows read-only system, service, hardware, process, and VFS diagnostics (HWMON-dependent)." },
        },
    },
    security = {
        title = "Capabilities & Security",
        category = "GUIDES",
        summary = "Capabilities, sudo, and protected paths.",
        blocks = {
            { kind = "heading", text = "CAPABILITIES" },
            { kind = "text", text = "Kernel APIs enforce capabilities and process ownership; command visibility does not imply permission." },
            { kind = "heading", text = "SUDO" },
            { kind = "code", text = "sudo edit /etc/modules.json" },
            { kind = "code", text = "sudo sysmon" },
            { kind = "text", text = "sudo runs /bin apps with per-command capability allowlists, not unrestricted root." },
            { kind = "heading", text = "VFS & PROCFS" },
            { kind = "text", text = "Protected paths and procfs reads (stats, parts of ps) require matching kernel capabilities." },
            { kind = "note", text = "Check individual man pages for command-specific restrictions." },
        },
    },
}

local function copyData(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in next, value do
        out[key] = copyData(item)
    end
    return out
end

local function buildCategories()
    local categories, seen, additional = {}, {}, {}
    local function add(name)
        if type(name) ~= "string" or name == "" or seen[name] then return end
        categories[#categories + 1] = name
        seen[name] = true
    end

    for index = 1, #MANUAL_SECTIONS do
        add(MANUAL_SECTIONS[index])
    end

    for _, doc in next, MANUAL_DOCS do
        if type(doc) == "table" and type(doc.category) == "string"
            and not seen[doc.category]
            and doc.category ~= "APPLICATIONS (/bin)" then
            additional[doc.category] = true
        end
    end

    local names = {}
    for name in next, additional do
        names[#names + 1] = name
    end
    for index = 2, #names do
        local value = names[index]
        local cursor = index - 1
        while cursor >= 1 and names[cursor] > value do
            names[cursor + 1] = names[cursor]
            cursor = cursor - 1
        end
        names[cursor + 1] = value
    end
    for index = 1, #names do
        add(names[index])
    end

    add("APPLICATIONS (/bin)")
    add("GUIDES")
    return categories
end

local function getSnapshot()
    return {
        catalog = copyData(MANUAL_DOCS),
        sections = copyData(MANUAL_SECTIONS),
        guides = copyData(MANUAL_GUIDES),
        categories = buildCategories(),
    }
end

return { getSnapshot = getSnapshot }