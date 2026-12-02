local Lib = LibStub:GetLibrary("LibMultiplayer-1.0", true)
local ns = Lib and Lib._ns
if not ns or ns.sealed then return end

local Crypto = LibStub:GetLibrary("LibCrypto-1.0")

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
local LOBBY_QUIET = ns.LOBBY_QUIET
local LOBBY_ASK_SPAN = ns.LOBBY_ASK_SPAN
local LOBBY_ASK_WAIT = ns.LOBBY_ASK_WAIT
local LOBBY_AD_MIN = ns.LOBBY_AD_MIN
local LOBBY_AD_MAX = ns.LOBBY_AD_MAX
local HEARTBEAT = ns.HEARTBEAT
local WHISPER_ECHO = ns.WHISPER_ECHO
local PRIO_ACK = ns.PRIO_ACK
local PRIO_DATA = ns.PRIO_DATA
local PRIO_DISCOVERY = ns.PRIO_DISCOVERY
local PRIO_BROADCAST = ns.PRIO_BROADCAST
local copyPlain = ns.copyPlain

function Session:OnLobbies(fn)
    self.lobbyListeners[#self.lobbyListeners + 1] = fn
end

function Session:OnLobby(fn)
    self.lobbyNewListeners = self.lobbyNewListeners or {}
    self.lobbyNewListeners[#self.lobbyNewListeners + 1] = fn
end

function Session:FireLobby(id)
    if not self.lobbies[id] then return end
    local lobby = self:WrapLobby(id)
    local listeners = copyList(self.lobbyNewListeners or {})
    for i = 1, #listeners do listeners[i](lobby) end
end

function Session:WrapLobby(id)
    local session = self
    local api = {}
    function api:Id() return id end
    local function entry() return session.lobbies[id] end
    function api:Host()
        local e = entry()
        return e and e.hostPlayer or nil
    end
    function api:Members()
        local e = entry()
        local list = {}
        if not e then return list end
        for i = 1, #e.members do
            local player = session:Intern(e.members[i])
            if player then list[#list + 1] = player end
        end
        return list
    end
    function api:Count()
        local e = entry()
        return e and #e.members or 0
    end
    function api:Capacity()
        local e = entry()
        return e and e.capacity or nil
    end
    function api:Title()
        local e = entry()
        return e and e.title or ""
    end
    function api:Info()
        local e = entry()
        return e and e.info or nil
    end
    function api:IsMine()
        local e = entry()
        return e and e.hostPlayer and session:IsMe(e.hostPlayer) or false
    end
    function api:Channel()
        local e = entry()
        return e and e.channelName or nil
    end
    function api:HasPassword()
        local e = entry()
        return e and e.hasPassword and true or false
    end
    function api:Spectators()
        local e = entry()
        local list = {}
        if not e or not e.watching then return list end
        for i = 1, #e.watching do
            local player = session:Intern(e.watching[i])
            if player then list[#list + 1] = player end
        end
        return list
    end
    function api:SpectatorCount()
        local e = entry()
        return e and e.watching and #e.watching or 0
    end
    function api:SpectatorCapacity()
        local e = entry()
        return e and e.spectatorCap or 0
    end
    function api:IsSpectator()
        local e = entry()
        if not e or not e.watching then return false end
        for i = 1, #e.watching do
            local player = session:Intern(e.watching[i])
            if player and session:IsMe(player) then return true end
        end
        return false
    end
    function api:Broadcast(payload)
        return session:Broadcast(payload, api)
    end
    function api:Announce()
        return session:Announce(id)
    end
    function api:Serialize()
        return session:SerializeLobby(id)
    end
    return api
end

local function foldLobbyId(id)
    if type(id) ~= "string" then return "" end
    return id:gsub("%-", ""):lower()
end

function Session:ResolveLobbyId(id)
    if type(id) == "table" and type(id.Id) == "function" then id = id:Id() end
    if type(id) ~= "string" or id == "" then return nil end
    if self.lobbies[id] then return id end
    local folded = foldLobbyId(id)
    if folded == "" then return nil end
    for key, entry in pairs(self.lobbies) do
        if foldLobbyId(key) == folded or foldLobbyId(entry.id) == folded then
            return entry.id
        end
    end
    return nil
end

function Session:GetLobby(id)
    local resolved = self:ResolveLobbyId(id)
    if not resolved then return nil end
    return self:WrapLobby(resolved)
end

function Session:FireLobbies()
    if self.firingLobbies then return end
    self.firingLobbies = true
    pcall(function()
        local list = self:Lobbies()
        local listeners = copyList(self.lobbyListeners)
        for i = 1, #listeners do listeners[i](list) end
    end)
    self.firingLobbies = false
end

function Session:PurgeLobbies()
    local t = now()
    local changed = false
    for id, entry in pairs(self.lobbies) do
        if not entry.localListed and t - (entry.seen or 0) > LOBBY_TTL then
            if self.joined and self.joined.id == id then
                self:DropLobbyChannel(entry)
                self.joined = nil
                self.relayHost = nil
                self.lobbyRole = nil
            end
            self.lobbies[id] = nil
            changed = true
        end
    end
    return changed
end

function Session:Lobbies()
    self:PurgeLobbies()
    local list = {}
    for _, entry in pairs(self.lobbies) do list[#list + 1] = entry end
    table.sort(list, function(a, b) return (a.seen or 0) > (b.seen or 0) end)
    local out = {}
    for i = 1, #list do out[i] = self:WrapLobby(list[i].id) end
    return out
end

function Session:RemoveLobby(id)
    local entry = self.lobbies[id]
    if not entry then return end
    self:CancelLobbyAsk(id)
    self:DropReannounce(id)
    self:DropLobbyAds(id)
    local mine = (self.joined and self.joined.id == id) or (self.hosted and self.hosted.id == id)
    if mine then self:DropLobbyChannel(entry) end
    self.lobbies[id] = nil
    if self.hosted and self.hosted.id == id then self.hosted = nil end
    if self.joined and self.joined.id == id then
        self.joined = nil
        self.relayHost = nil
        self.lobbyRole = nil
        if self.pendingJoin and self.pendingJoin.id == id then self.pendingJoin = nil end
    end
    self:FireLobbies()
end

function Session:UpsertLobby(desc, localListed)
    if type(desc) ~= "table" or type(desc.id) ~= "string" or desc.id == "" then return nil end
    if desc.delist then
        self:RemoveLobby(desc.id)
        return nil
    end
    local entry = self.lobbies[desc.id]
    local created = not entry
    local changed = created
    if not entry then
        entry = { id = desc.id }
        self.lobbies[desc.id] = entry
    end
    local members = desc.members
    if type(members) ~= "table" or #members == 0 then
        members = { desc.host }
    end
    local oldCount = entry.members and #entry.members or -1
    if entry.title ~= desc.title or entry.capacity ~= desc.capacity or oldCount ~= #members then
        changed = true
    end
    entry.title = desc.title or ""
    entry.capacity = desc.capacity
    entry.info = desc.info
    entry.hostName = desc.host
    entry.hostPlayer = desc.host and self:Intern(desc.host) or entry.hostPlayer
    local rev = tonumber(desc.rev)
    if rev and entry.rev and rev < entry.rev then
        entry.seen = now()
        entry.announced = entry.seen
        self:CancelLobbyAsk(desc.id)
        return entry
    end
    if rev then entry.rev = rev end
    local seated = self:InLobby(desc.id) or (self.hosted and self.hosted.id == desc.id)
    if not seated then
        entry.members = members
    elseif localListed then
        entry.members = members
    end
    entry.seen = now()
    entry.announced = entry.seen
    self:CancelLobbyAsk(desc.id)
    if desc.hasPassword ~= nil then
        local flag = desc.hasPassword and true or false
        if entry.hasPassword ~= flag then changed = true end
        entry.hasPassword = flag
    end
    if type(desc.spectators) == "number" then
        if entry.spectatorCap ~= desc.spectators then changed = true end
        entry.spectatorCap = desc.spectators
    else
        entry.spectatorCap = entry.spectatorCap or 0
    end
    local watching = type(desc.watching) == "table" and desc.watching or (entry.watching or {})
    local oldWatch = entry.watching and #entry.watching or -1
    if oldWatch ~= #watching then changed = true end
    if not seated or localListed then
        entry.watching = watching
    end
    entry.pending = entry.pending or {}
    if localListed then entry.localListed = true end
    if self.hosted and self.hosted.id == desc.id then
        self.hosted = entry
        entry.localListed = true
    end
    if created and not localListed then self:FireLobby(desc.id) end
    if changed then self:FireLobbies() end
    if self.debug and changed and not localListed then
        self:Log("lobby %s %q players=%d", tostring(entry.id), tostring(entry.title or ""), #(entry.members or {}))
    end
    return entry
end

function Session:LobbyDescriptor(entry)
    return {
        id = entry.id,
        title = entry.title,
        capacity = entry.capacity,
        host = self:MyName(),
        members = entry.members,
        watching = entry.watching or {},
        spectators = entry.spectatorCap or 0,
        hasPassword = (entry.password ~= nil and entry.password ~= "") or entry.hasPassword or false,
        info = entry.info,
        rev = entry.rev or 0,
    }
end

function Session:Advertise(entry, reason)
    local channelId = self.BoardChannelId and self:BoardChannelId() or self.channelId
    if not entry or not channelId then
        self.advertisePending = entry or self.advertisePending
        return false
    end
    local okPack, encoded, checksum = pcall(packValue, self:LobbyDescriptor(entry))
    if not okPack then return false end
    local chunks = chunkWire("Y", entry.id, encoded, checksum)
    for i = 1, #chunks do
        self:Enqueue({
            text = chunks[i],
            routes = { { kind = "broadcast", channel = "CHANNEL", target = channelId } },
            prio = PRIO_DISCOVERY,
        })
    end
    entry.seen = now()
    entry.announced = entry.seen
    entry.advertisedAt = now()
    if reason == "tick" then
        local delay = entry.adDelay or LOBBY_AD_MIN
        entry.adDelay = math.min(LOBBY_AD_MAX, delay * 2)
    else
        entry.adDelay = LOBBY_AD_MIN
    end
    self.advertisePending = nil
    return true
end

function Session:Announce(lobby)
    local entry
    if lobby ~= nil then
        local id = self:ResolveLobbyId(lobby)
        entry = id and self.lobbies[id]
    else
        entry = self.hosted
    end
    if not entry or not self.hosted or self.hosted.id ~= entry.id then return false end
    return self:Advertise(entry)
end

local function newUuid()
    local b = {}
    local raw = Crypto:Random(16)
    if type(raw) == "string" and #raw >= 16 then
        for i = 1, 16 do b[i] = raw:byte(i) end
    else
        for i = 1, 16 do b[i] = math.random(0, 255) end
    end
    b[7] = (b[7] % 16) + 64
    b[9] = (b[9] % 64) + 128
    return string.format(
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8],
        b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16]
    )
end

function Session:LobbyChannelName(id)
    local token = foldLobbyId(id):sub(1, 8)
    if token == "" then token = "lobby" end
    -- Must not start with the board channel name. LeaveChannelByName and
    -- GetChannelName otherwise hit LMPDebug when leaving LMPDebug<hex>.
    local name = "L" .. token
    local board = (self.channelName or ""):gsub("[^%w]", ""):lower()
    if board ~= "" and (name:lower() == board or name:lower():sub(1, #board) == board or board:sub(1, #name) == name:lower()) then
        name = "M" .. token
    end
    if #name > 31 then name = name:sub(1, 31) end
    return name
end

function Session:CancelLobbyAsk(id)
    if self.lobbyAsks then self.lobbyAsks[id] = nil end
end

function Session:LobbyAsk(id)
    self.lobbyAsks = self.lobbyAsks or {}
    local rec = self.lobbyAsks[id]
    if not rec then
        rec = {}
        self.lobbyAsks[id] = rec
    end
    return rec
end

function Session:DropReannounce(id)
    if not id then return end
    local i = 1
    while i <= #self.queue do
        local text = self.queue[i].text
        local kind, lobbyId
        if type(text) == "string" then
            local f = fieldsN(text, 2)
            kind, lobbyId = f[1], f[2]
        end
        if kind == "R" and lobbyId == id then
            table.remove(self.queue, i)
        else
            i = i + 1
        end
    end
end

function Session:RequestReannounce(entry)
    local channelId = self.BoardChannelId and self:BoardChannelId() or self.channelId
    if not entry or not channelId then return false end
    self:Enqueue({
        text = table.concat({ "R", entry.id }, SEP),
        routes = { { kind = "broadcast", channel = "CHANNEL", target = channelId } },
        prio = PRIO_DISCOVERY,
    })
    if self.debug then self:Log("ask reannounce %s", tostring(entry.id)) end
    return true
end

function Session:OnReannounce(player, id)
    if type(id) ~= "string" or id == "" then return end
    if player and self:IsMe(player) then return end
    local resolved = self:ResolveLobbyId(id) or id
    if self.hosted and self.lobbies[self.hosted.id] and self.hosted.id == resolved then
        if self.debug then self:Log("reannounce %s", tostring(resolved)) end
        self:Announce(resolved)
        return
    end
    local entry = self.lobbies[resolved]
    if not entry or entry.localListed then return end
    self:DropReannounce(resolved)
    local rec = self:LobbyAsk(resolved)
    rec.due = nil
    if not rec.askedAt then
        local t = now()
        rec.askedAt = t
        rec.deadline = t + LOBBY_ASK_WAIT
    end
end

function Session:PumpLobbyAsks()
    local t = now()
    local drop = {}
    for id, entry in pairs(self.lobbies) do
        local mine = entry.localListed or (self.hosted and self.hosted.id == id)
        if mine then
            self:CancelLobbyAsk(id)
        else
            local rec = self.lobbyAsks and self.lobbyAsks[id]
            if rec and rec.deadline and t >= rec.deadline then
                drop[#drop + 1] = id
            else
                local announced = entry.announced or entry.seen or 0
                if t - announced > LOBBY_QUIET and not (rec and rec.askedAt) then
                    if not rec or not rec.due then
                        rec = self:LobbyAsk(id)
                        rec.due = t + math.random() * LOBBY_ASK_SPAN
                    end
                    if rec.due and t >= rec.due then
                        if self:RequestReannounce(entry) then
                            rec.due = nil
                            rec.askedAt = t
                            rec.deadline = t + LOBBY_ASK_WAIT
                        else
                            rec.due = t + 1
                        end
                    end
                end
            end
        end
    end
    for i = 1, #drop do
        if self.debug then self:Log("lobby expired %s", tostring(drop[i])) end
        self:RemoveLobby(drop[i])
    end
end

function Session:DropLobbyAds(id)
    if not id then return end
    local i = 1
    while i <= #self.queue do
        local item = self.queue[i]
        local text = item and item.text
        local kind, lobbyId
        if type(text) == "string" then
            local f = fieldsN(text, 3)
            kind, lobbyId = f[1], f[2]
        end
        if kind == "Y" and lobbyId == id then
            table.remove(self.queue, i)
        else
            i = i + 1
        end
    end
    if self.advertisePending and self.advertisePending.id == id then
        self.advertisePending = nil
    end
end

function Session:ForgetListings()
    local keep = {}
    if self.hosted then keep[self.hosted.id] = true end
    if self.joined then keep[self.joined.id] = true end
    for id in pairs(self.lobbies) do
        if not keep[id] then self.lobbies[id] = nil end
    end
    self:FireLobbies()
end

function Session:InLobby(id)
    id = self:ResolveLobbyId(id) or id
    if self.joined and self.joined.id == id then return true end
    if self.hosted and self.hosted.id == id then return true end
    return false
end

function Session:ResolveLobbyBroadcast(channel)
    local entry
    if channel == "LOBBY" then
        entry = self.joined or self.hosted
    elseif type(channel) == "table" and type(channel.Id) == "function" then
        local id = self:ResolveLobbyId(channel)
        entry = id and self.lobbies[id] or nil
        if entry and not self:InLobby(id) then entry = nil end
    end
    if entry and entry.wantChannel and not entry.channelId then
        self:TryJoinLobbyChannel(entry)
    end
    return entry
end

function Session:LobbyChannelId(entry)
    if not entry or not entry.channelName then return entry and entry.channelId or nil end
    if GetChannelName then
        local ok, id, name = pcall(GetChannelName, entry.channelName)
        if ok and type(id) == "number" and id > 0 and (type(name) ~= "string" or name:lower() == entry.channelName:lower()) then
            entry.channelId = id
            return id
        end
        if entry.channelId then
            local okId, seenId, seenName = pcall(GetChannelName, entry.channelId)
            if okId and type(seenId) == "number" and seenId > 0 and type(seenName) == "string" and seenName:lower() == entry.channelName:lower() then
                return seenId
            end
            entry.channelId = nil
        end
    end
    return entry.channelId
end

function Session:WantLobbyChannel(entry)
    if not entry then return end
    local name = self:LobbyChannelName(entry.id)
    if entry.channelName ~= name then
        entry.joinTries = 0
        entry.nextJoin = nil
        entry.channelId = nil
    end
    entry.channelName = name
    entry.wantChannel = true
    if not entry.joinTries then entry.joinTries = 0 end
    if not entry.channelWait then entry.channelWait = now() end
end

function Session:DropLobbyChannel(entry)
    if not entry or not entry.channelName then return end
    local name = entry.channelName
    local board = self.channelName
    if LeaveChannelByName and name ~= board then pcall(LeaveChannelByName, name) end
    entry.wantChannel = false
    entry.channelId = nil
    entry.channelName = nil
    entry.joinTries = 0
    entry.nextJoin = nil
    if self.TryJoinChannel then self:TryJoinChannel() end
end

function Session:TryJoinLobbyChannel(entry)
    if not entry or not entry.wantChannel or not entry.channelName then return end
    if self:LobbyChannelId(entry) then
        if self.debug and entry._debugChannel ~= entry.channelId then
            entry._debugChannel = entry.channelId
            self:Log("lobby channel %s #%s", tostring(entry.channelName), tostring(entry.channelId))
        end
        self:HideNamedChannel(entry.channelName)
        return
    end
    if not self:ChannelReady() then return end
    local t = now()
    if entry.nextJoin and t < entry.nextJoin then return end
    if (entry.joinTries or 0) >= 16 then return end
    entry.joinTries = (entry.joinTries or 0) + 1
    entry.nextJoin = t + 0.5
    local join = JoinTemporaryChannel or JoinChannelByName
    if join then pcall(join, entry.channelName) end
    if self:LobbyChannelId(entry) then self:HideNamedChannel(entry.channelName) end
end

function Session:ListLobby(desc)
    desc = desc or {}
    if self.joined and not (self.hosted and self.joined.id == self.hosted.id) then return nil end
    if self.hosted and self.lobbies[self.hosted.id] then return self:WrapLobby(self.hosted.id) end
    local id = newUuid()
    while self.lobbies[id] do id = newUuid() end
    local me = self:MyName()
    local entry = self:UpsertLobby({
        id = id,
        title = desc.title or "",
        capacity = desc.capacity,
        host = me,
        members = { me },
        info = desc.info,
    }, true)
    if not entry then return nil end
    self.hosted = entry
    self.joined = entry
    self.relayHost = nil
    entry.localListed = true
    local password = desc.password
    if type(password) ~= "string" or password == "" then password = nil end
    local spectatorCap = tonumber(desc.spectators) or 0
    if spectatorCap < 0 then spectatorCap = 0 end
    entry.password = password
    entry.hasPassword = password ~= nil
    entry.spectatorCap = spectatorCap
    entry.watching = entry.watching or {}
    self.lobbyRole = "player"
    self:Advertise(entry)
    self:WantLobbyChannel(entry)
    self:TryJoinLobbyChannel(entry)
    self:FireLobby(id)
    if self.debug then self:Log("list lobby %s %q", tostring(id), tostring(entry.title or "")) end
    return self:WrapLobby(id)
end

function Session:DelistLobby()
    local entry = self.hosted
    if not entry then return false end
    if self.debug then self:Log("delist %s", tostring(entry.id)) end
    local channelId = self.BoardChannelId and self:BoardChannelId() or self.channelId
    if channelId then
        self:Enqueue({
            text = table.concat({ "N", entry.id }, SEP),
            routes = { { kind = "broadcast", channel = "CHANNEL", target = channelId } },
            prio = PRIO_DISCOVERY,
        })
    end
    self:RemoveLobby(entry.id)
    return true
end

local function splitNames(packed)
    local list = {}
    if type(packed) == "string" and packed ~= "" then
        for name in packed:gmatch("([^\002]+)") do list[#list + 1] = name end
    end
    return list
end

function Session:OnJoinResult(fn)
    self.joinListeners = self.joinListeners or {}
    self.joinListeners[#self.joinListeners + 1] = fn
end

function Session:JoinResult(id, accepted, reason)
    if self.debug then
        self:Log("join %s %s%s", tostring(id), accepted and "accepted" or "rejected", (reason and reason ~= "") and (" " .. tostring(reason)) or "")
    end
    local listeners = self.joinListeners
    if not listeners then return end
    for i = 1, #listeners do listeners[i](id, accepted and true or false, reason) end
end

function Session:RejectJoin(player, id, reason)
    local routes = self:Routes(player, false)
    if #routes == 0 then return end
    self:Enqueue({
        text = table.concat({ "K", id, reason or "full" }, SEP),
        routes = routes,
        prio = PRIO_DATA,
    })
end

function Session:SeatOpen(entry, role)
    if role == "S" then
        local cap = entry.spectatorCap or 0
        return cap > 0 and #(entry.watching or {}) < cap
    end
    if entry.capacity and entry.capacity > 0 and #entry.members >= entry.capacity then return false end
    return true
end

function Session:SendRoster(entry)
    local text = table.concat({
        "M", entry.id,
        table.concat(entry.members or {}, "\002"),
        table.concat(entry.watching or {}, "\002"),
    }, SEP)
    local function tell(name)
        local player = self:Intern(name)
        if player and not self:IsMe(player) then
            local routes = self:Routes(player, false)
            if #routes > 0 then
                self:Enqueue({ text = text, routes = routes, prio = PRIO_DATA })
            end
        end
    end
    for i = 1, #(entry.members or {}) do tell(entry.members[i]) end
    for i = 1, #(entry.watching or {}) do tell(entry.watching[i]) end
end

local function contains(self, list, player)
    for i = 1, #(list or {}) do
        local member = self:Intern(list[i])
        if member and member:Same(player) then return true end
    end
    return false
end

function Session:TellJoin(player, id, nonce)
    local seen = {}
    local function send(target)
        if not target or seen[target.key] then return end
        seen[target.key] = true
        local routes = self:Routes(target, false)
        if #routes == 0 then return end
        self:Enqueue({
            text = table.concat({ "H", id, Crypto:Hex(nonce) }, SEP),
            routes = routes,
            prio = PRIO_DATA,
        })
    end
    send(player)
    send(self:ResolveForeverPlayer(player))
    send(self:OtherForeverMatch(player))
end

function Session:OnJoin(player, id, role, proof)
    id = self:ResolveLobbyId(id) or id
    player = self:ResolveForeverPlayer(player) or player
    local entry = self.hosted and self.hosted.id == id and self.lobbies[id]
    if not entry or not player then return end
    if self:IsMe(player) then
        player = self:OtherForeverMatch(player)
        if not player or self:IsMe(player) then return end
    end
    role = role == "S" and "S" or "P"
    if contains(self, entry.members, player) or contains(self, entry.watching, player) then
        self:SendRoster(entry)
        return
    end
    if entry.password and entry.password ~= "" then
        entry.pending = entry.pending or {}
        if not proof or proof == "" then
            if not self:SeatOpen(entry, role) then
                self:RejectJoin(player, id, role == "S" and "spectators" or "full")
                return
            end
            local nonce = Crypto:Random(16)
            entry.pending[player.key] = { nonce = nonce, role = role }
            self:TellJoin(player, id, nonce)
            return
        end
        local pendingKey, pending
        for key, rec in pairs(entry.pending) do
            if rec and rec.nonce and proof == Crypto:Hex(Crypto:MAC(entry.password, rec.nonce)) then
                pendingKey, pending = key, rec
                break
            end
        end
        if not pending then
            self:RejectJoin(player, id, "password")
            return
        end
        role = pending.role or role
        entry.pending[pendingKey] = nil
    end
    if not self:SeatOpen(entry, role) then
        self:RejectJoin(player, id, role == "S" and "spectators" or "full")
        return
    end
    local name = self:WireName(player)
    if role == "S" then
        entry.watching = entry.watching or {}
        entry.watching[#entry.watching + 1] = name
    else
        entry.members[#entry.members + 1] = name
    end
    entry.seen = now()
    entry.rev = (entry.rev or 0) + 1
    self:SendRoster(entry)
    self:Advertise(entry)
    self:FireLobbies()
end

function Session:OnChallenge(player, id, hexNonce)
    id = self:ResolveLobbyId(id) or id
    local pending = self.pendingJoin
    if not pending or pending.id ~= id or not pending.password or not player then return end
    local entry = self.lobbies[id]
    player = self:ResolveForeverPlayer(player) or player
    if not entry or not entry.hostPlayer or not self:ForeverRelated(player, entry.hostPlayer) then return end
    local nonce = Crypto:Unhex(hexNonce)
    if not nonce or nonce == "" then return end
    local routes = self:Routes(entry.hostPlayer, false)
    if #routes == 0 then return end
    self:Enqueue({
        text = table.concat({
            "J", id, pending.spectator and "S" or "P", Crypto:Hex(Crypto:MAC(pending.password, nonce)),
        }, SEP),
        routes = routes,
        prio = PRIO_DATA,
    })
end

function Session:OnReject(id, reason)
    id = self:ResolveLobbyId(id) or id
    if not id or id == "" then return end
    if self.pendingJoin and self.pendingJoin.id == id then self.pendingJoin = nil end
    local entry = self.lobbies[id]
    if entry and not self:InLobby(id) then
        entry.password = nil
        self:DropLobbyChannel(entry)
    end
    self:JoinResult(id, false, (reason and reason ~= "") and reason or "full")
end

function Session:OnRoster(id, packedPlayers, packedWatchers)
    id = self:ResolveLobbyId(id) or id
    local members = splitNames(packedPlayers)
    local watching = splitNames(packedWatchers)
    if #members == 0 then return end
    local entry = self.lobbies[id]
    if not entry then
        entry = self:UpsertLobby({
            id = id,
            host = members[1],
            members = members,
            watching = watching,
        }, false)
        if not entry then return end
    end
    entry.members = members
    entry.watching = watching
    entry.seen = now()
    entry.rev = (entry.rev or 0) + 1
    local role
    for i = 1, #members do
        local player = self:Intern(members[i], nil, true)
        if player and self:IsMe(player) then role = "player" end
    end
    for i = 1, #watching do
        local player = self:Intern(watching[i])
        if player and self:IsMe(player) then role = "spectator" end
    end
    if role then
        self.joined = entry
        self.lobbyRole = role
        if role == "player" and entry.hostPlayer and not self:IsMe(entry.hostPlayer) then
            self.relayHost = entry.hostPlayer
        else
            self.relayHost = nil
            if role == "player" and entry.hostPlayer and self:IsMe(entry.hostPlayer) then
                self.hosted = entry
            end
        end
        self:WantLobbyChannel(entry)
        self:TryJoinLobbyChannel(entry)
        if self.pendingJoin and self.pendingJoin.id == id then
            self.pendingJoin = nil
            self:JoinResult(id, true)
        end
    elseif self.joined and self.joined.id == entry.id then
        self:DropLobbyChannel(entry)
        self.joined = nil
        self.relayHost = nil
        self.lobbyRole = nil
    end
    self:FireLobbies()
end

function Session:OnLeave(player, id)
    id = self:ResolveLobbyId(id) or id
    player = self:ResolveForeverPlayer(player) or player
    local entry = self.hosted and self.hosted.id == id and self.lobbies[id]
    if not entry or not player then return end
    local function keep(list)
        local nextList = {}
        for i = 1, #(list or {}) do
            local member = self:Intern(list[i])
            if not (member and member:Same(player)) then nextList[#nextList + 1] = list[i] end
        end
        return nextList
    end
    entry.members = keep(entry.members)
    entry.watching = keep(entry.watching)
    entry.seen = now()
    entry.rev = (entry.rev or 0) + 1
    self:SendRoster(entry)
    self:Advertise(entry)
    self:FireLobbies()
end

function Session:Join(lobby, opts)
    if type(opts) == "string" then opts = { password = opts } end
    opts = opts or {}
    local spectator = opts.spectator and true or false
    local password = opts.password
    if type(password) ~= "string" or password == "" then password = nil end
    local id = self:ResolveLobbyId(lobby)
    local entry = id and self.lobbies[id]
    if not entry or not entry.hostPlayer then return false end
    if self.joined and self.joined.id ~= id then return false end
    if self:IsMe(entry.hostPlayer) and not self:OtherForeverMatch(entry.hostPlayer) then
        self.joined = entry
        self.hosted = entry
        self.lobbyRole = "player"
        self:WantLobbyChannel(entry)
        self:TryJoinLobbyChannel(entry)
        return true
    end
    if entry.hasPassword and not password and not (entry.password and entry.password ~= "") then
        self:JoinResult(id, false, "password")
        return false
    end
    if password then entry.password = password end
    local routes = self:Routes(entry.hostPlayer, false)
    if #routes == 0 then
        self:JoinResult(id, false, "no-route")
        return false
    end
    if self.debug then self:Log("join %s %s", tostring(id), spectator and "spectator" or "player") end
    self.pendingJoin = { id = id, password = entry.password, spectator = spectator }
    self:WantLobbyChannel(entry)
    self:TryJoinLobbyChannel(entry)
    self:Enqueue({
        text = table.concat({ "J", id, spectator and "S" or "P", "" }, SEP),
        routes = routes,
        prio = PRIO_DATA,
    })
    return true
end

function Session:Leave()
    local entry = self.joined
    if not entry then return false end
    if self.hosted and self.hosted.id == entry.id then return self:DelistLobby() end
    if self.debug then self:Log("leave %s", tostring(entry.id)) end
    self:DropLobbyChannel(entry)
    local host = entry.hostPlayer
    self.joined = nil
    self.relayHost = nil
    self.lobbyRole = nil
    self.pendingJoin = nil
    if host then
        local routes = self:Routes(host, false)
        if #routes > 0 then
            self:Enqueue({
                text = table.concat({ "V", entry.id }, SEP),
                routes = routes,
                prio = PRIO_DATA,
            })
        end
    end
    return true
end

function Session:SerializeLobby(lobby)
    local id = self:ResolveLobbyId(lobby)
    local entry = id and self.lobbies[id]
    if not entry then return nil end
    local seated = self:InLobby(entry.id)
    local hosted = self.hosted and self.hosted.id == entry.id
    local relay
    if seated and self.relayHost then
        relay = self.relayHost.name or self.relayHost.heardName
    end
    return {
        v = 1,
        id = entry.id,
        title = entry.title or "",
        capacity = entry.capacity,
        hostName = entry.hostName,
        members = copyList(entry.members or {}),
        watching = copyList(entry.watching or {}),
        spectatorCap = entry.spectatorCap or 0,
        hasPassword = entry.hasPassword and true or nil,
        password = entry.password,
        info = copyPlain and copyPlain(entry.info, 0) or entry.info,
        localListed = entry.localListed and true or nil,
        wantChannel = entry.wantChannel and true or nil,
        hosted = hosted or nil,
        seated = seated or nil,
        lobbyRole = (self.joined and self.joined.id == entry.id) and self.lobbyRole or nil,
        relayHostName = relay,
    }
end

function Session:DeserializeLobby(data)
    if type(data) ~= "table" or type(data.id) ~= "string" or data.id == "" then return nil end
    local entry = self:UpsertLobby({
        id = data.id,
        title = data.title,
        capacity = data.capacity,
        host = data.hostName,
        members = data.members,
        watching = data.watching,
        spectators = data.spectatorCap,
        hasPassword = data.hasPassword,
        info = data.info,
    }, data.localListed or data.hosted)
    if not entry then return nil end
    if type(data.password) == "string" and data.password ~= "" then
        entry.password = data.password
        entry.hasPassword = true
    end
    if data.hosted then
        self.hosted = entry
        self.joined = entry
        self.relayHost = nil
        self.lobbyRole = "player"
        entry.localListed = true
        self:WantLobbyChannel(entry)
        self:TryJoinLobbyChannel(entry)
        self:Advertise(entry)
    elseif data.seated then
        self.joined = entry
        self.lobbyRole = data.lobbyRole or "player"
        if data.relayHostName then
            self.relayHost = self:Intern(data.relayHostName)
        elseif entry.hostPlayer and not self:IsMe(entry.hostPlayer) and self.lobbyRole == "player" then
            self.relayHost = entry.hostPlayer
        end
        self:WantLobbyChannel(entry)
        self:TryJoinLobbyChannel(entry)
    elseif data.wantChannel then
        self:WantLobbyChannel(entry)
    end
    return self:WrapLobby(entry.id)
end

function Session:OnUpdate()
    if self.locked and C_ChatInfo and C_ChatInfo.InChatMessagingLockdown then
        local ok, locked = pcall(C_ChatInfo.InChatMessagingLockdown)
        if ok and not locked then self:SetLocked(false) end
    end
    self:RunTimers()
    self:TryJoinChannel()
    self:TryJoinLobbyChannel(self.joined or self.hosted)
    self:Heartbeat()
    if self.hosted and self.lobbies[self.hosted.id] then
        local delay = self.hosted.adDelay or LOBBY_AD_MIN
        if not self.hosted.advertisedAt or now() - self.hosted.advertisedAt >= delay then
            self:Advertise(self.hosted, "tick")
        end
    end
    if self.PumpLobbyAsks then self:PumpLobbyAsks() end
    if self:PurgeLobbies() then self:FireLobbies() end
    if self.PumpDiscover then self:PumpDiscover() end
    self:ExpireChunks()
    self:PumpReliable()
    self:Flush()
end

function Session:NoteSelf()
    self.selfNonce = tostring(math.random(100000, 999999))
    local me = self:Me()
    if not me then return end
    self:After(0.2, function()
        self:Enqueue({
            text = table.concat({ "S", self.selfNonce }, SEP),
            routes = { { kind = "whisper", player = me } },
            prio = PRIO_DISCOVERY,
        })
    end)
end

ns.sealed = true
