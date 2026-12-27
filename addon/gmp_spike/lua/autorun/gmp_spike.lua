-- gmp: slice 1 youtube rip-and-play.
-- server owns queue + clock; backend (go) resolves/fetches/caches webm
-- renditions, serves signed https urls; clients play bare <video> in a
-- DHTML panel. drift anchors on state events + server time, never on
-- currentTime samples (slice 0: currentTime lies after seek).
-- path keeps spike name so dev-fetch bootstrap keeps working.

GMP = GMP or {}
GMP.Backend = CreateConVar("gmp_backend", "", FCVAR_ARCHIVE,
	"backend base host or url, e.g. gmp.preview.casuconsulto.click")
GMP.Secret = CreateConVar("gmp_secret", "", FCVAR_ARCHIVE + FCVAR_PROTECTED,
	"shared secret for the backend (server only)")
GMP.AdminOnly = CreateConVar("gmp_admin_only", "0", FCVAR_ARCHIVE,
	"1 = only admins may queue/skip/seek/clear")
if CLIENT then
	GMP.Volume = CreateClientConVar("gmp_volume", "1", true, false, "volume 0..1")
	GMP.MuteUnfocused = CreateClientConVar("gmp_mute_unfocused", "0", true, false,
		"mute when window loses focus")
end

function GMP.NormalizeBase(raw)
	raw = string.Trim(raw or "")
	raw = string.gsub(raw, "/+$", "")
	if raw == "" then return "" end
	if string.find(raw, "://", 1, true) then return raw end
	if string.match(raw, "^127%.") or string.match(raw, "^localhost") then
		return "http://" .. raw
	end
	return "https://" .. raw
end
function GMP.Base() return GMP.NormalizeBase(GMP.Backend:GetString()) end
function GMP.Log(fmt, ...) MsgN(string.format("[gmp] " .. fmt, ...)) end

GMP.Queue = GMP.Queue or {}
GMP.Now = GMP.Now or { state = "idle", item = nil, started_at = 0, offset_at_start = 0 }
function GMP.ExpectedPosition()
	local n = GMP.Now
	if not n.item then return 0 end
	if n.state ~= "playing" then return n.offset_at_start end
	return n.offset_at_start + (CurTime() - n.started_at)
end

if SERVER then
	util.AddNetworkString("gmp_state")
	util.AddNetworkString("gmp_cmd")
	util.AddNetworkString("gmp_search")
	util.AddNetworkString("gmp_search_results")
	util.AddNetworkString("gmp_notice")

	local function notice(ply, msg)
		if IsValid(ply) then
			net.Start("gmp_notice") net.WriteString(msg) net.Send(ply)
		else GMP.Log("%s", msg) end
	end

	local function broadcast()
		net.Start("gmp_state")
		net.WriteString(util.TableToJSON({
			now = { state = GMP.Now.state, item = GMP.Now.item,
				started_at = GMP.Now.started_at,
				offset_at_start = GMP.Now.offset_at_start,
				server_time = CurTime() },
			queue = GMP.Queue,
		}))
		net.Broadcast()
	end
	GMP.Broadcast = broadcast

	local function backendCall(method, path, body, onOk, onFail)
		local base = GMP.Base()
		if base == "" then
			if onFail then onFail("gmp_backend is not set") end
			return
		end
		HTTP({
			url = base .. path, method = method,
			headers = { Authorization = "Bearer " .. GMP.Secret:GetString() },
			type = "application/json",
			body = body and util.TableToJSON(body) or "",
			success = function(code, resp)
				local data = util.JSONToTable(resp or "")
				if code >= 200 and code < 300 and data then
					if onOk then onOk(data) end
				elseif onFail then
					onFail((data and (data.message or data.error)) or ("backend http " .. code))
				end
			end,
			failed = function(err)
				if onFail then onFail("backend unreachable: " .. tostring(err)) end
			end,
		})
	end

	local function pin(id, playing)
		if id then backendCall("POST", "/renditions/" .. id .. "/pin",
			{ playing = playing }, nil, nil) end
	end

	local function startItem(item)
		GMP.Now = { state = item.media_url and "playing" or "buffering",
			item = item, started_at = CurTime(), offset_at_start = 0 }
		pin(item.rendition_id, true)
		broadcast()
	end

	local function advance()
		if GMP.Now.item then pin(GMP.Now.item.rendition_id, false) end
		local nxt = table.remove(GMP.Queue, 1)
		if nxt then startItem(nxt)
		else
			GMP.Now = { state = "idle", item = nil, started_at = 0, offset_at_start = 0 }
			broadcast()
		end
	end
	GMP.Advance = advance

	local function pollJob(item)
		backendCall("GET", "/jobs/" .. item.job_id, nil, function(job)
			if job.state == "ready" and job.rendition then
				item.state = "ready"
				item.title = job.rendition.title
				item.duration = job.rendition.duration
				item.thumbnail = job.rendition.thumbnail
				item.rendition_id = job.rendition.rendition_id
				item.media_url = job.media_url
				if GMP.Now.item == item and GMP.Now.state == "buffering" then
					startItem(item)
				else broadcast() end
			elseif job.state == "failed" then
				item.state = "failed"
				item.error = job.error and (job.error.message or job.error.error) or "failed"
				if GMP.Now.item == item then advance() else broadcast() end
			else
				item.progress = job.progress or 0
				item.job_state = job.state
				if GMP.Now.item == item then broadcast() end
				timer.Simple(2, function()
					if item.state == "resolving" then pollJob(item) end
				end)
			end
		end, function(err)
			item.state = "failed" item.error = err
			if GMP.Now.item == item then advance() else broadcast() end
		end)
	end

	function GMP.QueueURL(url, ply)
		local item = { title = url, state = "resolving", progress = 0,
			requester = IsValid(ply) and ply:Nick() or "console" }
		backendCall("POST", "/resolve",
			{ source = "youtube", url = url, requester = item.requester },
			function(job)
				item.job_id = job.job_id
				if job.rendition then
					item.title = job.rendition.title
					item.duration = job.rendition.duration
					item.thumbnail = job.rendition.thumbnail
				end
				table.insert(GMP.Queue, item)
				notice(ply, "queued: " .. item.title)
				if not GMP.Now.item then advance() else broadcast() end
				if job.state == "ready" and job.rendition then
					item.state = "ready"
					item.rendition_id = job.rendition.rendition_id
					item.media_url = job.media_url
					if GMP.Now.item == item then startItem(item) else broadcast() end
				else pollJob(item) end
			end,
			function(err) notice(ply, "could not queue: " .. err) end)
	end

	local function canControl(ply)
		if not IsValid(ply) then return true end
		return not (GMP.AdminOnly:GetBool() and not ply:IsAdmin())
	end
	GMP.CanControl = canControl

	local lastCmd = {}
	net.Receive("gmp_cmd", function(_, ply)
		if not canControl(ply) then notice(ply, "admins only on this server") return end
		if lastCmd[ply] and CurTime() - lastCmd[ply] < 0.5 then return end
		lastCmd[ply] = CurTime()
		local action, arg = net.ReadString(), net.ReadString()
		if action == "queue" then GMP.QueueURL(arg, ply)
		elseif action == "skip" then advance()
		elseif action == "clear" then GMP.Queue = {} broadcast()
		elseif action == "pause" and GMP.Now.state == "playing" then
			GMP.Now.offset_at_start = GMP.ExpectedPosition()
			GMP.Now.state = "paused" broadcast()
		elseif action == "resume" and GMP.Now.state == "paused" then
			GMP.Now.started_at = CurTime() GMP.Now.state = "playing" broadcast()
		elseif action == "seek" and GMP.Now.item then
			GMP.Now.offset_at_start = math.max(0, tonumber(arg) or 0)
			GMP.Now.started_at = CurTime() broadcast()
		elseif action == "state" then broadcast() end
	end)

	net.Receive("gmp_search", function(_, ply)
		local query = net.ReadString()
		if #query < 2 or #query > 200 then return end
		backendCall("POST", "/search", { query = query, limit = 10 },
			function(data)
				net.Start("gmp_search_results")
				net.WriteString(util.TableToJSON(data.results or {}))
				net.Send(ply)
			end,
			function(err) notice(ply, "search failed: " .. err) end)
	end)

	timer.Create("gmp_track_end", 1, 0, function()
		local n = GMP.Now
		if n.state == "playing" and n.item and (n.item.duration or 0) > 0
			and GMP.ExpectedPosition() >= n.item.duration + 1 then
			advance()
		end
	end)

	hook.Add("PlayerSay", "gmp_chat", function(ply, text)
		local cmd, arg = string.match(text, "^!(%w+)%s*(.*)$")
		if not cmd or not canControl(ply) then return end
		cmd = string.lower(cmd)
		if cmd == "play" and arg ~= "" then GMP.QueueURL(arg, ply) return ""
		elseif cmd == "skip" then advance() return ""
		elseif cmd == "pause" and GMP.Now.state == "playing" then
			GMP.Now.offset_at_start = GMP.ExpectedPosition()
			GMP.Now.state = "paused" broadcast() return ""
		elseif cmd == "resume" and GMP.Now.state == "paused" then
			GMP.Now.started_at = CurTime() GMP.Now.state = "playing"
			broadcast() return ""
		end
	end)

	concommand.Add("gmp_queue_url", function(ply, _, args)
		if args[1] then GMP.QueueURL(args[1], ply) end
	end)
end

if CLIENT then
	net.Receive("gmp_notice", function()
		chat.AddText(Color(120, 220, 160), "[gmp] ", color_white, net.ReadString())
	end)
	local function sendCmd(action, arg)
		net.Start("gmp_cmd")
		net.WriteString(action) net.WriteString(arg or "")
		net.SendToServer()
	end
	GMP.SendCmd = sendCmd
	concommand.Add("gmp_play_url", function(_, _, args)
		if args[1] then sendCmd("queue", args[1]) end
	end)
	concommand.Add("gmp_skip", function() sendCmd("skip") end)
	concommand.Add("gmp_pause", function() sendCmd("pause") end)
	concommand.Add("gmp_resume", function() sendCmd("resume") end)
	concommand.Add("gmp_clear", function() sendCmd("clear") end)
	concommand.Add("gmp_seek", function(_, _, args) sendCmd("seek", args[1] or "0") end)

	net.Receive("gmp_state", function()
		local data = util.JSONToTable(net.ReadString())
		if not data then return end
		GMP.Queue = data.queue or {}
		local skew = CurTime() - (data.now.server_time or CurTime())
		GMP.Now = { state = data.now.state, item = data.now.item,
			started_at = (data.now.started_at or 0) + skew,
			offset_at_start = data.now.offset_at_start or 0 }
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			if ent.ApplyState then ent:ApplyState() end
		end
	end)

	-- request computer ui, first form: panel opens from the computer
	-- entity; type a search (or paste url), pick a result, it queues.
	-- literal world-keyboard typing is a later pass.
	local frameRef
	function GMP.OpenComputer()
		if IsValid(frameRef) then frameRef:Remove() end
		local frame = vgui.Create("DFrame")
		frameRef = frame
		frame:SetTitle("request computer")
		frame:SetSize(560, 520) frame:Center() frame:MakePopup()
		local entry = vgui.Create("DTextEntry", frame)
		entry:Dock(TOP)
		entry:SetPlaceholderText("type what you want to watch, or paste a youtube url")
		entry:RequestFocus()
		local list = vgui.Create("DListView", frame)
		list:Dock(FILL)
		list:AddColumn("title")
		list:AddColumn("length"):SetFixedWidth(70)
		list:AddColumn("channel"):SetFixedWidth(130)
		local results = {}
		local function submit()
			local text = string.Trim(entry:GetValue())
			if text == "" then return end
			if string.find(text, "youtube%.") or string.find(text, "youtu%.be") then
				sendCmd("queue", text) frame:Close() return
			end
			net.Start("gmp_search") net.WriteString(text) net.SendToServer()
		end
		entry.OnEnter = submit
		local btn = vgui.Create("DButton", frame)
		btn:Dock(BOTTOM) btn:SetText("search") btn.DoClick = submit
		list.OnRowSelected = function(_, _, row)
			local r = results[row:GetID()]
			if r then
				sendCmd("queue", "https://www.youtube.com/watch?v=" .. r.video_id)
				frame:Close()
			end
		end
		net.Receive("gmp_search_results", function()
			results = util.JSONToTable(net.ReadString()) or {}
			list:Clear()
			for _, r in ipairs(results) do
				list:AddLine(r.title,
					string.format("%d:%02d", math.floor((r.duration or 0) / 60),
						math.floor((r.duration or 0) % 60)),
					r.channel or "")
			end
		end)
	end
end

-- request computer entity: walk up, use, type.
local COMPUTER = { Type = "anim", Base = "base_anim",
	PrintName = "gmp request computer", Category = "gmp",
	Spawnable = true, AdminOnly = false }
function COMPUTER:Initialize()
	-- verified stock hl2 props; workspace001 was unverified/invisible
	self:SetModel("models/props_c17/furnituretable001a.mdl")
	self:DrawShadow(true)
	if SERVER then
		self:PhysicsInit(SOLID_VPHYSICS)
		self:SetMoveType(MOVETYPE_VPHYSICS)
		self:SetSolid(SOLID_VPHYSICS)
		local phys = self:GetPhysicsObject()
		if IsValid(phys) then phys:EnableMotion(false) end
		self:SetUseType(SIMPLE_USE)
	else
		self:SetRenderBounds(Vector(-70, -70, -10), Vector(70, 70, 90))
	end
end
function COMPUTER:SpawnFunction(ply, tr, class)
	if not tr.Hit then return end
	local ent = ents.Create(class)
	local ang = ply:EyeAngles()
	ent:SetPos(tr.HitPos + Vector(0, 0, 2))
	ent:SetAngles(Angle(0, ang.y + 180, 0))
	ent:Spawn()
	ent:Activate()
	return ent
end
if CLIENT then
	-- hl2 props face +x natively, same as the entity, so yaw 0 puts the
	-- monitor screen toward whoever walks up. placement is by model
	-- bounds at runtime (obb), not guessed offsets: each part's footprint
	-- center lands at (dx, dy) in entity space, its bottom on the
	-- tabletop (entity obb top). dx forward, dy left.
	local parts = {
		{ model = "models/props_lab/monitor02.mdl", dx = -8, dy = 0 },
		{ model = "models/props_c17/computer01_keyboard.mdl", dx = 11, dy = 0 },
		{ model = "models/props_lab/harddrive02.mdl", dx = -8, dy = -20 },
	}
	function COMPUTER:Draw()
		self:DrawModel()
		if not self.PartModels then
			self.PartModels = {}
			for i, part in ipairs(parts) do
				local m = ClientsideModel(part.model, RENDERGROUP_OPAQUE)
				if IsValid(m) then
					m:SetNoDraw(true)
					self.PartModels[i] = m
				end
			end
		end
		local tableTop = self:OBBMaxs().z
		for i, part in ipairs(parts) do
			local m = self.PartModels[i]
			if IsValid(m) then
				if not part.offset then
					local mins, maxs = m:OBBMins(), m:OBBMaxs()
					local cx, cy = (mins.x + maxs.x) / 2, (mins.y + maxs.y) / 2
					part.offset = Vector(part.dx - cx, part.dy - cy,
						tableTop - mins.z + 0.1)
				end
				m:SetPos(self:LocalToWorld(part.offset))
				m:SetAngles(self:LocalToWorldAngles(Angle(0, 0, 0)))
				m:DrawModel()
			end
		end
	end
	function COMPUTER:OnRemove()
		if self.PartModels then
			for _, m in pairs(self.PartModels) do
				if IsValid(m) then m:Remove() end
			end
		end
	end
end
if SERVER then
	function COMPUTER:AcceptInput(name, activator)
		if name == "Use" and IsValid(activator) and activator:IsPlayer() then
			activator:SendLua("GMP.OpenComputer()")
		end
	end
end
scripted_ents.Register(COMPUTER, "gmp_computer")
