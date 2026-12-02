local Lib = LibStub:GetLibrary("LibMultiplayer-1.0", true)
local ns = Lib and Lib._ns
if not ns or ns.sealed then return end

local Session = ns.Session
local Player = ns.Player
local now = ns.now
local trim = ns.trim
local secret = ns.secret
local anySecret = ns.anySecret
local copyList = ns.copyList
local fieldsN = ns.fieldsN
local packValue = ns.packValue
local unpackValue = ns.unpackValue
local chunkWire = ns.chunkWire
local SEP = ns.SEP
local WINDOW = ns.WINDOW
local BURST = ns.BURST
local RATE = ns.RATE
local LOBBY_TTL = ns.LOBBY_TTL
local LOBBY_AD = ns.LOBBY_AD
local HEARTBEAT = ns.HEARTBEAT
local WHISPER_ECHO = ns.WHISPER_ECHO
local PRIO_ACK = ns.PRIO_ACK
local PRIO_DATA = ns.PRIO_DATA
local PRIO_DISCOVERY = ns.PRIO_DISCOVERY
local PRIO_BROADCAST = ns.PRIO_BROADCAST

function Session:IsBlocked()
    if self.locked then return true end
    if C_ChatInfo and C_ChatInfo.InChatMessagingLockdown then
        local ok, locked = pcall(C_ChatInfo.InChatMessagingLockdown)
        if ok and locked then return true end
    end
    local legacy = not (C_ChatInfo and C_ChatInfo.InChatMessagingLockdown)
    local combat = self.opts.blockInCombat
    local instance = self.opts.blockInInstance
    if combat == nil then combat = "auto" end
    if instance == nil then instance = "auto" end
    if (combat == true or (combat == "auto" and legacy)) and InCombatLockdown and InCombatLockdown() then
        return true
    end
    if (instance == true or (instance == "auto" and legacy)) and IsInInstance and IsInInstance() then
        return true
    end
    return false
end

function Session:IsTrial()
    if IsTrialAccount and IsTrialAccount() then return true end
    if IsVeteranTrialAccount and IsVeteranTrialAccount() then return true end
    return false
end

function Session:Bucket()
    local bucket = Lib.buckets[self.prefix]
    if not bucket then
        bucket = { tokens = BURST, burst = BURST, rate = RATE }
        Lib.buckets[self.prefix] = bucket
    end
    return bucket
end

function Session:Delay(tries)
    local d = self.backoff * (self.backoffFactor ^ math.max(0, tries - 1))
    if d > self.backoffMax then d = self.backoffMax end
    return d
end

function Session:After(delay, fn)
    self.timers[#self.timers + 1] = { at = now() + delay, fn = fn }
end

function Session:RunTimers()
    local t = now()
    local i = 1
    while i <= #self.timers do
        if self.timers[i].at <= t then
            local fn = table.remove(self.timers, i).fn
            fn()
        else
            i = i + 1
        end
    end
end

function Session:HomeGroup()
    local inst = LE_PARTY_CATEGORY_INSTANCE
    local home = LE_PARTY_CATEGORY_HOME
    if inst and home and IsInGroup and IsInGroup(inst) and not IsInGroup(home) then
        return nil
    end
    if IsInRaid and IsInRaid() then return "RAID" end
    if IsInGroup and IsInGroup() then return "PARTY" end
    if GetNumGroupMembers and GetNumGroupMembers() > 0 then return "PARTY" end
    return nil
end

function Session:Member(player)
    local lobby = self.joined
    if not lobby or not player then return false end
    for i = 1, #lobby.members do
        local member = self:Intern(lobby.members[i])
        if member and member:Same(player) then return true end
    end
    return false
end

function Session:Routes(player, allowRelay)
    local routes = {}
    if player.gameAccountID then
        routes[#routes + 1] = { kind = "bn", player = player }
    end
    if player.viaChannel and self.channelId then
        routes[#routes + 1] = { kind = "channel", player = player }
    end
    routes[#routes + 1] = { kind = "whisper", player = player }
    if allowRelay and self.relayHost and self:Member(player) and not player:Same(self.relayHost) and not self:IsMe(player) then
        routes[#routes + 1] = { kind = "relay", player = player, host = self.relayHost }
    end
    return routes
end

function Session:LogWhisper(player, text)
    local address = player:Address()
    if not address then return end
    local key = address:lower()
    local log = self.whisperLog[key]
    if not log or log.player ~= player then
        log = { player = player, texts = {} }
        self.whisperLog[key] = log
    end
    log.at = now()
    log.texts[#log.texts + 1] = { at = now(), text = text }
    if #log.texts > 8 then table.remove(log.texts, 1) end
end

function Session:DropSendQueue()
    self.queue = {}
    for _, stream in pairs(self.out) do
        stream.pending = {}
        stream.unacked = (stream.seq or 0) + 1
    end
end

function Session:Enqueue(item)
    item.routeIndex = item.routeIndex or 1
    item.notBefore = item.notBefore or 0
    item.added = item.added or now()
    self.queue[#self.queue + 1] = item
end

function Session:DropGroup(group)
    if not group then return end
    local i = 1
    while i <= #self.queue do
        if self.queue[i].group == group then
            table.remove(self.queue, i)
        else
            i = i + 1
        end
    end
end

function Session:Wire(item)
    local route = item.routes and item.routes[item.routeIndex]
    if not route then return nil end
    if route.kind == "relay" and not item.rewritten then
        local host = route.host
        local text = table.concat({ "F", route.player:Address(), self:MyName(), item.text }, SEP)
        item.text = text
        item.routes = self:Routes(host, false)
        item.routeIndex = 1
        item.rewritten = true
        if #item.routes == 0 then return nil end
        route = item.routes[1]
    end
    local text = item.text
    if route.kind == "channel" then
        if not self.channelId then return nil end
        text = table.concat({ "@", route.player:Address(), text }, SEP)
        return text, "CHANNEL", self.channelId
    elseif route.kind == "bn" then
        return text, "BN", route.player.gameAccountID
    elseif route.kind == "whisper" then
        return text, "WHISPER", route.player:Address()
    elseif route.kind == "broadcast" then
        local target = route.target
        if route.channel == "CHANNEL" and self.channelName and self.BoardChannelId then
            local board = self:BoardChannelId()
            if board and (not target or target == self.channelId or target == board) then
                target = board
            end
        end
        return text, route.channel, target
    end
    return nil
end

function Session:ChatMark()
    return "[" .. self.prefix .. "]"
end

function Session:WrapChat(text)
    return self:ChatMark() .. text
end

function Session:UnwrapChat(text)
    if type(text) ~= "string" then return nil end
    local mark = self:ChatMark()
    if text:sub(1, #mark) ~= mark then return nil end
    return text:sub(#mark + 1)
end

local function callSend(fn, ...)
    if type(fn) ~= "function" then return nil, true end
    local ok, a, b = pcall(fn, ...)
    if not ok then return nil, true end
    local res = (b ~= nil) and b or a
    if res == nil or res == true then return 0, false end
    if res == false then return 9, false end
    if type(res) == "number" then return res, false end
    return 9, false
end

function Session:CallGameData(target, text)
    local send = C_BattleNet and C_BattleNet.SendGameData
    return callSend(send, target, self.prefix, text)
end

function Session:CallAddon(text, distribution, target)
    local send = (C_ChatInfo and C_ChatInfo.SendAddonMessage) or SendAddonMessage
    return callSend(send, self.prefix, text, distribution, target)
end

function Session:SendBnWhisper(gameAccountID, text)
    if type(BNSendWhisper) ~= "function" then return 9 end
    local player = self.byGame and self.byGame[gameAccountID]
    if player and not player.bnetAccountID and self.Enrich then self:Enrich(player) end
    local account = (player and player.bnetAccountID) or gameAccountID
    if not account then return 9 end
    local line = self:WrapChat(text)
    if #line > 255 then return 9 end
    local code, broken = callSend(BNSendWhisper, account, line)
    if broken or code == nil then return 9 end
    return code
end

function Session:SendChat(text, distribution, target)
    if type(SendChatMessage) ~= "function" then return 9 end
    local line = self:WrapChat(text)
    if #line > 255 then return 9 end
    local chatType, channel = distribution, target
    if distribution == "GUILD" or distribution == "PARTY" or distribution == "RAID" then
        channel = nil
    elseif distribution ~= "WHISPER" and distribution ~= "CHANNEL" then
        return 9
    end
    local code, broken = callSend(SendChatMessage, line, chatType, nil, channel)
    if broken or code == nil then return 9 end
    return code
end

function Session:AcceptChat(distribution, text, sender, bnSenderID)
    local body = self:UnwrapChat(text)
    if not body then return false end
    if distribution == "BN" then
        local player = self:PlayerByBnet(bnSenderID)
        if player and bnSenderID and not player.bnetAccountID then player.bnetAccountID = bnSenderID end
        if player and player.gameAccountID then
            self:Incoming("BN", body, nil, player.gameAccountID)
        else
            self:Incoming("BN", body, sender, bnSenderID)
        end
        return true
    end
    self:Incoming(distribution, body, sender)
    return true
end

-- Soft results stay on the addon API: 3 and 8 are throttles, 11 is a chat lockdown.
-- Any other failure is tried once on BNSendWhisper or SendChatMessage. A fallback
-- that succeeds, or a primary call that throws or is missing, sticks for later sends.
function Session:SendWithFallback(kind, primary, fallback)
    local latched = (kind == "bn") and Lib.bnFallback or Lib.chatFallback
    local function latch()
        if kind == "bn" then Lib.bnFallback = true else Lib.chatFallback = true end
    end
    local primaryName = (kind == "bn") and "SendGameData" or "SendAddonMessage"
    local fallbackName = (kind == "bn") and "BNSendWhisper" or "SendChatMessage"
    if not latched then
        local code, broken = primary()
        if broken then
            latch()
            if self.debug then self:Log("%s failed; using %s", primaryName, fallbackName) end
            return fallback()
        end
        if code == 0 or code == 3 or code == 8 or code == 11 then return code end
        local alt = fallback()
        if alt == 0 then
            latch()
            if self.debug then self:Log("%s code=%s; switched to %s", primaryName, tostring(code), fallbackName) end
            return 0
        end
        if self.debug then
            self:Log("%s code=%s; %s code=%s", primaryName, tostring(code), fallbackName, tostring(alt))
        end
        return code
    end
    return fallback()
end

function Session:SendDirect(text, distribution, target)
    local code, broken
    if distribution == "BN" then
        code, broken = self:CallGameData(target, text)
    else
        code, broken = self:CallAddon(text, distribution, target)
    end
    if broken or code == nil then return 9 end
    return code
end

function Session:SendRaw(text, distribution, target, direct)
    if direct then return self:SendDirect(text, distribution, target) end
    if distribution == "BN" then
        return self:SendWithFallback("bn", function()
            return self:CallGameData(target, text)
        end, function()
            return self:SendBnWhisper(target, text)
        end)
    end
    return self:SendWithFallback("chat", function()
        return self:CallAddon(text, distribution, target)
    end, function()
        return self:SendChat(text, distribution, target)
    end)
end

function Session:FailItem(item, reason)
    local group = item.group
    if group then
        if group.failed then return end
        group.failed = true
        self:DropGroup(group)
        if group.onFail then group.onFail(reason) end
        return
    end
    if item.onFail then item.onFail(reason) end
end

function Session:SentItem(item)
    local group = item.group
    if group then
        if group.failed then return end
        group.left = group.left - 1
        if group.left <= 0 and group.onDone then group.onDone() end
        return
    end
    if item.onSent then item.onSent() end
end

function Session:FlushOne()
    if self:IsBlocked() then return false end
    if self.sendHold and now() < self.sendHold then return false end
    local bucket = self:Bucket()
    if bucket.tokens < 1 then return false end
    local t = now()
    local best, bestAt, oldest, oldestAt
    for i = 1, #self.queue do
        local item = self.queue[i]
        if item.notBefore <= t and item.routes and item.routes[item.routeIndex] then
            if not oldest or (item.added or t) < (oldest.added or t) then
                oldest, oldestAt = item, i
            end
            if not best or item.prio < best.prio or (item.prio == best.prio and item.added < best.added) then
                best, bestAt = item, i
            end
        end
    end
    if not best then return false end
    bucket.fair = (bucket.fair or 0) + 1
    if oldest and oldest ~= best and bucket.fair % 3 == 0 and t - (oldest.added or t) >= 0.5 then
        best, bestAt = oldest, oldestAt
    end
    local text, distribution, target = self:Wire(best)
    if not text then
        best.routeIndex = best.routeIndex + 1
        if not best.routes[best.routeIndex] then
            table.remove(self.queue, bestAt)
            if self.debug then self:Log("wire no-route kind=%s", type(best.text) == "string" and best.text:sub(1, 1) or "?") end
            self:FailItem(best, "no-route")
        end
        return true
    end
    if #text > 255 then
        table.remove(self.queue, bestAt)
        if self.debug then self:Log("wire too-long %d via %s", #text, tostring(distribution)) end
        self:FailItem(best, "too-long")
        return true
    end
    local kind = type(best.text) == "string" and best.text:sub(1, 1) or ""
    local code = self:SendRaw(text, distribution, target, kind == "P" or kind == "O")
    bucket.tokens = bucket.tokens - 1
    if code == 0 then
        if distribution == "WHISPER" then
            local route = best.routes[best.routeIndex]
            if route and route.player then self:LogWhisper(route.player, best.text) end
        end
        table.remove(self.queue, bestAt)
        if self.locked then self:SetLocked(false) end
        if self.debug then
            local kind = text:sub(1, 1)
            local quiet = kind == "U" or kind == "P" or kind == "O" or kind == "Y" or kind == "S"
            local group = best.group
            if not quiet and (not group or not group.logged) then
                if group then group.logged = true end
                self:Log("out %s via %s to %s", kind, tostring(distribution), tostring(target))
            end
        end
        self:SentItem(best)
        return true
    elseif code == 3 or code == 8 then
        self.sendHold = t + 1
        best.notBefore = self.sendHold
        if self.debug and not best.throttled then
            best.throttled = true
            self:Log("wire throttle code=%s via %s to %s", tostring(code), tostring(distribution), tostring(target))
        end
        return false
    elseif code == 11 then
        self:SetLocked(true)
        best.notBefore = t + 2
        return true
    else
        local reason = (code == 12) and "offline" or "send"
        if self.debug then
            self:Log("wire fail code=%s via %s to %s kind=%s", tostring(code), tostring(distribution), tostring(target), text:sub(1, 1))
        end
        best.routeIndex = best.routeIndex + 1
        if not best.routes[best.routeIndex] then
            table.remove(self.queue, bestAt)
            if reason == "offline" then
                local route = best.routes[1]
                if route and route.player then route.player.online = false end
            end
            self:FailItem(best, reason)
        end
        return true
    end
end

function Session:Flush()
    if self.flushing then return end
    self.flushing = true
    local guard = 0
    while self:FlushOne() do
        guard = guard + 1
        if guard > 200 then break end
    end
    self.flushing = false
end
