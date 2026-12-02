local Lib = LibStub:GetLibrary("LibMultiplayer-1.0", true)
local ns = Lib and Lib._ns
if not ns or ns.sealed then return end

local Crypto = LibStub:GetLibrary("LibCrypto-1.0")
local LibDeflate = LibStub:GetLibrary("LibDeflate")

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
local foreverCore = ns.foreverCore

local DISCOVER_GAP = 1.5
local DISCOVER_ACCEPT = 48 * 60 * 60
local DISCOVER_RETRY = 60 * 60
local DISCOVER_IDLE = 30

function Session:Dispatch(player, text, distribution)
    if type(text) ~= "string" or text == "" then return end
    local f = fieldsN(text, 2)
    local kind = f[1]
    if kind == "@" then
        local parts = fieldsN(text, 3)
        local me = self:Me()
        if not me then return end
        local addressed = parts[2]
        local mine = me:Address()
        if addressed ~= mine and addressed ~= me:DisplayName() and addressed ~= self:MyName() then
            return
        end
        if player then
            player.viaChannel = true
            player.onChannel = true
        end
        return self:Dispatch(player, parts[3], "ADDRESSED")
    elseif kind == "F" then
        local parts = fieldsN(text, 4)
        return self:OnRelay(player, parts[2], parts[3], parts[4])
    elseif kind == "A" then
        local parts = fieldsN(text, 3)
        if player then self:HandleAck(player, parts[2], parts[3]) end
    elseif kind == "G" then
        local parts = fieldsN(text, 2)
        if player then self:HandleGap(player, parts[2]) end
    elseif kind == "C" then
        local parts = fieldsN(text, 8)
        if player then
            self:Ingest(player, "C", parts[2] .. ":" .. parts[3], parts[4], parts[5], parts[6], parts[8], "LOBBY", parts[2], parts[7])
        end
    elseif kind == "D" or kind == "B" or kind == "Y" then
        local parts = fieldsN(text, 6)
        if player then
            if distribution == "WHISPER" then player.direct = true end
            if distribution == "CHANNEL" or distribution == "ADDRESSED" then player.onChannel = true end
            self:Ingest(player, kind, parts[2], parts[3], parts[4], parts[5], parts[6], distribution)
        end
    elseif kind == "P" then
        self:OnPing(player, text, distribution)
    elseif kind == "O" then
        self:OnPong(player, text, distribution)
    elseif kind == "U" then
        self:OnHeartbeat(player, text)
    elseif kind == "S" then
        self:OnSelf(player, text)
    elseif kind == "J" then
        local parts = fieldsN(text, 4)
        self:OnJoin(player, parts[2], parts[3], parts[4])
    elseif kind == "H" then
        local parts = fieldsN(text, 3)
        if player then self:OnChallenge(player, parts[2], parts[3]) end
    elseif kind == "K" then
        local parts = fieldsN(text, 3)
        self:OnReject(parts[2], parts[3])
    elseif kind == "M" then
        local parts = fieldsN(text, 4)
        self:OnRoster(parts[2], parts[3], parts[4])
    elseif kind == "V" then
        local parts = fieldsN(text, 2)
        self:OnLeave(player, parts[2])
    elseif kind == "N" then
        local parts = fieldsN(text, 2)
        self:RemoveLobby(parts[2])
    elseif kind == "R" then
        local parts = fieldsN(text, 2)
        self:OnReannounce(player, parts[2])
    end
end

function Session:OnRelay(eventSender, targetName, originName, inner)
    if eventSender and self:IsMe(eventSender) then return end
    local target = self:PlayerByAddress(targetName)
    local origin = self:Intern(originName)
    if target and self:IsMe(target) then
        if origin then self:Dispatch(origin, inner, "RELAY") end
        return
    end
    if not (self.hosted and target and origin and self:Member(origin) and self:Member(target)) then
        return
    end
    local routes = self:Routes(target, false)
    if #routes == 0 then return end
    self:Enqueue({
        text = table.concat({ "F", targetName, originName, inner }, SEP),
        routes = routes,
        prio = PRIO_DATA,
    })
end

local function foreverExtends(shortPlayer, fullPlayer)
    if not foreverCore or not shortPlayer or not fullPlayer then return false end
    local short = foreverCore(shortPlayer.heardName or shortPlayer.name or "")
    local full = foreverCore(fullPlayer.name or "")
    return short[1] and full[1] and not short[2] and full[2]
        and short[1]:lower() == full[1]:lower()
end

function Session:OnPing(player, text, distribution)
    local parts = fieldsN(text, 4)
    local nonce, name, faction = parts[2], parts[3], parts[4]
    if name and name ~= "" then
        local heard = (distribution == "WHISPER" or distribution == "BN") and player and player.heardName or nil
        local who = self:Intern(name, heard)
        if who and player and who.key ~= player.key and distribution ~= "BN" then
            if not (self:UsesForever() and foreverExtends(player, who)) then
                who = player
            end
        end
        player = who or player
    end
    if player and faction and faction ~= "" then player.faction = faction end
    if player and distribution == "BN" and player.gameAccountID then
        self.byGame[player.gameAccountID] = player
    end
    if player and self:IsMe(player) then return end
    local me = self:Me()
    local reply = table.concat({ "O", nonce or "", me and self:MyName() or "", self:Faction() }, SEP)
    local delay = 0.2 + math.random() * 1.5
    self:After(delay, function()
        if player and self:IsMe(player) then return end
        local routes
        if distribution == "CHANNEL" and self.channelId then
            routes = { { kind = "broadcast", channel = "CHANNEL", target = self.channelId } }
        elseif distribution == "GUILD" or distribution == "PARTY" or distribution == "RAID" then
            routes = { { kind = "broadcast", channel = distribution } }
        elseif player then
            routes = self:Routes(player, false)
        end
        if not routes or #routes == 0 then return end
        self:Enqueue({
            text = reply,
            routes = routes,
            prio = PRIO_DATA,
        })
    end)
end

function Session:OnPong(player, text, distribution)
    local parts = fieldsN(text, 4)
    local nonce, name, faction = parts[2], parts[3], parts[4]
    if name and name ~= "" then
        local who = self:Intern(name)
        if who then player = who end
    end
    if not player or self:IsMe(player) then return end
    if faction and faction ~= "" then player.faction = faction end
    if distribution == "BN" and player.gameAccountID then self.byGame[player.gameAccountID] = player end
    self:Enrich(player)
    local mine = self:Faction()
    if player.faction and mine ~= "" and player.faction ~= mine and player.onChannel then
        player.viaChannel = true
    end
    player.online = true
    self:RememberDiscover(player, true)
    local discover = self.discover
    if not discover or discover.done or discover.nonce ~= nonce or discover.found[player.key] then return end
    discover.found[player.key] = player
    discover.list[#discover.list + 1] = player
    if self.debug then self:Log("found %s", self:Who(player)) end
    if discover.onPlayer then discover.onPlayer(player) end
end

function Session:OnHeartbeat(player, text)
    local parts = fieldsN(text, 3)
    local name, faction = parts[2], parts[3]
    if name and name ~= "" then
        local who = self:Intern(name)
        if who then player = who end
    end
    if not player or self:IsMe(player) then return end
    player.onChannel = true
    if faction and faction ~= "" then player.faction = faction end
    local mine = self:Faction()
    if player.faction and mine ~= "" and player.faction ~= mine then
        player.viaChannel = true
    end
end

function Session:OnSelf(player, text)
    local parts = fieldsN(text, 2)
    if parts[2] ~= self.selfNonce or not player then return end
    local heard = player.heardName or player.name
    if heard and heard ~= "" and self:PlayerKey(heard) == self:PlayerKey(self:MyName()) then
        self.serverSelf = heard
        self.me = nil
    end
end

function Session:WallTime()
    if GetServerTime then
        local ok, stamp = pcall(GetServerTime)
        if ok and type(stamp) == "number" and stamp > 0 then return stamp end
    end
    if time then return time() end
    return 0
end

function Session:DiscoverRecord(player)
    if not player or not player.key then return nil end
    if not self.discoverCache then self.discoverCache = {} end
    local rec = self.discoverCache[player.key]
    if not rec then
        rec = {}
        self.discoverCache[player.key] = rec
    end
    rec.name = player.name or rec.name
    return rec
end

function Session:RememberDiscover(player, accepted)
    if not player or self:IsMe(player) then return end
    local rec = self:DiscoverRecord(player)
    if not rec then return end
    local wall = self:WallTime()
    if accepted then
        rec.accepted = wall
        rec.asked = wall
    elseif not rec.asked then
        rec.asked = wall
    end
end

function Session:MarkDiscoverAsked(player)
    local rec = self:DiscoverRecord(player)
    if not rec then return end
    rec.asked = self:WallTime()
end

function Session:DiscoverDue(player)
    if not player or self:IsMe(player) then return false end
    local rec = self.discoverCache and self.discoverCache[player.key]
    if not rec then return true end
    local wall = self:WallTime()
    if rec.accepted and wall - rec.accepted < DISCOVER_ACCEPT then return false end
    if rec.asked and wall - rec.asked < DISCOVER_RETRY then return false end
    return true
end

function Session:DiscoverBroadcastDue(key)
    if not self.discoverBroadcasts then self.discoverBroadcasts = {} end
    local at = self.discoverBroadcasts[key]
    if not at then return true end
    return self:WallTime() - at >= DISCOVER_RETRY
end

function Session:NoteDiscoverBroadcast(key)
    if not self.discoverBroadcasts then self.discoverBroadcasts = {} end
    self.discoverBroadcasts[key] = self:WallTime()
end

-- true, false, or nil when no local roster knows this player.
function Session:ClientOnline(player)
    if not player then return nil end
    local known, online = false, false
    local function consider(isOnline)
        known = true
        if isOnline then online = true end
    end
    if C_FriendList and C_FriendList.GetNumFriends and C_FriendList.GetFriendInfoByIndex then
        for i = 1, (C_FriendList.GetNumFriends() or 0) do
            local info = C_FriendList.GetFriendInfoByIndex(i)
            if info and info.name and not secret(info.name) and self:PlayerKey(info.name) == player.key then
                consider(info.connected and true or false)
                break
            end
        end
    end
    if (player.bnetAccountID or player.battleTag or player.gameAccountID) and BNGetNumFriends then
        local saw = false
        self:EachBattleNet(function(account, game)
            if saw then return end
            local sameAccount = (player.bnetAccountID and account.bnetAccountID == player.bnetAccountID)
                or (player.battleTag and account.battleTag == player.battleTag)
                or (player.gameAccountID and game.gameAccountID == player.gameAccountID)
            if not sameAccount then return end
            local full = self:CharacterFromGame(game)
            if (full and self:PlayerKey(full) == player.key) or game.gameAccountID == player.gameAccountID then
                saw = true
            end
        end)
        consider(saw)
    end
    if IsInGuild and IsInGuild() and GetNumGuildMembers and GetGuildRosterInfo then
        for i = 1, (GetNumGuildMembers() or 0) do
            local name, _, _, _, _, _, _, _, isOnline = GetGuildRosterInfo(i)
            if name and not secret(name) and self:PlayerKey(name) == player.key then
                consider(isOnline and true or false)
                break
            end
        end
    end
    if IsInGroup and IsInGroup() and GetNumGroupMembers and GetRaidRosterInfo then
        for i = 1, (GetNumGroupMembers() or 0) do
            local name, _, _, _, _, _, _, isOnline = GetRaidRosterInfo(i)
            if name and not secret(name) and self:PlayerKey(name) == player.key then
                consider(isOnline ~= false)
                break
            end
        end
    end
    if not known then return nil end
    return online
end

function Session:DiscoverWhere(where)
    local set = {}
    if where == nil or where == "all" then
        set.guild, set.group, set.friends, set.battlenet = true, true, true, true
        if self.channelId or self.wantChannel then set.channel = true end
    elseif type(where) == "string" then
        set[where] = true
    else
        for i = 1, #where do
            if where[i] then set[where[i]] = true end
        end
    end
    return set
end

function Session:CacheSees(player, set)
    if set.friends and C_FriendList and C_FriendList.GetNumFriends and C_FriendList.GetFriendInfoByIndex then
        for i = 1, (C_FriendList.GetNumFriends() or 0) do
            local info = C_FriendList.GetFriendInfoByIndex(i)
            if info and info.name and not secret(info.name) and self:PlayerKey(info.name) == player.key then
                return true
            end
        end
    end
    if set.battlenet and (player.bnetAccountID or player.battleTag or player.gameAccountID) then return true end
    if set.guild and IsInGuild and IsInGuild() and GetNumGuildMembers and GetGuildRosterInfo then
        for i = 1, (GetNumGuildMembers() or 0) do
            local name = GetGuildRosterInfo(i)
            if name and not secret(name) and self:PlayerKey(name) == player.key then return true end
        end
    end
    if set.group and IsInGroup and IsInGroup() and GetNumGroupMembers and GetRaidRosterInfo then
        for i = 1, (GetNumGroupMembers() or 0) do
            local name = GetRaidRosterInfo(i)
            if name and not secret(name) and self:PlayerKey(name) == player.key then return true end
        end
    end
    if set.channel and player.onChannel then return true end
    return false
end

function Session:ReportCached(discover)
    local set = discover.where
    local broad = set.guild and set.group and set.friends and set.battlenet
    for _, player in pairs(self.byKey) do
        local rec = self.discoverCache and self.discoverCache[player.key]
        if rec and rec.accepted and self:WallTime() - rec.accepted < DISCOVER_ACCEPT and not self:IsMe(player) then
            if broad or self:CacheSees(player, set) then
                local online = self:ClientOnline(player)
                if online == false then
                    player.online = false
                else
                    if online == true then player.online = true end
                    if not discover.found[player.key] then
                        discover.found[player.key] = player
                        discover.list[#discover.list + 1] = player
                        if self.debug then self:Log("discover cached %s", self:Who(player)) end
                        if discover.onPlayer then discover.onPlayer(player) end
                    end
                end
            end
        end
    end
end

function Session:NextDueFriend()
    if not (C_FriendList and C_FriendList.GetNumFriends and C_FriendList.GetFriendInfoByIndex) then return nil end
    for i = 1, (C_FriendList.GetNumFriends() or 0) do
        local info = C_FriendList.GetFriendInfoByIndex(i)
        if info and info.connected and info.name and not secret(info.name) then
            local player = self:Player(info.name)
            if player and self:DiscoverDue(player) and #self:Routes(player, false) > 0 then
                return player
            end
        end
    end
    return nil
end

function Session:NextDueBattleNet()
    local found
    self:EachBattleNet(function(account, game)
        if found then return end
        local full = self:CharacterFromGame(game)
        if not full then return end
        local player = self:Intern(full)
        if not player or not self:DiscoverDue(player) then return end
        player.battleTag = account.battleTag
        player.bnetAccountID = account.bnetAccountID
        player.gameAccountID = game.gameAccountID
        player._enriched = player.name
        self.byGame[game.gameAccountID] = player
        if #self:Routes(player, false) > 0 then found = player end
    end)
    return found
end

function Session:NextDueKnown()
    for _, player in pairs(self.byKey) do
        if self:DiscoverDue(player) and #self:Routes(player, false) > 0 then
            return player
        end
    end
    return nil
end

function Session:NextDiscoverProbe(discover)
    local set = discover.where
    if set.guild and IsInGuild and IsInGuild() and self:DiscoverBroadcastDue("guild") then
        return { kind = "broadcast", channel = "GUILD", key = "guild" }
    end
    if set.group then
        local channel = self:HomeGroup()
        if channel and self:DiscoverBroadcastDue("group") then
            return { kind = "broadcast", channel = channel, key = "group" }
        end
    end
    if set.channel and self.channelId and self:DiscoverBroadcastDue("channel") then
        return { kind = "broadcast", channel = "CHANNEL", key = "channel" }
    end
    if set.friends then
        local player = self:NextDueFriend()
        if player then return { kind = "player", player = player } end
    end
    if set.battlenet then
        local player = self:NextDueBattleNet()
        if player then return { kind = "player", player = player } end
    end
    if set.friends or set.battlenet or set.channel then
        local player = self:NextDueKnown()
        if player then return { kind = "player", player = player } end
    end
    return nil
end

function Session:SendDiscoverProbe(discover, item)
    local ping = table.concat({ "P", discover.nonce, self:MyName(), self:Faction() }, SEP)
    if item.kind == "broadcast" then
        local routes
        if item.channel == "CHANNEL" then
            if not self.channelId then return false end
            routes = { { kind = "broadcast", channel = "CHANNEL", target = self.channelId } }
        else
            routes = { { kind = "broadcast", channel = item.channel } }
        end
        self:NoteDiscoverBroadcast(item.key)
        self:Enqueue({ text = ping, routes = routes, prio = PRIO_DISCOVERY })
        if self.debug then self:Log("discover %s", tostring(item.channel)) end
        return true
    end
    local player = item.player
    local routes = self:Routes(player, false)
    if #routes == 0 then return false end
    self:MarkDiscoverAsked(player)
    self:Enqueue({ text = ping, routes = routes, prio = PRIO_DISCOVERY })
    if self.debug then self:Log("discover ask %s", self:Who(player)) end
    return true
end

function Session:PumpDiscover()
    local discover = self.discover
    if not discover then return end
    local t = now()
    if discover.deadline and not discover.done and t >= discover.deadline then
        discover.done = true
        if self.debug then self:Log("discover done %d", #discover.list) end
        if discover.onDone then discover.onDone(discover.list) end
        discover.onPlayer = nil
        discover.onDone = nil
    end
    if discover.nextSend and t < discover.nextSend then return end
    if self:IsBlocked() or (self.sendHold and t < self.sendHold) then return end
    local item = self:NextDiscoverProbe(discover)
    if not item then
        discover.nextSend = t + DISCOVER_IDLE
        return
    end
    if self:SendDiscoverProbe(discover, item) then
        discover.nextSend = t + DISCOVER_GAP
    else
        discover.nextSend = t + DISCOVER_GAP
    end
end

function Session:Discover(opts)
    opts = opts or {}
    if self:IsTrial() then
        if self.debug then self:Log("discover failed: trial") end
        if opts.onDone then opts.onDone({}, "trial") end
        return false
    end
    local previous = self.discover
    if previous and previous.onDone and not previous.done then
        previous.done = true
        previous.onDone(previous.list)
    end
    local set = self:DiscoverWhere(opts.where)
    self.discoverNonce = (self.discoverNonce or 0) + 1
    local nonce = tostring(self.discoverNonce) .. tostring(math.random(100000, 999999))
    local discover = {
        nonce = nonce,
        where = set,
        found = {},
        list = {},
        onPlayer = opts.onPlayer,
        onDone = opts.onDone,
        deadline = now() + (opts.wait or 3),
        nextSend = 0,
    }
    self.discover = discover
    if self.debug then
        local names = {}
        for name in pairs(set) do names[#names + 1] = name end
        table.sort(names)
        self:Log("discover %s", table.concat(names, ","))
    end
    self:ReportCached(discover)
    return true
end

local function chunkLobby(lobbyId, seq, encoded, checksum, enc)
    local extra = math.max(0, #tostring(lobbyId or "") - 6)
    local size = math.max(40, 80 - extra)
    local n = math.max(1, math.ceil((#encoded > 0 and #encoded or 1) / size))
    if #encoded == 0 then n = 1 end
    local parts = {}
    for i = 1, n do
        local payload = encoded:sub((i - 1) * size + 1, i * size)
        parts[i] = table.concat({
            "C", lobbyId, tostring(seq), tostring(i), tostring(n), tostring(checksum), enc or "0", payload,
        }, SEP)
    end
    return parts
end

function Session:Broadcast(payload, channel)
    if self:IsTrial() then
        if self.debug then self:Log("broadcast failed: trial") end
        return false
    end
    local lobbyCast = channel == "LOBBY" or (type(channel) == "table" and type(channel.Id) == "function")
    local okPack, encoded, checksum = pcall(packValue, payload)
    if not okPack then return false end
    self.broadcastId = (self.broadcastId or 0) + 1
    local id = tostring(self:MyName() or "") .. ":" .. tostring(self.broadcastId)
    if lobbyCast then
        local entry = self:ResolveLobbyBroadcast(channel)
        if not entry then return false end
        if self.LobbyChannelId then self:LobbyChannelId(entry) end
        if not entry.channelId and entry.wantChannel then self:TryJoinLobbyChannel(entry) end
        local blob, encFlag = encoded, "0"
        if entry.password and entry.password ~= "" then
            local okSeal, raw = pcall(Crypto.Seal, Crypto, entry.password, entry.id, encoded)
            if not okSeal or type(raw) ~= "string" then return false end
            blob = LibDeflate:EncodeForWoWAddonChannel(raw)
            encFlag = "1"
        end
        local chunks = chunkLobby(entry.id, id, blob, checksum, encFlag)
        local queued = false
        if entry.channelId then
            for i = 1, #chunks do
                self:Enqueue({
                    text = chunks[i],
                    routes = { { kind = "broadcast", channel = "CHANNEL", target = entry.channelId } },
                    prio = PRIO_DATA,
                })
            end
            queued = true
        end
        local function fanout(list)
            for i = 1, #(list or {}) do
                local member = self:Intern(list[i])
                if member and not self:IsMe(member) then
                    local routes = self:Routes(member, false)
                    if #routes > 0 then
                        for j = 1, #chunks do
                            self:Enqueue({
                                text = chunks[j],
                                routes = copyList(routes),
                                prio = PRIO_DATA,
                            })
                        end
                        queued = true
                    end
                end
            end
        end
        fanout(entry.members)
        fanout(entry.watching)
        if self.debug then self:Log("broadcast LOBBY %s", queued and "queued" or "no-route") end
        return queued
    end
    local chunks = chunkWire("B", id, encoded, checksum)
    local channels = {}
    if channel == nil then
        if IsInGuild and IsInGuild() then channels[#channels + 1] = { channel = "GUILD" } end
        local group = self:HomeGroup()
        if group then channels[#channels + 1] = { channel = group } end
        if self.channelId then channels[#channels + 1] = { channel = "CHANNEL", target = self.channelId } end
    elseif channel == "CHANNEL" then
        if not self.channelId then return false end
        channels[1] = { channel = "CHANNEL", target = self.channelId }
    elseif channel == "GUILD" or channel == "PARTY" or channel == "RAID" then
        channels[1] = { channel = channel }
    else
        return false
    end
    for c = 1, #channels do
        for i = 1, #chunks do
            self:Enqueue({
                text = chunks[i],
                routes = { { kind = "broadcast", channel = channels[c].channel, target = channels[c].target } },
                prio = PRIO_BROADCAST,
            })
        end
    end
    if self.debug then self:Log("broadcast %s", tostring(channel or "all")) end
    return true
end

function Session:OnMessage(fn) self.onMessage = fn end
function Session:OnGap(fn) self.onGap = fn end
function Session:OnBroadcast(fn) self.onBroadcast = fn end

function Session:EnableChannel(name)
    if type(name) ~= "string" or name == "" then return false end
    self.channelName = name
    self.wantChannel = true
    self.joinTries = 0
    self.channelWait = now()
    return true
end

function Session:DisableChannel()
    if self.channelName and LeaveChannelByName then
        pcall(LeaveChannelByName, self.channelName)
    end
    self.wantChannel = false
    self.channelId = nil
    self.channelName = nil
end

function Session:HideNamedChannel(name)
    if not name or not ChatFrame_RemoveChannel then return end
    for i = 1, (NUM_CHAT_WINDOWS or 10) do
        local frame = _G["ChatFrame" .. i]
        if frame then pcall(ChatFrame_RemoveChannel, frame, name) end
    end
end

function Session:HideChannel()
    self:HideNamedChannel(self.channelName)
end

function Session:ChannelReady()
    if GetChannelList and select("#", GetChannelList()) == 0 and now() - (self.channelWait or now()) < 60 then
        return false
    end
    return true
end

function Session:BoardChannelId()
    if not self.channelName or not GetChannelName then return self.channelId end
    local ok, id, name = pcall(GetChannelName, self.channelName)
    if not ok or type(id) ~= "number" or id <= 0 then return self.channelId end
    if type(name) == "string" and name:lower() ~= self.channelName:lower() then return self.channelId end
    self.channelId = id
    return id
end

function Session:TryJoinChannel()
    if not self.wantChannel or not self.channelName then return end
    if GetChannelName then
        local ok, id, name = pcall(GetChannelName, self.channelName)
        if ok and type(id) == "number" and id > 0 and (type(name) ~= "string" or name:lower() == self.channelName:lower()) then
            if self.channelId ~= id then
                self.channelId = id
                if self.debug then self:Log("channel %s #%s", self.channelName, tostring(id)) end
            end
            self:HideChannel()
            if self.advertisePending then self:Advertise(self.advertisePending) end
            return
        end
    end
    if self.channelId then
        local ok, id, name = pcall(GetChannelName, self.channelId)
        if ok and type(id) == "number" and id > 0 and type(name) == "string" and name:lower() == self.channelName:lower() then
            return
        end
        self.channelId = nil
        self.joinTries = 0
    end
    if not self:ChannelReady() then return end
    if (self.joinTries or 0) >= 5 then return end
    self.joinTries = (self.joinTries or 0) + 1
    if self.debug then self:Log("join channel %s try %d", self.channelName, self.joinTries) end
    local join = JoinTemporaryChannel or JoinChannelByName
    if join then pcall(join, self.channelName) end
    if GetChannelName then
        local ok, id, name = pcall(GetChannelName, self.channelName)
        if ok and type(id) == "number" and id > 0 and (type(name) ~= "string" or name:lower() == self.channelName:lower()) then
            self.channelId = id
            if self.debug then self:Log("channel %s #%s", self.channelName, tostring(id)) end
            self:HideChannel()
            self.lastBeat = 0
            if self.advertisePending then self:Advertise(self.advertisePending) end
        end
    end
end

function Session:Heartbeat()
    if not self.channelId then return end
    if self.lastBeat and now() - self.lastBeat < HEARTBEAT then return end
    self.lastBeat = now()
    self:Enqueue({
        text = table.concat({ "U", self:MyName(), self:Faction() }, SEP),
        routes = { { kind = "broadcast", channel = "CHANNEL", target = self.channelId } },
        prio = PRIO_DISCOVERY,
    })
end

function Session:NotFoundName(msg)
    local src = ERR_CHAT_PLAYER_NOT_FOUND_S
    if type(src) ~= "string" or type(msg) ~= "string" then return nil end
    if not self.notFoundPattern then
        self.notFoundPattern = "^" .. src:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"):gsub("%%%%s", "(.+)") .. "$"
    end
    return msg:match(self.notFoundPattern)
end

function Session:OnPlayerNotFound(msg)
    local name = self:NotFoundName(msg)
    if not name then return false end
    local player = self:PlayerByAddress(name:gsub("%s+", "-"))
    if not player then player = self:PlayerByAddress(name) end
    if not player then return false end
    if self.debug then self:Log("whisper miss %s", self:Who(player)) end
    local log = self.whisperLog[player:Address():lower()]
    if not log or now() - (log.at or 0) > WHISPER_ECHO then return false end
    if player.onChannel and not player.direct then
        player.viaChannel = true
        local t = now()
        for i = 1, #log.texts do
            if t - log.texts[i].at <= WHISPER_ECHO and self.channelId then
                self:Enqueue({
                    text = log.texts[i].text,
                    routes = { { kind = "channel", player = player } },
                    prio = PRIO_DATA,
                })
            end
        end
        log.texts = {}
        return true
    end
    player.online = false
    for _, stream in pairs(self.out) do
        if stream.player and stream.player:Same(player) then
            for _, msg in pairs(stream.pending) do
                if msg.state ~= "done" then
                    msg.state = "done"
                    if msg.callbacks.onFail then msg.callbacks.onFail(player, "offline") end
                end
            end
            self:Advance(stream)
        end
    end
    return true
end

function Session:LearnSender(player, sender, distribution)
    if not player or not sender or secret(sender) then return player end
    if distribution == "WHISPER" or distribution == "CHANNEL" or distribution == "GUILD" or distribution == "PARTY" or distribution == "RAID" then
        player.heardName = sender
        local better = self:Intern(sender, sender)
        if better and better ~= player and better.key == player.key then
            player.heardName = sender
        end
    end
    return player
end

function Session:Incoming(distribution, text, sender, gameAccountID)
    if anySecret(self.prefix, text, distribution, sender, gameAccountID) then return end
    local player
    if distribution == "BN" then
        player = self:PlayerByGame(gameAccountID)
        if player then player.heardName = player.heardName or player.name end
    elseif type(sender) == "string" and not secret(sender) then
        local truncated = self:UsesForever() and not sender:find("%s") and not sender:find("%-")
        local keep = truncated and (distribution == "CHANNEL" or distribution == "WHISPER")
        player = self:Intern(sender, sender, keep)
        if player and distribution == "WHISPER" then
            player.direct = true
            player = self:ResolveForeverPlayer(player) or player
        end
        if player and (distribution == "CHANNEL") then player.onChannel = true end
    end
    if player and self:IsMe(player) then
        local kind = type(text) == "string" and text:sub(1, 1) or ""
        if kind ~= "S" then
            if not (self:UsesForever() and distribution == "CHANNEL") then return end
            local seen = foreverCore(player.heardName or player.name or "")
            local mine = foreverCore(self:MyName())
            if not (seen[1] and mine[2] and not seen[2] and seen[1]:lower() == mine[1]:lower()) then
                return
            end
        end
    end
    if distribution == "BN" and player == nil and type(text) == "string" then
        local kind = text:sub(1, 1)
        if kind == "P" or kind == "O" then
            local parts = fieldsN(text, 4)
            if parts[3] and parts[3] ~= "" then
                player = self:Intern(parts[3])
                if player and gameAccountID then
                    player.gameAccountID = gameAccountID
                    self.byGame[gameAccountID] = player
                end
            end
        end
    end
    self:Dispatch(player, text, distribution)
end
