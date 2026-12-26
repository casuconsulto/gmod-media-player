-- gmp dev bootstrap: fetches the real addon lua from github raw and runs it.
-- dev only. never ship this in a workshop build: it is remote code execution
-- by design, gated on the gmp_dev convar and a fixed repo url.
local DEV = CreateConVar("gmp_dev", "1", FCVAR_ARCHIVE,
	"fetch gmp lua from github on load / gmp_reload")
local RAW = "https://raw.githubusercontent.com/casuconsulto/gmod-media-player/master/addon/gmp_spike/lua/"
local FILES = {
	"autorun/gmp_spike.lua",
	"entities/gmp_screen.lua",
}

local function log(fmt, ...)
	MsgN(string.format("[gmp-dev] " .. fmt, ...))
end

local function fetchAll()
	if not DEV:GetBool() then log("gmp_dev=0, not fetching") return end
	for _, path in ipairs(FILES) do
		local url = RAW .. path .. "?t=" .. tostring(os.time())
		http.Fetch(url, function(body, _, _, code)
			if code ~= 200 or not body or body == "" then
				log("fetch failed %s code=%s", path, tostring(code))
				return
			end
			GMP_DEV_FETCH = true
			local fn = CompileString(body, "gmp_dev/" .. path, false)
			if isfunction(fn) then
				local ok, err = pcall(fn)
				log("ran %s ok=%s %s", path, tostring(ok), ok and "" or tostring(err))
			else
				log("compile failed %s: %s", path, tostring(fn))
			end
			GMP_DEV_FETCH = nil
		end, function(err)
			log("fetch error %s: %s", path, tostring(err))
		end)
	end
end

concommand.Add("gmp_reload", fetchAll)
fetchAll()
