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
	-- multi-pane audio (oz, 2026-12-26): every pane is its own audio
	-- source and they desync funny. default nearest: one shared panel
	-- for every screen, volume from the nearest pane, others silent
	-- by construction. "all" keeps per-pane panels + desync chaos.
	GMP.PaneAudio = CreateClientConVar("gmp_pane_audio", "nearest", true,
		false, "nearest = one shared panel/audio, all = per-pane chaos")
	cvars.AddChangeCallback("gmp_pane_audio", function()
		if GMP.RefreshPanels then GMP.RefreshPanels() end
	end, "gmp_pane_audio")
end
function GMP.PaneAudioMode()
	if CLIENT and GMP.PaneAudio
		and GMP.PaneAudio:GetString() == "all" then return "all" end
	return "nearest"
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
-- bump on every lua change: dev-fetch freshness is otherwise unprovable
-- from a console paste (stale lua = identical symptoms to live bugs)
GMP.LuaVersion = "2026-12-26-multipane1"
GMP.Log("lua version %s realm=%s", GMP.LuaVersion,
	CLIENT and "client" or "server")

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
	util.AddNetworkString("gmp_pane_cancel")

	local function notice(ply, msg)
		if IsValid(ply) then
			net.Start("gmp_notice") net.WriteString(msg) net.Send(ply)
		else GMP.Log("%s", msg) end
	end

	local function broadcast(ply)
		net.Start("gmp_state")
		net.WriteString(util.TableToJSON({
			now = { state = GMP.Now.state, item = GMP.Now.item,
				started_at = GMP.Now.started_at,
				offset_at_start = GMP.Now.offset_at_start,
				server_time = CurTime() },
			queue = GMP.Queue,
		}))
		if IsValid(ply) then net.Send(ply) else net.Broadcast() end
	end
	GMP.Broadcast = broadcast
	-- late joiners get current state without waiting for the next
	-- queue event; client anchors playback on server_time skew
	hook.Add("PlayerInitialSpawn", "gmp_state_sync", function(ply)
		timer.Simple(2, function()
			if IsValid(ply) then broadcast(ply) end
		end)
	end)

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

	-- failure is a tv state, not a silent skip: show it, then move on.
	local function failItem(item, msg)
		item.state = "failed"
		item.error = msg
		if GMP.Now.item == item then
			GMP.Now = { state = "error", item = item,
				started_at = CurTime(), offset_at_start = 0 }
			broadcast()
			timer.Simple(8, function()
				if GMP.Now.state == "error" and GMP.Now.item == item then
					advance()
				end
			end)
		else
			for i, q in ipairs(GMP.Queue) do
				if q == item then table.remove(GMP.Queue, i) break end
			end
			broadcast()
		end
	end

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
				failItem(item, job.error and
					(job.error.message or job.error.error) or "failed")
			else
				item.progress = job.progress or 0
				item.job_state = job.stage or job.state
				if job.title and job.title ~= "" then item.title = job.title end
				if job.thumbnail and job.thumbnail ~= "" then
					item.thumbnail = job.thumbnail
				end
				if job.duration and job.duration > 0 then
					item.duration = job.duration
				end
				broadcast()
				timer.Simple(1, function()
					if item.state == "resolving" then pollJob(item) end
				end)
			end
		end, function(err) failItem(item, err) end)
	end

	function GMP.QueueURL(url, ply)
		local item = { title = url, url = url, state = "resolving",
			progress = 0, job_state = "resolving",
			requester = IsValid(ply) and ply:Nick() or "console" }
		-- queue first, resolve second: the tv shows now-loading from
		-- the moment of selection, never a silent black rectangle.
		table.insert(GMP.Queue, item)
		if not GMP.Now.item then advance() else broadcast() end
		backendCall("POST", "/resolve",
			{ source = "youtube", url = url, requester = item.requester },
			function(job)
				item.job_id = job.job_id
				if job.title and job.title ~= "" then item.title = job.title end
				if job.thumbnail and job.thumbnail ~= "" then
					item.thumbnail = job.thumbnail
				end
				if job.rendition then
					item.title = job.rendition.title
					item.duration = job.rendition.duration
					item.thumbnail = job.rendition.thumbnail
				end
				notice(ply, "queued: " .. item.title)
				if job.state == "ready" and job.rendition then
					item.state = "ready"
					item.rendition_id = job.rendition.rendition_id
					item.media_url = job.media_url
					if GMP.Now.item == item
						and GMP.Now.state == "buffering" then
						startItem(item)
					else broadcast() end
				elseif job.state == "failed" then
					failItem(item, job.error and
						(job.error.message or job.error.error) or "failed")
				else
					broadcast()
					pollJob(item)
				end
			end,
			function(err)
				notice(ply, "could not queue: " .. err)
				failItem(item, err)
			end)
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
			function(err)
				net.Start("gmp_search_results")
				net.WriteString(util.TableToJSON({ error = err }))
				net.Send(ply)
			end)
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

	-- hdmi, no menu: look at the computer, press e, keystrokes are
	-- captured in-world and typed onto the tv letter by letter.
	-- enter submits -> results page on tv, capture released, look at
	-- a result + e queues it. escape cancels. bystanders see all of it.
	GMP.TV = nil
	GMP.Capture = nil
	local seedKeys = function() end -- replaced below, once key map exists -- { phase = "typing" | "results" }
	function GMP.PushTV()
		local screens = ents.FindByClass("gmp_screen")
		if GMP.TV then
			GMP.Log("tv push mode=%s phase=%s query=%q results=%d screens=%d",
				tostring(GMP.TV.mode), tostring(GMP.TV.phase),
				tostring(GMP.TV.query or ""),
				GMP.TV.results and #GMP.TV.results or 0, #screens)
		end
		for _, ent in ipairs(screens) do
			if ent.ApplyState then ent:ApplyState(true) end
		end
	end

	local function isURL(text)
		return string.find(text, "youtube%.") or string.find(text, "youtu%.be")
	end
	local searchSeq = 0
	local function doSearch(text)
		if not GMP.TV then return end
		searchSeq = searchSeq + 1
		GMP.TV.seq = searchSeq
		GMP.TV.searching = true
		GMP.TV.error = nil
		GMP.PushTV()
		GMP.Log("search submit query=%q seq=%d", text, searchSeq)
		net.Start("gmp_search") net.WriteString(text) net.SendToServer()
	end
	local function queueResult(i)
		if not GMP.TV or not GMP.TV.results then return end
		local r = GMP.TV.results[i + 1]
		if not r then return end
		GMP.Log("queue %s #%d %s",
			(GMP.Now.item and GMP.Now.state == "playing")
				and "next" or "selected", i + 1, tostring(r.title))
		sendCmd("queue", "https://www.youtube.com/watch?v=" .. r.video_id)
		GMP.EndCapture(true)
	end
	GMP.TVQueueSelected = function()
		if GMP.TV then queueResult(GMP.TV.selected or 0) end
	end
	-- scrolling window (oz, 2026-12-26): 6 rows visible, highlight
	-- clamped at both ends, window shifts only when the highlight
	-- would leave it -- wheel past the last visible row scrolls the
	-- list instead of highlighting a row that is not on the tv.
	-- window_start rides in the tv state so the page renders exactly
	-- the rows look-hover maps to.
	GMP.TVVisibleRows = 6
	GMP.TVSetSelected = function(i)
		if not GMP.TV or not GMP.TV.results or #GMP.TV.results == 0 then
			return
		end
		local sel = math.Clamp(i, 0, #GMP.TV.results - 1)
		local start = GMP.TV.window_start or 0
		if sel < start then start = sel end
		if sel >= start + GMP.TVVisibleRows then
			start = sel - GMP.TVVisibleRows + 1
		end
		start = math.Clamp(start, 0,
			math.max(0, #GMP.TV.results - GMP.TVVisibleRows))
		if sel == GMP.TV.selected and start == GMP.TV.window_start then
			return
		end
		GMP.TV.selected = sel
		GMP.TV.window_start = start
		GMP.PushTV()
	end
	-- escape drops out of typing and returns the tv to full video
	-- (oz, 2026-12-26, search-over-playback pip); the session
	-- persists hidden: walk back + e resumes where you left off.
	-- enter/queue clears it; delete key clears the query outright.
	function GMP.EndCapture(clear)
		timer.Remove("gmp_tv_search")
		GMP.Capture = nil
		if clear or not GMP.TV or (GMP.TV.query or "") == "" then
			GMP.TV = nil
			GMP.Log("capture ended, tv back to playback state")
		else
			GMP.TV.hidden = true
			GMP.Log("capture paused, tv back to video, query "
				.. "preserved: %q", GMP.TV.query)
		end
		GMP.PushTV()
	end
	function GMP.StartCapture()
		GMP.Log("capture start, lua version %s", GMP.LuaVersion)
		GMP.Capture = { phase = "typing" }
		if GMP.TV and GMP.TV.mode == "searching" then
			GMP.TV.hidden = false
			GMP.TV.phase = "typing"
			GMP.Log("capture resumed, query: %q", GMP.TV.query or "")
		else
			GMP.TV = { mode = "searching", phase = "typing", query = "",
				results = {}, selected = 0, window_start = 0, searching = false }
			GMP.Log("capture started: type, enter submits, esc pauses")
		end
		seedKeys()
		GMP.PushTV()
	end
	-- screen use NEVER starts capture (oz, 2026-12-26: pressing e at
	-- the tv locked him into typing; capture is the computer's job).
	-- results phase: queue the highlighted result. typing: nothing.
	-- otherwise: play/pause toggle when something is loaded.
	function GMP.ScreenUse()
		if GMP.Capture and GMP.Capture.phase == "results" then
			GMP.Log("screen use: queue highlighted result")
			GMP.TVQueueSelected()
		elseif GMP.Capture then
			GMP.Log("screen use ignored while typing at the computer")
		elseif GMP.Now.item and GMP.Now.state == "playing" then
			GMP.Log("screen use: pause")
			sendCmd("pause")
		elseif GMP.Now.item and GMP.Now.state == "paused" then
			GMP.Log("screen use: resume")
			sendCmd("resume")
		else
			GMP.Log("screen use: nothing loaded, capture lives "
				.. "at the request computer")
		end
	end

	net.Receive("gmp_search_results", function()
		local data = util.JSONToTable(net.ReadString()) or {}
		if not GMP.TV then
			GMP.Log("search results arrived with no tv state, dropped")
			return
		end
		GMP.TV.searching = false
		if data.error then
			GMP.TV.results = {}
			GMP.TV.selected = 0
			GMP.TV.window_start = 0
			GMP.TV.error = data.error
			GMP.Log("search error: %s", tostring(data.error))
		else
			GMP.TV.results = data
			GMP.TV.selected = 0
			GMP.TV.window_start = 0
			GMP.TV.error = nil
			GMP.Log("search results: %d", #data)
		end
		GMP.PushTV()
	end)

	-- keycode -> { plain, shifted }
	local keyChars = {}
	for i = 0, 25 do
		local letter = string.char(97 + i)
		keyChars[_G["KEY_" .. string.upper(letter)]] =
			{ letter, string.upper(letter) }
	end
	local digitShift = { ")", "!", "@", "#", "$", "%", "^", "&", "*", "(" }
	for i = 0, 9 do
		keyChars[_G["KEY_" .. i]] = { tostring(i), digitShift[i + 1] }
		if _G["KEY_PAD_" .. i] then
			keyChars[_G["KEY_PAD_" .. i]] = { tostring(i), tostring(i) }
		end
	end
	local punct = {
		KEY_MINUS = { "-", "_" }, KEY_EQUAL = { "=", "+" },
		KEY_LBRACKET = { "[", "{" }, KEY_RBRACKET = { "]", "}" },
		KEY_SEMICOLON = { ";", ":" }, KEY_APOSTROPHE = { "'", '"' },
		KEY_COMMA = { ",", "<" }, KEY_PERIOD = { ".", ">" },
		KEY_SLASH = { "/", "?" }, KEY_BACKSLASH = { "\\", "|" },
		KEY_BACKQUOTE = { "`", "~" }, KEY_SPACE = { " ", " " },
	}
	for name, pair in pairs(punct) do
		if _G[name] then keyChars[_G[name]] = pair end
	end

	local function clipboardText()
		local clip = GetClipboardText() or ""
		clip = string.gsub(clip, "%c", " ")
		return string.Trim(clip)
	end
	local function submitCapture()
		local text = string.Trim(GMP.TV.query or "")
		if text == "" then
			-- enter on empty query grabs the clipboard as query/url
			text = clipboardText()
			if text == "" then return end
			GMP.TV.query = string.sub(text, 1, 200)
			text = GMP.TV.query
			GMP.Log("empty submit: using clipboard, len %d", #text)
			GMP.PushTV()
		end
		if isURL(text) then
			GMP.Log("queue url typed at computer")
			sendCmd("queue", text)
			GMP.EndCapture(true)
			return
		end
		-- enter hands the tv to look-to-select; search first if the
		-- live results are not for this exact query yet
		GMP.Capture.phase = "results"
		GMP.TV.phase = "results"
		if GMP.TV.searchedFor ~= text then
			GMP.TV.searchedFor = text
			doSearch(text)
		else
			GMP.PushTV()
		end
	end
	local function typeChanged()
		GMP.TV.selected = 0
		GMP.PushTV()
		local trimmed = string.Trim(GMP.TV.query)
		if #trimmed >= 2 and not isURL(trimmed) then
			timer.Create("gmp_tv_search", 0.45, 1, function()
				if GMP.Capture and GMP.Capture.phase == "typing"
					and GMP.TV
					and string.Trim(GMP.TV.query) == trimmed then
					GMP.TV.searchedFor = trimmed
					doSearch(trimmed)
				end
			end)
		end
	end

	-- key input by client polling, NOT PlayerButtonDown: that hook is
	-- predicted and in singleplayer never fires in the client realm
	-- (wiki.facepunch.com/gmod/GM:PlayerButtonDown) -- oz's listen
	-- server froze movement but no key ever arrived. input.IsKeyDown
	-- edge detection works in every realm shape. held keys repeat
	-- after 0.45s, then every 0.05s, like a real keyboard.
	local pollKeys = {}
	for code in pairs(keyChars) do pollKeys[#pollKeys + 1] = code end
	for _, code in ipairs({ KEY_ENTER, KEY_PAD_ENTER, KEY_BACKSPACE,
		KEY_DELETE, KEY_TAB, KEY_ESCAPE }) do
		if code then pollKeys[#pollKeys + 1] = code end
	end
	local keyState = {} -- code -> { downSince, lastFire }
	seedKeys = function()
		keyState = {}
		for _, code in ipairs(pollKeys) do
			if input.IsKeyDown(code) then
				keyState[code] = { down = CurTime(), fired = CurTime() }
			end
		end
	end
	local function handleKey(button)
		if button == KEY_ESCAPE or button == KEY_TAB then
			GMP.Log("key %d exit capture, query preserved", button)
			GMP.EndCapture()
			if button == KEY_ESCAPE then gui.HideGameUI() end
			return
		end
		if GMP.Capture.phase ~= "typing" then return end
		if button == KEY_ENTER or button == KEY_PAD_ENTER then
			GMP.Log("key %d enter, query=%q", button, GMP.TV.query)
			submitCapture()
		elseif button == KEY_DELETE then
			GMP.TV.query = ""
			GMP.TV.results = {}
			GMP.TV.searchedFor = nil
			GMP.Log("key %d delete, query cleared", button)
			typeChanged()
		elseif button == KEY_BACKSPACE then
			if #GMP.TV.query > 0 then
				GMP.TV.query = string.sub(GMP.TV.query, 1, -2)
				GMP.Log("key %d backspace, query len %d", button,
					#GMP.TV.query)
				typeChanged()
			end
		elseif button == KEY_V and (input.IsKeyDown(KEY_LCONTROL)
			or input.IsKeyDown(KEY_RCONTROL)) then
			local clip = clipboardText()
			if clip ~= "" then
				GMP.TV.query = string.sub(GMP.TV.query .. clip, 1, 200)
				GMP.Log("ctrl+v paste, query len %d", #GMP.TV.query)
				typeChanged()
			end
		elseif keyChars[button] then
			local shifted = input.IsKeyDown(KEY_LSHIFT)
				or input.IsKeyDown(KEY_RSHIFT)
			if #GMP.TV.query < 200 then
				local ch = keyChars[button][shifted and 2 or 1]
				GMP.TV.query = GMP.TV.query .. ch
				GMP.Log("key %d char %q query len %d", button, ch,
					#GMP.TV.query)
				typeChanged()
			end
		end
	end
	hook.Add("Think", "gmp_capture_keys", function()
		if not GMP.Capture then
			if next(keyState) then keyState = {} end
			return
		end
		local now = CurTime()
		for _, code in ipairs(pollKeys) do
			if not GMP.Capture then break end
			local down = input.IsKeyDown(code)
			local st = keyState[code]
			if down and not st then
				keyState[code] = { down = now, fired = now }
				handleKey(code)
			elseif down and st and now - st.down > 0.45
				and now - st.fired > 0.05
				and keyChars[code] or (down and st
				and code == KEY_BACKSPACE and now - st.down > 0.45
				and now - st.fired > 0.05) then
				st.fired = now
				handleKey(code)
			elseif not down and st then
				keyState[code] = nil
			end
		end
	end)
	-- rawkey diagnostic: while capturing, log every key-code
	-- transition 1..120, mapped or not. distinguishes "keys never
	-- reach lua" (no rawkey lines) from "mapping broken" (rawkey
	-- lines, no key lines). transitions only, no repeat spam.
	local rawState = {}
	hook.Add("Think", "gmp_capture_rawkey", function()
		if not GMP.Capture then
			if next(rawState) then rawState = {} end
			return
		end
		for code = 1, 120 do
			local down = input.IsKeyDown(code)
			if down and not rawState[code] then
				rawState[code] = true
				GMP.Log("rawkey %d down", code)
			elseif not down and rawState[code] then
				rawState[code] = nil
				GMP.Log("rawkey %d up", code)
			end
		end
	end)
	concommand.Add("gmp_capture_debug", function()
		GMP.Log("capture debug: lua=%s capture=%s phase=%s query=%q "
			.. "pollKeys=%d e=%s enter=%s a=%s",
			GMP.LuaVersion, tostring(GMP.Capture ~= nil),
			GMP.Capture and GMP.Capture.phase or "-",
			GMP.TV and GMP.TV.query or "-",
			#pollKeys, tostring(input.IsKeyDown(KEY_E)),
			tostring(input.IsKeyDown(KEY_ENTER)),
			tostring(input.IsKeyDown(KEY_A)))
	end)
	-- escape: engine owns it, but OnPauseMenuShow returning false
	-- prevents the menu for that press (shift+esc bypasses, engine
	-- side). exit capture, query preserved, e resumes.
	hook.Add("OnPauseMenuShow", "gmp_capture_esc", function()
		if not GMP.Capture then return end
		GMP.Log("escape: exit capture, query preserved")
		GMP.EndCapture()
		return false
	end)
	-- while typing, wasd types: freeze movement and eat binds so the
	-- query does not walk/fire/switch weapons. look still moves.
	hook.Add("CreateMove", "gmp_capture_move", function(cmd)
		if not GMP.Capture or GMP.Capture.phase ~= "typing" then return end
		cmd:SetForwardMove(0) cmd:SetSideMove(0) cmd:SetUpMove(0)
		cmd:RemoveKey(IN_FORWARD + IN_BACK + IN_MOVELEFT + IN_MOVERIGHT
			+ IN_ATTACK + IN_ATTACK2 + IN_USE + IN_JUMP + IN_DUCK
			+ IN_SPEED + IN_WALK + IN_RELOAD + IN_ZOOM)
	end)
	-- diegetic selection: while search is on the tv, looking at a
	-- result row highlights it, use (e) queues it, mouse wheel moves
	-- the highlight. look detection is ray-vs-quad math, not a trace:
	-- the html quad is bigger than the rt_screen collision, so traces
	-- at quad edges (or through the thin model) missed and wheel fell
	-- through to weapon switch (oz, 2026-12-26). quad center/size
	-- mirror gmp_screen Draw (rt_screen face x2: 112x66).
	local function tvLookQuad()
		local ply = LocalPlayer()
		if not IsValid(ply) then return nil end
		local eye, aim = ply:EyePos(), ply:GetAimVector()
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			-- per-entity quad: tv preset or drawn pane rectangle
			local center, qw, qh
			-- display rect, not raw quad: shared-panel mode
			-- letterboxes 16:9 inside the pane, and look geometry
			-- must map to where the page actually is
			if ent.GetDisplayRect then
				center, qw, qh = ent:GetDisplayRect()
			elseif ent.GetQuad then center, qw, qh = ent:GetQuad()
			else
				center = ent:GetPos() + ent:GetForward() * 13
					+ ent:GetUp() * 37.6
				qw, qh = 112, 66
			end
			local normal = ent:GetForward()
			local denom = aim:Dot(normal)
			if denom < -0.01 then -- facing the screen front
				local t = (center - eye):Dot(normal) / denom
				if t > 0 and t < 1500 then
					local rel = (eye + aim * t) - center
					local right = rel:Dot(ent:GetRight())
					local up = rel:Dot(ent:GetUp())
					if math.abs(right) <= qw / 2
						and math.abs(up) <= qh / 2 then
						return ent, right, up, qw, qh
					end
				end
			end
		end
		return nil
	end
	local function tvLookRow()
		if not GMP.TV or not GMP.TV.results or #GMP.TV.results == 0 then
			return nil
		end
		local ent, _, up, qw, qh = tvLookQuad()
		if not ent then return nil end
		-- page layout is vw-based: header ~12.54vw, rows 6.25vw,
		-- 6 shown. measure aim in vw (quad height in vw units) so
		-- the mapping holds at any pane aspect, not just 16:9.
		local vvw = (0.5 - up / qh) * (qh / qw * 100)
		local row = math.floor((vvw - 12.54) / 6.25)
		if row < 0 or row >= math.min(GMP.TVVisibleRows,
			#GMP.TV.results) then
			return nil
		end
		-- visible row -> absolute result index via the window
		return (GMP.TV.window_start or 0) + row
	end
	local useWasDown = false
	local lastLookRow = nil
	hook.Add("Think", "gmp_tv_look", function()
		if not GMP.TV or not GMP.Capture
			or GMP.Capture.phase ~= "results" then
			useWasDown = input.IsKeyDown(KEY_E)
			lastLookRow = nil
			return
		end
		-- hover sets highlight only when aim moves to a new row;
		-- continuous look-tracking must not fight the wheel, which
		-- is what scrolls the list (oz, 2026-12-26). wheel selection
		-- stands until aim deliberately moves to another row.
		local row = tvLookRow()
		if row ~= nil and row ~= lastLookRow then
			GMP.TVSetSelected(row)
		end
		lastLookRow = row
		local useDown = input.IsKeyDown(KEY_E)
		if useDown and not useWasDown and row ~= nil then
			GMP.TVQueueSelected()
		end
		useWasDown = useDown
	end)
	-- one bind hook for both phases, so hook order can never eat the
	-- wheel before scroll sees it. eat only binds that would act on
	-- the world: eating ALL binds consumed key events before
	-- input.IsKeyDown polling saw them (oz, 2026-12-26). CreateMove
	-- already strips movement/attack/use while typing; weapon switch
	-- + chat are the leaks. toggleconsole stays live. results phase:
	-- wheel/slot binds scroll the highlight while looking at the tv,
	-- and are eaten there so weapons never switch mid-browse; not
	-- looking at the tv, binds behave normally.
	local lastWheel = 0
	hook.Add("PlayerBindPress", "gmp_capture_binds", function(ply, bind, pressed)
		if not GMP.Capture then return end
		if GMP.Capture.phase == "typing" then
			if string.match(bind, "^slot%d") or bind == "invnext"
				or bind == "invprev" or bind == "lastinv"
				or string.match(bind, "^%+attack")
				or string.match(bind, "^messagemode") then
				return true
			end
			return
		end
		-- results phase
		if pressed and bind == "cancelselect" then
			GMP.EndCapture()
			return true
		end
		-- left click selects the looked-at/highlighted result.
		-- narrow eat: +attack only, only while looking at a screen
		-- in results phase; everything else keeps working.
		if pressed and string.match(bind, "^%+attack")
			and tvLookQuad() then
			local row = tvLookRow()
			GMP.Log("click select row=%s selected=%d",
				tostring(row), GMP.TV.selected or 0)
			if row ~= nil then GMP.TVSetSelected(row) end
			GMP.TVQueueSelected()
			return true
		end
		local dir = (bind == "invnext" or bind == "mwheeldown") and 1
			or (bind == "invprev" or bind == "mwheelup") and -1 or 0
		if dir ~= 0 then
			-- wheel is captured for the whole results phase: it
			-- scrolls the list, never switches weapons (oz,
			-- 2026-12-26). press+release deduped, one notch one step.
			if pressed and CurTime() - lastWheel > 0.03 then
				lastWheel = CurTime()
				GMP.Log("wheel %s: highlight -> %d", bind,
					math.Clamp((GMP.TV.selected or 0) + dir, 0,
						math.max(0, #(GMP.TV.results or {}) - 1)))
				GMP.TVSetSelected((GMP.TV.selected or 0) + dir)
			end
			return true
		end
		if string.match(bind, "^slot%d") and tvLookQuad() then
			return true
		end
	end)
end

-- request computer entity: walk up, use, type.
local COMPUTER = { Type = "anim", Base = "base_anim",
	PrintName = "gmp request computer", Category = "gmp",
	Spawnable = true, AdminOnly = false }
-- immovable furniture, same contract as gmp_screen: physgun places
-- it, release freezes it in the placed orientation, no falling or
-- bouncing (oz, 2026-12-26). re-asserted after Activate, on physgun
-- drop, and on collision while not held.
function COMPUTER:FreezePhysics()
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
function COMPUTER:PhysicsCollide()
	if self:IsPlayerHolding() then return end
	self:FreezePhysics()
end
function COMPUTER:Initialize()
	-- verified stock hl2 props; workspace001 was unverified/invisible
	self:SetModel("models/props_c17/furnituretable001a.mdl")
	self:DrawShadow(true)
	if SERVER then
		self:PhysicsInit(SOLID_VPHYSICS)
		self:SetMoveType(MOVETYPE_VPHYSICS)
		self:SetSolid(SOLID_VPHYSICS)
		self:FreezePhysics()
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
	ent:FreezePhysics()
	return ent
end
if SERVER then
	-- physgun places, release freezes in place: no drop, no bounce,
	-- no landing flat. gravity-gun punt is not placement, block it.
	local function isFurniture(ent)
		return IsValid(ent) and (ent:GetClass() == "gmp_screen"
			or ent:GetClass() == "gmp_computer")
			and not (ent.GetIsPane and ent:GetIsPane())
	end
	hook.Add("PhysgunDrop", "gmp_freeze_on_drop", function(_, ent)
		if isFurniture(ent) then
			-- next tick: physgun may re-enable motion after the hook
			timer.Simple(0, function()
				if IsValid(ent) and ent.FreezePhysics then
					ent:FreezePhysics()
				end
			end)
		end
	end)
	hook.Add("GravityGunPunt", "gmp_no_punt", function(_, ent)
		if isFurniture(ent) then return false end
	end)
end
if CLIENT then
	-- hl2 props face +x natively, same as the entity, so yaw 0 puts the
	-- monitor screen toward whoever walks up. placement is by model
	-- bounds at runtime (obb), not guessed offsets: each part's footprint
	-- center lands at (dx, dy) in entity space, its bottom on the
	-- tabletop (entity obb top). dx forward, dy left.
	local parts = {
		{ name = "monitor", model = "models/props_lab/monitor02.mdl",
			dx = -8, dy = 0 },
		{ name = "keyboard",
			model = "models/props_c17/computer01_keyboard.mdl",
			dx = 11, dy = 0 },
		{ name = "tower", model = "models/props_lab/harddrive02.mdl",
			dx = -8, dy = -20 },
	}
	-- calibration: gmp_nudge monitor|keyboard|tower <dx> <dy> <dz>
	-- shifts a part live; gmp_computer_debug logs table/part bounds
	-- and world positions so one paste calibrates the defaults.
	GMP.PartNudge = GMP.PartNudge or {}
	concommand.Add("gmp_nudge", function(_, _, args)
		local name = args[1]
		if not name then
			GMP.Log("usage: gmp_nudge monitor|keyboard|tower dx dy dz")
			return
		end
		GMP.PartNudge[name] = Vector(tonumber(args[2]) or 0,
			tonumber(args[3]) or 0, tonumber(args[4]) or 0)
		GMP.Log("nudge %s = %s", name, tostring(GMP.PartNudge[name]))
	end)
	concommand.Add("gmp_computer_debug", function()
		for _, ent in ipairs(ents.FindByClass("gmp_computer")) do
			GMP.Log("computer pos=%s ang=%s obbmins=%s obbmaxs=%s",
				tostring(ent:GetPos()), tostring(ent:GetAngles()),
				tostring(ent:OBBMins()), tostring(ent:OBBMaxs()))
			if ent.PartModels then
				for i, part in ipairs(parts) do
					local m = ent.PartModels[i]
					if IsValid(m) then
						GMP.Log(" part %s world=%s obbmins=%s obbmaxs=%s",
							part.name, tostring(m:GetPos()),
							tostring(m:OBBMins()), tostring(m:OBBMaxs()))
					end
				end
			end
		end
	end)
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
		-- recompute every draw, never cache: bounds read before the
		-- model finished loading are zero, and a cached zero offset
		-- put the parts at ground level behind the table (2026-12-26)
		local tableTop = self:OBBMaxs().z
		for i, part in ipairs(parts) do
			local m = self.PartModels[i]
			if IsValid(m) then
				local mins, maxs = m:OBBMins(), m:OBBMaxs()
				local cx, cy = (mins.x + maxs.x) / 2, (mins.y + maxs.y) / 2
				local offset = Vector(part.dx - cx, part.dy - cy,
					tableTop - mins.z + 0.1)
					+ (GMP.PartNudge[part.name] or Vector(0, 0, 0))
				m:SetPos(self:LocalToWorld(offset))
				m:SetAngles(self:LocalToWorldAngles(Angle(0, 0, 0)))
				m:DrawModel()
			end
		end
	end
	function COMPUTER:DrawTranslucent()
		local ply = LocalPlayer()
		if not IsValid(ply) or GMP.Capture then return end
		local tr = util.TraceLine({ start = ply:EyePos(),
			endpos = ply:EyePos() + ply:GetAimVector() * 200,
			filter = ply })
		if tr.Entity ~= self then return end
		local pos = self:GetPos() + Vector(0, 0, 62)
		local ang = ply:EyeAngles()
		cam.Start3D2D(pos, Angle(0, ang.y - 90, 90), 0.12)
			draw.SimpleTextOutlined("e — type a search on the tv",
				"DermaLarge", 0, 0, color_white, TEXT_ALIGN_CENTER,
				TEXT_ALIGN_CENTER, 2, color_black)
		cam.End3D2D()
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
			activator:SendLua("GMP.StartCapture()")
		end
	end
end
scripted_ents.Register(COMPUTER, "gmp_computer")

-- draw-a-screen tool (oz, 2026-12-26): aim at a wall, click the
-- top-left corner, click the bottom-right corner (two clicks, not
-- drag-release: dragging made unintended proportions); a pane of
-- that size
-- appears and the video is sized to it. projector on any wall; the tv
-- entity is the preset. registered into the toolgun's tool table from
-- autorun because dev-fetch delivers exactly two files and the
-- bootstrap on the host must not need updating. autorun runs before
-- weapons on a normal install, so registration retries until the
-- toolgun table exists; dev-fetch runs late and registers at once.
local PANE_MIN, PANE_MAX, PANE_CAP = 24, 600, 8
local drags = {} -- owner -> { corner, normal } per realm

local function paneBasis(normal, owner)
	local up = Vector(0, 0, 1)
	if math.abs(normal.z) > 0.9 then -- floor/ceiling: up = facing
		up = IsValid(owner) and owner:GetForward() or Vector(1, 0, 0)
	end
	up = up - normal * up:Dot(normal)
	up:Normalize()
	local right = normal:Cross(up) -- facing +x, right is -y
	return right, up
end
-- corners -> center, w, h, angles. pure geometry, mirrored in the
-- local check script; clamps size, keeps midpoint.
local function paneRect(a, b, normal, owner)
	local right, up = paneBasis(normal, owner)
	-- project b onto a's plane: corners must be coplanar
	b = b - normal * (b - a):Dot(normal)
	local center = (a + b) / 2
	local w = math.Clamp(math.abs((b - a):Dot(right)), PANE_MIN, PANE_MAX)
	local h = math.Clamp(math.abs((b - a):Dot(up)), PANE_MIN, PANE_MAX)
	local m = Matrix()
	m:SetForward(normal) m:SetRight(right) m:SetUp(up)
	return center, w, h, m:GetAngles()
end
GMP.PaneRect = paneRect

if SERVER then
	net.Receive("gmp_pane_cancel", function(_, ply)
		drags[ply] = nil
	end)
end

local function ownerTrace(owner)
	local tr = util.TraceLine({ start = owner:EyePos(),
		endpos = owner:EyePos() + owner:GetAimVector() * 1500,
		filter = owner })
	return tr
end

local function finishDrag(owner, tr)
	local drag = drags[owner]
	drags[owner] = nil
	if not drag or not IsValid(owner) then return end
	tr = tr or ownerTrace(owner)
	if not tr.Hit then return end
	if CLIENT then return end -- server creates; client was previewing
	if GMP.AdminOnly:GetBool() and not owner:IsAdmin() then
		owner:ChatPrint("[gmp] admins only on this server") return
	end
	if tr.HitNormal:Dot(drag.normal) < 0.99 then
		owner:ChatPrint("[gmp] corners must be on the same wall")
		return
	end
	if owner:GetPos():Distance(drag.corner) > 1500
		or owner:GetPos():Distance(tr.HitPos) > 1500 then
		owner:ChatPrint("[gmp] pane too far away") return
	end
	local mine = 0
	for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
		if ent.GMPOwner == owner then mine = mine + 1 end
	end
	if mine >= PANE_CAP then
		owner:ChatPrint("[gmp] pane limit reached (reload clears yours)")
		return
	end
	local center, w, h, ang = paneRect(drag.corner, tr.HitPos,
		drag.normal, owner)
	local ent = ents.Create("gmp_screen")
	if not IsValid(ent) then return end
	ent:SetIsPane(true)
	ent:SetPaneW(w) ent:SetPaneH(h)
	ent:SetPos(center + drag.normal * 1) -- proud of the wall, no z-fight
	ent:SetAngles(ang)
	ent.GMPOwner = owner
	ent:Spawn()
	ent:Activate()
	undo.Create("gmp pane")
		undo.AddEntity(ent)
		undo.SetPlayer(owner)
	undo.Finish()
	GMP.Log("pane drawn %dx%d by %s", math.Round(w), math.Round(h),
		owner:Nick())
end

if CLIENT then
	language.Add("tool.gmp_draw_screen.name", "draw screen")
	language.Add("tool.gmp_draw_screen.desc",
		"click two corners on a wall; the video is sized to the pane")
	language.Add("tool.gmp_draw_screen.left",
		"click top-left corner, then click bottom-right corner")
	language.Add("tool.gmp_draw_screen.right",
		"cancel pending corner, or remove a drawn pane")
	language.Add("tool.gmp_draw_screen.reload", "clear your panes")
	-- live preview rectangle while dragging
	hook.Add("PostDrawTranslucentRenderables", "gmp_pane_preview",
		function(_, sky)
			if sky then return end
			local ply = LocalPlayer()
			local drag = IsValid(ply) and drags[ply]
			if not drag then return end
			local tr = ownerTrace(ply)
			if not tr.Hit then return end
			local center, w, h = paneRect(drag.corner, tr.HitPos,
				drag.normal, ply)
			local right, up = paneBasis(drag.normal, ply)
			local c = center + drag.normal * 1.2
			render.DrawQuadEasy(c, drag.normal, w, h,
				Color(120, 220, 160, 60), 180)
			render.SetColorMaterial()
			local corners = {
				c - right * w / 2 - up * h / 2,
				c + right * w / 2 - up * h / 2,
				c + right * w / 2 + up * h / 2,
				c - right * w / 2 + up * h / 2,
			}
			for i = 1, 4 do
				render.DrawBeam(corners[i], corners[i % 4 + 1], 1.5,
					0, 1, Color(120, 220, 160))
			end
			local ang = ply:EyeAngles()
			cam.Start3D2D(c, Angle(0, ang.y - 90, 90), 0.15)
				draw.SimpleTextOutlined(
					string.format("%d x %d", math.Round(w),
						math.Round(h)),
					"DermaLarge", 0, 0, color_white,
					TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER, 2,
					color_black)
			cam.End3D2D()
		end)
end

if CLIENT then
	hook.Add("OnPauseMenuShow", "gmp_pane_esc_cancel", function()
		local ply = LocalPlayer()
		if IsValid(ply) and drags[ply] then
			drags[ply] = nil
			net.Start("gmp_pane_cancel") net.SendToServer()
			GMP.Log("pane corner cancelled (esc)")
			return false
		end
	end)
	concommand.Add("gmp_equip_draw_screen", function()
		RunConsoleCommand("gmod_toolmode", "gmp_draw_screen")
		RunConsoleCommand("use", "gmod_tool")
		GMP.Log("draw screen tool equipped via menu")
	end)
end

local function ensureDrawToolMenu(tool)
	if not CLIENT or GMP.DrawToolMenuHooked then return end
	GMP.DrawToolMenuHooked = true
	-- menu option must be added from PopulateToolMenu: the spawnmenu
	-- rebuilds its option table there, so an option added at
	-- autorun/dev-fetch time is wiped or never built into the panel
	-- (oz, 2026-12-26: no gmp category in the tools menu). hook
	-- re-adds on every populate; if the menu was already built
	-- before dev-fetch delivered this file, reload it once so the
	-- hook fires now.
	hook.Add("PopulateToolMenu", "gmp_draw_screen_menu", function()
		-- command is our own concommand, not bare gmod_toolmode:
		-- menu click set the mode but never equipped the toolgun
		-- (oz, 2026-12-26, had to console it manually)
		spawnmenu.AddToolMenuOption("Main", "gmp", "gmp_draw_screen",
			"draw screen", "gmp_equip_draw_screen",
			"gmp_draw_screen", tool.BuildCPanel)
		GMP.Log("draw screen menu option added "
			.. "(Main > gmp > draw screen)")
	end)
	timer.Simple(1, function()
		GMP.Log("reloading spawnmenu so the gmp tool category appears")
		RunConsoleCommand("spawnmenu_reload")
	end)
end

local function registerDrawTool()
	local stored = weapons.GetStored("gmod_tool")
	if not stored or not stored.Tool then return false end
	if stored.Tool.gmp_draw_screen then
		ensureDrawToolMenu(stored.Tool.gmp_draw_screen)
		return true
	end
	-- inherit ToolObj methods from an existing tool object; ToolObj
	-- itself is nil after stools load
	local base
	for _, tool in pairs(stored.Tool) do base = tool break end
	if not base then return false end
	local TOOL = setmetatable({}, { __index = base })
	TOOL.Mode = "gmp_draw_screen"
	TOOL.Category = "gmp"
	TOOL.Name = "#tool.gmp_draw_screen.name"
	TOOL.Command = "gmod_toolmode gmp_draw_screen"
	TOOL.ConfigName = "gmp_draw_screen"
	TOOL.ClientConVar = {}
	TOOL.LeftClickAutomatic = false
	-- two clicks (oz, 2026-12-26): first click plants the
	-- top-left corner, preview rectangle follows aim, second
	-- click plants bottom-right and creates the pane. no
	-- drag-release: holding the button while aiming skewed
	-- proportions.
	function TOOL:LeftClick(trace)
		local owner = self:GetOwner()
		if not IsValid(owner) or not trace.Hit then return false end
		if trace.Entity and trace.Entity:IsPlayer() then return false end
		if drags[owner] then
			finishDrag(owner, trace)
		else
			drags[owner] = { corner = trace.HitPos,
				normal = trace.HitNormal }
			if CLIENT then
				GMP.Log("pane corner set; click opposite corner, "
					.. "right-click or esc cancels")
			end
		end
		return true
	end
	function TOOL:RightClick(trace)
		local owner = self:GetOwner()
		-- pending corner: right-click cancels it, removes nothing
		if IsValid(owner) and drags[owner] then
			drags[owner] = nil
			if CLIENT then
				net.Start("gmp_pane_cancel") net.SendToServer()
				GMP.Log("pane corner cancelled (right-click)")
			end
			return true
		end
		if CLIENT then return true end
		local owner = self:GetOwner()
		if not IsValid(owner) then return false end
		-- panes are SOLID_NONE, so find by point-in-quad, not trace ent
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			if ent.GetIsPane and ent:GetIsPane()
				and (ent.GMPOwner == owner or owner:IsAdmin()) then
				local center, w, h = ent:GetQuad()
				local rel = trace.HitPos - center
				if math.abs(rel:Dot(ent:GetForward())) < 8
					and math.abs(rel:Dot(ent:GetRight())) <= w / 2
					and math.abs(rel:Dot(ent:GetUp())) <= h / 2 then
					ent:Remove()
					GMP.Log("pane removed by %s", owner:Nick())
					return true
				end
			end
		end
		return false
	end
	function TOOL:Reload()
		if CLIENT then return true end
		local owner = self:GetOwner()
		if not IsValid(owner) then return false end
		local n = 0
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			if ent.GMPOwner == owner then ent:Remove() n = n + 1 end
		end
		GMP.Log("cleared %d panes for %s", n, owner:Nick())
		return true
	end
	function TOOL:Holster()
		-- tool switch cancels a pending corner in both realms
		local owner = self:GetOwner()
		if IsValid(owner) and drags[owner] then
			drags[owner] = nil
			if CLIENT then
				net.Start("gmp_pane_cancel") net.SendToServer()
			end
		end
	end
	function TOOL.BuildCPanel(panel)
		if panel.Help then
			panel:Help("click the top-left corner of the screen on "
				.. "a wall, then click the bottom-right corner. "
				.. "right-click or esc cancels a pending corner, "
				.. "right-click a pane removes it, reload clears "
				.. "yours. panes mirror the same queue as the tv.")
		end
	end
	stored.Tool.gmp_draw_screen = TOOL
	ensureDrawToolMenu(TOOL)
	GMP.Log("draw screen tool registered realm=%s",
		CLIENT and "client" or "server")
	return true
end
if not registerDrawTool() then
	timer.Create("gmp_register_draw_tool", 1, 0, function()
		if registerDrawTool() then
			timer.Remove("gmp_register_draw_tool")
		end
	end)
end

-- slice 2: jellyfin library as a place (oz, 2026-12-26). shelves and
-- cases are generated furniture usable in any map, themed around the
-- library level; the room kit is the first form of that level.
-- posters are image files cached client-side, drawn as materials --
-- never one DHTML panel per case. case cap bounds fps cost.
GMP.LuaVersion = "2026-12-27-libraryfix1"
local CASE_CAP = 48
if SERVER then
	util.AddNetworkString("gmp_inspect")
	local function backendCall2(method, path, body, onOk, onFail)
		local base = GMP.Base()
		if base == "" then if onFail then onFail("gmp_backend is not set") end return end
		HTTP({ url = base .. path, method = method,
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
			end })
	end
	GMP.BackendCall = backendCall2

	function GMP.QueueJellyfin(itemId, title, ply)
		local item = { title = title or itemId, state = "resolving",
			progress = 0, job_state = "resolving", jellyfin_id = itemId,
			requester = IsValid(ply) and ply:Nick() or "console" }
		table.insert(GMP.Queue, item)
		if not GMP.Now.item then GMP.Advance() else GMP.Broadcast() end
		backendCall2("POST", "/resolve",
			{ source = "jellyfin", item_id = itemId, requester = item.requester },
			function(job)
				item.state = "ready"
				item.title = job.title or item.title
				item.duration = job.duration
				item.thumbnail = job.thumbnail
				item.media_url = job.media_url
				item.jellyfin_id = job.item_id or itemId
				if IsValid(ply) then ply:ChatPrint("[gmp] queued from library: " .. item.title) end
				if GMP.Now.item == item and GMP.Now.state == "buffering" then
					-- restart through advance path for clock/pin bookkeeping
					GMP.Now = { state = "playing", item = item,
						started_at = CurTime(), offset_at_start = 0 }
					GMP.Broadcast()
				else GMP.Broadcast() end
			end,
			function(err)
				if IsValid(ply) then ply:ChatPrint("[gmp] library queue failed: " .. err) end
				for i, q in ipairs(GMP.Queue) do
					if q == item then table.remove(GMP.Queue, i) break end
				end
				if GMP.Now.item == item then GMP.Advance() else GMP.Broadcast() end
			end)
		return item
	end

	-- jellyfin progress: report while playing, stop on advance/skip
	timer.Create("gmp_jellyfin_progress", 15, 0, function()
		local n = GMP.Now
		if n.item and n.item.jellyfin_id and n.state == "playing" then
			backendCall2("POST", "/jellyfin/progress",
				{ item_id = n.item.jellyfin_id, event = "progress",
					position = GMP.ExpectedPosition() }, nil, nil)
		end
	end)
	local lastJellyfin = nil
	timer.Create("gmp_jellyfin_stop", 2, 0, function()
		local cur = GMP.Now.item and GMP.Now.item.jellyfin_id or nil
		if lastJellyfin and lastJellyfin ~= cur then
			backendCall2("POST", "/jellyfin/progress",
				{ item_id = lastJellyfin, event = "stop",
					position = 0 }, nil, nil)
		end
		lastJellyfin = cur
	end)
end
if CLIENT then
	net.Receive("gmp_inspect", function()
		local data = util.JSONToTable(net.ReadString()) or {}
		GMP.TV = { mode = "inspect", phase = "inspect", item = data,
			query = "", results = {}, selected = 0, window_start = 0 }
		GMP.Capture = nil
		GMP.Log("inspect case: %s", tostring(data.title))
		GMP.PushTV()
		timer.Simple(20, function()
			if GMP.TV and GMP.TV.mode == "inspect" then
				GMP.TV = nil GMP.PushTV()
			end
		end)
	end)
	-- poster cache: download once to data/, material from file.
	-- signed backend url, 360px cap server-side.
	GMP.PosterMats = GMP.PosterMats or {}
	function GMP.PosterMaterial(id, url)
		if not id or id == "" then return nil end
		if GMP.PosterMats[id] then return GMP.PosterMats[id] end
		local path = "gmp_posters/" .. id .. ".jpg"
		if file.Exists(path, "DATA") then
			local mat = Material("../data/" .. path, "smooth")
			if mat and not mat:IsError() then
				GMP.PosterMats[id] = mat return mat
			end
		end
		if url and url ~= "" and not GMP.PosterMats[id .. ":fetching"] then
			GMP.PosterMats[id .. ":fetching"] = true
			http.Fetch(url, function(body)
				file.CreateDir("gmp_posters")
				file.Write(path, body)
				GMP.PosterMats[id] = nil
				GMP.Log("poster cached for case %s (%d bytes)", id, #body)
			end, function(err)
				GMP.Log("poster fetch failed %s: %s", id, tostring(err))
			end)
		end
		return nil
	end
end

local function furnitureInit(self, model)
	self:SetModel(model)
	self:DrawShadow(true)
	if SERVER then
		self:PhysicsInit(SOLID_VPHYSICS)
		self:SetMoveType(MOVETYPE_VPHYSICS)
		self:SetSolid(SOLID_VPHYSICS)
		self:SetUseType(SIMPLE_USE)
		local phys = self:GetPhysicsObject()
		if IsValid(phys) then
			phys:SetMass(50000) phys:EnableGravity(false)
			phys:EnableMotion(false) phys:Sleep()
		end
	else
		self:SetRenderBounds(Vector(-160, -160, -20), Vector(160, 160, 180))
	end
end
local function furnitureSpawn(ply, tr, class, lift)
	if not tr.Hit then return end
	local ent = ents.Create(class)
	local ang = ply:EyeAngles()
	ent:SetPos(tr.HitPos + Vector(0, 0, lift or 2))
	ent:SetAngles(Angle(0, ang.y + 180, 0))
	ent:Spawn() ent:Activate()
	return ent
end

-- movie case: poster front, title/year/runtime, pick up to inspect,
-- use again to insert (play/queue), use while it plays to return/stop.
local CASE = { Type = "anim", Base = "base_anim",
	PrintName = "gmp movie case", Category = "gmp",
	Spawnable = false, AdminOnly = false }
function CASE:SetupDataTables()
	self:NetworkVar("String", 0, "ItemID")
	self:NetworkVar("String", 1, "Title")
	self:NetworkVar("String", 2, "PosterURL")
	self:NetworkVar("String", 3, "ItemType")
	self:NetworkVar("Int", 0, "Year")
	self:NetworkVar("Float", 0, "Duration")
	self:NetworkVar("Float", 1, "ResumeAt")
end
function CASE:Initialize()
	furnitureInit(self, "models/props_lab/box01a.mdl")
	-- box01a is a ~36u crate; scale to case size (~9x13 face)
	self:SetModelScale(0.28)
	if SERVER then
		self:PhysicsInitBox(Vector(-4.5, -3, -6.5), Vector(4.5, 3, 6.5))
		self:SetMoveType(MOVETYPE_NONE)
		self:SetSolid(SOLID_BBOX)
	end
end
if SERVER then
	function CASE:AcceptInput(name, activator)
		if name ~= "Use" or not IsValid(activator) or not activator:IsPlayer() then return end
		local now = GMP.Now
		if now.item and now.item.jellyfin_id == self:GetItemID()
			and now.state == "playing" then
			activator:ChatPrint("[gmp] returned " .. self:GetTitle() .. " to the shelf")
			GMP.Advance()
			self.InspectedBy = nil
			return
		end
		if self.InspectedBy ~= activator then
			self.InspectedBy = activator
			net.Start("gmp_inspect")
			net.WriteString(util.TableToJSON({
				title = self:GetTitle(), year = self:GetYear(),
				duration = self:GetDuration(), type = self:GetItemType(),
				resume_at = self:GetResumeAt(),
				poster = self:GetPosterURL() }))
			net.Send(activator)
			activator:ChatPrint("[gmp] " .. self:GetTitle()
				.. " — use the case again to insert it")
		else
			self.InspectedBy = nil
			GMP.QueueJellyfin(self:GetItemID(), self:GetTitle(), activator)
		end
	end
end
if CLIENT then
	function CASE:Draw()
		self:DrawModel()
		local mat = GMP.PosterMaterial(self:GetItemID(), self:GetPosterURL())
		-- poster 8x12 centered on case front (case ~9 wide, 13 tall)
		local pos = self:GetPos() + self:GetForward() * 5.2
		if mat then
			render.SetMaterial(mat)
			render.DrawQuadEasy(pos, self:GetForward(), 8, 12,
				color_white, 180)
		else
			render.SetColorMaterial()
			render.DrawQuadEasy(pos, self:GetForward(), 8, 12,
				Color(40, 40, 48), 180)
		end
		local ply = LocalPlayer()
		if IsValid(ply) and ply:GetPos():Distance(self:GetPos()) < 220 then
			local ang = ply:EyeAngles()
			cam.Start3D2D(pos + Vector(0, 0, -7.5), Angle(0, ang.y - 90, 90), 0.045)
				local label = self:GetTitle()
				if self:GetYear() > 0 then label = label .. " (" .. self:GetYear() .. ")" end
				if self:GetDuration() > 0 then
					label = label .. " · " .. math.floor(self:GetDuration() / 60) .. "m"
				end
				if self:GetResumeAt() > 60 then label = label .. " · resume" end
				draw.SimpleTextOutlined(label, "DermaDefault", 0, 0,
					color_white, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER, 1, color_black)
			cam.End3D2D()
		end
	end
end
scripted_ents.Register(CASE, "gmp_case")

-- shelf unit: spawn, it fills itself from the first jellyfin library;
-- use it to cycle libraries / refresh. cases in rows, signage above.
local SHELF = { Type = "anim", Base = "base_anim",
	PrintName = "gmp library shelf", Category = "gmp",
	Spawnable = true, AdminOnly = false }
function SHELF:SetupDataTables()
	self:NetworkVar("String", 0, "Signage")
end
-- shelf geometry (units): 120 wide, 90 tall, 6 rows of cases.
-- row r plank top at z = 4 + r*15, case center 6.5 above plank.
-- cols span x -49..49 step 14. front plane at forward 0.
local SHELF_W, SHELF_H, ROWS, COLS = 120, 90, 6, 8
local function rowZ(row) return 4 + row * 15 end
function SHELF:Initialize()
	-- no table model: structure drawn as boards/uprights/back;
	-- tiny model only for physics/use trace at shelf base
	furnitureInit(self, "models/props_junk/popcan01a.mdl")
	self:SetModelScale(0.01)
	if SERVER then
		-- use-trace box = whole shelf unit
		self:PhysicsInitBox(Vector(-60, -6, 0), Vector(60, 6, 90))
		self:SetMoveType(MOVETYPE_NONE)
		self:SetSolid(SOLID_BBOX)
		self.LibraryIndex = 0
		timer.Simple(0.5, function()
			if IsValid(self) then self:Fill() end
		end)
	end
end
function SHELF:SpawnFunction(ply, tr, class)
	return furnitureSpawn(ply, tr, class, 2)
end
if SERVER then
	function SHELF:ClearCases()
		for _, ent in ipairs(self.Cases or {}) do
			if IsValid(ent) then ent:Remove() end
		end
		self.Cases = {}
	end
	function SHELF:OnRemove() self:ClearCases() end
	function SHELF:Fill()
		GMP.BackendCall("GET", "/jellyfin/libraries", nil, function(data)
			local libs = data.libraries or {}
			if #libs == 0 then
				self:SetSignage("jellyfin: no libraries")
				return
			end
			self.LibraryIndex = (self.LibraryIndex % #libs) + 1
			local lib = libs[self.LibraryIndex]
			self:SetSignage(lib.title)
			GMP.BackendCall("GET",
				"/jellyfin/items?parent=" .. lib.id, nil, function(res)
					if not IsValid(self) then return end
					self:ClearCases()
					local items = res.items or {}
					local n = math.min(#items, CASE_CAP)
					for i = 1, n do
						local it = items[i]
						local col = (i - 1) % 8
						local row = math.floor((i - 1) / 8)
						local ent = ents.Create("gmp_case")
						ent:SetItemID(it.id or "")
						ent:SetTitle(it.title or "?")
						ent:SetPosterURL(it.poster_url or "")
						ent:SetItemType(it.type or "Movie")
						ent:SetYear(it.year or 0)
						ent:SetDuration(it.duration or 0)
						ent:SetResumeAt(it.resume_at or 0)
						ent:SetPos(self:GetPos()
							+ self:GetForward() * 2
							+ self:GetRight() * ((col - 3.5) * 14)
							+ Vector(0, 0, rowZ(row) + 6.5))
						ent:SetAngles(self:GetAngles())
						ent:Spawn() ent:Activate()
						table.insert(self.Cases, ent)
					end
					GMP.Log("shelf filled: %s, %d cases (cap %d)",
						lib.title, n, CASE_CAP)
				end, function(err)
					self:SetSignage("jellyfin: " .. err)
				end)
		end, function(err)
			if IsValid(self) then self:SetSignage("jellyfin: " .. err) end
		end)
	end
	function SHELF:AcceptInput(name, activator)
		if name == "Use" and IsValid(activator) and activator:IsPlayer() then
			activator:ChatPrint("[gmp] shelf: next library / refresh")
			self:Fill()
		end
	end
end
if CLIENT then
	function SHELF:Draw()
		local fwd, right, up = self:GetForward(), self:GetRight(), self:GetUp()
		local base = self:GetPos()
		local wood, dark = Color(96, 72, 48), Color(52, 40, 30)
		render.SetColorMaterial()
		-- back panel
		render.DrawQuadEasy(base - fwd * 4 + up * (SHELF_H / 2), fwd,
			SHELF_W, SHELF_H, dark, 180)
		-- uprights
		for _, sx in ipairs({ -SHELF_W / 2, SHELF_W / 2 }) do
			render.DrawQuadEasy(base + right * sx + up * (SHELF_H / 2),
				fwd, 3, SHELF_H, wood, 180)
		end
		-- planks under each row + top board
		for row = 0, ROWS - 1 do
			render.DrawQuadEasy(base + up * (rowZ(row) - 1), fwd,
				SHELF_W, 2, wood, 180)
		end
		render.DrawQuadEasy(base + up * (SHELF_H + 1), fwd,
			SHELF_W + 4, 3, wood, 180)
		-- signage just above top board, facing shelf front
		local ply = LocalPlayer()
		local ang = IsValid(ply) and ply:EyeAngles() or self:GetAngles()
		cam.Start3D2D(base + fwd * 2 + up * (SHELF_H + 9),
			Angle(0, ang.y - 90, 90), 0.14)
			draw.SimpleTextOutlined(self:GetSignage() or "library",
				"DermaLarge", 0, 0, color_white,
				TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER, 2, color_black)
		cam.End3D2D()
	end
end
scripted_ents.Register(SHELF, "gmp_shelf")

-- library room kit: first form of the library level, generated
-- furniture usable in any map (dedicated .bsp is a later slice).
-- three shelves in an arc, screen, request computer, signage.
local ROOM = { Type = "anim", Base = "base_anim",
	PrintName = "gmp library room", Category = "gmp",
	Spawnable = true, AdminOnly = false }
function ROOM:Initialize()
	furnitureInit(self, "models/props_junk/popcan01a.mdl")
	self:SetModelScale(0.01)
	if SERVER then
		timer.Simple(0.5, function()
			if IsValid(self) then self:Build() end
		end)
	end
end
function ROOM:SpawnFunction(ply, tr, class)
	return furnitureSpawn(ply, tr, class, 2)
end
if SERVER then
	function ROOM:Build()
		self.Children = {}
		local function child(class, offset, yaw)
			local ent = ents.Create(class)
			if not IsValid(ent) then return end
			ent:SetPos(self:LocalToWorld(offset))
			ent:SetAngles(self:LocalToWorldAngles(Angle(0, yaw or 0, 0)))
			ent:Spawn() ent:Activate()
			table.insert(self.Children, ent)
			return ent
		end
		-- shelves 120 wide: arc radius ~150, side shelves angled in
		child("gmp_shelf", Vector(40, -140, 0), 28)
		child("gmp_shelf", Vector(90, 0, 0), 0)
		child("gmp_shelf", Vector(40, 140, 0), -28)
		child("gmp_screen", Vector(-230, 0, 42), 180)
		child("gmp_computer", Vector(-150, 80, 0), 180)
		GMP.Log("library room kit built: 3 shelves, screen, computer")
	end
	function ROOM:OnRemove()
		for _, ent in ipairs(self.Children or {}) do
			if IsValid(ent) then ent:Remove() end
		end
	end
end
if CLIENT then
	function ROOM:Draw()
		-- floor rug + signage; shelves/screen/computer draw themselves
		render.SetColorMaterial()
		render.DrawQuadEasy(self:GetPos() + Vector(0, 0, 1),
			Vector(0, 0, 1), 520, 460, Color(45, 40, 60, 200), 0)
		local ply = LocalPlayer()
		if IsValid(ply) then
			local ang = ply:EyeAngles()
			cam.Start3D2D(self:GetPos() + Vector(90, 0, 122),
				Angle(0, ang.y - 90, 90), 0.22)
				draw.SimpleTextOutlined("library", "DermaLarge", 0, 0,
					color_white, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER,
					2, color_black)
			cam.End3D2D()
		end
	end
end
scripted_ents.Register(ROOM, "gmp_library_room")
