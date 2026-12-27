if GMP_DEV_FETCH then ENT = {} end
-- gmp_screen: slice 1 screen entity. DHTML panel -> html material.
-- panel pooled per screen, bridge registered at begin-loading (stock
-- cef + site isolation), state applied from server clock anchors.
if not GMP_DEV_FETCH then AddCSLuaFile() end

ENT.Type = "anim"
ENT.Base = "base_anim"
ENT.PrintName = "gmp screen"
ENT.Category = "gmp"
ENT.Spawnable = true
ENT.AdminOnly = false

function ENT:Initialize()
	self:SetModel("models/props_phx/rt_screen.mdl")
	self:SetModelScale(2)
	self:DrawShadow(true)
	if SERVER then
		self:PhysicsInit(SOLID_VPHYSICS)
		self:SetMoveType(MOVETYPE_VPHYSICS)
		self:SetSolid(SOLID_VPHYSICS)
		local phys = self:GetPhysicsObject()
		-- frozen upright: awake thin screen topples flat and reads invisible
		if IsValid(phys) then phys:EnableMotion(false) end
		self:SetUseType(SIMPLE_USE)
	else
		self:SetRenderBounds(Vector(-80, -80, -60), Vector(80, 80, 60))
		self:OpenPlayer()
	end
end

-- spawn upright facing the player, raised so the panel clears the floor
function ENT:SpawnFunction(ply, tr, class)
	if not tr.Hit then return end
	local ent = ents.Create(class)
	local ang = ply:EyeAngles()
	ent:SetPos(tr.HitPos + Vector(0, 0, 42))
	ent:SetAngles(Angle(0, ang.y + 180, 0))
	ent:Spawn()
	ent:Activate()
	return ent
end

if CLIENT then
	local function jsString(s)
		return string.format("%q", tostring(s or ""))
	end

	function ENT:OpenPlayer()
		if IsValid(self.Panel) then self.Panel:Remove() end
		self.Mat = nil
		self.AppliedKey = nil
		local panel = vgui.Create("DHTML", GetHUDPanel())
		panel:SetSize(1280, 720)
		-- offscreen but painted: slice 0 showed hidden/alpha-0 panels
		-- may never load; texture is drawn on the screen entity
		panel:SetPos(0, 0)
		panel:SetPaintedManually(true)
		panel:SetAlpha(255)
		panel:SetMouseInputEnabled(false)
		panel:SetKeyboardInputEnabled(false)
		panel:SetVisible(true)
		self.Panel = panel
		local ent = self
		panel.OnBeginLoadingDocument = function()
			panel:AddFunction("gmp", "onEvent", function(kind, json)
				ent:OnPlayerEvent(kind, json)
			end)
		end
		panel.OnDocumentReady = function()
			ent.Ready = true
			panel:RunJavascript("gmpPlayer.probe()")
			ent:ApplyState(true)
		end
		local base = GMP.Base()
		if base ~= "" then
			panel:OpenURL(base .. "/player/index.html")
		else
			GMP.Log("gmp_backend unset; set it then respawn the screen")
		end
	end

	function ENT:OnPlayerEvent(kind, json)
		local data = util.JSONToTable(json or "") or {}
		if kind == "probe" then
			local ct = data.canPlayType or {}
			self.CodecLine = (ct["h264+aac"] ~= "" and ct["h264+aac"] ~= nil)
				and "patched cef" or "stock cef"
			GMP.Log("probe: %s vp9=%s h264=%s", self.CodecLine,
				tostring(ct["vp9+opus"]), tostring(ct["h264+aac"]))
		elseif kind == "ended" then
			-- server clock also advances; nothing to do client-side
		elseif kind == "error" then
			GMP.Log("player error: %s", util.TableToJSON(data))
		elseif kind == "stalled" or kind == "waiting" then
			-- stall recovery anchors on server clock, not currentTime
			timer.Simple(3, function()
				if IsValid(self) then self:ApplyState(true) end
			end)
		end
	end

	-- apply state to the player page as one json tv state. priority:
	-- search (computer open, hdmi input) > error > loading > playing
	-- > idle. key covers everything rendered, progress included, so
	-- loading updates actually reach the page.
	function ENT:ApplyState(force)
		if not IsValid(self.Panel) or not self.Ready then return end
		local now = GMP.Now
		local item = now.item
		local queue = {}
		for _, q in ipairs(GMP.Queue or {}) do
			table.insert(queue, { title = q.title })
		end
		local st
		if GMP.TV then
			st = GMP.TV
		elseif now.state == "error" and item then
			st = { mode = "error", title = item.title,
				message = item.error or "failed", queue = queue }
		elseif item and (now.state == "buffering" or not item.media_url) then
			st = { mode = "loading", title = item.title,
				thumbnail = item.thumbnail, requester = item.requester,
				stage = item.job_state or "resolving",
				progress = item.progress or 0, queue = queue }
		elseif item then
			st = { mode = "playing", title = item.title,
				paused = now.state == "paused", queue = queue }
		else
			st = { mode = "idle", queue = queue }
		end
		local key = util.TableToJSON(st) .. "|" .. now.state .. "|"
			.. tostring(now.started_at) .. "|" .. tostring(now.offset_at_start)
		if not force and key == self.AppliedKey then return end
		self.AppliedKey = key
		local panel = self.Panel
		if st.mode == "playing" then
			self.WasPlaying = true
			-- play() only when playback anchors change; queue/badge
			-- updates must not re-seek (currentTime lies, slice 0)
			local playKey = table.concat({ item.media_url or "", now.state,
				tostring(now.started_at), tostring(now.offset_at_start) }, "|")
			if force or playKey ~= self.PlayKey then
				self.PlayKey = playKey
				local offset = GMP.ExpectedPosition()
				panel:RunJavascript(string.format("gmpPlayer.play(%s,%.3f,%s)",
					jsString(item.media_url), offset,
					now.state == "paused" and "true" or "false"))
			end
			panel:RunJavascript(string.format(
				"gmpPlayer.showState(JSON.parse(%s))",
				jsString(util.TableToJSON(st))))
		else
			if st.mode ~= "searching" then self.WasPlaying = false end
			panel:RunJavascript(string.format(
				"gmpPlayer.showState(JSON.parse(%s))",
				jsString(util.TableToJSON(st))))
		end
	end

	-- distance attenuation + per-player volume, applied 2x/sec
	function ENT:Think()
		if IsValid(self.Panel) and self.Ready then
			local ply = LocalPlayer()
			local vol = GMP.Volume:GetFloat()
			if IsValid(ply) then
				local dist = ply:GetPos():Distance(self:GetPos())
				vol = vol * math.Clamp(1 - (dist - 200) / 1200, 0, 1)
			end
			if GMP.MuteUnfocused:GetBool() and not system.HasFocus() then
				vol = 0
			end
			self.Panel:RunJavascript(string.format(
				"gmpPlayer.setVolume(%.3f)", vol))
		end
		self:NextThink(CurTime() + 0.5)
		return true
	end

	function ENT:Draw()
		-- physical model first, html as a quad on its front face;
		-- material-override over the whole model garbles the page
		self:DrawModel()
		if IsValid(self.Panel) then self.Panel:UpdateHTMLTexture() end
		if not self.Mat and IsValid(self.Panel) then
			self.Mat = self.Panel:GetHTMLMaterial()
		end
		if self.Mat then
			render.SetMaterial(self.Mat)
			-- rt_screen screen face (gm-mediaplayer model config):
			-- 56x33, top-left at fwd 6.5 / right 27.9 / up 35.3, so
			-- center is fwd 6.5, right ~0, up 18.8. model scale is 2,
			-- so double every number. entity origin is below the face;
			-- quad at origin hangs down-left out of the frame.
			local pos = self:GetPos()
				+ self:GetForward() * 13
				+ self:GetUp() * 37.6
			render.DrawQuadEasy(pos, self:GetForward(), 112, 66,
				Color(255, 255, 255), 180)
		end
	end

	function ENT:OnRemove()
		if IsValid(self.Panel) then self.Panel:Remove() end
	end
end

if GMP_DEV_FETCH then
	scripted_ents.Register(ENT, "gmp_screen")
end

if SERVER then
	-- all-on-screen variant: use the tv itself to enable search mode
	-- when no request computer is spawned. typing panel is the same;
	-- display and selection live on the tv either way.
	function ENT:AcceptInput(name, activator)
		if name == "Use" and IsValid(activator) and activator:IsPlayer() then
			activator:SendLua("GMP.OpenComputer()")
		end
	end
end
