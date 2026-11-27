local sys = ...
local me = sys.proc.self()
local ttyId = me.tty or 1

local passed = true
local childPid
local altEntered = false
local originalX, originalY

local token = tostring(me.pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local childPath = "/tmp/nyx17-background-" .. token .. ".lua"
local resultTopic = "nyx17_result_" .. token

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

    local tty = sys.registry.get("tty")

    if tty and altEntered then
        pcall(tty.leaveAltScreen, ttyId)
        altEntered = false
    end

    if tty and originalX and originalY then
        pcall(tty.setCursor, ttyId, originalX, originalY)
    end

    if sys.fs.exists(childPath) then
        pcall(sys.fs.delete, childPath)
    end
end

local runOK, runError = xpcall(function()

    assert(ttyId >= 1 and ttyId <= 4,
        "!")

    local tty = sys.registry.get("tty")

    assert(type(tty) == "table",
        "!")

    local w, h = tty.getSize()
    local color = tty.isColor()

    originalX, originalY = tty.getCursor(ttyId)

    check(75,
        type(w) == "number" and w >= 1
        and type(h) == "number" and h >= 1)

    check(79,
        type(color) == "boolean")

    check(82,
        type(originalX) == "number"
        and type(originalY) == "number"
        and originalX >= 1 and originalX <= w
        and originalY >= 1 and originalY <= h)

    local writeOK = tty.write(
        ttyId, "[TTY17] Foreground write test\n"
    )

    check(92,
        writeOK == true)

    local stream, streamErr =
        tty.createOutputStream(ttyId, "0")

    check(98,
        type(stream) == "table"
        and stream.isTTY == true,
        streamErr)

    if stream then
        local streamWriteOK =
            stream.writeLine("TTY17 output stream test")

        check(107,
            streamWriteOK == true)

        check(110,
            stream.close() == true)
    end

    local otherTTY = (ttyId == 1) and 2 or 1

    local crossWrite =
        tty.write(otherTTY, "UNAUTHORIZED")

    local crossWriteln =
        tty.writeln(otherTTY, "UNAUTHORIZED")

    local crossClear =
        tty.clear(otherTTY)

    local crossBlit =
        tty.blitRow(otherTTY, 1, "UNAUTHORIZED", "0", "f")

    local crossCursor =
        tty.setCursor(otherTTY, 1, 1)

    local crossBlink =
        tty.setCursorBlink(otherTTY, false)

    local crossAlt =
        tty.enterAltScreen(otherTTY)

    local crossAttach =
        tty.attach(otherTTY, me.pid)

    local crossStream =
        tty.createOutputStream(otherTTY, "0")

    check(143,
        crossWrite == false)

    check(146,
        crossWriteln == false)

    check(149,
        crossClear == false)

    check(152,
        crossBlit == false)

    check(155,
        crossCursor == false and crossBlink == false)

    check(158,
        crossAlt == false)

    check(161,
        crossAttach == false)

    check(164,
        crossStream == nil)

    local attachOK, attachError =
        tty.attach(ttyId, me.pid)

    check(170,
        attachOK == false, attachError)

    local delegateOK, delegateError = false, "attachChild unavailable"
    if type(tty.attachChild) == "function" then
        delegateOK, delegateError = tty.attachChild(ttyId, me.pid)
    end
    check(177,
        delegateOK == false
        and tostring(delegateError):find("foreground group owner", 1, true) ~= nil,
        delegateError)

    check(182,
        tty.setCursor(ttyId, 3, 2) == true)

    local x1, y1 = tty.getCursor(ttyId)

    check(187,
        x1 == math.min(3, w)
        and y1 == math.min(2, h))

    check(191,
        tty.setCursor(ttyId, 0, 0) == true)

    local x2, y2 = tty.getCursor(ttyId)

    check(196,
        x2 == 1 and y2 == 1)

    check(199,
        tty.setCursor(ttyId, w + 100, h + 100) == true)

    local x3, y3 = tty.getCursor(ttyId)

    check(204,
        x3 == w and y3 == h)

    check(207,
        tty.blitRow(ttyId, h + 1, "X", "0", "f") == false)

    assert(tty.setCursor(ttyId, originalX, originalY))

    local enterOK, enterErr =
        tty.enterAltScreen(ttyId)

    assert(enterOK,
        "!")

    altEntered = true

    local ax, ay = tty.getCursor(ttyId)

    check(222,
        ax == 1 and ay == 1)

    check(225,
        tty.blitRow(ttyId, 1, "NYXOS TTY17 TEST", "0", "f")
        == true)

    check(229,
        tty.enterAltScreen(ttyId) == true)

    assert(tty.leaveAltScreen(ttyId),
        "!")

    altEntered = false

    local rx, ry = tty.getCursor(ttyId)

    check(239,
        rx == originalX and ry == originalY)

    check(242,
        tty.leaveAltScreen(ttyId) == false)

    local childSource = [[
        local s, topic = ...
        local t = s.registry.get("tty")
        local me = s.proc.self()
        local report = {}

        if not t then
            s.proc.exit(2)
        end

        local id = me.tty

        
        
        local writeOK, writeErr =
            t.write(id, "UNAUTHORIZED BACKGROUND OUTPUT")

        report.writeDenied = writeOK == false

        local stream, streamErr =
            t.createOutputStream(id, "0")

        report.streamDenied = stream == nil

        local attachOK =
            t.attach(id, me.pid)

        report.attachDenied = attachOK == false

        local readLine, readError =
            t.readLine(id, s)

        report.inputDenied =
            readLine == nil
            and readError == "permission_denied"

        local altOK =
            t.enterAltScreen(id)

        report.altScreenDenied = altOK == false

        report.tty = id

        local allOK =
            report.writeDenied
            and report.streamDenied
            and report.attachDenied
            and report.inputDenied
            and report.altScreenDenied

        local sent = s.ipc.send(
            s.proc.self().ppid,
            topic,
            report
        )

        s.proc.exit(sent and allOK and 0 or 1)
    ]]

    writeFile(childPath, childSource)

    local spawned, spawnErr = sys.proc.spawn(
        "nyx17_background_test",
        childPath,
        {
            tty = ttyId,
            caps = {},
            args = { resultTopic },
        }
    )

    assert(spawned,
        "!")

    childPid = spawned

    local message, receiveError =
        sys.ipc.recv(3, resultTopic)

    assert(message and type(message.payload) == "table",
        "!")

    local report = message.payload

    check(329,
        report.tty == ttyId)

    check(332,
        report.writeDenied == true)

    check(335,
        report.streamDenied == true)

    check(338,
        report.attachDenied == true)

    check(341,
        report.inputDenied == true)

    check(344,
        report.altScreenDenied == true)

    local waitOK, exitCode, exitError =
        sys.proc.wait(childPid, 3)

    check(350,
        waitOK == true and exitCode == 0,
        exitError)

    childPid = nil

    local ttyAgain = sys.registry.get("tty")

    local finalW, finalH = ttyAgain.getSize()

    check(360,
        type(ttyAgain) == "table")

    check(363,
        finalW == w and finalH == h)

    check(366,
        ttyAgain.write(ttyId, "[TTY17] Test completed\n") == true)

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
