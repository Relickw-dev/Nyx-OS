local sys = ...
local parentPid = sys.proc.self().pid
local token = tostring(parentPid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local workerPath = "/tmp/nyx-ipc-peer-" .. token .. ".lua"
local childPid
local passed = true
local invalidCounter = 0

local function log(s)
    sys.io.writeLine(tostring(s), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. id .. (detail and (":" .. tostring(detail)) or ""))
        passed = false
    end
    return condition
end

local function writeFile(path, content)
    local h, err = sys.fs.open(path, "w")
    assert(h, "!")
    h.write(content)
    h.close()
end

local function cleanup()
    if childPid and sys.proc.isAlive(childPid) then
        pcall(sys.proc.kill, childPid, sys.signals.SIGKILL)
    end

    if childPid then
        pcall(sys.proc.wait, childPid, 2)
    end

    if sys.fs.exists(workerPath) then
        pcall(sys.fs.delete, workerPath)
    end
end

local function rejectedPayload(payload, expectedError)
    invalidCounter = invalidCounter + 1

    local topic = "nyx_ipc_invalid_"
        .. token .. "_" .. tostring(invalidCounter)

    local ok, err = sys.ipc.send(parentPid, topic, payload)

    local unexpectedMessage = sys.ipc.poll(topic)

    return ok == false
        and type(err) == "string"
        and err:find(expectedError, 1, true) ~= nil
        and unexpectedMessage == nil,
        err
end

local runOK, runError = xpcall(function()

    local reservedSend, reservedSendErr =
        sys.ipc.send(parentPid, "proc.signal", {})

    local reservedRpc, reservedRpcErr =
        sys.ipc.send(parentPid, "__rpc_req__", {})

    local reservedPublish, reservedPublishErr =
        sys.ipc.publish("__rpc_res__", {})

    check(72,
        reservedSend == false
        and tostring(reservedSendErr):find(
            "Reserved kernel IPC topic", 1, true) ~= nil)

    check(77,
        reservedRpc == false
        and tostring(reservedRpcErr):find(
            "Reserved kernel IPC topic", 1, true) ~= nil)

    check(82,
        reservedPublish == 0
        and tostring(reservedPublishErr):find(
            "Reserved kernel IPC topic", 1, true) ~= nil)

    local metaPayload = setmetatable({ value = 1 }, {})

    check(89,
        rejectedPayload(
            metaPayload,
            "must not have metatables"
        ))

    local cyclic = {}
    cyclic.self = cyclic

    check(98,
        rejectedPayload(cyclic, "cyclic table"))

    check(101,
        rejectedPayload(function() end, "unsupported type: function"))

    check(104,
        rejectedPayload(math.huge, "non-finite number"))

    local deep = {}
    local cursor = deep

    for i = 1, 9 do
        cursor.next = {}
        cursor = cursor.next
    end

    check(115,
        rejectedPayload(deep, "maximum depth exceeded"))

    local oversizedTable = {}

    for i = 1, 513 do
        oversizedTable[i] = true
    end

    check(124,
        rejectedPayload(oversizedTable, "entry budget exceeded"))

    local oversizedString = string.rep("X", 16385)

    check(129,
        rejectedPayload(oversizedString, "string budget exceeded"))

    local dataTopic = "nyx_ipc_data_" .. token
    local readyTopic = "nyx_ipc_ready_" .. token
    local dataReplyTopic = "nyx_ipc_data_reply_" .. token
    local rpcReportTopic = "nyx_ipc_rpc_report_" .. token

    local workerSource = [[
        local s, dataTopic, readyTopic,
            dataReplyTopic, rpcReportTopic = ...

        local parent = s.proc.self().ppid

        local readyOK = s.ipc.send(parent, readyTopic, {
            ready = true
        })

        if not readyOK then
            s.proc.exit(10)
        end

        local message = s.ipc.recv(5, dataTopic)

        if not message then
            s.ipc.send(parent, dataReplyTopic, {
                error = "Data message timeout"
            })
            s.proc.exit(11)
        end

        
        
        s.ipc.send(parent, dataReplyTopic, {
            envelopeFrom = message.from,
            claimedFrom = message.payload.from,
            nestedValue = message.payload.nested.value,
            firstElement = message.payload.nested.list[1],
            marker = message.payload.marker,
        })

        
        local req = s.ipc.recv(5, "__rpc_req__")

        if not req then
            s.ipc.send(parent, rpcReportTopic, {
                error = "RPC request timeout"
            })
            s.proc.exit(12)
        end

        
        local fakeIdOK, fakeIdErr = s.ipc.reply({
            from = req.from,
            payload = {
                id = req.payload.id + 1000000
            }
        }, true, "FORGED_ID")

        
        local fakeSenderOK, fakeSenderErr = s.ipc.reply({
            from = req.from + 1,
            payload = {
                id = req.payload.id
            }
        }, true, "FORGED_SENDER")

        
        local realReplyOK, realReplyErr =
            s.ipc.reply(req, true, {
                echo = req.payload.data
            })

        s.ipc.send(parent, rpcReportTopic, {
            fakeIdAccepted = fakeIdOK,
            fakeSenderAccepted = fakeSenderOK,
            realReplyAccepted = realReplyOK,
            fakeIdError = fakeIdErr,
            fakeSenderError = fakeSenderErr,
            realReplyError = realReplyErr,
        })

        s.proc.exit(0)
    ]]

    writeFile(workerPath, workerSource)

    childPid = assert(sys.proc.spawn(
        "nyx_ipc_test_peer",
        workerPath,
        {
            caps = {},
            args = {
                dataTopic,
                readyTopic,
                dataReplyTopic,
                rpcReportTopic,
            },
        }
    ))

    local ready = sys.ipc.recv(3, readyTopic)

    assert(ready and ready.payload and ready.payload.ready,
        "!")

    local payload = {
        from = 987654321,
        nested = {
            value = 7,
            list = { "ORIGINAL_A", "ORIGINAL_B" },
        },
        marker = "ORIGINAL_MARKER",
    }

    local sent, sendErr = sys.ipc.send(
        childPid, dataTopic, payload)

    assert(sent, "!")

    payload.from = 1
    payload.nested.value = 999
    payload.nested.list[1] = "MUTATED"
    payload.marker = "MUTATED_MARKER"

    local returned = sys.ipc.recv(3, dataReplyTopic)

    assert(returned and returned.payload,
        "!")

    local result = returned.payload

    check(261,
        result.envelopeFrom == parentPid)

    check(264,
        result.claimedFrom == 987654321)

    check(267,
        result.nestedValue == 7)

    check(270,
        result.firstElement == "ORIGINAL_A")

    check(273,
        result.marker == "ORIGINAL_MARKER")

    local pubTopic = "nyx_ipc_pub_" .. token

    local subscribed = sys.ipc.subscribe(pubTopic)

    local pubPayload = {
        nested = { value = 42 }
    }

    local delivered, dropped =
        sys.ipc.publish(pubTopic, pubPayload)

    pubPayload.nested.value = 999

    local pubMessage = sys.ipc.poll(pubTopic)

    local unsubscribed = sys.ipc.unsubscribe(pubTopic)

    check(293, subscribed == true)

    check(295,
        delivered == 1 and dropped == 0)

    check(298,
        pubMessage ~= nil
        and pubMessage.payload.nested.value == 42)

    check(302, unsubscribed == true)

    local fakeReply = sys.ipc.reply({
        from = parentPid,
        payload = { id = 999999999 }
    }, true, "FAKE")

    check(309,
        fakeReply == false)

    local rpcOK, rpcResult = sys.ipc.call(
        childPid,
        "echo",
        { value = "NYXOS_RPC_ORIGINAL" },
        4
    )

    check(319,
        rpcOK == true
        and rpcResult ~= nil
        and rpcResult.echo ~= nil
        and rpcResult.echo.value == "NYXOS_RPC_ORIGINAL")

    local rpcReport = sys.ipc.recv(3, rpcReportTopic)

    assert(rpcReport and rpcReport.payload,
        "!")

    local r = rpcReport.payload

    check(332,
        r.fakeIdAccepted == false)

    check(335,
        r.fakeSenderAccepted == false)

    check(338,
        r.realReplyAccepted == true)

    local waitOK, waitCode, waitError =
        sys.proc.wait(childPid, 3)

    check(344,
        waitOK == true and waitCode == 0,
        waitError)

end, function(err)
    return tostring(err)
end)

cleanup()

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if runOK and passed then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
