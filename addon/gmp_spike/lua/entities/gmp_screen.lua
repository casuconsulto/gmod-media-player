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
	if SERVER then
		self:PhysicsInit(SOLID_VPHYSICS)
		self:SetMoveType(MOVETYPE_VPHYSICS)
		self:SetSolid(SOLID_VPHYSICS)
		local phys = self:GetPhysicsObject()
		if IsValid(phys) then phys:Wake() end
	else
		self:OpenPlayer()
	end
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
		panel:SetPos(ScrW() + 10, 0)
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

	-- apply server state to the player. force re-seeks even if the item
	-- is unchanged (stall recovery / late join).
	function ENT:ApplyState(force)
		if not IsValid(self.Panel) or not self.Ready then return end
		local now = GMP.Now
		local item = now.item
		local key = table.concat({
			now.state, item and item.rendition_id or "",
			tostring(now.started_at), tostring(now.offset_at_start),
		}, "|")
		if not force and key == self.AppliedKey then return end
		self.AppliedKey = key
		local panel = self.Panel
		if not item then
			panel:RunJavascript("gmpPlayer.showIdle()")
		elseif now.state == "buffering" or not item.media_url then
			panel:RunJavascript(string.format(
				"gmpPlayer.showBuffering(%s,%s,%s)",
				jsString(item.title), jsString(item.thumbnail),
				jsString(item.job_state or "resolving")))
		else
			local offset = GMP.ExpectedPosition()
			panel:RunJavascript(string.format("gmpPlayer.play(%s,%.3f,%s)",
				jsString(item.media_url), offset,
				now.state == "paused" and "true" or "false"))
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
		if IsValid(self.Panel) then self.Panel:UpdateHTMLTexture() end
		if not self.Mat and IsValid(self.Panel) then
			self.Mat = self.Panel:GetHTMLMaterial()
		end
		if self.Mat then
			render.MaterialOverride(self.Mat)
			self:DrawModel()
			render.MaterialOverride(nil)
		else
			self:DrawModel()
		end
	end

	function ENT:OnRemove()
		if IsValid(self.Panel) then self.Panel:Remove() end
	end
end

if GMP_DEV_FETCH then
	scripted_ents.Register(ENT, "gmp_screen")
end
