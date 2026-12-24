-- Create animated GIFs with mpv
-- Requires ffmpeg.
-- Adapted from http://blog.pkh.me/p/21-high-quality-gif-with-ffmpeg.html
-- Usage: "g" to set start frame, "G" to set end frame, "Ctrl+g" to create.
local mp = require('mp')
local msg = require('mp.msg')
local utils = require('mp.utils')
mp.options = require('mp.options')
local IS_WINDOWS = package.config:sub(1, 1) ~= '/'

-- Global start and end time
local start_time = -1
local end_time = -1

---@class BaseOptions
---@field fps number
---@field width number
---@field height number
---@field extension string
---@field outputDirectory string
---@field flags string
---@field customFilters string
---@field key string
---@field keyStartTime string
---@field keyEndTime string
---@field keyMakeGif string
---@field keyMakeGifSub string
---@field ffmpegCmd string
---@field ffprogCmd string Deprecated: no longer used
---@field ytdlpCmd string
---@field ytdlpSubLang string
---@field ytdlpAutoSubs boolean
---@field paletteSubtitles boolean
---@field copyVideoCodec string
---@field copyAudioCodec string
---@field debug boolean
---@field mode 'gif' | 'video' | 'all'

---@class FileOptions
---@field save_video boolean
---@field save_gif boolean
---@field hash string
---@field tmp string
---@field palette string
---@field segment string
---@field tmpvideo string
---@field tmpgif string
---@field segment_base string
---@field segment_cmd string
---@field gifname string
---@field videoname string
---@field videoext string
---@field filters string

---@class Options: FileOptions, BaseOptions

---@type BaseOptions
local default_options = {
  fps = -1,
  width = 680,
  height = -1,
  extension = 'gif', -- file extension by default
  outputDirectory = '~/mpv-gifs', -- save to home directory by default
  flags = 'lanczos', -- or "spline"
  customFilters = '',
  ffmpegCmd = 'ffmpeg',
  ffprogCmd = '', -- Deprecated: no longer used. Kept so existing configs don't error.
  ytdlpCmd = 'yt-dlp',
  ytdlpSubLang = 'en.*', -- Fallback language regex when no subtitle track is selected in mpv
  ytdlpAutoSubs = false, -- Fall back to auto-generated captions when no uploaded subtitles exist
  paletteSubtitles = true, -- Render subtitles in the palette pass too (better subtitle colors)
  copyVideoCodec = 'copy',
  copyAudioCodec = 'copy',
  debug = false, -- for debug
  mode = 'gif',
  -- NOTE: key related configs cannot be remaped on the fly
  -- The other configs can be changed at any time
  key = 'g', -- Default key. It will be used as "g": start, "G": end, "Ctrl+g" create non-sub, "Ctrl+G": create sub.
  keyStartTime = '',
  keyEndTime = '',
  keyMakeGif = '',
  keyMakeGifSub = '',
}

-- Read options on startup. Later executions will read the options again
-- so things like the commands and paths can be changed on the fly
-- while other things like keybindings will require you to relaunch
mp.options.read_options(default_options, 'gifgen')

local log_verbose = default_options.debug and function(...)
  msg.info(...)
end or function(...) end

local debug_enabled = default_options.debug

-- Debug only - Get printable strings for tables
local function dump(o)
  if not debug_enabled then
    return ''
  end

  if type(o) == 'table' then
    local s = '{ '
    for k, v in pairs(o) do
      if type(k) ~= 'number' then
        k = '"' .. k .. '"'
      end
      s = s .. '[' .. k .. '] = ' .. dump(v) .. ','
    end
    return s .. '} '
  else
    return tostring(o)
  end
end

---Create a temporary lock file to reserve the filename
---as multiple gifts can be made in parallel
---@param name string Name of the lock file
---@return boolean
local function create_lock_file(name)
  -- "echo '' >> $name" should work to create an empty file on
  -- windows (cmd) and linux.
  -- os.execute(string.format("echo '' >> '%s'", name))
  local f = io.open(name, 'w')
  if f ~= nil then
    io.close(f)
    return true
  else
    return false
  end
end

---Delete lock file
---@param name string Name of the lock file to delete
---@return boolean If deletion succeded
---@return string? Error if deletion failed
local function delete_lock_file(name)
  local ok, err = os.remove(name)
  return ok, err
end

---Replace a lock file with the final file
---@param source string Path to the file that will replace the lockfile
---@param destination string Path to the lockfile to be replaced
---@return boolean If replacement of lockfile was successful
---@return string? Error if replacement of lockfile failed
local function replace_lock_file(source, destination)
  local message = string.format('[GIF][LOCK] Replacing %s with %s', source, destination)
  log_verbose(message)
  delete_lock_file(destination)
  if not IS_WINDOWS then
    -- Lua 5.1/LuaJIT return the exit code, Lua 5.2+ return true|nil, 'exit', code
    local result, _, code = os.execute(string.format('mv "%s" "%s"', source, destination))
    if result == true or result == 0 then
      return true
    end
    return false, 'Unable to move temp file. Exit code: ' .. tostring(code or result)
  end
  local ok, err = os.rename(source, destination)
  return ok, err
end

---@alias SourceKind
---| 'local' # File from the filesystem
---| 'stream' # URL that mpv opened directly, ffmpeg can read it like a local file
---| 'ytdlp' # URL that mpv opened through yt-dlp
---| 'unsupported' # Source that only mpv can read (dvd://, edl://, memory://, ...)

---@class Source
---@field kind SourceKind
---@field location string Filesystem path for local files, the URL otherwise

-- Network protocols that ffmpeg reads like mpv does. URLs with these protocols
-- that mpv opened directly (without yt-dlp) are passed to ffmpeg as they are.
local STREAM_PROTOCOLS = {
  http = true,
  https = true,
  ftp = true,
  rtmp = true,
  rtmps = true,
  rtsp = true,
  rtsps = true,
  srt = true,
  udp = true,
  tcp = true,
}

---Get the scheme of a URL (e.g. "https"), nil for filesystem paths
---@param s string
---@return string|nil
local function url_scheme(s)
  local scheme = string.match(s, '^(%a[%w+.-]*)://')
  return scheme ~= nil and string.lower(scheme) or nil
end

---Convert a file:// URL to a filesystem path
---@param url string
---@return string
local function file_url_to_path(url)
  local path = string.gsub(url, '^[fF][iI][lL][eE]://[^/]*', '')
  path = string.gsub(path, '%%(%x%x)', function(hex)
    return string.char(tonumber(hex, 16))
  end)
  -- file:///C:/dir/video.mkv
  if IS_WINDOWS then
    path = string.gsub(path, '^/(%a:)', '%1')
  end
  return path
end

---Percent-encode characters that are not valid in URLs (spaces, non-ASCII, ...).
---mpv does it before opening a URL, ffmpeg does not. Some servers build URLs
---without escaping them (e.g. a local server that puts a file name in the query).
---@param url string
---@return string
local function escape_url(url)
  local escaped = string.gsub(url, "[^%w%-%._~:/%?#%[%]@!%$&'%(%)%*%+,;=%%]", function(c)
    return string.format('%%%02X', string.byte(c))
  end)
  return escaped
end

---Get the result of yt-dlp if mpv opened the playing URL through it (mpv 0.36+)
---@return table|nil
local function get_ytdl_result()
  local result = mp.get_property_native('user-data/mpv/ytdl/json-subprocess-result')
  if type(result) == 'table' and result['status'] == 0 then
    return result
  end
  return nil
end

---Get the video URL when yt-dlp only found a direct link to a video file.
---yt-dlp runs before mpv opens a URL when ytdl_hook is set to try it first or the URL
---matches its include list. For links to video files (e.g. a video served locally over
---http) it reports "direct" and mpv opens the URL itself, so ffmpeg can read it too.
---@return string|nil
local function get_ytdl_direct_url()
  local result = get_ytdl_result()
  if result == nil or type(result['stdout']) ~= 'string' then
    return nil
  end
  local info = utils.parse_json(result['stdout'])
  if type(info) == 'table' and info['direct'] == true and type(info['url']) == 'string' then
    return info['url']
  end
  return nil
end

---Check if mpv opened the playing URL through yt-dlp.
---mpv's ytdl_hook only runs yt-dlp when mpv can't open a URL directly, or when the
---URL matches its include list or starts with ytdl://. Direct links to video files and
---videos served locally over http (http://localhost:<port>/...) are opened directly.
---When yt-dlp runs, ytdl_hook stores its result in user-data (mpv 0.36+) and replaces
---stream-open-filename with the media URLs it found.
---@param path string
---@return boolean
local function opened_with_ytdl(path)
  if get_ytdl_result() ~= nil then
    return true
  end
  return mp.get_property('stream-open-filename', path) ~= path
end

---Find out where the playing asset comes from and how ffmpeg can read it
---@return Source
local function get_source()
  local path = mp.get_property('path', '')
  local scheme = url_scheme(path)

  if scheme == nil then
    return { kind = 'local', location = path }
  end
  if scheme == 'file' then
    return { kind = 'local', location = file_url_to_path(path) }
  end
  local direct_url = get_ytdl_direct_url()
  if direct_url ~= nil and STREAM_PROTOCOLS[url_scheme(direct_url) or ''] then
    return { kind = 'stream', location = escape_url(direct_url) }
  end
  if opened_with_ytdl(path) then
    return { kind = 'ytdlp', location = path }
  end
  if STREAM_PROTOCOLS[scheme] then
    return { kind = 'stream', location = escape_url(path) }
  end
  return { kind = 'unsupported', location = path }
end

---Replace all forward slash with backslash for windows
---specific paths that do not handle forward slash appropriately
---@param s string Path with potential forward slashes
---@return string Path forward slashes replaced by backslashes
local function win_dir_esc(s)
  -- To create a dir using mkdir in cmd path requires to use backslash
  local replaced = string.gsub(s, [[/]], [[\]])
  return replaced
end

-- local function win_dir_esc_str(s)
--     return string.gsub(s, [[/]], [[\\]])
-- end

-- shell escape
-- local function esc(s)
--     -- Copied function. Probably not needed
--     return string.gsub(s, '"', '"\\""')
-- end

---Escape a value (e.g. a file path) to be used as a filter option inside
---an ffmpeg filtergraph. ffmpeg parses filtergraphs in two levels, so the
---value is escaped twice:
---  1. filter option level: \ ' :
---  2. filtergraph level:   \ ' [ ] , ;
---Ref: https://ffmpeg.org/ffmpeg-filters.html#Notes-on-filtergraph-escaping
---@param s string Value to escape
---@return string Escaped value, to be used without surrounding quotes
local function ffmpeg_filter_escape(s)
  local escaped = string.gsub(s, "[\\':]", '\\%0')
  escaped = string.gsub(escaped, "[\\'%[%],;]", '\\%0')
  return escaped
end

---Escape characters for ffmpeg
---@param s string String to be processed
---@return string Escaped string
local function ffmpeg_esc(s)
  -- escape string to be used in ffmpeg arguments (i.e. filenames in filter)
  -- s = string.gsub(s, "/", IS_WINDOWS and "\\" or "/" )
  -- Windows seems to work fine with forward slash '/'
  -- Change the paths if running on windows.
  if IS_WINDOWS then
    -- TODO: local files with quotes are escaped
    -- and the next gsub change the escape to forward
    -- slash breaking the file name
    s = string.gsub(s, [[\]], [[/]])
  end

  -- ffmpeg is working with names with quotes,
  -- leave it commented for now.
  -- s = string.gsub(s, '"', '"\\""')
  -- s = string.gsub(s, "'", "\\'")
  return s
end

---Remove special characters from video/gif name to avoid issues
---due to presence of special characters.
---Carriage return and new line characters are removed. Others are
---replaced by an underscore
---@param s string string to be cleanup
---@return string cleaned string
local function clean_string(s)
  -- Remove problematic chars from strings
  local escaped = string.gsub(s, '[\\/:|!?*%[%]"\'><, ]', [[_]]):gsub('[\n\r]', [[]])
  return escaped
end

---Expand special strings for mpv such as ~/, ~~/, etc.
---@param s string String to expand
---@return string Expanded string
local function expand_string(s)
  -- expand given path (i.e. ~/, ~~/, …)
  local expand_res, expand_err = mp.command_native({ 'expand-path', s })
  return ffmpeg_esc(expand_res)
end

--- Check if a file or directory exists in this path
---@param file string Path to item in filesystem
---@return boolean if the path exists
---@return string|nil Error if path check could not be verified
local function exists(file)
  local ok, err, code = os.rename(file, file)
  if not ok then
    if code == 13 then
      -- Permission denied, but it exists
      return true
    end
  end
  return ok, err
end

--- Check if a directory exists in this path
---@param path string check if a path to a directory exists
---@return boolean If the path exists
local function is_dir(path)
  -- "/" works on both Unix and Windows
  return exists(path .. '/')
end

--- Verify that path exists or creates it if not
--- This rely on native shell commands per platform
--- @param pathname string Path to directory make if it doesn't exists
local function ensure_out_dir(pathname)
  if is_dir(pathname) then
    return
  end

  msg.info('Out dir not found, creating: ' .. pathname)
  if not IS_WINDOWS then
    os.execute('mkdir -p ' .. pathname)
    return
  end

  -- TODO: Experimental if MSYS/MINGW is available, use its mkdir
  -- if os.execute("uname") then
  --     -- uname is available, so we can try to use gnu "mkdir"

  --     -- TODO: Add additional test to this
  --     os.execute('bash -c "mkdir -p \'' .. pathname .. '\'"')
  -- end

  -- Windows mkdir should behave like "mkdir -p" if command extensions are enabled.
  os.execute('mkdir ' .. win_dir_esc(pathname))
end

---Check that path exists and it is a file with write permissions
---@param name string Path to file to check
---@return boolean If the name is a file and it is writable
local function file_exists(name)
  -- io.open supports both '/' and '\' path separators
  local f = io.open(name, 'r')
  if f ~= nil then
    io.close(f)
    return true
  else
    return false
  end
end

-- TODO: Check for removal
-- local function get_containing_path(str, sep)
--     sep = sep or package.config:sub(1,1)
--     return str:match("(.*"..sep..")")
-- end

-- Seed process id + time so mpv instances started in the same second time
-- won't share the same random seed
local pid = utils.getpid and utils.getpid() or 0
math.randomseed(os.time() * 1000 + pid % 1000)
local random = math.random
---Generate a pseudo random UUID for temporary file storage
---This ensures that multiple gifs can be made simultaneously without
---temporary files conflicting due to sharing same name.
---@return string new UUID
local function uuid()
  local template = 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'
  local id, _ = string.gsub(template, '[xy]', function(c)
    local v = (c == 'x') and random(0, 0xf) or random(8, 0xb)
    return string.format('%x', v)
  end)

  return id
end

---Get the absolute path of a local asset, ready to be passed to ffmpeg
---@param initial_pathname string Path of the asset (see get_source)
---@return string
local function get_path(initial_pathname)
  local is_absolute = nil

  local pathname = ffmpeg_esc(initial_pathname)

  if IS_WINDOWS then
    is_absolute = string.find(pathname, '^[a-zA-Z]:[/\\]') ~= nil
  else
    is_absolute = string.find(pathname, '^/') ~= nil
  end

  pathname = is_absolute and pathname
    or ffmpeg_esc(utils.join_path(mp.get_property('working-directory', ''), initial_pathname))

  log_verbose('[GIF][AssetPath] Filename/no-ext: ' .. mp.get_property('filename/no-ext'))
  log_verbose('[GIF][AssetPath] Media title: ' .. mp.get_property('media-title'))
  log_verbose('[GIF][AssetPath] Generated path: ' .. pathname)

  return pathname
end

-- Remnant: Allow similar behavior to mkdir -p in linux
-- local function split(inputstr, sep)
--     if sep == nil then
--         sep = "%s"
--     end
--     local t={}
--     for str in string.gmatch(inputstr, "([^"..sep.."]+)") do
--         table.insert(t, str)
--     end
--     return t
-- end

-- function get_file_name(name)
--   return name:match("^.+/(.+)$")
-- end

local function get_file_extension(name)
  return name:match('^.+(%..+)$')
end

-- Extensions kept for videos saved from direct streams. Others use mkv, which
-- accepts any codec.
local STREAM_VIDEO_EXTENSIONS = { mkv = true, mp4 = true, m4v = true, webm = true, mov = true }

---Name and extension for files made from a direct stream.
---Stream URLs often don't end with the file name (e.g. http://localhost:<port>/stream?id=...),
---so the media title is used instead. It may hold a file name or path set by the server or a script.
---@return string Name without extension
---@return string Extension of the video file
local function get_stream_file_name()
  local title = mp.get_property('media-title', '')
  local base = string.match(title, '([^/\\]+)$') or title
  if base == '' then
    base = mp.get_property('filename/no-ext', 'stream')
  end
  local name, ext = string.match(base, '^(.+)%.(%w+)$')
  if name ~= nil and STREAM_VIDEO_EXTENSIONS[string.lower(ext)] then
    return name, string.lower(ext)
  end
  return base, 'mkv'
end

---Define the file names to be used for the gif or video
---@param options BaseOptions Options from the user
---@return string Name to be assined to the gif file
---@return string Name to be assined to the video file
---@return string Extension to be used for the video file
local function get_file_names(options)
  local source = get_source()
  local filename = nil
  ---@type string
  local videoext = nil
  if source.kind == 'local' then
    local basename = string.match(source.location, '([^/\\]+)$') or source.location
    filename = string.match(basename, '^(.+)%.[^.]*$') or basename
    videoext = get_file_extension(basename) or 'mkv'
  elseif source.kind == 'stream' then
    filename, videoext = get_stream_file_name()
  else
    filename = mp.get_property('media-title', mp.get_property('filename/no-ext'))
    videoext = 'mp4'
  end
  local file_path = options.outputDirectory .. '/' .. clean_string(filename)
  ---@type string
  local gifname = nil
  ---@type string
  local videoname = nil

  -- remove starting dot
  if videoext:sub(1, 1) == '.' then
    videoext = videoext:sub(2)
  end

  -- increment filename
  for i = 0, 999 do
    local gif_name = string.format('%s_%03dg.%s', file_path, i, options.extension)
    local video_name = string.format('%s_%03dv.%s', file_path, i, videoext)
    if (not file_exists(gif_name)) and (not file_exists(video_name)) then
      gifname = gif_name
      videoname = video_name
      break
    end
  end

  if not gifname or not videoname then
    msg.warn('No available filename')
    mp.osd_message('No available filenames!')
    return '', '', ''
  end

  return gifname, videoname, videoext
end

--- Create shallow copy of a table
---@generic T Table to be shallowed copied
---@param t T Object table to be copied
---@return T New table with same properties as original
local function shallow_copy(t)
  local table = {}
  for k, v in pairs(t) do
    table[k] = v
  end
  return table
end

---Log the result of async commands if using a log file
---@param res string Result from native command
---@param val { status: integer; stderr: string? }|nil Status code and stderror from native command
---@param err string? Error if native command exited with non zero status code
---@param command string command that was run
---@param tmp string temporary location for files
---@return integer 0 if native command succeded
local function log_command_result(res, val, err, command, tmp)
  command = command or 'command'
  log_verbose('[GIF][RES] ' .. command .. ' :', res)

  if val ~= nil then
    log_verbose('[GIF][VAL]:', dump(val))
  end

  if err ~= nil then
    log_verbose('[GIF][ERR]:', dump(err))
  end

  if not (res and (val == nil or val['status'] == 0)) then
    local file = nil
    local options = shallow_copy(default_options)
    mp.options.read_options(options, 'gifgen')

    if val ~= nil and val['stderr'] then
      if mp.get_property('options/terminal') == 'no' or options.debug then
        file = io.open(string.format(tmp .. '/mpv-gif-ffmpeg.%s.log', os.time()), 'w')
        if file ~= nil then
          file:write(
            string.format(
              'Gif generation error %d:\n%s\n[VAL]: %s\n[ERR]: %s',
              val['status'],
              val['stderr'],
              dump(val),
              dump(err)
            )
          )
          file:close()
        end
      else
        msg.error(val['stderr'])
      end
    else
      if mp.get_property('options/terminal') == 'no' or options.debug then
        file = io.open(string.format(tmp .. '/mpv-gif-ffmpeg.%s.log', os.time()), 'w')
        if file ~= nil then
          file:write(string.format('Gif generation error:\n%s\n[VAL]: %s\n[ERR]: %s', err, dump(val), dump(err)))
          file:close()
        end
      else
        msg.error('Error msg: ' .. err)
      end
    end

    local message = string.format('[GIF] Command "%s" execution was unsuccessful', command)
    msg.error(message)
    mp.osd_message(message)
    return -1
  end

  return 0
end

-- Subtitle codecs (as reported by mpv/ffmpeg) that are images rather than text.
-- These can't be rendered by the "subtitles" filter and are overlaid instead.
local BITMAP_SUB_CODECS = {
  hdmv_pgs_subtitle = true,
  pgs = true,
  dvd_subtitle = true,
  dvdsub = true,
  dvb_subtitle = true,
  dvbsub = true,
  xsub = true,
}

-- Text subtitle codecs that can be stream-copied into a Matroska file as is.
-- Others (e.g. mov_text from mp4 files) are converted to ASS.
local COPYABLE_TEXT_SUB_CODECS = {
  ass = true,
  ssa = true,
  subrip = true,
  srt = true,
  webvtt = true,
}

---@class Track Entry of mpv's track-list property
---@field id integer
---@field type 'video'|'audio'|'sub'
---@field selected boolean
---@field external boolean
---@field codec string?
---@field lang string?

---@class TrackInfo
---@field tracks Track[] All tracks reported by mpv
---@field video Track|nil Selected video track
---@field video_index integer Index of the selected video among the video streams of the file (ffmpeg's 0:v:N)
---@field audio_index integer|nil Index of the selected audio among the audio streams of the file. Nil if none or external
---@field sub Track|nil Selected subtitle track, or the default to use if none is selected
---@field sub_selected boolean Whether the user selected the subtitle track in mpv

---Position of a track among the tracks of the same type in the same file
---(the video itself, or an external file), as ffmpeg counts them in stream
---specifiers like 0:s:N.
---mpv track ids count tracks from all files, so they can't be used for this.
---@param tracks Track[] All tracks
---@param target Track Track to find the position of
---@return integer
local function stream_index(tracks, target)
  local index = 0
  local target_ff = target['ff-index']
  local target_file = target['external'] and target['external-filename'] or nil
  local seen_target = false
  for _, track in ipairs(tracks) do
    local file = track['external'] and track['external-filename'] or nil
    if track == target then
      seen_target = true
    elseif track['type'] == target['type'] and file == target_file then
      local ff = track['ff-index']
      local before
      if target_ff ~= nil and ff ~= nil then
        before = ff < target_ff
      else
        before = not seen_target
      end
      if before then
        index = index + 1
      end
    end
  end
  return index
end

---Read the tracks of the playing asset and find the selected ones
---@return TrackInfo|nil
local function get_tracks()
  ---@type Track[]|nil
  local tracks = mp.get_property_native('track-list')
  if tracks == nil then
    msg.warn("Couldn't read track-list")
    return nil
  end

  local video = nil
  local audio = nil
  local sub = nil
  local first_embedded_sub = nil
  local first_sub = nil

  for _, track in ipairs(tracks) do
    if track['type'] == 'sub' then
      first_sub = first_sub or track
      if not track['external'] then
        first_embedded_sub = first_embedded_sub or track
      end
    end

    if track['selected'] == true then
      if track['type'] == 'video' and video == nil then
        video = track
      elseif track['type'] == 'audio' and audio == nil then
        audio = track
      elseif track['type'] == 'sub' and sub == nil then
        sub = track
      end
    end
  end

  ---@type TrackInfo
  local info = {
    tracks = tracks,
    video = video,
    video_index = video ~= nil and stream_index(tracks, video) or 0,
    audio_index = (audio ~= nil and not audio['external']) and stream_index(tracks, audio) or nil,
    -- Keep previous behavior: with no subtitle selected, use the first one available
    sub = sub or first_embedded_sub or first_sub,
    sub_selected = sub ~= nil,
  }

  log_verbose('[GIF][TRACKS] video:', dump(info.video), 'index:', info.video_index, 'sub:', dump(info.sub))

  return info
end

--- Create the config for files based on the provided config
---@param options BaseOptions Options from gifgen.conf file
---@return FileOptions Names and other file related data
local function get_file_options(options)
  local save_video = options.mode == 'video' or options.mode == 'all'
  local save_gif = options.mode == 'gif' or options.mode == 'all' or save_video == false
  local hash_name = uuid()
  local gifname, videoname, videoext = get_file_names(options)
  local temp_location = IS_WINDOWS and ffmpeg_esc(os.getenv('TEMP') or '') or '/tmp'
  temp_location = temp_location .. '/gifgen/' .. hash_name
  local palette = temp_location .. '/mpv-gif-gen_palette.png'
  local tmpvideo = temp_location .. '/mpv-gif-gen_tmpvideo' .. '.' .. videoext
  local tmpgif = temp_location .. '/mpv-gif-gen_tmpgif' .. '.' .. options.extension
  local segment_base = 'mpv-gif-gen_segment'
  local segment_cmd = segment_base .. '.%(ext)s'
  local segment = temp_location .. '/' .. segment_base .. '.mp4'
  local filters = ''

  if options.customFilters == nil or options.customFilters == '' then
    -- Set this to the filters to pass into ffmpeg's -vf option.
    -- filters="fps=24,scale='trunc(ih*dar/2)*2:trunc(ih/2)*2',setsar=1/1,scale=320:-1:flags=lanczos"
    filters = options.fps < 0 and '' or string.format('fps=%d,', options.fps)
    filters = filters
      .. string.format(
        "scale='trunc(ih*dar/2)*2:trunc(ih/2)*2',setsar=1/1,scale=%d:%d:flags=%s",
        options.width,
        options.height,
        options.flags
      )
  else
    filters = string.format(options.customFilters, options.width, options.height, options.flags)
  end

  log_verbose('[GIF][TMP] Location:', temp_location)

  ---@type FileOptions
  local file_options = {
    save_video = save_video,
    save_gif = save_gif,
    hash = hash_name,
    tmp = temp_location,
    palette = palette,
    segment = segment,
    tmpvideo = tmpvideo,
    tmpgif = tmpgif,
    segment_base = segment_base,
    segment_cmd = segment_cmd,
    gifname = gifname,
    videoname = videoname,
    videoext = videoext,
    filters = filters,
  }

  log_verbose('[GIF] File opts:', utils.to_string(file_options))

  return file_options
end

---Generates the filenames and other file related options such as extension
---@return Options Options for the gif or video processing
local function get_options()
  local options = shallow_copy(default_options)
  mp.options.read_options(options, 'gifgen')

  -- Enable verbose if requested
  log_verbose = options.debug and function(...)
    msg.info(...)
  end or function(...) end

  -- You can only see this message if debug mode is enabled
  log_verbose('[GIF] Debug mode enabled!')
  debug_enabled = options.debug

  options.outputDirectory = ffmpeg_esc(expand_string(options.outputDirectory))
  options.ytdlpCmd = expand_string(options.ytdlpCmd)
  options.ffmpegCmd = expand_string(options.ffmpegCmd)

  log_verbose('[GIF][OPTIONS]:', utils.to_string(default_options))

  local file_options = get_file_options(options)

  ---@cast options Options
  local fullOptions = options

  -- merge options
  for k, v in pairs(file_options) do
    fullOptions[k] = v
  end

  return fullOptions
end

---Copy a file from target to destination
---using native cli commands.
---cp in unix/unix-like operative systems
---Copy-Item cmdlet in windows
---@param target string File/directory to be copied
---@param destination string Path where the item should be copied to
---@param tmp string Path where temporary directories are located
local function copy_file(target, destination, tmp)
  -- TODO: Allow custom copy command in config
  local args_cp = IS_WINDOWS
      and {
        -- Insert reference: "Look what they need to mimic a fraction of our power"
        -- Using powershell (although slower up-time) as cmd copy command
        -- only accept '\' in the path. It is fine to change slash into
        -- backslash for os.execute but it seems to have issues with
        -- subprocess command. Either subprocess fails because of backslashes
        -- in strings or cmd complains of invalid syntax with forward slash.
        -- This can't use os.execute as the copy could take too much
        -- time for a blockeing call. Would be nice to have a proper
        -- executable for copy thus it may be useful to support custom
        -- commands in the future.
        'powershell',
        '-WindowStyle',
        'Hidden',
        '-NoLogo',
        '-NonInteractive',
        '-NoProfile',
        '-Command',
        'Copy-Item',
        '-Force',
        '-Path',
        string.format("'%s'", target),
        '-Destination',
        string.format("'%s'", destination),
        -- "cmd",
        -- "/c",
        -- "copy",
        -- target, -- cmd doesn't like
        -- destination, -- cmd does't like
        -- win_dir_esc_str(target), -- subprocess doesn't like
        -- win_dir_esc_str(destination), -- subprocess doesn't like
      }
    or {
      'cp',
      '-f',
      target,
      destination,
    }

  local cp_cmd = {
    name = 'subprocess',
    args = args_cp,
    capture_stdout = true,
    capture_stderr = true,
  }

  log_verbose('[GIF][ARGS] cp:', dump(args_cp))

  mp.command_native_async(cp_cmd, function(res, val, err)
    if log_command_result(res, val, err, 'cp', tmp) ~= 0 then
      delete_lock_file(destination)
      local file = io.open(string.format(tmp .. '/mpv-gif-ffmpeg_cp.%s.log', os.time()), 'w')
      if file ~= nil then
        file:write(string.format('[CP] Command: %s\n[CP] Args: %s', dump(cp_cmd), dump(args_cp)))
        file:close()
      end
      return
    end

    local message = string.format('Copy created - %s', destination)
    msg.info(message)
    mp.osd_message(message)
  end)
end

-- TODO: Consider alternative for copy files by copying
-- bytes rather than rely on native commands.
-- Ref: https://forum.cockos.com/showthread.php?t=244397
-- local function copy_file(old_path, new_path)
--   local old_file = io.open(old_path, "rb")
--   local new_file = io.open(new_path, "wb")
--   local old_file_sz, new_file_sz = 0, 0
--   if not old_file or not new_file then
--     return false
--   end
--   while true do
--     local block = old_file:read(2^13)
--     if not block then
--       old_file_sz = old_file:seek( "end" )
--       break
--     end
--     new_file:write(block)
--   end
--   old_file:close()
--   new_file_sz = new_file:seek( "end" )
--   new_file:close()
--   return new_file_sz == old_file_sz
-- end

---Run an ffmpeg command that writes options.tmpvideo and move the result
---to the final video name
---@param args string[] Command arguments
---@param label string Name of the command for logs
---@param options Options
local function run_video_command(args, label, options)
  local videoname = options.videoname
  local tmpvideo = options.tmpvideo

  mp.command_native_async({
    name = 'subprocess',
    args = args,
    capture_stdout = true,
    capture_stderr = true,
  }, function(res, val, err)
    if log_command_result(res, val, err, label, options.tmp) ~= 0 then
      delete_lock_file(videoname)
      return
    end

    local message = string.format('Video created - %s', videoname)
    local success_replace, err_replace = replace_lock_file(tmpvideo, videoname)

    if not success_replace then
      message = string.format('Error copying to destination. Video in: %s', tmpvideo)
      mp.osd_message(message, 2)
      msg.info(message)
      msg.info(err_replace)
      delete_lock_file(videoname)
      return
    end

    msg.info(message)
    mp.osd_message(message)
  end)
end

---Cut segment of video with the requested starting and ending time
---@param start_time_l number Start time for the video segment
---@param end_time_l number End time for the video segment
---@param pathname string Path to the video to be processed
---@param options Options Options with the data for the video process
local function cut_video(start_time_l, end_time_l, pathname, options)
  local position = start_time_l
  local duration = end_time_l - start_time_l

  -- Check time setup is in range
  if start_time_l == -1 or end_time_l == -1 or start_time_l >= end_time_l then
    mp.osd_message('Invalid start/end time.')
    delete_lock_file(options.videoname)
    return
  end

  local tmpvideo = options.tmpvideo

  -- Codecs for re-encoding 'libx264' and 'aac'
  -- Ref: https://shotstack.io/learn/use-ffmpeg-to-trim-video/
  local args_cut = {
    options.ffmpegCmd,
    '-v',
    'warning',
    '-ss',
    tostring(position),
    '-t',
    tostring(duration), -- define which part to use
    '-accurate_seek',
    '-i',
    pathname, -- input file
    '-c:v',
    options.copyVideoCodec, -- Use codec for video e.g. "libx264"
    '-c:a',
    options.copyAudioCodec, -- Use codec for audio e.g. "aac"
    tmpvideo, -- output file
  }

  log_verbose('[GIF][ARGS] ffmpeg cut:', dump(args_cut))

  run_video_command(args_cut, 'ffmpeg->cut', options)
end

---@class SubtitlePlan What subtitle to burn and where to get it from. Built synchronously from mpv state.
---@field kind 'text'|'bitmap'|'ytdlp'
---@field source string? File, URL or memory:// data containing the subtitle
---@field stream integer Index of the subtitle among the subtitle streams of source
---@field external boolean Whether source is a different file than the video
---@field codec string? Codec reported by mpv
---@field lang string? Language to request from yt-dlp
---@field delay number mpv's sub-delay in seconds
---@field heartbeat string? Stream of the subtitle input to decode alongside embedded bitmap subtitles (see plan_subtitle)

---@class Subtitle A subtitle ready to be burned
---@field kind 'text'|'bitmap'
---@field file string File containing the subtitle
---@field stream integer Index of the subtitle among the subtitle streams of file
---@field external boolean Whether file is a different file than the video
---@field offset number Source time (seconds) of the first frame of the processed video
---@field delay number mpv's sub-delay in seconds
---@field heartbeat string? Stream of the subtitle input to decode alongside embedded bitmap subtitles

---@class SubtitleContext
---@field options Options
---@field start_time number Start time in the source video
---@field end_time number End time in the source video
---@field offset number Source time of the first frame of the processed video (start time for downloaded segments, 0 otherwise)
---@field url string? URL of the playing video, if it is not local
---@field stream boolean Whether the video is a direct stream (see get_source)

local SUB_BASENAME = 'mpv-gif-gen_sub'
-- Subtitles downloaded by yt-dlp use their own name so they can't be confused with
-- files written by this script
local YTDLP_SUB_BASENAME = 'mpv-gif-gen_ytsub'

-- Seconds before the gif start to read bitmap subtitles from.
-- ffmpeg drops subtitle images that start before the seek position, so an image
-- already on screen at the gif start would be missing without this margin.
local BITMAP_SUB_PREROLL = 10

-- Seconds before the gif start to read embedded text subtitles of direct streams from.
-- Reading them from the start would download the whole stream up to the gif,
-- so only lines that start up to this long before the gif are found.
local STREAM_TEXT_SUB_PREROLL = 10

---Check if a string looks like a URL (http://, memory://, ...)
---@param s string
---@return boolean
local function is_url(s)
  return string.find(s, '^%a[%w+.-]*://') ~= nil
end

---Decide which subtitle to burn and how to obtain it
---@param info TrackInfo|nil Tracks of the playing asset
---@param is_local boolean Whether ffmpeg can read the playing asset directly (local file or direct stream)
---@param pathname string Path or URL of the video
---@return SubtitlePlan|nil Nil if there is no subtitle to burn
local function plan_subtitle(info, is_local, pathname)
  local delay = mp.get_property_number('sub-delay', 0) or 0
  local sub = info ~= nil and info.sub or nil

  ---@type SubtitlePlan
  local ytdlp_plan = {
    kind = 'ytdlp',
    stream = 0,
    external = true,
    -- Only follow the language of a track the user selected. Otherwise the default track is
    -- just the first one listed (e.g. alphabetical on YouTube), so use ytdlpSubLang instead.
    lang = (sub ~= nil and info.sub_selected) and sub['lang'] or nil,
    delay = delay,
  }

  if sub == nil then
    -- yt-dlp may still find subtitles that mpv did not load
    return (not is_local) and ytdlp_plan or nil
  end

  local kind = BITMAP_SUB_CODECS[sub['codec'] or ''] and 'bitmap' or 'text'

  if sub['external'] then
    local file = sub['external-filename'] or ''
    local is_memory = string.find(file, '^memory://') ~= nil

    -- Subtitles that mpv's ytdl_hook loaded from the web: let yt-dlp download them,
    -- it handles cookies, headers and format selection. Subtitle URLs of direct
    -- streams (e.g. added with sub-add) are read by ffmpeg.
    if not is_local and is_url(file) and not is_memory then
      return ytdlp_plan
    end

    if kind == 'bitmap' and not is_local then
      msg.warn('Bitmap subtitles are not supported for videos opened with yt-dlp')
      return nil
    end

    return {
      kind = kind,
      source = file,
      stream = stream_index(info.tracks, sub),
      external = true,
      codec = sub['codec'],
      delay = delay,
    }
  end

  if not is_local then
    -- The downloaded segment does not keep embedded streams of remote videos
    return ytdlp_plan
  end

  -- ffmpeg only notices that no subtitle image is coming when other streams of the
  -- same input are decoded. Without that, overlay waits forever when there is no
  -- image near the gif. Decode the audio (cheap), or the video if there is no audio.
  local heartbeat = nil
  if kind == 'bitmap' then
    heartbeat = string.format('v:%d', info.video_index)
    for _, track in ipairs(info.tracks) do
      if track['type'] == 'audio' and not track['external'] then
        heartbeat = 'a:0'
        break
      end
    end
  end

  return {
    kind = kind,
    source = pathname,
    stream = stream_index(info.tracks, sub),
    external = false,
    codec = sub['codec'],
    delay = delay,
    heartbeat = heartbeat,
  }
end

---Notify that subtitles could not be prepared and the gif continues without them
---@param reason string
local function warn_subtitle_skipped(reason)
  local message = 'GIF: ' .. reason .. ', continuing without subtitles'
  msg.warn(message)
  mp.osd_message(message, 3)
end

---Extract a text subtitle into a small Matroska file in the temporary directory.
---Reading the subtitle from the full video is the slow part of burning subtitles,
---so it is done once and both ffmpeg passes read the small file instead.
---Font attachments are kept so styled ASS subtitles render with their fonts.
---It also avoids escaping issues with the original file name.
---@param plan SubtitlePlan
---@param ctx SubtitleContext
---@param callback fun(sub: Subtitle|nil)
local function extract_text_subtitle(plan, ctx, callback)
  local options = ctx.options
  local source = plan.source or ''

  -- mpv can hold subtitles in memory (memory://<data>). Write them to a file.
  if string.find(source, '^memory://') then
    local memory_file = options.tmp .. '/' .. SUB_BASENAME .. '_source'
    local f = io.open(memory_file, 'wb')
    if f == nil then
      warn_subtitle_skipped('unable to write subtitle file')
      callback(nil)
      return
    end
    f:write(string.sub(source, #'memory://' + 1))
    f:close()
    source = memory_file
  end

  local output = options.tmp .. '/' .. SUB_BASENAME .. '.mks'
  local codec = COPYABLE_TEXT_SUB_CODECS[plan.codec or ''] and 'copy' or 'ass'
  -- Only read up to the end of the gif (plus the delay and a margin)
  local read_until = ctx.end_time + math.abs(plan.delay) + 1

  local args_extract = {
    options.ffmpegCmd,
    '-v',
    'warning',
    '-y',
  }
  if ctx.stream and not plan.external then
    -- Seek close to the gif in streams instead of reading them from the start.
    -- -copyts keeps source timestamps, so the extracted file has the same timing
    -- as a full extraction.
    local read_from = math.max(0, ctx.start_time - math.abs(plan.delay) - STREAM_TEXT_SUB_PREROLL)
    for _, arg in ipairs({ '-ss', tostring(read_from), '-copyts' }) do
      table.insert(args_extract, arg)
    end
  end
  for _, arg in ipairs({
    '-i',
    source,
    '-map',
    '0:s:' .. plan.stream,
    '-map',
    '0:t?', -- font attachments
    '-c:t',
    'copy',
    '-c:s',
    codec,
    '-to',
    tostring(read_until),
    '-f',
    'matroska', -- ffmpeg does not pick the muxer from the .mks extension
    output,
  }) do
    table.insert(args_extract, arg)
  end

  log_verbose('[GIF][ARGS] ffmpeg subtitle:', dump(args_extract))

  mp.command_native_async({
    name = 'subprocess',
    args = args_extract,
    capture_stdout = true,
    capture_stderr = true,
  }, function(res, val, err)
    if log_command_result(res, val, err, 'ffmpeg->subtitle', options.tmp) ~= 0 then
      warn_subtitle_skipped('unable to read subtitles')
      callback(nil)
      return
    end

    -- The track has no subtitle up to the end of the gif
    if val ~= nil and val['stderr'] ~= nil and string.find(val['stderr'], 'Output file is empty') then
      warn_subtitle_skipped('no subtitles in the selected range')
      callback(nil)
      return
    end

    callback({
      kind = 'text',
      file = output,
      stream = 0,
      external = true,
      offset = ctx.offset,
      delay = plan.delay,
    })
  end)
end

---Escape a language code to be used as a literal in yt-dlp's --sub-langs regex
---@param lang string
---@return string
local function lang_to_regex(lang)
  local escaped = string.gsub(lang, '[%^%$%(%)%.%[%]%*%+%?%{%}|\\]', '\\%0')
  return escaped
end

---Find the subtitle file downloaded by yt-dlp.
---yt-dlp names it <basename>.<lang>.<ext>. If several languages matched,
---the shortest name is picked (e.g. "en" over "en-US").
---@param dir string Directory where yt-dlp saved the subtitles
---@return string|nil
local function find_downloaded_subtitle(dir)
  local files = utils.readdir(dir, 'files') or {}
  local prefix = YTDLP_SUB_BASENAME .. '.'
  local best = nil
  for _, name in ipairs(files) do
    local matches = string.sub(name, 1, #prefix) == prefix
      and string.find(name, '%.part$') == nil
      and string.find(name, '%.ytdl$') == nil
    if matches and (best == nil or #name < #best or (#name == #best and name < best)) then
      best = name
    end
  end
  return best ~= nil and (dir .. '/' .. best) or nil
end

---Download the subtitles of a remote video with yt-dlp.
---Only the subtitles are downloaded, for the whole video, so their timing is
---relative to the start of the video and not to the downloaded segment.
---@param plan SubtitlePlan
---@param ctx SubtitleContext
---@param callback fun(sub: Subtitle|nil)
local function download_subtitle(plan, ctx, callback)
  local options = ctx.options
  local langs = plan.lang ~= nil and plan.lang ~= '' and lang_to_regex(plan.lang) or options.ytdlpSubLang

  local args_ytdlp = {
    options.ytdlpCmd,
    '--skip-download',
    '--no-playlist',
    '--write-subs',
    '--sub-langs',
    langs,
    '--sub-format',
    'ass/srt/vtt/best', -- Formats ffmpeg can render
    '--path',
    options.tmp,
    '--output',
    YTDLP_SUB_BASENAME .. '.%(ext)s',
    '--force-overwrites',
  }

  if options.ytdlpAutoSubs then
    -- yt-dlp prefers uploaded subtitles over auto-generated ones for the same language
    table.insert(args_ytdlp, '--write-auto-subs')
  end

  table.insert(args_ytdlp, ctx.url)

  log_verbose('[GIF][ARGS] yt-dlp subtitle:', dump(args_ytdlp))

  mp.command_native_async({
    name = 'subprocess',
    args = args_ytdlp,
    capture_stdout = true,
    capture_stderr = true,
  }, function(res, val, err)
    if log_command_result(res, val, err, 'yt-dlp->subtitle', options.tmp) ~= 0 then
      warn_subtitle_skipped('unable to download subtitles')
      callback(nil)
      return
    end

    local file = find_downloaded_subtitle(options.tmp)
    if file == nil then
      warn_subtitle_skipped(string.format('no subtitles found for "%s"', langs))
      callback(nil)
      return
    end

    log_verbose('[GIF][YTDLP] Subtitle downloaded:', file)

    callback({
      kind = 'text',
      file = file,
      stream = 0,
      external = true,
      offset = ctx.offset,
      delay = plan.delay,
    })
  end)
end

---Get the subtitle described by the plan ready to be burned
---@param plan SubtitlePlan|nil
---@param ctx SubtitleContext
---@param callback fun(sub: Subtitle|nil)
local function prepare_subtitle(plan, ctx, callback)
  if plan == nil then
    callback(nil)
  elseif plan.kind == 'ytdlp' then
    download_subtitle(plan, ctx, callback)
  elseif plan.kind == 'text' then
    extract_text_subtitle(plan, ctx, callback)
  else
    -- Bitmap subtitles are read directly by the overlay filter
    callback({
      kind = 'bitmap',
      file = plan.source or '',
      stream = plan.stream,
      external = plan.external,
      offset = ctx.offset,
      delay = plan.delay,
      heartbeat = plan.heartbeat,
    })
  end
end

---Format a timestamp shift as a setpts expression
---@param seconds number
---@return string
local function pts_shift(seconds)
  if seconds >= 0 then
    return string.format('PTS+%.3f/TB', seconds)
  end
  return string.format('PTS-%.3f/TB', -seconds)
end

---Filter that renders a text subtitle file.
---The subtitles filter picks the subtitle to show from the frame timestamp, so frames are
---shifted to the source time while rendering and shifted back afterwards.
---@param file string Subtitle file
---@param shift number Seconds to add to frame timestamps to get the subtitle time
---@return string
local function text_subtitle_filter(file, shift)
  local filter = 'subtitles=filename=' .. ffmpeg_filter_escape(file)
  if math.abs(shift) < 0.0005 then
    return filter
  end
  return string.format('setpts=%s,%s,setpts=%s', pts_shift(shift), filter, pts_shift(-shift))
end

---Build the filtergraph that processes the video, burning subtitles if any
---@param video_index integer Index of the video stream in the first input
---@param filters string User filters (scale, fps, ...)
---@param sub Subtitle|nil Subtitle to burn
---@param pts_origin number Source time of frames with timestamp 0 in this ffmpeg pass
---@param sub_input integer Input index of bitmap subtitles
---@return string Filtergraph with an unlabeled output
local function build_filtergraph(video_index, filters, sub, pts_origin, sub_input)
  local graph = ''
  local video = string.format('[0:v:%d]', video_index)

  if sub ~= nil and sub.kind == 'bitmap' then
    local sub_label = string.format('[%d:s:%d]', sub_input, sub.stream)
    if sub.heartbeat ~= nil then
      local sink = string.sub(sub.heartbeat, 1, 1) == 'a' and 'anullsink' or 'nullsink'
      graph = graph .. string.format('[%d:%s]%s;', sub_input, sub.heartbeat, sink)
    end
    if math.abs(sub.delay) >= 0.0005 then
      graph = graph .. sub_label .. 'setpts=' .. pts_shift(sub.delay) .. '[gifsub];'
      sub_label = '[gifsub]'
    end
    -- Overlay at the source resolution, before scaling. The subtitle canvas can be larger
    -- than the video (e.g. 1080p PGS on a cropped video): center it and align it to the bottom.
    graph = graph .. video .. sub_label .. 'overlay=x=(W-w)/2:y=H-h:eof_action=pass[gifbase];'
    video = '[gifbase]'
  end

  local chain = video .. (filters ~= '' and filters or 'null')

  if sub ~= nil and sub.kind == 'text' then
    -- Rendered after scaling so text is drawn at the gif resolution
    chain = chain .. ',' .. text_subtitle_filter(sub.file, pts_origin - sub.delay)
  end

  return graph .. chain
end

---Input arguments for bitmap subtitles. They are read from their own input
---(the video itself for embedded ones) that starts a bit earlier than the video.
---With -copyts both inputs keep source timestamps, so overlay keeps them in sync.
---@param s Subtitle|nil
---@param position number Start time of the clip in the processed file
---@param duration number Duration of the clip
---@return string[] Empty if the subtitle needs no extra input
local function bitmap_sub_input_args(s, position, duration)
  if s == nil or s.kind ~= 'bitmap' then
    return {}
  end
  if s.external then
    -- ffmpeg seeks relative to each file's start time, which differs between the
    -- video and a subtitle file. Subtitle files are small: read them from the start.
    return { '-t', tostring(position + duration + 1), '-i', s.file }
  end
  local sub_start = math.max(0, position - BITMAP_SUB_PREROLL)
  -- Stop reading shortly after the clip end instead of waiting for the next subtitle
  local sub_duration = position - sub_start + duration + 1
  return { '-ss', tostring(sub_start), '-t', tostring(sub_duration), '-i', s.file }
end

---Video encoder arguments used when subtitles are burned into the video,
---as the video can't be stream copied
---@param options Options
---@return string[]
local function burn_video_codec_args(options)
  if options.copyVideoCodec ~= nil and options.copyVideoCodec ~= '' and options.copyVideoCodec ~= 'copy' then
    return { '-c:v', options.copyVideoCodec }
  end
  if string.lower(options.videoext or '') == 'webm' then
    -- webm only accepts VP8/VP9/AV1
    return { '-c:v', 'libvpx-vp9', '-b:v', '0', '-crf', '32', '-row-mt', '1' }
  end
  return { '-c:v', 'libx264', '-crf', '18', '-preset', 'veryfast' }
end

---@class StreamIndexes
---@field video integer|nil Index of the video stream to use. Nil if there is no video
---@field audio integer|nil Index of the audio stream to use. Nil to drop audio

---Cut a segment of video burning subtitles into it.
---The video is re-encoded (see burn_video_codec_args), audio uses copyAudioCodec.
---@param start_time_l number Start time of the segment
---@param end_time_l number End time of the segment
---@param pathname string Path to the video to process
---@param options Options
---@param streams StreamIndexes
---@param sub Subtitle Subtitle to burn
local function burn_video(start_time_l, end_time_l, pathname, options, streams, sub)
  local position = start_time_l
  local duration = end_time_l - start_time_l

  if start_time_l == -1 or end_time_l == -1 or start_time_l >= end_time_l then
    mp.osd_message('Invalid start/end time.')
    delete_lock_file(options.videoname)
    return
  end

  msg.info('Creating video (with subtitles)')

  -- Same timing as the gif passes: -copyts keeps source timestamps for the
  -- filters, the output -ss makes the output start at 0
  local args_burn = {
    options.ffmpegCmd,
    '-v',
    'warning',
    '-ss',
    tostring(position),
    '-t',
    tostring(duration),
    '-copyts',
    '-i',
    pathname,
  }
  for _, arg in ipairs(bitmap_sub_input_args(sub, position, duration)) do
    table.insert(args_burn, arg)
  end

  local graph = build_filtergraph(streams.video, '', sub, sub.offset, 1) .. '[vout]'
  for _, arg in ipairs({ '-lavfi', graph, '-map', '[vout]' }) do
    table.insert(args_burn, arg)
  end
  if streams.audio ~= nil then
    for _, arg in ipairs({ '-map', string.format('0:a:%d?', streams.audio), '-c:a', options.copyAudioCodec }) do
      table.insert(args_burn, arg)
    end
  end
  for _, arg in ipairs(burn_video_codec_args(options)) do
    table.insert(args_burn, arg)
  end
  for _, arg in ipairs({
    '-sn', -- subtitles are burned
    '-ss',
    tostring(position), -- output starts at 0 and copied audio from before the start is dropped
    '-y',
    options.tmpvideo,
  }) do
    table.insert(args_burn, arg)
  end

  log_verbose('[GIF][ARGS] ffmpeg burn:', dump(args_burn))

  run_video_command(args_burn, 'ffmpeg->burn', options)
end

---Creates a gif using ffmpeg
---@param start_time_l number Gif start time
---@param end_time_l number Gif end time
---@param options Options Options for the gif creation
---@param pathname string Path to the video to process
---@param video_index integer|nil Index of the video stream to use. Nil if there is no video
---@param sub Subtitle|nil Subtitle to burn into the gif
local function make_gif_internal(start_time_l, end_time_l, options, pathname, video_index, sub)
  -- Check time setup is in range
  if start_time_l == -1 or end_time_l == -1 or start_time_l >= end_time_l then
    mp.osd_message('Invalid start/end time.')
    delete_lock_file(options.gifname)
    return
  end

  -- abort if no gifname available
  local gifname = options.gifname
  local tmpgif = options.tmpgif

  -- gifname will be an empty string if there was abort
  -- failure to create the filename
  if gifname == '' then
    delete_lock_file(gifname)
    return
  end

  if video_index == nil then
    mp.osd_message('GIF abort: no video')
    msg.info('No video selected')
    delete_lock_file(gifname)
    return
  end

  local with_subs_msg = sub ~= nil and ' (with subtitles)' or ''
  msg.info('Creating GIF' .. with_subs_msg)
  mp.osd_message('Creating GIF' .. with_subs_msg)

  local position = start_time_l
  local duration = end_time_l - start_time_l
  local palette = options.palette
  local filters = options.filters
  local palette_sub = options.paletteSubtitles and sub or nil

  local function sub_input_args(s)
    return bitmap_sub_input_args(s, position, duration)
  end

  -- Both passes use -copyts: frames keep the timestamps of the processed file, so
  -- frames with timestamp T show source time T + offset (offset is non zero for
  -- downloaded segments only)
  local pts_origin = sub ~= nil and sub.offset or 0

  local filter_pal = build_filtergraph(video_index, filters, palette_sub, pts_origin, 1)
    .. ',palettegen=stats_mode=diff'
  local args_palette = {
    options.ffmpegCmd,
    '-v',
    'warning',
    '-ss',
    tostring(position),
    '-t',
    tostring(duration),
    '-copyts',
    '-i',
    pathname,
  }
  for _, arg in ipairs(sub_input_args(palette_sub)) do
    table.insert(args_palette, arg)
  end
  for _, arg in ipairs({ '-lavfi', filter_pal, '-an', '-sn', '-update', '1', '-y', palette }) do
    table.insert(args_palette, arg)
  end

  local filter_gif = build_filtergraph(video_index, filters, sub, pts_origin, 2) .. ' [x]; '
  filter_gif = filter_gif .. '[x][1:v] paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle'
  local args_gif = {
    options.ffmpegCmd,
    '-v',
    'warning',
    '-ss',
    tostring(position),
    '-t',
    tostring(duration), -- define which part to use
    '-copyts', -- otherwise ss can't be reused
    '-i',
    pathname,
    '-i',
    palette, -- open files
  }
  for _, arg in ipairs(sub_input_args(sub)) do
    table.insert(args_gif, arg)
  end
  for _, arg in ipairs({
    '-an', -- remove audio
    '-sn', -- remove subtitle streams
    '-ss',
    tostring(position), -- required for burning subtitles
    '-lavfi',
    filter_gif,
    '-y',
    tmpgif, -- output
  }) do
    table.insert(args_gif, arg)
  end

  local palette_cmd = {
    name = 'subprocess',
    args = args_palette,
    capture_stdout = true,
    capture_stderr = true,
  }

  local gif_cmd = {
    name = 'subprocess',
    args = args_gif,
    capture_stdout = true,
    capture_stderr = true,
  }

  log_verbose('[GIF][ARGS] ffmpeg palette:', dump(args_palette))
  log_verbose('[GIF][ARGS] ffmpeg gif:', dump(args_gif))

  -- first, create the palette
  mp.command_native_async(palette_cmd, function(res_palette, val_palette, err_palette)
    if log_command_result(res_palette, val_palette, err_palette, 'ffmpeg->palette', options.tmp) ~= 0 then
      delete_lock_file(gifname)
      return
    end

    msg.info('Generated palette: ' .. palette)

    -- then, make the gif
    mp.command_native_async(gif_cmd, function(res_gif, val_gif, err_gif)
      if log_command_result(res_gif, val_gif, err_gif, 'ffmpeg->gif', options.tmp) ~= 0 then
        delete_lock_file(gifname)
        return
      end

      local completed_message = string.format('GIF created - %s', gifname)
      local success_replace, err_replace = replace_lock_file(tmpgif, gifname)

      if not success_replace then
        completed_message = string.format('Error copying to destination. Gif in: %s', tmpgif)
        mp.osd_message(completed_message, 2)
        msg.info(completed_message)
        msg.info(err_replace)
        delete_lock_file(gifname)
        return
      end

      msg.info(completed_message)
      mp.osd_message(completed_message, 2)
    end)
  end)
end

---Create a gif and/or video with the requested time
---and options.
---@param start_time_l number Start time for gif or video
---@param end_time_l number End time for gif or video
---@param options Options Options for the file processing
---@param pathname string Path to local video
---@param was_downloaded boolean Flag that indicates if the video segment was downloaded with yt-dlp
---@param streams StreamIndexes Streams to use
---@param sub Subtitle|nil Subtitle to burn into the gif and video
local function process_local_video(start_time_l, end_time_l, options, pathname, was_downloaded, streams, sub)
  if options.save_gif then
    make_gif_internal(start_time_l, end_time_l, options, pathname, streams.video, sub)
  else
    delete_lock_file(options.gifname)
  end

  if options.save_video then
    if sub ~= nil and streams.video ~= nil then
      -- Burning subtitles requires re-encoding the video
      burn_video(start_time_l, end_time_l, pathname, options, streams, sub)
    elseif was_downloaded then
      -- Downloaded file already has the requested time
      -- Just copy file to final destination
      copy_file(pathname, options.videoname, options.tmp)
    else
      -- For local files it is required to cut the video with ffmpeg
      cut_video(start_time_l, end_time_l, pathname, options)
    end
  else
    delete_lock_file(options.videoname)
  end
end

---Downloads the segment of video to be processed
---This function is only called when the video is not local
---@param start_time_l number Start time for gif
---@param end_time_l number End time for gif
---@param options Options Options for the gif creation process
---@param callback fun(segment: string|nil) Called with the path to the segment, or nil if the download failed
local function download_video_segment(start_time_l, end_time_l, options, callback)
  msg.info('Start video segment download')
  mp.osd_message('Start video segment download')

  local url = mp.get_property('path', '')

  local args_ytdlp = {
    options.ytdlpCmd,
    '-v', -- For debug
    '--download-sections',
    '*' .. start_time_l .. '-' .. end_time_l, -- Specify download segment
    '--force-keyframes-at-cuts', -- Force cut at specify segment
    '-S',
    'proto:https', -- Avoid hls m3u8 for ffmpeg bug (https://github.com/yt-dlp/yt-dlp/issues/7824)
    '--path',
    options.tmp, -- Path to download video
    '--output',
    options.segment_cmd, -- Name of the out file
    '--force-overwrites', -- Always overwrite previous file with same name in tmp dir
    -- Select video and audio. A plain "mp4" format can pick a video-only stream
    -- (e.g. on YouTube), leaving saved videos without sound. Prefer separate mp4/m4a
    -- streams, then a single mp4 file, then anything.
    '-f',
    'bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b',
    '--merge-output-format',
    'mp4', -- Always produce the mp4 file expected in options.segment
    url,
  }

  log_verbose('[GIF][ARGS] yt-dlp:', dump(args_ytdlp))

  local ytdlp_cmd = {
    name = 'subprocess',
    args = args_ytdlp,
    capture_stdout = true,
    capture_stderr = true,
  }

  -- Download video segment
  mp.command_native_async(ytdlp_cmd, function(res, val, err)
    if log_command_result(res, val, err, 'yt-dlp', options.tmp) ~= 0 then
      delete_lock_file(options.gifname)
      delete_lock_file(options.videoname)
      callback(nil)
      return
    end

    local segment = options.segment
    local message = string.format('Video segment downloaded: %s', segment)
    -- It is possible that the download completes but the output is either a bad video
    -- or empty due to the some encoding issue with youtube source.
    log_verbose('[GIF][YTDLP] Completed with success status code. For errors review the output video.')
    msg.info(message)
    mp.osd_message(message)

    callback(segment)
  end)
end

---Starts the gif making process
---@param with_subtitles boolean Whether or not to include subtitles
local function process_gif_request(with_subtitles)
  local start_time_l = start_time
  local end_time_l = end_time

  -- Check time setup is in range before preparing anything
  if start_time_l == -1 or end_time_l == -1 or start_time_l >= end_time_l then
    mp.osd_message('Invalid start/end time.')
    return
  end

  local options = get_options()
  -- Prepare temporary files directory
  ensure_out_dir(options.tmp)
  -- Prepare out directory
  ensure_out_dir(options.outputDirectory)

  -- Prevent two calls to make gif override themselves
  -- due to same file names.
  create_lock_file(options.gifname)
  create_lock_file(options.videoname)

  -- Read mpv state now: it may change while files are prepared
  local source = get_source()
  log_verbose('[GIF][Source]', source.kind, source.location)
  if source.kind == 'unsupported' then
    local message = 'GIF: unsupported source ' .. (url_scheme(source.location) or '') .. '://'
    msg.warn(message)
    mp.osd_message(message, 3)
    delete_lock_file(options.gifname)
    delete_lock_file(options.videoname)
    return
  end
  -- Direct streams are processed like local files: ffmpeg reads the URL itself
  local is_local = source.kind ~= 'ytdlp'
  local pathname = source.kind == 'local' and get_path(source.location) or source.location
  local info = get_tracks()
  local has_video = info ~= nil and info.video ~= nil

  local plan = nil
  if with_subtitles and (options.save_gif or options.save_video) then
    plan = plan_subtitle(info, is_local, pathname)
    if plan == nil then
      msg.info('There are no subtitle tracks')
      mp.osd_message('GIF: ignoring subtitle request')
    end
  end

  ---@type SubtitleContext
  local ctx = {
    options = options,
    start_time = start_time_l,
    end_time = end_time_l,
    offset = is_local and 0 or start_time_l,
    url = (not is_local) and pathname or nil,
    stream = source.kind == 'stream',
  }

  if is_local then
    prepare_subtitle(plan, ctx, function(sub)
      ---@type StreamIndexes
      local streams = {
        video = has_video and info.video_index or nil,
        audio = info ~= nil and info.audio_index or nil,
      }
      process_local_video(start_time_l, end_time_l, options, pathname, false, streams, sub)
    end)
    return
  end

  -- Remote video: download the segment and the subtitles in parallel
  local pending = 2
  local segment = nil
  local subtitle = nil

  local function on_ready()
    pending = pending - 1
    if pending > 0 or segment == nil then
      -- Wait for the other task, or the segment download failed (lock files are already removed)
      return
    end
    -- The downloaded segment only contains one video and one audio stream
    ---@type StreamIndexes
    local streams = { video = has_video and 0 or nil, audio = 0 }
    process_local_video(0, end_time_l - start_time_l, options, segment, true, streams, subtitle)
  end

  download_video_segment(start_time_l, end_time_l, options, function(path)
    segment = path
    on_ready()
  end)

  prepare_subtitle(plan, ctx, function(sub)
    subtitle = sub
    on_ready()
  end)
end

-- Functions for keybindings

local function set_gif_start()
  start_time = mp.get_property_number('time-pos', -1)
  mp.osd_message('GIF Start: ' .. start_time)
end

local function set_gif_end()
  end_time = mp.get_property_number('time-pos', -1)
  mp.osd_message('GIF End: ' .. end_time)
end

local function make_gif_with_subtitles()
  process_gif_request(true)
end

local function make_gif()
  process_gif_request(false)
end

local lower_key = string.lower(default_options.key)
local upper_key = string.upper(default_options.key)
local start_time_key = default_options.keyStartTime ~= '' and default_options.keyStartTime or lower_key
local end_time_key = default_options.keyEndTime ~= '' and default_options.keyEndTime or upper_key
local make_gif_key = default_options.keyMakeGif ~= '' and default_options.keyMakeGif
  or string.format('Ctrl+%s', lower_key)
local make_gif_sub_key = default_options.keyMakeGifSub ~= '' and default_options.keyMakeGifSub
  or string.format('Ctrl+%s', upper_key)

log_verbose(
  '[GIF] Keybindings:',
  dump({
    lower_key,
    upper_key,
    start_time_key,
    end_time_key,
    make_gif_key,
    make_gif_sub_key,
  })
)

mp.add_key_binding(start_time_key, 'set_gif_start', set_gif_start)
mp.add_key_binding(end_time_key, 'set_gif_end', set_gif_end)
mp.add_key_binding(make_gif_key, 'make_gif', make_gif)
mp.add_key_binding(make_gif_sub_key, 'make_gif_with_subtitles', make_gif_with_subtitles)
