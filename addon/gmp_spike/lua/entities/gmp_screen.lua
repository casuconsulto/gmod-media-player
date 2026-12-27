if GMP_DEV_FETCH then ENT = {} end
-- gmp_screen: spike screen entity. DHTML panel -> html material -> rt_screen.
if not GMP_DEV_FETCH then AddCSLuaFile() end

ENT.Type = "anim"
ENT.Base = "base_anim"
ENT.PrintName = "gmp spike screen"
ENT.Category = "gmp spike"
ENT.Spawnable = true
ENT.AdminOnly = false

function ENT:Initialize()
	if SERVER then
		self:SetModel("models/props_phx/rt_screen.mdl")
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
	function ENT:OpenPlayer()
		if IsValid(self.Panel) then self.Panel:Remove() end
		self.Mat = nil
		local panel = vgui.Create("DHTML", GetHUDPanel())
		-- spike: panel stays visible in the corner. a hidden/alpha-0 panel
		-- may never paint or run; visibility eliminates that variable and
		-- lets the tester see the video even if the screen texture fails.
		panel:SetSize(640, 360)
		panel:SetPos(ScrW() - 660, 20)
		panel:SetAlpha(255)
		panel:SetMouseInputEnabled(false)
		panel:SetKeyboardInputEnabled(false)
		panel:SetVisible(true)
		panel:MoveToFront()
		self.Panel = panel
		-- poll loading state: distinguishes never-started from stuck-loading
		for i = 1, 10 do
			timer.Simple(i * 2, function()
				if IsValid(panel) then
					local px, py = panel:GetPos()
					local pw, ph = panel:GetSize()
					GMP.Log("poll t=%ds loading=%s visible=%s pos=%d,%d size=%dx%d",
						i * 2, tostring(panel:IsLoading()),
						tostring(panel:IsVisible()), px, py, pw, ph)
				end
			end)
		end

		local base = GMP.Base()
		GMP.Log("creating panel base=%q", base)
		-- bridge registration at begin-loading: earliest point that works
		-- on stock cef and under gmodpatchtool site isolation
		panel.OnBeginLoadingDocument = function(_, url)
			GMP.Log("begin loading %s", tostring(url))
			panel:AddFunction("gmp", "onEvent", function(kind, json)
				GMP.OnPlayerEvent(kind, json)
			end)
		end
		panel.OnFinishLoadingDocument = function(_, url)
			GMP.Log("finish loading %s", tostring(url))
		end
		panel.OnDocumentReady = function()
			GMP.Log("player page ready")
			panel:RunJavascript("gmpPlayer.probe()")
			self:ApplyState()
		end
		panel.ConsoleMessage = function(_, msg)
			GMP.Log("console %s", tostring(msg))
		end

		local playerURL = GMP.PlayerURL:GetString()
		if playerURL ~= "" then
			GMP.Log("opening player url=%s", playerURL)
			panel:OpenURL(playerURL)
		elseif base ~= "" then
			GMP.Log("opening player url=%s/player/index.html", base)
			panel:OpenURL(base .. "/player/index.html")
		else
			GMP.Log("gmp_spike_base unset; set gmp_spike_base 127.0.0.1:8931 then respawn the screen")
			panel:SetHTML("<body style='background:#111;color:#0f0;font-family:monospace'>"
				.. "set gmp_spike_base 127.0.0.1:8931, then respawn</body>")
		end
	end

	function ENT:RunJS(js)
		if IsValid(self.Panel) then self.Panel:RunJavascript(js) end
	end

	function ENT:ApplyState()
		if not IsValid(self.Panel) then return end
		local st = GMP.State
		if st.url == "" then return end
		local expected = GMP.ExpectedPosition()
		if st.paused then
			self:RunJS(string.format(
				"gmpPlayer.play(%q, %.3f); setTimeout(function(){gmpPlayer.pause()}, 300)",
				st.url, expected))
		else
			self:RunJS(string.format("gmpPlayer.play(%q, %.3f)", st.url, expected))
		end
	end

	function ENT:Draw()
		if IsValid(self.Panel) then self.Panel:UpdateHTMLTexture() end
		if not self.Mat and IsValid(self.Panel) then
			local htmlMat = self.Panel:GetHTMLMaterial()
			if htmlMat then
				local uid = string.Replace(htmlMat:GetName(), "__vgui_texture_", "")
				self.Mat = CreateMaterial("gmp_spike_screen_" .. uid, "UnlitGeneric", {
					["$basetexture"] = htmlMat:GetName(),
					["$basetexturetransform"] = "center .5 .5 scale 1 1 rotate 0 translate 0 0",
					["$model"] = "1",
				})
			end
		end
		if self.Mat then
			render.ModelMaterialOverride(self.Mat)
			self:DrawModel()
			render.ModelMaterialOverride(nil)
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
