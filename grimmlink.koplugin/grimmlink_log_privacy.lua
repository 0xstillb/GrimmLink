-- Scrub the complete log line, including values passed as separate arguments.
local M = {}
local sensitive = {
    authorization=true, password=true, secret=true, authkey=true, xauthkey=true,
    xauthuser=true, xapikey=true, xreaderproof=true, xreadernonce=true,
    cookie=true, setcookie=true, paircode=true, pairingcode=true, md5key=true,
}

local function scrubLine(line)
    local lower = line:lower()
    if lower:find("payload_json", 1, true) or lower:find("raw metadata payload", 1, true)
        or lower:find('"highlights"', 1, true) or lower:find('"bookmarks"', 1, true)
        or lower:find('"annotations"', 1, true) then
        return "[REDACTED_METADATA_PAYLOAD]"
    end
    if (lower:find("highlight", 1, true) or lower:find("bookmark", 1, true))
        and lower:find("text", 1, true) then return "[REDACTED_TEXT]" end
    if lower:find("note", 1, true) and #line > 240 then return "[REDACTED_NOTE_TEXT]" end
    -- Hide the entire line for arbitrary quoted/escaped values, not just the first word.
    for key in lower:gmatch([=[%f[%w_%-]([%w_%-]+)["']?%s*[:=]]=]) do
        key = key:gsub("[_%-]", "")
        if sensitive[key] or key:match("token$") then return "[REDACTED]" end
    end
    if lower:find("%f[%a]bearer%s+") or lower:find("%f[%a]basic%s+") then return "[REDACTED]" end
    if lower:find([=[%f[%a]code["']?%s*[:=]%s*["']?%d%d%d%d%d%d%f[%D]]=]) then return "[REDACTED]" end
    line = line:gsub("glr_[%w_%-]+", "[REDACTED]")
    line = line:gsub("[Hh][Tt][Tt][Pp][Ss]?://%S+", "[URL REDACTED]")
    return line
end

function M.message(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local value = select(i, ...)
        parts[i] = value == nil and "" or tostring(value)
    end
    local result = table.concat(parts, " "):gsub("[^\r\n]+", scrubLine)
    return result
end

return M
