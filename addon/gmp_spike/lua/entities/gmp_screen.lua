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

-- one entity, two shapes: tv preset (rt_screen model, fixed quad) and
-- drawn pane (toolgun drag on a wall, quad = drawn rectangle, no
-- model). both mirror the same queue/clock state; panes are just
-- screens with networked size. letterbox is the page's object-fit.
function ENT:SetupDataTables()
	self:NetworkVar("Bool", 0, "IsPane")
	self:NetworkVar("Float", 0, "PaneW")
	self:NetworkVar("Float", 1, "PaneH")
end
function ENT:GetQuad()
	if self.GetIsPane and self:GetIsPane() then
		return self:GetPos(), math.max(8, self:GetPaneW() or 112),
			math.max(8, self:GetPaneH() or 66)
	end
	return self:GetPos() + self:GetForward() * 13
		+ self:GetUp() * 37.6, 112, 66
end
-- where the page actually draws. nearest-audio mode shares one
-- 1280x720 panel across every screen (see CLIENT below), so the
-- page letterboxes 16:9 centered inside the pane: video fills the
-- pane width on tall/square panes, fills height on wide ones,
-- never stretched, never postage-stamp. all-audio mode panels are
-- aspect-matched per pane, so display rect == quad.
function ENT:GetDisplayRect()
	local center, qw, qh = self:GetQuad()
	if CLIENT and GMP.PaneAudioMode and GMP.PaneAudioMode() == "all"
		and not self.UseShared then
		return center, qw, qh
	end
	local aspect = 16 / 9
	if qw / qh > aspect then return center, qh * aspect, qh end
	return center, qw, qw / aspect
end

-- immovable furniture (oz, 2026-12-26: tv knocked flat mid-kazoo).
-- EnableMotion(false) alone wasn't enough: SpawnFunction's Activate()
-- and physgun/gravity-gun handling can wake the physobj, after which
-- player collision and thrown props topple the thin screen. freeze is
-- re-asserted after Activate, on physgun drop (autorun hook), and on
-- any physics collision while not held. MOVETYPE_VPHYSICS stays so
-- physgun can still place it; remover/toolgun delete as normal.
function ENT:FreezePhysics()
	if not SERVER then return end
	local phys = self:GetPhysicsObject()
	if not IsValid(phys) then return end
	phys:SetVelocity(Vector(0, 0, 0))
	phys:SetAngleVelocity(Vector(0, 0, 0))
	phys:SetMass(50000)
	phys:EnableDrag(false)
	phys:EnableGravity(false)
	phys:EnableMotion(false)
	phys:Sleep()
end

function ENT:PhysicsCollide()
	if self:IsPlayerHolding() then return end
	self:FreezePhysics()
end

function ENT:Initialize()
	self:SetModel("models/props_phx/rt_screen.mdl")
	local pane = self.GetIsPane and self:GetIsPane()
	self:SetModelScale(pane and 0.01 or 2)
	self:DrawShadow(not pane)
	if SERVER then
		if pane then
			self:SetMoveType(MOVETYPE_NONE)
			self:SetSolid(SOLID_NONE)
		else
			self:PhysicsInit(SOLID_VPHYSICS)
			self:SetMoveType(MOVETYPE_VPHYSICS)
			self:SetSolid(SOLID_VPHYSICS)
			self:FreezePhysics()
		end
		self:SetUseType(SIMPLE_USE)
	else
		local _, w, h = self:GetQuad()
		local r = math.max(w, h)
		self:SetRenderBounds(Vector(-r, -r, -r), Vector(r, r, r))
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
	-- Activate can wake the physobj Initialize just froze
	ent:FreezePhysics()
	return ent
end

if CLIENT then
	local function jsString(s)
		return string.format("%q", tostring(s or ""))
	end

	-- panel size matches quad aspect (tv 112x66, drawn pane any
	-- rectangle): a fixed 1280x720 page stretched onto a non-16:9
	-- quad distorts video and ui. width fixed, height from aspect.
	function ENT:DesiredPanelSize()
		local _, qw, qh = self:GetQuad()
		local h = math.Clamp(math.Round(1280 * qh / qw), 360, 1440)
		return 1280, h
	end

	-- multi-pane (oz, 2026-12-26: ~7 panes, only one playing, rest
	-- black; each pane own audio, funny desync). root cause class:
	-- every pane owned a DHTML panel stacked at hud 0,0, and cef
	-- only keeps painting/playing one of them reliably -- loading ui
	-- rendered on all, video frames froze black on all but one.
	-- fix is architectural, not per-panel tuning: all panes mirror
	-- the same queue/clock anyway, so nearest-audio mode (default)
	-- shares ONE panel/video/audio source and draws its texture on
	-- every quad. late-drawn panes mirror instantly, mid-video, at
	-- the server-clock offset by construction. volume comes from
	-- the nearest pane; the rest are silent because there is only
	-- one source. gmp_pane_audio=all restores per-pane panels
	-- (desync chaos, opt-in), capped so cef cost stays bounded.
	local onPlayerEvent, applyTo -- defined below, used by makePanel
	local PANEL_CAP = 8
	local shared = { Panel = nil, Ready = false }
	GMP.SharedPanel = shared

	local function resetTarget(t)
		t.Ready = false
		t.AppliedKey = nil
		-- PlayKey too: a recreated panel with a stale PlayKey never
		-- gets play() for the current item and sits black forever
		t.PlayKey = nil
		t.LoggedMode = nil
		t.WasPlaying = false
		t.Mat = nil
		t.LoggedTex = nil
		t.PanelSizedFor = nil
	end

	local function makePanel(target, w, h)
		if IsValid(target.Panel) then target.Panel:Remove() end
		resetTarget(target)
		local panel = vgui.Create("DHTML", GetHUDPanel())
		panel:SetSize(w, h)
		-- offscreen but painted: slice 0 showed hidden/alpha-0 panels
		-- may never load; texture is drawn on the screen entity
		panel:SetPos(0, 0)
		panel:SetPaintedManually(true)
		panel:SetAlpha(255)
		panel:SetMouseInputEnabled(false)
		panel:SetKeyboardInputEnabled(false)
		panel:SetVisible(true)
		target.Panel = panel
		-- js errors land in console with [gmp] instead of silence:
		-- an old player page (backend not restarted) is exactly the
		-- failure that read as a black tv on 2026-12-26
		panel.ConsoleMessage = function(_, msg)
			GMP.Log("player page: %s", tostring(msg))
		end
		panel.OnBeginLoadingDocument = function()
			panel:AddFunction("gmp", "onEvent", function(kind, json)
				onPlayerEvent(target, kind, json)
			end)
		end
		panel.OnDocumentReady = function()
			target.Ready = true
			panel:RunJavascript("gmpPlayer.probe()")
			-- replay current state into the fresh panel: a pane
			-- drawn mid-video joins at the server-clock offset
			applyTo(target, true)
		end
		local base = GMP.Base()
		if base ~= "" then
			-- cache-bust: cef must never serve a stale player page
			-- against new lua
			local url = base .. "/player/index.html?v=" .. os.time()
			GMP.Log("screen opening player page %s", url)
			panel:OpenURL(url)
		else
			GMP.Log("gmp_backend unset; set it then respawn the screen")
		end
		return panel
	end

	local function ensureShared()
		if not IsValid(shared.Panel) then makePanel(shared, 1280, 720) end
		return shared
	end

	function ENT:PanelTarget()
		if GMP.PaneAudioMode and GMP.PaneAudioMode() == "all"
			and not self.UseShared then
			if not IsValid(self.Panel) then self:OpenPlayer() end
			return self
		end
		return ensureShared()
	end

	function ENT:OpenPlayer()
		if not (GMP.PaneAudioMode and GMP.PaneAudioMode() == "all") then
			if IsValid(self.Panel) then self.Panel:Remove() end
			self.Panel = nil
			self.UseShared = true
			ensureShared()
			return
		end
		-- all-audio chaos mode: per-pane panels, capped. panes past
		-- the cap mirror the shared panel (picture, no own audio)
		local count = 0
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			if ent ~= self and IsValid(ent.Panel) then
				count = count + 1
			end
		end
		if count >= PANEL_CAP then
			self.UseShared = true
			if not self.CapLogged then
				self.CapLogged = true
				GMP.Log("pane panel cap %d reached; this pane "
					.. "mirrors the shared panel", PANEL_CAP)
			end
			ensureShared()
			return
		end
		self.UseShared = false
		makePanel(self, self:DesiredPanelSize())
	end

	-- convar flip / reload: tear down every panel shape, rebuild in
	-- the new mode, replay state
	function GMP.RefreshPanels()
		if IsValid(shared.Panel) then shared.Panel:Remove() end
		shared.Panel = nil
		resetTarget(shared)
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			if IsValid(ent.Panel) then ent.Panel:Remove() end
			ent.Panel = nil
			ent.CapLogged = nil
			if ent.OpenPlayer then ent:OpenPlayer() end
		end
		GMP.Log("panels refreshed, pane audio=%s",
			GMP.PaneAudioMode and GMP.PaneAudioMode() or "nearest")
	end

	onPlayerEvent = function(self, kind, json)
		local data = util.JSONToTable(json or "") or {}
		if kind == "ready" then
			local feats = data.features or {}
			local hasStates = false
			for _, f in ipairs(feats) do
				if f == "showState" then hasStates = true end
			end
			GMP.Log("player page ready, features=%s viewport=%s dpr=%s",
				util.TableToJSON(feats), tostring(data.viewport),
				tostring(data.dpr))
			if not hasStates then
				GMP.Log("player page is OLD (no tv states): restart "
					.. "start.ps1 on the host so the backend self-updates")
				chat.AddText(Color(255, 180, 80), "[gmp] ",
					color_white, "player page is old — restart start.ps1 "
					.. "on the host computer, then respawn the screen")
			end
		end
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
			timer.Simple(3, function() applyTo(self, true, true) end)
		end
	end

	-- apply state to the player page as one json tv state. priority:
	-- search (computer open) > error > loading > playing > idle.
	-- search over playback is a layer, not an input switch (oz,
	-- 2026-12-26): searching state carries now-playing so the page
	-- shrinks the same <video> to a pip corner; server clock keeps
	-- running, selecting queues next, esc returns to full video.
	-- key covers everything rendered, progress included, so loading
	-- updates actually reach the page.
	applyTo = function(self, force, reanchor)
		if not IsValid(self.Panel) or not self.Ready then
			-- replayed by OnDocumentReady -> ApplyState(true)
			GMP.Log("tv state held: panel not ready yet")
			return
		end
		local now = GMP.Now
		local item = now.item
		local queue = {}
		local nextLoading = nil
		for _, q in ipairs(GMP.Queue or {}) do
			table.insert(queue, { title = q.title })
			if not nextLoading and q.state == "resolving" then
				nextLoading = { title = q.title,
					stage = q.job_state or "resolving",
					progress = q.progress or 0 }
			end
		end
		-- now-playing payload for the pip corner; only when a real
		-- rendition is loaded (buffering has nothing to shrink)
		local nowPlaying = nil
		if item and item.media_url and (now.state == "playing"
			or now.state == "paused") then
			nowPlaying = { title = item.title,
				paused = now.state == "paused" }
		end
		local st
		if GMP.TV and not GMP.TV.hidden then
			st = table.Copy(GMP.TV)
			st.now = nowPlaying
			st.queue = queue
			st.next_loading = nextLoading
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
				paused = now.state == "paused", queue = queue,
				next_loading = nextLoading }
		else
			st = { mode = "idle", queue = queue }
		end
		local key = util.TableToJSON(st) .. "|" .. now.state .. "|"
			.. tostring(now.started_at) .. "|" .. tostring(now.offset_at_start)
		if key == self.AppliedKey and not reanchor then return end
		self.AppliedKey = key
		if st.mode ~= self.LoggedMode then
			self.LoggedMode = st.mode
			GMP.Log("tv state -> %s", st.mode)
		end
		local panel = self.Panel
		if st.mode == "playing" then
			self.WasPlaying = true
			-- play() only when playback anchors change; queue/badge
			-- updates must not re-seek (currentTime lies, slice 0).
			-- returning from pip search must not re-seek either: the
			-- video never stopped, only its css box changed.
			local playKey = table.concat({ item.media_url or "", now.state,
				tostring(now.started_at), tostring(now.offset_at_start) }, "|")
			if reanchor or playKey ~= self.PlayKey then
				self.PlayKey = playKey
				local offset = GMP.ExpectedPosition()
				panel:RunJavascript(string.format("gmpPlayer.play(%s,%.3f,%s)",
					jsString(item.media_url), offset,
					now.state == "paused" and "true" or "false"))
			end
			panel:RunJavascript(string.format(
				"(window.gmpPlayer&&gmpPlayer.showState)"
				.. "?gmpPlayer.showState(JSON.parse(%s))"
				.. ":console.error('[gmp] no showState on player page')",
				jsString(util.TableToJSON(st))))
		else
			if st.mode ~= "searching" then self.WasPlaying = false end
			panel:RunJavascript(string.format(
				"(window.gmpPlayer&&gmpPlayer.showState)"
				.. "?gmpPlayer.showState(JSON.parse(%s))"
				.. ":console.error('[gmp] no showState on player page')",
				jsString(util.TableToJSON(st))))
		end
	end

	function ENT:ApplyState(force, reanchor)
		applyTo(self:PanelTarget(), force, reanchor)
	end

	-- distance attenuation + per-player volume, applied 2x/sec.
	-- nearest mode: one shared source, volume from the NEAREST
	-- screen, computed once per interval no matter how many panes
	-- think. all mode: each pane's own panel, own distance.
	function ENT:Think()
		-- render bounds from live quad: networked pane size can land
		-- after client Initialize, and stale tv-size bounds cull
		-- big panes whose origin leaves the view
		local _, qw, qh = self:GetQuad()
		local r = math.max(qw, qh)
		self:SetRenderBounds(Vector(-r, -r, -r), Vector(r, r, r))
		local target = self:PanelTarget()
		if target == self and IsValid(self.Panel) then
			local dw, dh = self:DesiredPanelSize()
			local pw, ph = self.Panel:GetSize()
			-- once per desired size: vgui scaling may report a
			-- smaller actual size than requested, and resizing
			-- against that every think would loop forever
			local sig = dw .. "x" .. dh
			if self.PanelSizedFor ~= sig
				and (math.abs(pw - dw) > 2
					or math.abs(ph - dh) > 2) then
				self.PanelSizedFor = sig
				GMP.Log("panel resize %dx%d -> %dx%d (quad aspect)",
					pw, ph, dw, dh)
				self.Panel:SetSize(dw, dh)
				self.LoggedTex = nil
			end
		end
		if IsValid(target.Panel) and target.Ready then
			local vol = GMP.Volume:GetFloat()
			if GMP.MuteUnfocused:GetBool()
				and not system.HasFocus() then
				vol = 0
			end
			local ply = LocalPlayer()
			if target == self then
				if IsValid(ply) then
					local dist = ply:GetPos():Distance(self:GetPos())
					vol = vol * math.Clamp(
						1 - (dist - 200) / 1200, 0, 1)
				end
				target.Panel:RunJavascript(string.format(
					"gmpPlayer.setVolume(%.3f)", vol))
			elseif CurTime() - (GMP.SharedVolAt or 0) > 0.5 then
				GMP.SharedVolAt = CurTime()
				-- nearest pane owns the one audio source
				local nearest = math.huge
				if IsValid(ply) then
					for _, ent in ipairs(
						ents.FindByClass("gmp_screen")) do
						local d = ply:GetPos():Distance(
							ent:GetPos())
						if d < nearest then nearest = d end
					end
				end
				if nearest ~= math.huge then
					vol = vol * math.Clamp(
						1 - (nearest - 200) / 1200, 0, 1)
				end
				target.Panel:RunJavascript(string.format(
					"gmpPlayer.setVolume(%.3f)", vol))
			end
		end
		self:NextThink(CurTime() + 0.5)
		return true
	end

	function ENT:DrawInner()
		-- physical model first (tv only; drawn pane is frameless),
		-- html as a quad on its front face; material-override over
		-- the whole model garbles the page
		local pane = self.GetIsPane and self:GetIsPane()
		if not pane then self:DrawModel() end
		local target = self:PanelTarget()
		-- one texture update per frame total, however many panes
		-- draw the shared panel this frame
		if IsValid(target.Panel)
			and target.UpdatedFrame ~= FrameNumber() then
			target.UpdatedFrame = FrameNumber()
			target.Panel:UpdateHTMLTexture()
		end
		if not target.Mat and IsValid(target.Panel) then
			target.Mat = target.Panel:GetHTMLMaterial()
		end
		-- html material ships $ignorez: quad drew through walls
		-- (oz 02:06). wrap its texture in our own UnlitGeneric
		-- with depth test on; texture updates in place, wrapper
		-- stays live. refresh basetexture if cef reallocates it.
		if target.Mat then
			local tex = target.Mat:GetTexture("$basetexture")
			if tex then
				if not target.DrawMat then
					target.DrawMat = CreateMaterial(
						"gmp_html_" .. tostring(target):gsub("%W", "_"),
						"UnlitGeneric", {
							["$basetexture"] = tex:GetName(),
							["$ignorez"] = 0,
							["$translucent"] = 0,
						})
					target.DrawTex = tex
				elseif target.DrawTex ~= tex then
					target.DrawMat:SetTexture("$basetexture", tex)
					target.DrawTex = tex
				end
			end
		end
		if target.Mat then
			render.SetMaterial(target.Mat)
			-- rt_screen screen face (gm-mediaplayer model config):
			-- 56x33, top-left at fwd 6.5 / right 27.9 / up 35.3, so
			-- center is fwd 6.5, right ~0, up 18.8. model scale is 2,
			-- so double every number. entity origin is below the face;
			-- quad at origin hangs down-left out of the frame.
			local center, qw, qh = self:GetQuad()
			local _, dw, dh = self:GetDisplayRect()
			-- html material texture is power-of-two padded: page
			-- occupies the top-left panel rect of a larger texture.
			-- first fix cropped via $basetexturetransform scale and
			-- the ui still stopped short of the quad edges (oz,
			-- 2026-12-26) -- transform origin/composition is not
			-- ours to guess. draw the quad as a mesh with explicit
			-- uvs cropped to the panel rect, using the panel's
			-- ACTUAL size (vgui scaling can shrink it below the
			-- requested 1280 wide), so sampled region == page rect
			-- exactly and the ui fills the quad edge to edge.
			local u1, v1 = 1, 1
			local pw, ph = 1280, 720
			if IsValid(target.Panel) then
				pw, ph = target.Panel:GetSize()
			end
			local tex = target.Mat:GetTexture("$basetexture")
			if tex then
				local tw, th = tex:Width(), tex:Height()
				if tw > 0 and th > 0 then
					u1 = math.min(1, pw / tw)
					v1 = math.min(1, ph / th)
					local sig = string.format("%dx%d/%dx%d",
						pw, ph, tw, th)
					if target.LoggedTex ~= sig then
						target.LoggedTex = sig
						GMP.Log("html panel %dx%d texture %dx%d, "
							.. "uv crop %.3f x %.3f quad %.0fx%.0f",
							pw, ph, tw, th, u1, v1, qw, qh)
					end
				end
			end
			-- explicit corners from the entity's own right/up axes:
			-- DrawQuadEasy derives quad up from the normal alone, so
			-- a pitched/rolled screen (physgun-placed, or flat on
			-- the ground) had the quad rotated against the model.
			-- entity right is the viewer's left when facing the
			-- screen front, hence the sign. cull disabled so
			-- winding can't blank it in odd orientations.
			local right, up = self:GetRight(), self:GetUp()
			-- entity right is the viewer's left facing the screen
			-- front, hence corner order: viewer top-left first.
			-- cull disabled so winding can't blank it in odd
			-- orientations (physgun-placed, flat on the ground).
			local function corners(c, w, h)
				local hw, hh = right * (w / 2), up * (h / 2)
				return c + hw + hh, c - hw + hh,
					c - hw - hh, c + hw - hh
			end
			if pane then
				-- thin dark backing slightly larger, so the pane
				-- reads as a surface on the wall, not a decal
				render.SetColorMaterial()
				local b1, b2, b3, b4 = corners(
					center - self:GetForward() * 0.5, qw + 4, qh + 4)
				-- both windings instead of render.CullMode: the
				-- disable enum is MATERIAL_CULLMODE_NONE, added
				-- recently and nil on oz's build -- calling
				-- CullMode(nil) errored every frame (500+ errors,
				-- achievement earned, 2026-12-26)
				render.DrawQuad(b1, b2, b3, b4, Color(18, 18, 20))
				render.DrawQuad(b4, b3, b2, b1, Color(18, 18, 20))
			end
			-- front face only: from behind, the html quad showed
			-- mirrored/upside-down through the model (oz 02:02).
			-- gate on viewer side; pane backing stays visible.
			local viewerFront = (EyePos() - center)
				:Dot(self:GetForward()) > 0
			if not viewerFront then return end
			render.SetMaterial(target.DrawMat or target.Mat)
			-- letterboxed display rect centered in the pane
			local tl, tr, br, bl = corners(center, dw, dh)
			local normal = self:GetForward()
			mesh.Begin(MATERIAL_QUADS, 1)
				mesh.Position(tl) mesh.Normal(normal)
				mesh.TexCoord(0, 0, 0) mesh.AdvanceVertex()
				mesh.Position(tr) mesh.Normal(normal)
				mesh.TexCoord(0, u1, 0) mesh.AdvanceVertex()
				mesh.Position(br) mesh.Normal(normal)
				mesh.TexCoord(0, u1, v1) mesh.AdvanceVertex()
				mesh.Position(bl) mesh.Normal(normal)
				mesh.TexCoord(0, 0, v1) mesh.AdvanceVertex()
			mesh.End()
		end
	end

	-- one bad frame must not spam: pcall, log first error only
	function ENT:Draw()
		local ok, err = pcall(self.DrawInner, self)
		if not ok and not self.DrawErrLogged then
			self.DrawErrLogged = true
			GMP.Log("screen draw error (further suppressed): %s",
				tostring(err))
		end
	end

	function ENT:OnRemove()
		if IsValid(self.Panel) then self.Panel:Remove() end
		local others = 0
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			if ent ~= self then others = others + 1 end
		end
		if others == 0 and IsValid(shared.Panel) then
			shared.Panel:Remove()
			shared.Panel = nil
			resetTarget(shared)
		end
	end
end

if GMP_DEV_FETCH then
	scripted_ents.Register(ENT, "gmp_screen")
end

if SERVER then
	-- screen use never starts capture: typing lives at the request
	-- computer only (oz, 2026-12-26). client decides what use means
	-- from its phase: queue highlighted result, pause/resume, or
	-- nothing. see GMP.ScreenUse.
	function ENT:AcceptInput(name, activator)
		if name == "Use" and IsValid(activator) and activator:IsPlayer() then
			activator:SendLua("GMP.ScreenUse()")
		end
	end
end
