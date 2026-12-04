--[[
This file is part of mpv.

mpv is free software; you can redistribute it and/or
modify it under the terms of the GNU Lesser General Public
License as published by the Free Software Foundation; either
version 2.1 of the License, or (at your option) any later version.

mpv is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU Lesser General Public License for more details.

You should have received a copy of the GNU Lesser General Public License
along with mpv.  If not, see <http://www.gnu.org/licenses/>.
]]

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"

local MAX_MANIFEST_SIZE = 2 * 1024 * 1024
local MAX_IMAGE_SIZE = 10 * 1000 * 1000
local HEADER_SIZE = 16
local MAGIC = "VID1"

local bit
pcall(function() bit = require "bit" end)
bit = bit or _G.bit32

local function xor_fallback(a, b)
    local result, place = 0, 1
    for _ = 1, 8 do
        local aa, bb = a % 2, b % 2
        if aa ~= bb then
            result = result + place
        end
        a, b, place = math.floor(a / 2), math.floor(b / 2), place * 2
    end
    return result
end

local function xor_byte(a, b)
    if bit then
        return bit.band(bit.bxor(a, b), 0xFF)
    end
    return xor_fallback(a, b)
end

local function xor_u32(a, b)
    if bit then
        local value = bit.bxor(a, b)
        return value < 0 and value + 0x100000000 or value
    end
    local result, place = 0, 1
    for _ = 1, 4 do
        result = result + xor_byte(a % 256, b % 256) * place
        a, b, place = math.floor(a / 256), math.floor(b / 256), place * 256
    end
    return result
end

local crc_table = {}
for i = 0, 255 do
    local value = i
    for _ = 1, 8 do
        if value % 2 == 1 then
            value = xor_u32(math.floor(value / 2), 0xEDB88320)
        else
            value = math.floor(value / 2)
        end
    end
    crc_table[i] = value
end

local function crc32(data)
    local crc = 0xFFFFFFFF
    for i = 1, #data do
        local index = xor_byte(crc % 256, data:byte(i))
        crc = xor_u32(math.floor(crc / 256), crc_table[index])
    end
    return xor_u32(crc, 0xFFFFFFFF)
end

local function trim(value)
    return value:match("^%s*(.-)%s*$")
end

local function is_http_url(url)
    return url:match("^https?://") ~= nil
end

local function manifest_candidate(url)
    local path = url:match("^[^?#]*") or url
    return path:lower():match("%.m3u8$") ~= nil
end

local function local_path(url)
    if url:match("^file://") then
        url = url:gsub("^file://", "")
        url = url:gsub("%%(%x%x)", function(hex)
            return string.char(tonumber(hex, 16))
        end)
    end
    return url
end

local function read_local_file(path, limit)
    local file, err = io.open(path, "rb")
    if not file then
        return nil, err
    end
    local data = file:read(limit + 1)
    file:close()
    if not data then
        return nil, "empty or unreadable file"
    end
    if #data > limit then
        return nil, "file exceeds size limit"
    end
    return data
end

local function fetch(url, limit, timeout, callback)
    if not is_http_url(url) then
        local data, err = read_local_file(local_path(url), limit)
        callback(data, err)
        return
    end

    local args = {
        "curl", "--fail", "--location", "--silent", "--show-error",
        "--proto", "=http,https", "--proto-redir", "=http,https",
        "--connect-timeout", "5", "--max-time", tostring(timeout),
        "--max-filesize", tostring(limit), "--output", "-", url,
    }
    mp.command_native_async({
        _name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        capture_size = limit,
        playback_only = true,
    }, function(success, result, err)
        if not success or not result or result.status ~= 0 then
            local detail = result and result.stderr or err or "curl failed"
            callback(nil, trim(detail))
            return
        end
        callback(result.stdout or "")
    end)
end

local function resolve_url(base, path)
    if path:match("^https?://") then
        return path
    end
    if path:match("^[%a][%w+%.%-]*:") then
        return path
    end
    if path:match("^//") then
        local scheme = base:match("^(https?):")
        return (scheme or "https") .. ":" .. path
    end
    if is_http_url(base) then
        base = base:match("^[^?#]*")
        local scheme, authority, base_path =
            base:match("^(https?)://([^/]+)(/[^?#]*)")
        if not authority then
            scheme, authority, base_path = base:match("^(https?)://([^/]+)")
            base_path = "/"
        end
        if path:sub(1, 1) == "/" then
            return scheme .. "://" .. authority .. path
        end
        local directory = (base_path or "/"):match("^(.*)/") or ""
        return scheme .. "://" .. authority .. directory .. "/" .. path
    end
    local directory = utils.split_path(local_path(base))
    return utils.join_path(directory, local_path(path))
end

local function parse_fields(value)
    local fields = {}
    for item in value:gmatch("[^,]+") do
        local equal = item:find("=", 1, true)
        if equal then
            fields[trim(item:sub(1, equal - 1))] = trim(item:sub(equal + 1))
        end
    end
    return fields
end

local function parse_playlist(text, base_url)
    local groups = {}
    local pending = {}
    local duration
    local target_duration = 1

    for raw_line in text:gmatch("[^\r\n]+") do
        local line = trim(raw_line)
        if line:match("^#EXT%-X%-TARGETDURATION:") then
            local value = tonumber(line:match(":(.+)$"))
            if not value or value < 1 or value > 86400 or value % 1 ~= 0 then
                return nil, "invalid target duration"
            end
            target_duration = value
        elseif line:match("^#EXTINF:") then
            duration = tonumber(line:match("^#EXTINF:([%d%.]+)"))
            if not duration or duration <= 0 or duration > 86400 then
                return nil, "invalid EXTINF duration"
            end
        elseif line:match("^#EXT%-X%-VID1%-PART:") then
            local fields = parse_fields(line:sub(18))
            local crc_text = fields.CRC32
            local part = {
                segment = tonumber(fields.SEG),
                chunk = tonumber(fields.CHUNK),
                offset = tonumber(fields.OFFSET),
                bytes = tonumber(fields.BYTES),
                crc = crc_text and tonumber(crc_text, 16),
                url = fields.S3_URL or fields.URL,
            }
            if not part.segment or not part.chunk or not part.offset or
               not part.bytes or not part.crc or not part.url or
               part.segment % 1 ~= 0 or part.chunk % 1 ~= 0 or
               part.offset % 1 ~= 0 or part.bytes % 1 ~= 0 or
               not crc_text:match("^%x%x%x%x%x%x%x%x$") or
               part.crc > 0xFFFFFFFF or
               part.segment < 0 or part.chunk < 0 or part.offset < 0 or
               part.bytes < 0 or part.bytes > MAX_IMAGE_SIZE - HEADER_SIZE then
                return nil, "invalid VID1 part metadata"
            end
            pending[#pending + 1] = part
        elseif line ~= "" and line:sub(1, 1) ~= "#" and #pending > 0 then
            if not duration or #pending == 0 then
                return nil, "VID1 segment is missing EXTINF or parts"
            end
            local segment_id = pending[1].segment
            table.sort(pending, function(a, b) return a.chunk < b.chunk end)
            for _, part in ipairs(pending) do
                if part.segment ~= segment_id then
                    return nil, "mixed segment IDs in VID1 segment"
                end
                part.url = resolve_url(base_url, part.url)
                if is_http_url(base_url) and not is_http_url(part.url) then
                    return nil, "unsupported URL scheme in remote VID1 playlist"
                end
                if not is_http_url(part.url) and
                   part.url:match("^[%a][%w+%.%-]*:") then
                    return nil, "unsupported VID1 part URL scheme"
                end
            end
            groups[#groups + 1] = {
                id = segment_id,
                duration = duration,
                parts = pending,
            }
            pending = {}
            duration = nil
        end
    end

    if #pending > 0 then
        return nil, "VID1 segment has no following URI line"
    end
    if #groups == 0 then
        return nil, "VID1 playlist contains no segments"
    end
    table.sort(groups, function(a, b) return a.id < b.id end)

    local expected_chunk = 0
    local max_duration = 0
    for _, group in ipairs(groups) do
        max_duration = math.max(max_duration, group.duration)
        for _, part in ipairs(group.parts) do
            if part.chunk ~= expected_chunk then
                return nil, "VID1 playlist has missing or duplicate chunks"
            end
            expected_chunk = expected_chunk + 1
        end
    end
    return groups, math.max(math.ceil(target_duration), math.ceil(max_duration))
end

local function read_u32(data, pos)
    local a, b, c, d = data:byte(pos, pos + 3)
    if not d then
        return nil
    end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function extract_part(data, part)
    local header = part.offset + 1
    if header + HEADER_SIZE - 1 > #data or
       data:sub(header, header + 3) ~= MAGIC then
        return nil, "VID1 header is missing or invalid at chunk " .. part.chunk
    end
    local chunk = read_u32(data, header + 4)
    local size = read_u32(data, header + 8)
    local expected_crc = read_u32(data, header + 12)
    if chunk ~= part.chunk or size ~= part.bytes or
       header + HEADER_SIZE + size - 1 > #data then
        return nil, "VID1 chunk metadata mismatch at chunk " .. part.chunk
    end
    local payload = data:sub(header + HEADER_SIZE, header + HEADER_SIZE + size - 1)
    if crc32(payload) ~= expected_crc or expected_crc ~= part.crc then
        return nil, "VID1 CRC32 check failed at chunk " .. part.chunk
    end
    return payload
end

local resources = {}

local function remove_files(files)
    for _, path in ipairs(files) do
        os.remove(path)
    end
end

local function cleanup_current()
    local path = mp.get_property("stream-open-filename", "")
    local resource = resources[path]
    if resource then
        resource.cancel()
        remove_files(resource.files)
        resources[path] = nil
    end
end

local function continue_with_error(hook, files, error)
    msg.error("VID1: " .. error)
    if files then
        remove_files(files)
    end
    hook:cont()
end

local function convert_vid1(text, source, hook)
    local groups, target_duration_or_error = parse_playlist(text, source)
    if not groups then
        continue_with_error(hook, nil, target_duration_or_error)
        return
    end
    local target_duration = target_duration_or_error

    local base = os.tmpname()
    os.remove(base)
    local playlist_path = base .. ".m3u8"
    local directory, playlist_name = utils.split_path(playlist_path)
    local files = {playlist_path}
    local started = false
    local finished = false
    local cancelled = false
    local outputs = {}
    local segment_states = {}
    local next_index = 1
    local sequential_running = false
    local priority_running = false
    local pending_priority
    local pending_seek
    local seek_handler
    local schedule_sequential
    local run_priority
    local maybe_finish

    local segment_ends = {}
    local total_duration = 0
    for i, group in ipairs(groups) do
        total_duration = total_duration + group.duration
        segment_ends[i] = total_duration
    end

    local function segment_for_time(time)
        local low, high = 1, #segment_ends
        while low < high do
            local middle = math.floor((low + high) / 2)
            if time < segment_ends[middle] then
                high = middle
            else
                low = middle + 1
            end
        end
        return low
    end

    local function set_paused(paused)
        local ok, err = mp.set_property_native("pause", paused)
        if not ok then
            msg.error("VID1: cannot update pause state: " .. (err or "unknown error"))
        end
    end

    local function release_pending_seek()
        local seek = pending_seek
        pending_seek = nil
        if seek and not seek.was_paused then
            set_paused(false)
        end
    end

    local function retry_pending_seek(index)
        local seek = pending_seek
        if not seek or seek.index ~= index then
            return
        end
        mp.add_timeout(0, function()
            if cancelled or not started or pending_seek ~= seek then
                return
            end
            pending_seek = nil
            local ok, err = mp.commandv("seek", seek.time, "absolute", "exact")
            if not ok then
                msg.error("VID1: cannot retry seek: " .. (err or "unknown error"))
            end
            if not seek.was_paused then
                set_paused(false)
            end
        end)
    end

    local function cancel()
        cancelled = true
        release_pending_seek()
        if seek_handler then
            mp.unregister_event(seek_handler)
            seek_handler = nil
        end
        for index, output in pairs(outputs) do
            output:close()
            outputs[index] = nil
        end
    end

    local function write_playlist(data)
        local file, err = io.open(playlist_path, "wb")
        if not file then
            return nil, err
        end
        local ok, write_error = file:write(data)
        local close_ok, close_error = file:close()
        if not ok or not close_ok then
            return nil, write_error or close_error or "cannot write temporary playlist"
        end
        return true
    end

    local function finish(error)
        if finished or cancelled then
            return
        end
        finished = true
        if error then
            for index, output in pairs(outputs) do
                output:close()
                outputs[index] = nil
            end
            if not started then
                continue_with_error(hook, files, error)
                return
            end
            msg.error("VID1: " .. error)
            release_pending_seek()
        end
    end

    local function publish_playlist()
        local lines = {
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-TARGETDURATION:" .. target_duration,
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
        }
        for i, group in ipairs(groups) do
            local filename = playlist_name .. string.format(".segment%04d.ts", i - 1)
            lines[#lines + 1] = string.format("#EXTINF:%.3f,", group.duration)
            lines[#lines + 1] = filename
        end
        lines[#lines + 1] = "#EXT-X-ENDLIST"
        local ok, err = write_playlist(table.concat(lines, "\n") .. "\n")
        if not ok then
            return nil, err
        end

        resources[playlist_path] = {files = files, cancel = cancel}
        local set_ok, set_error = mp.set_property("stream-open-filename", playlist_path)
        if not set_ok then
            resources[playlist_path] = nil
            return nil, set_error or "cannot switch to rebuilt playlist"
        end
        started = true
        seek_handler = function()
            if cancelled or finished or not started then
                return
            end
            local time = mp.get_property_number("time-pos")
            if not time then
                return
            end
            local index = segment_for_time(math.max(0, time))
            pending_priority = nil
            if segment_states[index] == "ready" then
                release_pending_seek()
                return
            end

            local was_paused
            if pending_seek then
                was_paused = pending_seek.was_paused
            else
                was_paused = mp.get_property_native("pause") == true
            end
            pending_seek = {time = time, index = index, was_paused = was_paused}
            if not was_paused then
                set_paused(true)
            end
            if not segment_states[index] then
                pending_priority = index
                msg.verbose("VID1: reconstructing segment " .. index .. " for seek")
                run_priority()
            end
        end
        mp.register_event("seek", seek_handler)
        msg.info("VID1 playback started; reconstructing remaining segments")
        hook:cont()
        return true
    end

    local function build_segment(index, callback)
        local group = groups[index]
        segment_states[index] = "building"
        local filename = playlist_name .. string.format(".segment%04d.ts", index - 1)
        local path = utils.join_path(directory, filename)
        files[#files + 1] = path
        local output, err = io.open(path, "wb")
        if not output then
            finish(err or "cannot create temporary segment")
            return
        end
        outputs[index] = output

        local function close_output()
            output:close()
            outputs[index] = nil
        end

        local part_index = 1
        local function process_part()
            if cancelled or finished then
                return
            end
            if part_index > #group.parts then
                local ok, close_error = output:close()
                outputs[index] = nil
                if not ok then
                    finish(close_error or "cannot close temporary segment")
                    return
                end
                if not started then
                    local published, publish_error = publish_playlist()
                    if not published then
                        finish(publish_error or "cannot write temporary playlist")
                        return
                    end
                end
                segment_states[index] = "ready"
                retry_pending_seek(index)
                callback()
                return
            end

            local part = group.parts[part_index]
            fetch(part.url, MAX_IMAGE_SIZE, 60, function(image, fetch_error)
                if cancelled or finished then
                    return
                end
                if not image then
                    close_output()
                    finish("cannot fetch chunk " .. part.chunk .. ": " ..
                           (fetch_error or "unknown error"))
                    return
                end
                local payload, decode_error = extract_part(image, part)
                if not payload then
                    close_output()
                    finish(decode_error)
                    return
                end
                local ok, write_error = output:write(payload)
                if not ok then
                    close_output()
                    finish(write_error or "cannot write temporary segment")
                    return
                end
                part_index = part_index + 1
                mp.add_timeout(0, process_part)
            end)
        end
        process_part()
    end

    maybe_finish = function()
        if cancelled or finished or sequential_running or priority_running or
           pending_priority or next_index <= #groups then
            return
        end
        for i = 1, #groups do
            if segment_states[i] ~= "ready" then
                return
            end
        end
        finish()
    end

    schedule_sequential = function()
        if cancelled or finished or sequential_running then
            return
        end
        while next_index <= #groups and segment_states[next_index] do
            next_index = next_index + 1
        end
        if next_index > #groups then
            maybe_finish()
            return
        end
        local index = next_index
        next_index = index + 1
        sequential_running = true
        build_segment(index, function()
            sequential_running = false
            schedule_sequential()
            maybe_finish()
        end)
    end

    run_priority = function()
        if cancelled or finished or priority_running then
            return
        end
        while pending_priority do
            local index = pending_priority
            pending_priority = nil
            if not segment_states[index] then
                priority_running = true
                build_segment(index, function()
                    priority_running = false
                    run_priority()
                    schedule_sequential()
                    maybe_finish()
                end)
                return
            end
        end
        maybe_finish()
    end

    schedule_sequential()
end

local function handle_manifest(text, source, hook)
    if not text:find("#EXT%-X%-VID1%-MODE:EOF") then
        hook:cont()
        return
    end
    convert_vid1(text, source, hook)
end

mp.add_hook("on_load", 5, function(hook)
    local source = mp.get_property("stream-open-filename", "")
    if not manifest_candidate(source) then
        return
    end

    if is_http_url(source) then
        hook:defer()
        fetch(source, MAX_MANIFEST_SIZE, 8, function(text, err)
            if not text then
                msg.verbose("VID1 probe skipped: " .. (err or "cannot read playlist"))
                hook:cont()
                return
            end
            handle_manifest(text, source, hook)
        end)
    else
        local text, err = read_local_file(local_path(source), MAX_MANIFEST_SIZE)
        if not text then
            msg.verbose("VID1 probe skipped: " .. (err or "cannot read playlist"))
            return
        end
        if text:find("#EXT%-X%-VID1%-MODE:EOF") then
            hook:defer()
            convert_vid1(text, source, hook)
        end
    end
end)

mp.register_event("end-file", cleanup_current)
mp.register_event("shutdown", function()
    for _, resource in pairs(resources) do
        resource.cancel()
        remove_files(resource.files)
    end
    resources = {}
end)
