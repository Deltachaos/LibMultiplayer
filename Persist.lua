local Lib = LibStub:GetLibrary("LibMultiplayer-1.0", true)
local ns = Lib and Lib._ns
if not ns or ns.sealed then return end

local Session = ns.Session
local now = ns.now
local copyList = ns.copyList
local secret = ns.secret

local SNAPSHOT = 1

local function copyPlain(value, depth)
    local kind = type(value)
    if kind == "string" or kind == "number" or kind == "boolean" then return value end
    if kind ~= "table" or (depth or 0) > 4 then return nil end
    local out = {}
    for key, item in pairs(value) do
        local tk, tv = type(key), type(item)
        if (tk == "string" or tk == "number") and not secret(key) and not secret(item) then
            if tv == "string" or tv == "number" or tv == "boolean" then
                out[key] = item
            elseif tv == "table" then
                out[key] = copyPlain(item, (depth or 0) + 1)
            end
        end
    end
    return out
end
ns.copyPlain = copyPlain

local function playerRecord(player)
    return {
        name = player.name,
        heardName = player.heardName,
        battleTag = player.battleTag,
        bnetAccountID = player.bnetAccountID,
        gameAccountID = player.gameAccountID,
        faction = player.faction,
        viaChannel = player.viaChannel and true or nil,
        onChannel = player.onChannel and true or nil,
        direct = player.direct and true or nil,
        online = player.online,
    }
end

local function restorePlayer(session, rec)
    if type(rec) ~= "table" or type(rec.name) ~= "string" or rec.name == "" then return nil end
    local player = session:Intern(rec.name, rec.heardName)
    if not player then return nil end
    if rec.heardName then player.heardName = rec.heardName end
    if rec.battleTag then player.battleTag = rec.battleTag end
    if rec.bnetAccountID then player.bnetAccountID = rec.bnetAccountID end
    if rec.gameAccountID then
        player.gameAccountID = rec.gameAccountID
        session.byGame[rec.gameAccountID] = player
    end
    if rec.faction then player.faction = rec.faction end
    if rec.onChannel then player.onChannel = true end
    if rec.direct then player.direct = true end
    if rec.online == false then player.online = false end
    return player
end

function Session:Serialize()
    local players = {}
    for _, player in pairs(self.byKey) do
        if player.name and not player.isSelf then
            players[#players + 1] = playerRecord(player)
        end
    end
    table.sort(players, function(a, b) return (a.name or "") < (b.name or "") end)

    local out = {}
    for _, stream in pairs(self.out) do
        local player = stream.player
        if player and player.name then
            local pending = {}
            for _, msg in pairs(stream.pending) do
                if msg.state ~= "done" and type(msg.encoded) == "string" then
                    pending[#pending + 1] = {
                        seq = msg.seq,
                        encoded = msg.encoded,
                        checksum = msg.checksum,
                        tries = msg.tries,
                    }
                end
            end
            table.sort(pending, function(a, b) return (a.seq or 0) < (b.seq or 0) end)
            out[#out + 1] = {
                name = player.name,
                seq = stream.seq,
                unacked = stream.unacked,
                pending = pending,
            }
        end
    end
    table.sort(out, function(a, b) return (a.name or "") < (b.name or "") end)

    local inn = {}
    for key, stream in pairs(self.inn) do
        local player = self.byKey[key]
        if player and player.name then
            inn[#inn + 1] = { name = player.name, expect = stream.expect }
        end
    end
    table.sort(inn, function(a, b) return (a.name or "") < (b.name or "") end)

    local lobbies = {}
    for _, entry in pairs(self.lobbies) do
        local rec = self:SerializeLobby(entry.id)
        if rec then lobbies[#lobbies + 1] = rec end
    end
    table.sort(lobbies, function(a, b) return (a.id or "") < (b.id or "") end)

    return {
        v = SNAPSHOT,
        prefix = self.prefix,
        channelName = self.channelName,
        wantChannel = self.wantChannel and true or nil,
        players = players,
        out = out,
        inn = inn,
        lobbies = lobbies,
        hostedId = self.hosted and self.hosted.id or nil,
        joinedId = self.joined and self.joined.id or nil,
        lobbyRole = self.lobbyRole,
        relayHostName = self.relayHost and (self.relayHost.name or self.relayHost.heardName) or nil,
        broadcastId = self.broadcastId,
        discovery = self:SerializeDiscovery(),
        discoveryBroadcasts = self:SerializeDiscoveryBroadcasts(),
    }
end

function Session:SerializeDiscovery()
    local list = {}
    for _, rec in pairs(self.discoverCache or {}) do
        if type(rec.name) == "string" and rec.name ~= "" then
            list[#list + 1] = {
                name = rec.name,
                asked = rec.asked,
                accepted = rec.accepted,
            }
        end
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

function Session:SerializeDiscoveryBroadcasts()
    local out = {}
    for key, at in pairs(self.discoverBroadcasts or {}) do
        if type(key) == "string" and type(at) == "number" then out[key] = at end
    end
    return out
end

function Session:Deserialize(data)
    if type(data) ~= "table" or data.v ~= SNAPSHOT then return false end
    if data.prefix and data.prefix ~= self.prefix then return false end
    local t = now()

    local recs = data.players or {}
    for i = 1, #recs do restorePlayer(self, recs[i]) end

    self.out = {}
    local outs = data.out or {}
    for i = 1, #outs do
        local rec = outs[i]
        local player = rec and rec.name and self:Intern(rec.name)
        if player then
            local stream = self:OutStream(player)
            stream.seq = tonumber(rec.seq) or stream.seq
            stream.unacked = tonumber(rec.unacked) or 1
            local pending = rec.pending or {}
            for p = 1, #pending do
                local msg = pending[p]
                local seq = tonumber(msg.seq)
                if seq and type(msg.encoded) == "string" then
                    stream.pending[seq] = {
                        seq = seq,
                        encoded = msg.encoded,
                        checksum = msg.checksum,
                        created = t,
                        tries = tonumber(msg.tries) or 0,
                        nextTry = t + (p - 1) * 0.25,
                        state = "wait",
                        callbacks = {},
                    }
                end
            end
            self:Advance(stream)
        end
    end

    self.inn = {}
    local inns = data.inn or {}
    for i = 1, #inns do
        local rec = inns[i]
        local player = rec and rec.name and self:Intern(rec.name)
        if player then
            local stream = self:InStream(player)
            stream.expect = tonumber(rec.expect) or 1
        end
    end

    self.lobbies = {}
    self.hosted = nil
    self.joined = nil
    self.relayHost = nil
    self.lobbyRole = nil
    local lobbies = data.lobbies or {}
    for i = 1, #lobbies do
        self:DeserializeLobby(lobbies[i])
    end

    local hostedId = self:ResolveLobbyId(data.hostedId)
    if hostedId and self.lobbies[hostedId] then
        self.hosted = self.lobbies[hostedId]
        self.hosted.localListed = true
        self:WantLobbyChannel(self.hosted)
    end
    local joinedId = self:ResolveLobbyId(data.joinedId)
    if joinedId and self.lobbies[joinedId] then
        self.joined = self.lobbies[joinedId]
        self.lobbyRole = data.lobbyRole or "player"
        if data.relayHostName then self.relayHost = self:Intern(data.relayHostName) end
        self:WantLobbyChannel(self.joined)
    end

    if type(data.broadcastId) == "number" then self.broadcastId = data.broadcastId end

    self.discoverCache = {}
    local discovery = data.discovery or {}
    for i = 1, #discovery do
        local rec = discovery[i]
        local player = rec and type(rec.name) == "string" and self:Intern(rec.name)
        if player then
            self.discoverCache[player.key] = {
                name = player.name,
                asked = tonumber(rec.asked),
                accepted = tonumber(rec.accepted),
            }
        end
    end
    self.discoverBroadcasts = {}
    if type(data.discoveryBroadcasts) == "table" then
        for key, at in pairs(data.discoveryBroadcasts) do
            if type(key) == "string" and type(at) == "number" then
                self.discoverBroadcasts[key] = at
            end
        end
    end

    if data.wantChannel and type(data.channelName) == "string" and data.channelName ~= "" then
        self:EnableChannel(data.channelName)
    end

    self:FireLobbies()
    return true
end
