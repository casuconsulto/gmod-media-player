-- gmp spike: slice 0 proof instrumentation. not the addon.
-- measures: canPlayType probe, rendition playback, seek accuracy,
-- currentTime reporting vs server clock drift, fps with screen up.
-- every measurement prints one structured line: [gmp-spike] key=value ...

GMP = GMP or {}
GMP.BaseURL = CreateConVar("gmp_spike_base", "", FCVAR_ARCHIVE,
	"base url serving player/index.html and media/ (https, no trailing slash)")
GMP.PlayerURL = CreateConVar("gmp_spike_player", "", FCVAR_ARCHIVE,
	"full player page url; overrides <base>/player/index.html")

-- the source console treats // as a comment, so a pasted http://host:port
-- arrives truncated to "http:". accept bare host:port and add the scheme.
function GMP.NormalizeBase(raw)
	raw = string.Trim(raw or "")
	raw = string.gsub(raw, "/+$", "")
	if raw == "" then return "" end
	if string.find(raw, "://", 1, true) then return raw end
	-- bare host: localhost/ip gets http (local test server), a real
	-- hostname gets https (cef hangs on localhost http, loads https fine)
	if string.match(raw, "^127%.") or string.match(raw, "^localhost")
		or string.match(raw, "^%d+%.%d+%.%d+%.%d+") then
		return "http://" .. raw
	end
	return "https://" .. raw
end
function GMP.Base()
	return GMP.NormalizeBase(GMP.BaseURL:GetString())
end

-- telemetry: every log line also posts to <base>/log, appended server-side
-- to spike.log, readable by tacitus via local-agent file reads. no more
-- console paste relay. failures are silent by design.
local function log(fmt, ...)
	local line = string.format("[gmp-spike] " .. fmt, ...)
	print(line)
	local base = GMP.Base()
	if base ~= "" and http and http.Post then
		http.Post(base .. "/log", { line = line, realm = SERVER and "server" or "client" },
			function() end, function() end)
	end
end
GMP.Log = log

if SERVER then
	util.AddNetworkString("gmp_spike_state")
	util.AddNetworkString("gmp_spike_cmd")

	-- server owns the clock: {url, startedAt (CurTime), offset, paused}
	GMP.State = { url = "", startedAt = 0, offset = 0, paused = true }

	local function broadcast()
		net.Start("gmp_spike_state")
			net.WriteString(GMP.State.url)
			net.WriteDouble(GMP.State.startedAt)
			net.WriteDouble(GMP.State.offset)
			net.WriteBool(GMP.State.paused)
		net.Broadcast()
	end
	GMP.Broadcast = broadcast

	-- expected position right now, the sync truth clients compare against
	function GMP.ExpectedPosition()
		if GMP.State.paused then return GMP.State.offset end
		return GMP.State.offset + (CurTime() - GMP.State.startedAt)
	end

	net.Receive("gmp_spike_cmd", function(_, ply)
		-- spike only: singleplayer / trusted server. slice 1 gets real perms.
		local cmd = net.ReadString()
		local arg = net.ReadString()
		local now = CurTime()
		if cmd == "play" then
			GMP.State = { url = arg, startedAt = now, offset = 0, paused = false }
		elseif cmd == "pause" then
			GMP.State.offset = GMP.ExpectedPosition()
			GMP.State.paused = true
		elseif cmd == "resume" then
			GMP.State.startedAt = now
			GMP.State.paused = false
		elseif cmd == "seek" then
			GMP.State.offset = tonumber(arg) or 0
			GMP.State.startedAt = now
		else
			return
		end
		log("server cmd=%s arg=%s expected=%.3f paused=%s",
			cmd, arg, GMP.ExpectedPosition(), tostring(GMP.State.paused))
		broadcast()
	end)

	hook.Add("PlayerInitialSpawn", "gmp_spike_sync", function(ply)
		timer.Simple(2, function()
			if IsValid(ply) then broadcast() end
		end)
	end)
end

if CLIENT then
	GMP.State = { url = "", startedAt = 0, offset = 0, paused = true }
	GMP.LastReport = nil
	GMP.DriftSamples = {}

	function GMP.ExpectedPosition()
		if GMP.State.paused then return GMP.State.offset end
		return GMP.State.offset + (CurTime() - GMP.State.startedAt)
	end

	local function sendCmd(cmd, arg)
		net.Start("gmp_spike_cmd")
			net.WriteString(cmd)
			net.WriteString(arg or "")
		net.SendToServer()
	end

	net.Receive("gmp_spike_state", function()
		GMP.State.url = net.ReadString()
		GMP.State.startedAt = net.ReadDouble()
		GMP.State.offset = net.ReadDouble()
		GMP.State.paused = net.ReadBool()
		log("state url=%s offset=%.3f paused=%s expected=%.3f",
			GMP.State.url, GMP.State.offset, tostring(GMP.State.paused),
			GMP.ExpectedPosition())
		for _, ent in ipairs(ents.FindByClass("gmp_screen")) do
			ent:ApplyState()
		end
	end)

	-- called by the player page through the DHTML bridge
	function GMP.OnPlayerEvent(kind, json)
		local data = util.JSONToTable(json or "{}") or {}
		if kind == "probe" then
			log("probe ua=%s", tostring(data.userAgent))
			for k, v in SortedPairs(data.canPlayType or {}) do
				log("probe canPlayType[%s]=%q", k, tostring(v))
			end
		elseif kind == "report" then
			GMP.LastReport = data
			local expected = GMP.ExpectedPosition()
			local drift = (data.currentTime or 0) - expected
			table.insert(GMP.DriftSamples, drift)
			log("report t=%.3f expected=%.3f drift=%+.3f paused=%s ready=%s buffered=%.1f %sx%s err=%s",
				data.currentTime or -1, expected, drift, tostring(data.paused),
				tostring(data.readyState), data.bufferedEnd or -1,
				tostring(data.videoWidth), tostring(data.videoHeight),
				data.error and tostring(data.error.code) or "none")
		else
			log("event %s t=%s paused=%s err=%s", kind,
				tostring(data.currentTime), tostring(data.paused),
				data.error and tostring(data.error.code) or "none")
		end
	end

	local function eachScreen(fn)
		local screens = ents.FindByClass("gmp_screen")
		if #screens == 0 then
			log("no gmp_screen spawned; spawn one from entities > gmp spike")
			return
		end
		for _, ent in ipairs(screens) do fn(ent) end
	end

	concommand.Add("gmp_probe", function()
		eachScreen(function(ent) ent:RunJS("gmpPlayer.probe()") end)
	end)

	-- gmp_play vp9 | vp8 | h264   (files under <base>/media/test-<name>.*)
	-- gmp_play <full-url>          (any direct media url)
	concommand.Add("gmp_play", function(_, _, args)
		local name = args[1] or "vp9"
		if string.find(name, "://", 1, true) then
			sendCmd("play", name)
			return
		end
		local ext = (name == "h264") and "mp4" or "webm"
		local base = GMP.Base()
		if base == "" then
			log("set gmp_spike_base first, e.g. gmp_spike_base 127.0.0.1:8931 (no scheme, console eats //)")
			return
		end
		sendCmd("play", string.format("%s/media/test-%s.%s", base, name, ext))
	end)

	concommand.Add("gmp_status", function()
		log("status base_raw=%q base=%q player=%q screens=%d state_url=%q expected=%.3f paused=%s",
			GMP.BaseURL:GetString(), GMP.Base(), GMP.PlayerURL:GetString(),
			#ents.FindByClass("gmp_screen"), GMP.State.url,
			GMP.ExpectedPosition(), tostring(GMP.State.paused))
		eachScreen(function(ent)
			log("status screen panel=%s mat=%s", tostring(IsValid(ent.Panel)),
				tostring(ent.Mat ~= nil))
		end)
	end)

	concommand.Add("gmp_reopen", function()
		eachScreen(function(ent) ent:OpenPlayer() end)
	end)

	concommand.Add("gmp_pause", function() sendCmd("pause") end)
	concommand.Add("gmp_resume", function() sendCmd("resume") end)
	concommand.Add("gmp_seek", function(_, _, args) sendCmd("seek", args[1] or "0") end)
	concommand.Add("gmp_report", function()
		eachScreen(function(ent) ent:RunJS("gmpPlayer.report()") end)
	end)

	-- sample drift + fps once a second for N seconds (default 60)
	concommand.Add("gmp_drift", function(_, _, args)
		local secs = tonumber(args[1]) or 60
		GMP.DriftSamples = {}
		local frames, lastFpsT = 0, RealTime()
		local fpsSamples = {}
		hook.Add("Think", "gmp_spike_fps", function() frames = frames + 1 end)
		log("drift sampling started seconds=%d", secs)
		for i = 1, secs do
			timer.Simple(i, function()
				local now = RealTime()
				table.insert(fpsSamples, frames / math.max(now - lastFpsT, 0.001))
				frames, lastFpsT = 0, now
				eachScreen(function(ent) ent:RunJS("gmpPlayer.report()") end)
				if i == secs then
					hook.Remove("Think", "gmp_spike_fps")
					local n = #GMP.DriftSamples
					if n > 0 then
						local sum, mn, mx = 0, math.huge, -math.huge
						for _, d in ipairs(GMP.DriftSamples) do
							sum = sum + d
							mn = math.min(mn, d)
							mx = math.max(mx, d)
						end
						local fsum = 0
						for _, f in ipairs(fpsSamples) do fsum = fsum + f end
						log("drift summary n=%d mean=%+.3f min=%+.3f max=%+.3f fps_mean=%.1f",
							n, sum / n, mn, mx, fsum / math.max(#fpsSamples, 1))
					else
						log("drift summary n=0 (no reports arrived)")
					end
				end
			end)
		end
	end)
end
