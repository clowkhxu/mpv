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

local function read_local_file(path, limit, range_start, range_end)
    local file, err = io.open(path, "rb")
    if not file then
        return nil, err
    end
    if range_start then
        local ok, seek_error = file:seek("set", range_start)
        if not ok then
            file:close()
            return nil, seek_error or "cannot seek in local VID1 image"
        end
        limit = math.min(limit, range_end - range_start + 1)
    end
    local data = file:read(range_start and limit or limit + 1)
    file:close()
    if not data then
        return nil, "empty or unreadable file"
    end
    if not range_start and #data > limit then
        return nil, "file exceeds size limit"
    end
    return data
end

local function fetch(url, limit, timeout, callback, range_start, range_end)
    if not is_http_url(url) then
        local data, err = read_local_file(local_path(url), limit, range_start,
                                          range_end)
        callback(data, err)
        return
    end

    local args = {
        "curl", "--fail", "--location", "--silent", "--show-error",
        "--proto", "=http,https", "--proto-redir", "=http,https",
        "--connect-timeout", "5", "--max-time", tostring(timeout),
    }
    if range_start then
        args[#args + 1] = "--range"
        args[#args + 1] = tostring(range_start) .. "-" .. tostring(range_end)
    end
    args[#args + 1] = "--max-filesize"
    args[#args + 1] = tostring(limit)
    args[#args + 1] = "--output"
    args[#args + 1] = "-"
    args[#args + 1] = url
    local cancelled = false
    local request = mp.command_native_async({
        _name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        capture_size = limit,
        playback_only = true,
    }, function(success, result, err)
        if cancelled then
            return
        end
        if not success or not result or result.status ~= 0 then
            local detail = result and result.stderr or err or "curl failed"
            callback(nil, trim(detail))
            return
        end
        callback(result.stdout or "")
    end)
    return function()
        if cancelled then
            return
        end
        cancelled = true
        if request then
            mp.abort_async_command(request)
        end
    end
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
            local field_value = trim(item:sub(equal + 1))
            if field_value:sub(1, 1) == '"' and field_value:sub(-1) == '"' then
                field_value = field_value:sub(2, -2)
            end
            fields[trim(item:sub(1, equal - 1))] = field_value
        end
    end
    return fields
end

local function has_vid1_marker(text)
    return text:find("#EXT%-X%-VID1%-MODE:EOF") or
           text:find("#EXT%-X%-VID1%-PART:") or
           text:find("#EXT%-X%-PART:[^%c]*CHUNK=[^,%s]+[^%c]*CRC32=%x%x%x%x%x%x%x%x")
end

local function parse_playlist(text, base_url)
    local groups = {}
    local pending = {}
    local segment_tags = {}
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
        elseif line:match("^#EXT%-X%-VID1%-PART:") or
               line:match("^#EXT%-X%-PART:") then
            local fields_text = line:match("^#[^:]+:(.*)$")
            local fields = parse_fields(fields_text or "")
            local crc_text = fields.CRC32
            local part = {
                segment = tonumber(fields.SEG),
                chunk = tonumber(fields.CHUNK),
                offset = tonumber(fields.BYTE_OFFSET or fields.OFFSET),
                bytes = tonumber(fields.BYTES),
                total_bytes = tonumber(fields.TOTAL_BYTES),
                crc = crc_text and tonumber(crc_text, 16),
                url = fields.S3_URL or fields.URL or fields.SRC or fields.URI,
            }
            if not part.segment or not part.chunk or not part.offset or
               not part.bytes or not part.crc or not part.url or
               part.segment % 1 ~= 0 or part.chunk % 1 ~= 0 or
               part.offset % 1 ~= 0 or part.bytes % 1 ~= 0 or
               (part.total_bytes and part.total_bytes % 1 ~= 0) or
               not crc_text:match("^%x%x%x%x%x%x%x%x$") or
               part.crc > 0xFFFFFFFF or
               part.segment < 0 or part.chunk < 0 or part.offset < 0 or
               part.bytes < 0 or part.bytes > MAX_IMAGE_SIZE - HEADER_SIZE or
               (part.total_bytes and
                (part.total_bytes < HEADER_SIZE or
                 part.total_bytes > MAX_IMAGE_SIZE or
                 part.offset < HEADER_SIZE or
                 part.offset + part.bytes > part.total_bytes)) then
                return nil, "invalid VID1 part metadata"
            end
            pending[#pending + 1] = part
        elseif line == "#EXT-X-DISCONTINUITY" or
               line:match("^#EXT%-X%-KEY:") or
               line:match("^#EXT%-X%-MAP:") or
               line:match("^#EXT%-X%-PROGRAM%-DATE%-TIME:") or
               line == "#EXT-X-GAP" then
            local resolved = line:gsub('URI="([^"]*)"', function(uri)
                return 'URI="' .. resolve_url(base_url, uri):gsub('"', '\\"') .. '"'
            end)
            segment_tags[#segment_tags + 1] = resolved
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
                tags = segment_tags,
            }
            pending = {}
            segment_tags = {}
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

    local expected_chunk
    local max_duration = 0
    for _, group in ipairs(groups) do
        max_duration = math.max(max_duration, group.duration)
        for _, part in ipairs(group.parts) do
            if not expected_chunk then
                expected_chunk = part.chunk
            elseif part.chunk ~= expected_chunk then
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

local function extract_part(data, part, is_range)
    local header = part.offset + 1
    if part.total_bytes and
       #data ~= part.total_bytes and #data ~= HEADER_SIZE + part.bytes then
        return nil, "VID1 image size mismatch at chunk " .. part.chunk
    end
    if is_range and #data == HEADER_SIZE + part.bytes then
        header = 1
    elseif data:sub(1, 4) ~= MAGIC and
           #data >= part.offset + HEADER_SIZE + part.bytes then
        header = part.offset + 1
    end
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

local function write_file(path, data)
    local file, err = io.open(path, "wb")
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

local function create_vid1_stream(groups, target_duration, files, on_error)
    local base = os.tmpname()
    os.remove(base)
    local playlist_path = base .. ".m3u8"
    local directory, playlist_name = utils.split_path(playlist_path)
    local stream = {
        groups = groups,
        playlist_path = playlist_path,
        segment_states = {},
        segment_ends = {},
        files = files,
        on_error = on_error,
    }
    files[#files + 1] = playlist_path

    local total_duration = 0
    for i, group in ipairs(groups) do
        total_duration = total_duration + group.duration
        stream.segment_ends[i] = total_duration
    end

    local function write_playlist()
        local lines = {
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-TARGETDURATION:" .. target_duration,
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
        }
        for i, group in ipairs(groups) do
            for _, tag in ipairs(group.tags or {}) do
                lines[#lines + 1] = tag
            end
            lines[#lines + 1] = string.format("#EXTINF:%.3f,", group.duration)
            lines[#lines + 1] =
                playlist_name .. string.format(".segment%04d.ts", i - 1)
        end
        lines[#lines + 1] = "#EXT-X-ENDLIST"
        return write_file(playlist_path, table.concat(lines, "\n") .. "\n")
    end

    local active_builds = {}
    local cancelled = false
    local next_index = 1
    local sequential_running = false
    local priority_running = false
    local pending_priority
    local run_priority
    local schedule_sequential

    local function cancel_build(task)
        if task.cancelled then
            return
        end
        task.cancelled = true
        if task.cancel_fetch then
            task.cancel_fetch()
            task.cancel_fetch = nil
        end
        if task.output then
            task.output:close()
            task.output = nil
        end
        active_builds[task.index] = nil
        stream.segment_states[task.index] = nil
        os.remove(task.path)
        if task.kind == "sequential" then
            sequential_running = false
        elseif task.kind == "priority" then
            priority_running = false
        end
    end

    function stream.cancel()
        cancelled = true
        local active = {}
        for _, task in pairs(active_builds) do
            active[#active + 1] = task
        end
        for _, task in ipairs(active) do
            cancel_build(task)
        end
    end

    function stream:cancel_obsolete(index)
        stream.prefetch_paused = true
        if pending_priority ~= index then
            pending_priority = nil
        end
        local obsolete = {}
        for active_index, task in pairs(active_builds) do
            if active_index ~= index then
                obsolete[#obsolete + 1] = task
            end
        end
        for _, task in ipairs(obsolete) do
            cancel_build(task)
        end
        next_index = index + 1
    end

    local function build_segment(index, callback, kind)
        local group = groups[index]
        stream.segment_states[index] = "building"
        local filename = playlist_name .. string.format(".segment%04d.ts", index - 1)
        local path = utils.join_path(directory, filename)
        files[#files + 1] = path
        local output, err = io.open(path, "wb")
        if not output then
            stream.on_error(err or "cannot create temporary segment")
            return
        end
        local task = {
            index = index,
            kind = kind,
            path = path,
            output = output,
        }
        active_builds[index] = task

        local function close_output()
            output:close()
            task.output = nil
            active_builds[index] = nil
        end

        local part_index = 1
        local function process_part()
            if cancelled or task.cancelled then
                return
            end
            if part_index > #group.parts then
                local ok, close_error = output:close()
                task.output = nil
                active_builds[index] = nil
                if not ok then
                    stream.on_error(close_error or "cannot close temporary segment")
                    return
                end
                if not stream.playlist_written then
                    local write_ok, write_error = write_playlist()
                    if not write_ok then
                        stream.on_error(write_error or "cannot write temporary playlist")
                        return
                    end
                    stream.playlist_written = true
                end
                stream.segment_states[index] = "ready"
                if stream.on_segment_ready then
                    stream.on_segment_ready(index)
                end
                callback(index)
                return
            end

            local part = group.parts[part_index]
            local range_start
            local range_end
            if part.offset >= 0 then
                range_start = part.offset
                range_end = part.offset + HEADER_SIZE + part.bytes - 1
            end
            task.cancel_fetch = fetch(part.url, MAX_IMAGE_SIZE, 60,
                function(image, fetch_error)
                task.cancel_fetch = nil
                if cancelled or task.cancelled then
                    return
                end
                if not image then
                    close_output()
                    stream.on_error("cannot fetch chunk " .. part.chunk .. ": " ..
                                    (fetch_error or "unknown error"))
                    return
                end
                local is_range = #image == HEADER_SIZE + part.bytes
                local payload, decode_error = extract_part(image, part, is_range)
                if not payload then
                    close_output()
                    stream.on_error(decode_error)
                    return
                end
                local ok, write_error = output:write(payload)
                if not ok then
                    close_output()
                    stream.on_error(write_error or "cannot write temporary segment")
                    return
                end
                part_index = part_index + 1
                mp.add_timeout(0, process_part)
            end, range_start, range_end)
        end
        process_part()
    end

    local function request_priority(index)
        if cancelled or stream.segment_states[index] then
            return
        end
        if priority_running then
            pending_priority = index
            return
        end
        priority_running = true
        build_segment(index, function()
            priority_running = false
            if pending_priority then
                local pending = pending_priority
                pending_priority = nil
                request_priority(pending)
            end
            schedule_sequential()
        end, "priority")
    end

    run_priority = request_priority
    schedule_sequential = function()
        if cancelled or sequential_running or stream.prefetch_paused then
            return
        end
        while next_index <= #groups and stream.segment_states[next_index] do
            next_index = next_index + 1
        end
        if next_index > #groups then
            return
        end
        local index = next_index
        next_index = index + 1
        sequential_running = true
        build_segment(index, function()
            sequential_running = false
            schedule_sequential()
        end, "sequential")
    end

    function stream.start()
        schedule_sequential()
    end

    function stream:request(index)
        if not stream.segment_states[index] then
            run_priority(index)
        elseif not stream.prefetch_paused then
            schedule_sequential()
        end
    end

    function stream:resume_prefetch()
        stream.prefetch_paused = false
        schedule_sequential()
    end

    function stream:index_for_time(time)
        local low, high = 1, #stream.segment_ends
        while low < high do
            local middle = math.floor((low + high) / 2)
            if time < stream.segment_ends[middle] then
                high = middle
            else
                low = middle + 1
            end
        end
        return low
    end

    return stream
end

local function start_vid1_playback(streams, master_text, master_source, hook)
    local files = streams[1].files
    local started = false
    local failed = false
    local pending_seek
    local retrying_seek
    local seek_handler
    local time_handler
    local last_position
    local playback_path
    local fail

    if master_text then
        local base = os.tmpname()
        os.remove(base)
        playback_path = base .. ".m3u8"
        files[#files + 1] = playback_path
    else
        playback_path = streams[1].playlist_path
    end

    local function set_paused(paused)
        local ok, err = mp.set_property_native("pause", paused)
        if not ok then
            msg.error("VID1: cannot update pause state: " .. (err or "unknown error"))
        end
    end

    local function cancel()
        for _, stream in ipairs(streams) do
            stream.cancel()
        end
        if seek_handler then
            mp.unregister_event(seek_handler)
            seek_handler = nil
        end
        if time_handler then
            mp.unobserve_property(time_handler)
            time_handler = nil
        end
        if pending_seek and not pending_seek.was_paused then
            set_paused(false)
        end
        pending_seek = nil
    end

    fail = function(error)
        if failed then
            return
        end
        failed = true
        for _, stream in ipairs(streams) do
            stream.cancel()
        end
        if not started then
            continue_with_error(hook, files, error)
            return
        end
        msg.error("VID1: " .. error)
        if pending_seek and not pending_seek.was_paused then
            set_paused(false)
        end
        pending_seek = nil
    end
    for _, stream in ipairs(streams) do
        stream.on_error = fail
    end

    local function retry_pending_seek()
        local seek = pending_seek
        if not seek then
            return
        end
        for _, requirement in ipairs(seek.requirements) do
            if requirement.stream.segment_states[requirement.index] ~= "ready" then
                return
            end
        end
        mp.add_timeout(0, function()
            if failed or not started or pending_seek ~= seek then
                return
            end
            pending_seek = nil
            local retry = {time = seek.time}
            retrying_seek = retry
            mp.add_timeout(1, function()
                if retrying_seek == retry then
                    retrying_seek = nil
                end
            end)
            local ok, err = mp.commandv("seek", seek.time, "absolute", "exact")
            if not ok then
                retrying_seek = nil
                msg.error("VID1: cannot retry seek: " .. (err or "unknown error"))
            end
            if not seek.was_paused then
                set_paused(false)
            end
            for _, stream in ipairs(streams) do
                stream:resume_prefetch()
            end
        end)
    end

    local function request_position(time, reason)
        local requirements = {}
        local targets = {}
        for _, stream in ipairs(streams) do
            local index = stream:index_for_time(math.max(0, time))
            targets[#targets + 1] = {stream = stream, index = index}
            if stream.segment_states[index] ~= "ready" then
                requirements[#requirements + 1] = {stream = stream, index = index}
            end
        end
        if #requirements == 0 then
            if reason == "seek" then
                for _, target in ipairs(targets) do
                    target.stream:cancel_obsolete(target.index)
                end
            end
            if pending_seek then
                local was_paused = pending_seek.was_paused
                pending_seek = nil
                if not was_paused then
                    set_paused(false)
                end
                for _, stream in ipairs(streams) do
                    stream:resume_prefetch()
                end
            elseif reason == "seek" then
                for _, stream in ipairs(streams) do
                    stream:resume_prefetch()
                end
            end
            return
        end

        local was_paused
        if pending_seek then
            was_paused = pending_seek.was_paused
        else
            was_paused = mp.get_property_native("pause") == true
        end
        pending_seek = {
            time = time,
            was_paused = was_paused,
            requirements = requirements,
        }
        if not was_paused then
            set_paused(true)
        end
        for _, target in ipairs(targets) do
            target.stream:cancel_obsolete(target.index)
        end
        for _, requirement in ipairs(requirements) do
            msg.verbose("VID1: reconstructing segment " .. requirement.index ..
                        " for " .. reason)
            requirement.stream:request(requirement.index)
        end
    end

    local function publish()
        if started or failed then
            return
        end
        if master_text then
            local lines = {}
            for _, line in ipairs(master_text) do
                local updated = line
                local uri = line:match('URI="([^"]*)"')
                if uri then
                    local resolved = resolve_url(master_source, uri)
                    local replacement = master_text.replacements[resolved]
                    replacement = replacement or resolved
                    updated = line:gsub('URI="[^"]*"', 'URI="' ..
                        replacement:gsub('"', '\\"') .. '"', 1)
                elseif line ~= "" and line:sub(1, 1) ~= "#" then
                    local resolved = resolve_url(master_source, line)
                    local replacement = master_text.replacements[resolved]
                    if replacement then
                        updated = replacement
                    else
                        updated = resolved
                    end
                end
                if not line:match("^#EXT%-X%-VID1%-") then
                    lines[#lines + 1] = updated
                end
            end
            local ok, err = write_file(playback_path,
                                      table.concat(lines, "\n") .. "\n")
            if not ok then
                fail(err or "cannot write temporary master playlist")
                return
            end
        end

        resources[playback_path] = {files = files, cancel = cancel}
        local ok, err = mp.set_property("stream-open-filename", playback_path)
        if not ok then
            resources[playback_path] = nil
            fail(err or "cannot switch to rebuilt playlist")
            return
        end
        started = true
        seek_handler = function()
            if failed or not started then
                return
            end
            local time = mp.get_property_number("time-pos")
            if time then
                if retrying_seek and math.abs(time - retrying_seek.time) < 0.05 then
                    retrying_seek = nil
                    return
                end
                retrying_seek = nil
                request_position(time, "seek")
            end
        end
        mp.register_event("seek", seek_handler)
        time_handler = function(_, time)
            if failed or not started or type(time) ~= "number" then
                return
            end
            local previous = last_position
            last_position = time
            if pending_seek or mp.get_property_native("pause") == true or
               mp.get_property_native("seeking") == true or not previous or
               time <= previous then
                return
            end

            for _, stream in ipairs(streams) do
                local index = stream:index_for_time(math.max(0, time))
                if stream.segment_states[index] ~= "ready" then
                    request_position(time, "playback")
                    return
                end
                if index < #stream.groups then
                    local remaining = stream.segment_ends[index] - time
                    local buffer_time = math.min(1, stream.groups[index].duration / 4)
                    if remaining <= buffer_time and
                       stream.segment_states[index + 1] ~= "ready" then
                        request_position(stream.segment_ends[index], "playback")
                        return
                    end
                end
            end
        end
        mp.observe_property("time-pos", "number", time_handler)
        msg.info("VID1 playback started; reconstructing remaining video and audio segments")
        hook:cont()
    end

    for _, stream in ipairs(streams) do
        local original_start = stream.start
        stream.start = function()
            stream.on_segment_ready = function(index)
                if index == 1 then
                    stream.initial_ready = true
                    for _, candidate in ipairs(streams) do
                        if not candidate.initial_ready then
                            return
                        end
                    end
                    publish()
                end
                retry_pending_seek()
            end
            original_start()
        end
    end

    for _, stream in ipairs(streams) do
        stream.start()
    end
end

local function convert_vid1(text, source, hook)
    local groups, target_duration_or_error = parse_playlist(text, source)
    if not groups then
        continue_with_error(hook, nil, target_duration_or_error)
        return
    end

    local stream = create_vid1_stream(groups, target_duration_or_error, {}, function() end)
    local streams = {stream}
    start_vid1_playback(streams, nil, nil, hook)
end

local function is_master_playlist(text)
    return text:find("#EXT%-X%-STREAM%-INF:") or
           text:find("#EXT%-X%-MEDIA:")
end

local function convert_master(text, source, hook)
    local references = {}
    local seen = {}
    local pending_variant = false
    for line in text:gmatch("[^\r\n]+") do
        local uri = line:match('URI="([^"]*)"')
        local is_variant_uri = false
        if line:match("^%s*#EXT%-X%-STREAM%-INF:") then
            pending_variant = true
        elseif pending_variant and line:sub(1, 1) ~= "#" and trim(line) ~= "" then
            uri = trim(line)
            pending_variant = false
            is_variant_uri = true
        end
        if uri then
            local resolved = resolve_url(source, uri)
            local is_audio_uri = line:match("^%s*#EXT%-X%-MEDIA:") and
                                 line:match("TYPE=\"?AUDIO")
            if (manifest_candidate(resolved) or is_variant_uri or is_audio_uri) and
               not seen[resolved] then
                seen[resolved] = true
                references[#references + 1] = resolved
            end
        end
    end
    if #references == 0 then
        hook:cont()
        return
    end

    local descriptors = {}
    local remaining = #references
    local streams = {}
    local replacements = {}
    local files = {}

    local function finish_probe()
        remaining = remaining - 1
        if remaining > 0 then
            return
        end

        for _, url in ipairs(references) do
            local descriptor = descriptors[url]
            if descriptor and descriptor.groups then
                local stream = create_vid1_stream(descriptor.groups,
                    descriptor.target_duration, files, function() end)
                streams[#streams + 1] = stream
                replacements[url] = stream.playlist_path
            else
                replacements[url] = url
            end
        end
        if #streams == 0 then
            hook:cont()
            return
        end

        local master = {replacements = replacements}
        for line in text:gmatch("[^\r\n]+") do
            master[#master + 1] = line
        end
        start_vid1_playback(streams, master, source, hook)
    end

    for _, url in ipairs(references) do
        fetch(url, MAX_MANIFEST_SIZE, 8, function(child_text, fetch_error)
            if child_text and
               has_vid1_marker(child_text) then
                local groups, target_duration = parse_playlist(child_text, url)
                if groups then
                    descriptors[url] = {
                        groups = groups,
                        target_duration = target_duration,
                    }
                else
                    msg.error("VID1: cannot parse child playlist " .. url ..
                              ": " .. target_duration)
                end
            elseif not child_text and fetch_error then
                msg.verbose("VID1 child playlist probe skipped for " .. url ..
                            ": " .. fetch_error)
            end
            finish_probe()
        end)
    end
end

local function handle_manifest(text, source, hook)
    if is_master_playlist(text) then
        convert_master(text, source, hook)
        return
    end
    if not has_vid1_marker(text) then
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
        if is_master_playlist(text) then
            hook:defer()
            convert_master(text, source, hook)
        elseif has_vid1_marker(text) then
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
