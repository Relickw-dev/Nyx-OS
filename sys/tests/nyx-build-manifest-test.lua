
local sys = ...
local passed = true

local function check(id, condition, detail)
    if not condition then
        sys.io.writeLine("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""), "e")
        passed = false
    end
    return condition
end

local ok, snapshot = pcall(sys.monitor.snapshot)
check(1, ok and type(snapshot) == "table", "monitor snapshot unavailable")
local build = ok and type(snapshot) == "table" and snapshot.build or nil
check(2, type(build) == "table", "build diagnostics missing")
if type(build) == "table" then
    check(3, build.buildId == "nyxos-0.5.23", "unexpected build id")
    check(4, build.kernelVersion == "NyxOS 0.5.23", "kernel version mismatch")
    check(5, build.stage1Version == "0.2.5", "Stage-1 version mismatch")
    check(6, build.stage1Abi == 2 and build.kernelAbi == 3 and build.componentAbi == 2,
        "ABI contract mismatch")
    check(7, build.manifestSchema == 1, "unsupported manifest schema")
    check(8, build.complete == true, "not all boot files were verified")
    check(9, type(build.expectedFiles) == "number" and build.expectedFiles == 43
        and build.verifiedFiles == build.expectedFiles, "verified file count mismatch")
    check(10, type(build.manifestSha256) == "string"
        and #build.manifestSha256 == 64
        and build.manifestSha256:match("^[0-9a-f]+$") ~= nil, "invalid manifest digest")
    check(11, type(build.verifiedIds) == "table" and #build.verifiedIds == build.expectedFiles,
        "verified component inventory mismatch")
    check(12, type(build.missingIds) == "table" and #build.missingIds == 0,
        "build manifest reports missing files")

    local verified = {}
    local unique = true
    for i = 1, #(build.verifiedIds or {}) do
        local id = build.verifiedIds[i]
        if type(id) ~= "string" or verified[id] then
            unique = false
            break
        end
        verified[id] = true
    end
    check(13, unique and #build.verifiedIds == 43, "verified IDs are duplicated or incomplete")
    local required = {
        "stage1", "kernel", "process_catalog", "timer_manager", "lock_manager", "ipc_manager",
        "syscall_api", "vfs_boot", "vfs_bootstrap", "storage_mount_manager", "peripheral_event_handler",
        "service_policy", "manifest_manager", "pid1",
    }
    local requiredPresent = true
    for i = 1, #required do
        if verified[required[i]] ~= true then
            requiredPresent = false
            break
        end
    end
    check(14, requiredPresent, "required boot component is absent from the verified inventory")
end

if passed then
    sys.io.writeLine("Build manifest: verified " .. tostring(build.verifiedFiles)
        .. "/" .. tostring(build.expectedFiles) .. " files (" .. build.buildId .. ")", "o")
    sys.proc.exit(0)
else
    sys.proc.exit(1)
end
