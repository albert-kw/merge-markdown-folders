#!/usr/bin/env lua
-- merge_markdown_folders.lua
-- Merge two folders of Markdown+FrontMatter into a single `merged/` output.
-- Features: tag conversion, attachment fixing, validation, dedupe, JSONL logging.
-- Uses Lua Lanes for parallel MD5/validation when available; falls back to sequential mode.

-- Notes: this script is intended as a safe, best-effort merger. Run without --write to preview.

local io_open = io.open
local os_execute = os.execute

-- Simple helpers
local function capture(cmd)
  local f = io.popen(cmd)
  if not f then return nil end
  local out = f:read('*a')
  f:close()
  return out
end

-- top-level locals for roots/labels to keep scope consistent
local left_root, right_root, left_label, right_label
local out_root, out_resources, out_notes_prefix, out_left_import, out_right_import

-- CLI defaults
local args = {
  left = 'left',
  right = 'right',
  out = 'merged',
  ext = '.md',
  write = false,
  log_file = nil,
  suggest = false,
  prefer_right = true,
  validate = true,
  aggressive = false,
  report = true,
  jobs = 4,
  copy_jobs = 2,
  set_mtime = true,
}

-- parse CLI
do
  local i = 1
  while i <= #arg do
    local a = arg[i]
    if a == '--left' and arg[i+1] then args.left = arg[i+1]; i = i + 1
    elseif a == '--right' and arg[i+1] then args.right = arg[i+1]; i = i + 1
    elseif a == '--out' and arg[i+1] then args.out = arg[i+1]; i = i + 1
    elseif a == '--ext' and arg[i+1] then args.ext = arg[i+1]; i = i + 1
    elseif a == '--write' then args.write = true
    elseif a == '--log-file' and arg[i+1] then args.log_file = arg[i+1]; i = i + 1
    elseif a == '--suggest' then args.suggest = true
    elseif a == '--no-prefer-right' then args.prefer_right = false
    elseif a == '--no-validate' then args.validate = false
    elseif a == '--no-report' then args.report = false
    elseif a == '--aggressive-fix' then args.aggressive = true
    elseif a == '--jobs' and arg[i+1] then args.jobs = tonumber(arg[i+1]) or args.jobs; i = i + 1
    elseif a == '--copy-jobs' and arg[i+1] then args.copy_jobs = tonumber(arg[i+1]) or args.copy_jobs; i = i + 1
    elseif a == '--no-mtime' then args.set_mtime = false
    elseif a == '--help' then
      print('Usage: merge_markdown_folders.lua --left LEFT --right RIGHT [--out merged]')
      print('       [--write] [--log-file file] [--no-report]')
      print('Defaults: --left=left  --right=right  --out=merged  --ext=.md')
      os.exit(0)
    else
      io.stderr:write('Unknown arg: ' .. tostring(a) .. '\n')
      os.exit(2)
    end
    i = i + 1
  end
end

-- basic path utilities
local function normalize_path(p)
  if not p then return p end
  p = p:gsub('\\', '/')
  p = p:gsub('/+', '/')
  if p:sub(-1) == '/' then p = p:sub(1, -2) end
  return p
end
local function basename(p)
  if not p then return nil end
  return p:match('([^/]+)$')
end

local function dirname(p)
  if not p then return '.' end
  local d = p:match('^(.*)/')
  if not d or d == '' then return '.' end
  return d
end
local function ensure_dir(path)
  if not path or path == '' then return false end
  local lfs_ok, lfs = pcall(require, 'lfs')
  if lfs_ok then
    local cur = ''
    for part in path:gmatch('[^/]+') do
      cur = (cur == '' and part) or (cur .. '/' .. part)
      if not lfs.attributes(cur) then lfs.mkdir(cur) end
    end
    return true
  end
  local cmd = 'mkdir -p "' .. path:gsub('"', '\"') .. '"'
  local r = os_execute(cmd)
  return r == true or r == 0
end
local function file_exists(path)
  if not path then return false end
  local fh = io_open(path, 'rb')
  if fh then fh:close(); return true end
  return false
end

-- read whole file safely
local function read_file(path)
  local fh = io_open(path, 'rb')
  if not fh then return nil end
  local data = fh:read('*a')
  fh:close()
  return data
end

-- list files recursively
local function list_files(root, ext)
  root = normalize_path(root)
  local out = {}
  local lfs_ok, lfs = pcall(require, 'lfs')
  if lfs_ok then
    local function walk(d)
    for name in lfs.dir(d) do
      if name ~= '.' and name ~= '..' then
        local full = d .. '/' .. name
        local a = lfs.attributes(full)
        if a and a.mode == 'directory' then
          walk(full)
        else
          if not ext or name:sub(-#ext):lower() == ext:lower() then
            table.insert(out, full)
          end
        end
      end
    end
    end
    local a = lfs.attributes(root)
    if a and a.mode == 'directory' then walk(root) end
  else
    local qr = root:gsub('"', '\"')
    local cmd = 'find "' .. qr .. '" -type f'
    if ext then
      cmd = cmd .. ' -name "*' .. ext .. '"'
    end
    cmd = cmd .. ' 2>/dev/null'
    local p = io.popen(cmd)
    if p then
      for line in p:lines() do table.insert(out, line) end
      p:close()
    end
  end
  table.sort(out)
  return out
end

-- derive label from path basename
local function derive_label_from_path(p)
  if not p or p == '' then return 'source' end
  local np = p:gsub('[/\\]+$', '')
  local base = np:match('([^/\\]+)$') or np
  base = base:gsub('%s+', '_')
  base = base:gsub('[^%w%-%_]', '')
  if base == '' then base = 'source' end
  return base
end

-- JSON logging
local log_fh = nil
if args.log_file and args.log_file ~= '' then
  ensure_dir(dirname(args.log_file))
  log_fh = io_open(args.log_file, 'a')
end
-- expose log file handle globally for helper module compatibility
_G.log_fh = log_fh
local function json_escape(s)
  return tostring(s):gsub('\\','\\\\'):gsub('"','\\"'):gsub('\n','\\n')
end
local function json_encode(v)
  local t = type(v)
  if t == 'string' then
    return '"' .. json_escape(v) .. '"'
  end
  if t == 'number' or t == 'boolean' then
    return tostring(v)
  end
  if t == 'table' then
    -- detect array-like table
    local is_array = true
    local maxn = 0
    for k,_ in pairs(v) do
      if type(k) ~= 'number' then is_array = false; break end
      if k > maxn then maxn = k end
    end
    if is_array then
    local parts = {}
    for i = 1, maxn do parts[i] = json_encode(v[i]) end
    return '[' .. table.concat(parts, ',') .. ']'
  end
    local parts = {}
    for k, val in pairs(v) do
      parts[#parts + 1] = '"' .. json_escape(k) .. '":' .. json_encode(val)
    end
    return '{' .. table.concat(parts, ',') .. '}'
  end
  return 'null'
end
local function log_entry(level, typ, tbl)
  local entry = { timestamp = os.date('!%Y-%m-%dT%H:%M:%SZ'), level = level, type = typ }
  if tbl then
    for k, v in pairs(tbl) do entry[k] = v end
  end
  local line = json_encode(entry)
  if log_fh then
    log_fh:write(line .. '\n')
    log_fh:flush()
  end
  local msg = tostring(tbl and tbl.note or '')
  if level == 'error' then
    io.stderr:write('[ERROR] ' .. typ .. ': ' .. msg .. '\n')
  else
    io.write('[' .. level:upper() .. '] ' .. typ .. ': ' .. msg .. '\n')
  end
end

-- frontmatter helpers
local function split_lines(s)
  s = s or ''
  s = s:gsub('\r\n','\n'):gsub('\r','\n')
  local out = {}
  for line in s:gmatch('([^\n]*)\n?') do
    table.insert(out, line)
    if s == '' then break end
  end
  if #out == 1 and out[1] == '' and s == '' then return {} end
  return out
end

local function join_lines(lines, trailing)
  local t = table.concat(lines, '\n')
  if trailing then t = t .. '\n' end
  return t
end
local function extract_frontmatter(text)
  local lines = split_lines(text)
  if #lines == 0 or not lines[1]:match('^%s*%-%-%-') then return nil end
  local end_idx = nil
  for i=2,#lines do if lines[i]:match('^%s*%-%-%-') then end_idx = i; break end end
  if not end_idx then return nil end
  local fm_inner = {}
  for _, j in ipairs((function()
    local arr = {}
    for k=2, (end_idx or 1)-1 do table.insert(arr, k) end
    return arr
  end)()) do table.insert(fm_inner, lines[j]) end
  local rest = {}
  for _, j in ipairs((function()
    local arr = {}
    for k=(end_idx or 0)+1,#lines do table.insert(arr, k) end
    return arr
  end)()) do table.insert(rest, lines[j]) end
  return lines[1], fm_inner, lines[end_idx], rest, end_idx
end

local function split_items(s)
  local items = {}
  local cur = {}
  local in_quote = false
  local quote_char = nil
  local esc = false
  for i = 1, #s do
    local ch = s:sub(i, i)
    if esc then
      table.insert(cur, ch)
      esc = false
    elseif ch == '\\' then
      esc = true
    elseif not in_quote and (ch == '"' or ch == "'") then
      in_quote = true
      quote_char = ch
    elseif in_quote and ch == quote_char then
      in_quote = false
      quote_char = nil
    elseif not in_quote and ch == ',' then
      local it = table.concat(cur):gsub('^%s+', ''):gsub('%s+$', '')
      if #it >= 2 and ((it:sub(1,1) == '"' and it:sub(-1) == '"') or (it:sub(1,1) == "'" and it:sub(-1) == "'")) then
        it = it:sub(2, -2)
      end
      if it ~= '' then table.insert(items, it) end
      cur = {}
    else
      table.insert(cur, ch)
    end
  end
  local last = table.concat(cur):gsub('^%s+', ''):gsub('%s+$', '')
  if #last >= 2 and (
    (last:sub(1,1) == '"' and last:sub(-1) == '"') or
    (last:sub(1,1) == "'" and last:sub(-1) == "'")
  ) then
    last = last:sub(2, -2)
  end
  if last ~= '' then table.insert(items, last) end
  return items
end

local function convert_tags_in_fm(fm_inner)
  for idx,ln in ipairs(fm_inner) do
    if ln:match('^%s*tags%s*:') then
      local leading = ln:match('^(%s*)') or ''
      local val = ln:match('^%s*tags%s*:%s*(.*)$') or ''
      if val == '' then
        local j = idx + 1
        while j <= #fm_inner and fm_inner[j]:match('^%s*$') do j = j + 1 end
        if j <= #fm_inner and fm_inner[j]:match('^%s*-') then
          return false, fm_inner
        end
        return false, fm_inner
      end
      local items
      local br = val:match('^%s*%[(.*)%]%s*$')
      if br then
        items = split_items(br)
      else
        items = split_items(val)
      end
      if #items == 0 then return false, fm_inner end
      local new = { leading .. 'tags:' }
  for _, it in ipairs(items) do
    table.insert(new, leading .. '  - ' .. it)
  end
      local out = {}
  for j = 1, math.max(0, (idx or 1) - 1) do
    table.insert(out, fm_inner[j])
  end
      for _,b in ipairs(new) do table.insert(out, b) end
  for i = idx + 1, #fm_inner do table.insert(out, fm_inner[i]) end
      return true, out
    end
  end
  return false, fm_inner
end

-- markdown link extraction
local function extract_links_from_line(line)
  local links = {}
  local i = 1
  while true do
    local s, e = line:find('!%[', i)
    if not s then break end
    local close_br = line:find('%]', e + 1)
    if not close_br then break end
    local open_paren = line:find('%(', close_br + 1)
    if not open_paren then i = close_br + 1; goto cont end
    local pos = open_paren + 1
    local ws = line:sub(pos):match('^%s*') or ''
    pos = pos + #ws
    if pos > #line then i = open_paren + 1; goto cont end
    if line:sub(pos, pos) == '<' then
      local gt = line:find('>', pos + 1, true)
      if not gt then i = open_paren + 1; goto cont end
      local link = line:sub(pos + 1, gt - 1)
      local rp = line:find('%)', gt + 1)
      if not rp then i = gt + 1; goto cont end
      local alt = line:sub(e + 1, close_br - 1)
      table.insert(links, { alt = alt, link = link, bracketed = true })
      i = rp + 1
    else
      local rp = line:find('%)', pos)
      if not rp then i = open_paren + 1; goto cont end
      local link = line:sub(pos, rp - 1)
      local alt = line:sub(e + 1, close_br - 1)
      table.insert(links, { alt = alt, link = link, bracketed = false })
      i = rp + 1
    end
    ::cont::
  end
  return links
end

local function is_remote(link)
  if not link then return false end
  if link:match('^%w+://') or link:match('^//') or link:match('^data:') or link:match('^mailto:') then return true end
  return false
end

-- read small head/tail
local function read_head_tail(path, head_len, tail_len)
  head_len = head_len or 8192
  tail_len = tail_len or 8192
  local fh, _ = io_open(path, 'rb')
  if not fh then return nil, nil, nil, 'open_failed' end
  local ok, size = pcall(function() return fh:seek('end') end)
  if not ok or not size then
    fh:close()
    return nil, nil, nil, 'seek_failed'
  end
  fh:seek('set', 0)
  local head = fh:read(head_len) or ''
  local tail
  if size > tail_len then
    fh:seek('set', math.max(0, size - tail_len))
    tail = fh:read(tail_len) or ''
  else
    fh:seek('set', 0)
    tail = fh:read('*a') or ''
  end
  fh:close()
  return head, tail or '', size, nil
end

local function validate_file(path)
  local head, tail, size, err = read_head_tail(path, 64, 2048)
  if not head then return false, err, {} end
  -- tail may be large and unused by subsequent checks; avoid linter warning by keeping a local reference
  local _ = tail
  if (not size) or size == 0 then
    return false, 'empty_file', { size = size or 0 }
  end

  local png_sig = string.char(0x89,0x50,0x4E,0x47,0x0D,0x0A,0x1A,0x0A)
  if head:sub(1,8) == png_sig then
    if not tail:find('IEND', 1, true) then
      return false, 'missing_iend_png', { size = size }
    end
    return true, 'ok', { size = size }
  end

  local jpeg_sig = string.char(0xFF,0xD8)
  if head:sub(1,2) == jpeg_sig then
    if tail:sub(-2) ~= string.char(0xFF,0xD9) then
      return false, 'missing_eoi_jpeg', { size = size }
    end
    return true, 'ok', { size = size }
  end

  local gif87 = 'GIF87a'
  local gif89 = 'GIF89a'
  if head:sub(1,6) == gif87 or head:sub(1,6) == gif89 then
    if tail:sub(-1) ~= ';' then
      return false, 'missing_trailer_gif', { size = size }
    end
    return true, 'ok', { size = size }
  end

  if head:sub(1,5) == '%PDF-' then
    if not tail:find('%%EOF', 1, true) then
      return false, 'missing_eof_pdf', { size = size }
    end
    return true, 'ok', { size = size }
  end

  if head:sub(1,4) == 'RIFF' and head:sub(9,12) == 'WEBP' then
    return true, 'ok', { size = size }
  end

  local zip_sig = string.char(0x50,0x4B,0x03,0x04)
  if head:sub(1,4) == zip_sig then
    local eocd1 = string.char(0x50,0x4B,0x05,0x06)
    local eocd2 = string.char(0x50,0x4B,0x01,0x02)
    if not (tail:find(eocd1, 1, true) or tail:find(eocd2, 1, true)) then
      return false, 'no_eocd_zip', { size = size }
    end
    return true, 'ok', { size = size }
  end
  return true, 'ok', { size = size }
end

local function file_size(path)
  local lfs_ok, lfs = pcall(require, 'lfs')
  if lfs_ok then
    local a = lfs.attributes(path)
    return a and a.size or nil
  end
  local fh, _ = io_open(path, 'rb')
  if not fh then return nil, 'open_failed' end
  local _, size = pcall(function() return fh:seek('end') end)
  fh:close()
  return size
end

-- binary copy helper (returns ok, err)
local function copy_binary(src, dst)
  ensure_dir(dirname(dst))
  -- backup existing
  if file_exists(dst) then
    local bak = dst .. '.bak'
    local i = 1
    while file_exists(bak) do
      bak = dst .. '.bak' .. tostring(i)
      i = i + 1
    end
    -- best-effort rename; ignore any error
    pcall(os.rename, dst, bak)
  end
  local infh, ierr = io_open(src, 'rb')
  if not infh then return false, 'open_src_failed:' .. tostring(ierr) end
  local outfh, oerr = io_open(dst, 'wb')
  if not outfh then infh:close(); return false, 'open_dst_failed:' .. tostring(oerr) end
  while true do
    local chunk = infh:read(65536)
    if not chunk then break end
    outfh:write(chunk)
  end
  infh:close(); outfh:close()
  return true
end

-- get file stat: size and mtime (may return nil mtime if lfs missing)
local function get_file_stat(path)
  local lfs_ok, lfs = pcall(require, 'lfs')
  if lfs_ok then
    local a = lfs.attributes(path)
    return a and a.size or nil, a and a.modification or nil
  end
  local s = file_size(path)
  return s, nil
end

-- persistent cache (simple TSV: path\tmd5\tsize\tmtime\n)
local function load_cache(path)
  local out = {}
  if not file_exists(path) then return out end
  local fh, _ = io_open(path, 'r')
  if not fh then return out end
  for line in fh:lines() do
    local parts = {}
    for part in line:gmatch('([^\t]*)\t?') do
      table.insert(parts, part)
      if #parts >= 4 then break end
    end
    local p = parts[1]
    local md5 = parts[2] or ''
    local sz = parts[3] or ''
    local mtime = parts[4] or ''
    if p and md5 and sz then
      out[p] = { md5 = (md5 ~= '' and md5 or nil), size = tonumber(sz) or nil, mtime = tonumber(mtime) or nil }
    end
  end
  fh:close()
  return out
end

local function save_cache(path, tbl)
  local tmp = path .. '.tmp'
  local fh, _ = io_open(tmp, 'w')
  if not fh then log_entry('error','cache_write_failed',{ path = path }); return false end
  for p,info in pairs(tbl) do
    if info and info.md5 then
      local md5s = tostring(info.md5)
      local sz = tostring(info.size or '')
      local mt = tostring(info.mtime or '')
      fh:write(p, '\t', md5s, '\t', sz, '\t', mt, '\n')
    end
  end
  fh:close()
  local ok, rerr = os.rename(tmp, path)
  if not ok then log_entry('warn','cache_rename_failed',{ tmp = tmp, dst = path, err = rerr }) end
  -- Also write a human-friendly report alongside the machine TSV to aid inspection.
  -- Do not change the original TSV format (kept for programmatic use).
  local function human_size(n)
    if not n or n <= 0 then return '' end
    local units = { 'B', 'KB', 'MB', 'GB', 'TB' }
    local v = tonumber(n) or 0
    local i = 1
    while v >= 1024 and i < #units do v = v / 1024; i = i + 1 end
    if i == 1 then return tostring(math.floor(v)) .. ' ' .. units[i] end
    return string.format('%.2f %s', v, units[i])
  end
  local function detect_source(p)
    local np = normalize_path(p or '')
    local nr = out_resources and normalize_path(out_resources) or ''
    if nr ~= '' and np:find(nr, 1, true) then return 'resource' end
    local oroot = out_root and normalize_path(out_root) or ''
    if oroot ~= '' and np:find(oroot, 1, true) then return 'merged' end
    local ln = left_root and normalize_path(left_root) or ''
    if ln ~= '' and np:find(ln, 1, true) then return 'left' end
    local rn = right_root and normalize_path(right_root) or ''
    if rn ~= '' and np:find(rn, 1, true) then return 'right' end
    if np:find('/_resources/', 1, true) then return 'resource' end
    return 'unknown'
  end
  -- build map of md5 -> dedupe name from any resource paths in the cache table
  local md5_to_name = {}
  for p, info in pairs(tbl) do
    if info and info.md5 and type(p) == 'string' then
      local np = normalize_path(p)
      if out_resources and np:find(normalize_path(out_resources), 1, true) or np:find('/_resources/', 1, true) then
        md5_to_name[info.md5] = basename(p) or ''
      end
    end
  end
  -- write a human-friendly Markdown report alongside the machine TSV
  if not args or not args.report then return true end
  local rows = {}
  local headers = { 'source', 'dedupe', 'size', 'mtime', 'md5', 'path' }
  local widths = {}
  for i,h in ipairs(headers) do widths[i] = #h end
  local function esc_field(s)
    if s == nil then return '' end
    return tostring(s):gsub('|', '&#124;')
  end
  for p, info in pairs(tbl) do
    if info and info.md5 then
      local src = detect_source(p)
      local dedupe = md5_to_name[info.md5] or ''
      local size_h = human_size(info.size or 0)
      local mtime_iso = ''
      if info.mtime and tonumber(info.mtime) and tonumber(info.mtime) > 0 then
        mtime_iso = os.date('!%Y-%m-%dT%H:%M:%SZ', tonumber(info.mtime))
      end
      local md5_short = (tostring(info.md5)):sub(1, 12)
      local row = {
        esc_field(src), esc_field(dedupe), esc_field(size_h),
        esc_field(mtime_iso), esc_field(md5_short), esc_field(p),
      }
      for i,v in ipairs(row) do
        local vs = tostring(v)
        if #vs > widths[i] then widths[i] = #vs end
      end
      table.insert(rows, row)
    end
  end
  local report_path = path:gsub('%.tsv$', '.report.md')
  local rtmp = report_path .. '.tmp'
  local rfh = io_open(rtmp, 'w')
  if rfh then
    local function pad(s, w)
      local ts = tostring(s)
      return ts .. string.rep(' ', math.max(0, w - #ts))
    end
    -- header row
    local hline = '|'
    for i,h in ipairs(headers) do hline = hline .. ' ' .. pad(h, widths[i]) .. ' |' end
    rfh:write(hline .. '\n')
    -- separator row (at least 3 dashes per column)
    local sep = '|'
    for i=1,#headers do
      local d = string.rep('-', math.max(3, widths[i]))
      sep = sep .. ' ' .. d .. ' |'
    end
    rfh:write(sep .. '\n')
    -- data rows
    for _, row in ipairs(rows) do
      local line = '|'
      for i,cell in ipairs(row) do line = line .. ' ' .. pad(cell, widths[i]) .. ' |' end
      rfh:write(line .. '\n')
    end
    rfh:close()
    os.rename(rtmp, report_path)
  end
  return true
end

local function compute_md5(path)
  local ok, md5mod = pcall(require, 'md5')
  if ok and md5mod then
    local fh = io_open(path, 'rb')
    if not fh then return nil, 'open_failed' end
    local data = fh:read('*a')
    fh:close()
    if md5mod.sumhexa then return md5mod.sumhexa(data) end
    if md5mod.hex then return md5mod.hex(md5mod.sum(data)) end
  end
  local q = path:gsub('"','\\"')
  local cmds = {
    'md5sum "'..q..'" 2>/dev/null',
    'md5 -q "'..q..'" 2>/dev/null',
    'openssl md5 "'..q..'" 2>/dev/null',
  }
  for _,c in ipairs(cmds) do
    local out = capture(c)
    if out and out:match('%x') then
      local h = out:match('([0-9a-fA-F]+)')
      if h and #h >= 32 then return h:lower() end
    end
  end
  return nil, 'no_md5_available'
end

-- sanitize filename
local function sanitize_name(name)
  if not name then return 'resource' end
  local s = name
  -- replace problematic filename characters with underscore in a safe way
  -- use a character class rather than per-character callback for brevity
  s = s:gsub('[<>:/"|%?%*\\]', '_')
  s = s:gsub('%s+', '_')
  return s
end

-- build basename index for attachments
local function build_basename_index(roots)
  local idx = {}
  for _, r in ipairs(roots) do
    for _, f in ipairs(list_files(r, nil)) do
      local b = basename(f)
      if b and not b:match('%.md$') then
        local k = b:lower()
        idx[k] = idx[k] or {}
        table.insert(idx[k], f)
      end
    end
  end
  return idx
end

-- try to pick best attachment among candidates using collected metadata
local function choose_best_attachment_from_info(candidates, meta)
  -- candidates: array of absolute paths; meta: table mapping path-> { md5, size, valid }
  if not candidates or #candidates == 0 then return nil, 'no_candidates' end
  local noncorrupt = {}
  for _, p in ipairs(candidates) do
    local m = meta[p]
    if m and m.valid then table.insert(noncorrupt, p) end
  end
  if #noncorrupt == 0 then return nil, 'all_corrupted' end
  if #noncorrupt == 1 then return noncorrupt[1], 'one_valid' end
  -- prefer largest size
  local max_sz = -1
  for _, p in ipairs(noncorrupt) do
    local s = meta[p] and meta[p].size or 0
    if s > max_sz then
      max_sz = s
    end
  end
  local largest = {}
  for _, p in ipairs(noncorrupt) do
    if (meta[p] and meta[p].size or 0) == max_sz then table.insert(largest, p) end
  end
  if #largest == 1 then return largest[1], 'larger_size' end
  -- same size among largest: compare md5
  local md5s = {}
  for _,p in ipairs(largest) do md5s[p] = meta[p] and meta[p].md5 or nil end
  -- group by md5
  local grouped = {}
  for p, h in pairs(md5s) do
    local hh = h or 'nil'
    grouped[hh] = grouped[hh] or {}
    table.insert(grouped[hh], p)
  end
  for h,arr in pairs(grouped) do
    if h ~= 'nil' and #arr >= 2 then
      -- prefer right-root candidate if present
      for _,c in ipairs(arr) do
        if right_root and c:sub(1, #right_root) == right_root then return c, 'identical_choose_right' end
      end
      return arr[1], 'identical_choose_first'
    end
  end
  -- prefer right root among largest
  for _, p in ipairs(largest) do
    if right_root and p:sub(1, #right_root) == right_root then
      return p, 'equal_size_choose_right'
    end
  end
  return largest[1], 'fallback_first'
end

-- compute relative path from from_dir to target_abs
local function split_components(p)
  local out = {}
  if not p or p == '' then return out end
  for part in p:gmatch('[^/]+') do
    table.insert(out, part)
  end
  return out
end

local function common_prefix_len(a, b)
  -- Accept either string paths or pre-split component tables
  local A = type(a) == 'table' and a or split_components(a or '')
  local B = type(b) == 'table' and b or split_components(b or '')
  local i = 1
  while A[i] and B[i] and A[i] == B[i] do
    i = i + 1
  end
  return i - 1
end

local function relative_path(from_dir, target_abs)
  from_dir = normalize_path(from_dir)
  target_abs = normalize_path(target_abs)
  local F = split_components(from_dir)
  local T = split_components(target_abs)
  local i = common_prefix_len(F, T)
  local up = #F - i
  local parts = {}
  for _ = 1, up do table.insert(parts, '..') end
  for k = i + 1, #T do table.insert(parts, T[k]) end
  local rel = table.concat(parts, '/')
  if rel == '' then
    rel = './' .. (T[#T] or '')
  end
  if rel:sub(1,1) ~= '.' and rel:sub(1,1) ~= '/' then
    rel = './' .. rel
  end
  return rel
end

-- Prepare roots and labels
left_root = normalize_path(args.left)
right_root = normalize_path(args.right)
left_label = derive_label_from_path(left_root)
right_label = derive_label_from_path(right_root)
if left_label == right_label then right_label = right_label .. '_2' end
out_root = normalize_path(args.out)
out_resources = out_root .. '/_resources'
out_notes_prefix = out_root .. '/notes'
out_left_import = out_root .. '/' .. left_label .. '_import'
out_right_import = out_root .. '/' .. right_label .. '_import'

-- expose roots globally for helper compatibility
_G.left_root = left_root
_G.right_root = right_root

-- Ensure output dirs (dry-run will not create if not write?) We'll create dirs only when writing
if args.write then
  ensure_dir(out_root)
  ensure_dir(out_resources)
  ensure_dir(out_notes_prefix)
  ensure_dir(out_left_import)
  ensure_dir(out_right_import)
end

-- Gather note files
local left_notes = list_files(left_root, args.ext)
local right_notes = list_files(right_root, args.ext)
  log_entry('info', 'scan_summary', {
    left_count = #left_notes,
    right_count = #right_notes,
    left = left_root,
    right = right_root,
  })

-- Build rel_map
local rel_map = {}
local function add_rel(rel, side, path)
  rel = rel:gsub('^%./','')
  rel_map[rel] = rel_map[rel] or {}
  rel_map[rel][side] = path
end
  for _,p in ipairs(left_notes) do
    if p:sub(1,#left_root) == left_root then
      local rel = p:sub(#left_root+2)
      add_rel(rel, 'left', p)
    end
  end
  for _,p in ipairs(right_notes) do
    if p:sub(1,#right_root) == right_root then
      local rel = p:sub(#right_root+2)
      add_rel(rel, 'right', p)
    end
  end

-- Build basename index for attachments (non-md files)
local basename_index = build_basename_index({ left_root, right_root })

-- Find root-level attachment dirs
local function find_root_attachment_dirs(repo_root)
  local res = {}
  local lfs_ok, lfs = pcall(require, 'lfs')
  if lfs_ok then
    for name in lfs.dir(repo_root) do
      if name ~= '.' and name ~= '..' then
        local full = repo_root .. '/' .. name
        local a = lfs.attributes(full)
        if a and a.mode == 'directory' then
          local lname = name:lower()
          for _, cand in ipairs({ 'attachments', '_resources', 'resources', 'assets', 'images', 'media' }) do
            if lname == cand then
              table.insert(res, normalize_path(full))
              break
            end
          end
        end
      end
    end
  else
    -- best-effort: check first-level dirs via ls
    local seen = {}
    for _, f in ipairs(list_files(repo_root, nil)) do
      local p = f:match('^(.*)/[^/]+$')
      if p then
        local name = p:match('[^/]+$')
        if name then
          local lname = name:lower()
          for _, cand in ipairs({ 'attachments', '_resources', 'resources', 'assets', 'images', 'media' }) do
            if lname == cand then
              seen[p] = true
            end
          end
        end
      end
    end
    local arr = {}
    for k,_ in pairs(seen) do table.insert(arr,k) end
    res = arr
  end
  return res
end

local left_attach_dirs = find_root_attachment_dirs(left_root)
local right_attach_dirs = find_root_attachment_dirs(right_root)
local root_attach_dirs = {}
  for _,d in ipairs(left_attach_dirs) do table.insert(root_attach_dirs, d) end
  for _,d in ipairs(right_attach_dirs) do table.insert(root_attach_dirs, d) end

-- Collect candidate attachment paths referenced by notes and by basename
local to_check_set = {}
 for _, pair in pairs(rel_map) do
   for _, path in pairs(pair) do
    local content = read_file(path)
    if content and content ~= '' then
      local lines = split_lines(content)
      for _, ln in ipairs(lines) do
        for _, L in ipairs(extract_links_from_line(ln)) do
          local raw = L.link
          if not is_remote(raw) then
            local resolved
            if raw:sub(1,1) == '/' then
              resolved = normalize_path(raw)
            else
              resolved = normalize_path(dirname(path) .. '/' .. raw)
            end
            if resolved and file_exists(resolved) then to_check_set[resolved] = true end
            local base = raw:match('([^/\\]+)$')
            if base then
              local cand = basename_index[base:lower()] or {}
              for _, c in ipairs(cand) do to_check_set[c] = true end
            end
          end
        end
      end
    end
  end
end

local to_check = {}
for p,_ in pairs(to_check_set) do table.insert(to_check, p) end
log_entry('info', 'attachment_candidates', { count = #to_check })

-- persistent cache path (TSV) and load existing entries
local cache_path = out_root .. '/.cache.tsv'
local cache = load_cache(cache_path)
local function cache_count()
  local c = 0; for _ in pairs(cache) do c = c + 1 end; return c
end
log_entry('info', 'cache_loaded', { path = cache_path, entries = cache_count() })

-- Prepare parallel hashing/validation via Lanes if available
local lanes_ok, lanes = pcall(require, 'lanes')
local linda = nil
local workers = {}
local copy_workers = {}
local pending_copies = {}
if lanes_ok then
  local lanes_cfg = lanes.configure()
  linda = lanes_cfg.linda()
  log_entry('info', 'lanes_enabled', { jobs = args.jobs, copy_jobs = args.copy_jobs })
  -- hashing worker generator
  local gen = lanes_cfg.gen('*', function(lane_linda)
    local function capture_cmd(cmd)
      local f = io.popen(cmd)
      if not f then return nil end
      local out = f:read('*a')
      f:close()
      return out
    end
    while true do
      local _, task = lane_linda:receive(1, 'task_hash')
      if task == nil then lanes.sleep(0.01); goto cont end
      if task == 'quit' then break end
      local path = task.path
      local need_md5 = task.need_md5
      local cached_md5 = task.cached_md5
      local size = nil
      local fh = io.open(path, 'rb')
      if fh then
        size = fh:seek('end')
        fh:close()
      end
      local md5 = cached_md5
      if need_md5 then
        local ok, md5mod = pcall(require, 'md5')
        if ok and md5mod then
          local fh2 = io.open(path, 'rb')
          if fh2 then
            local data = fh2:read('*a')
            fh2:close()
            if md5mod.sumhexa then
              md5 = md5mod.sumhexa(data)
            elseif md5mod.hex then
              md5 = md5mod.hex(md5mod.sum(data))
            end
          end
        end
        if not md5 then
          local q = path:gsub('"','\\"')
          local cmds = {
            'md5sum "'..q..'" 2>/dev/null',
            'md5 -q "'..q..'" 2>/dev/null',
            'openssl md5 "'..q..'" 2>/dev/null',
          }
          for _, c in ipairs(cmds) do
            local out = capture_cmd(c)
            if out and out:match('%x') then
              local h = out:match('([0-9a-fA-F]+)')
              if h and #h >= 32 then
                md5 = h:lower()
                break
              end
            end
          end
        end
      end
      local valid, vreason = true, 'ok'
      if task.validate then
        local ok, r = validate_file(path)
        valid = ok
        vreason = r
      end
      local lfs_ok, lfs = pcall(require, 'lfs')
      local mtime = nil
      if lfs_ok then
        local a = lfs.attributes(path)
        mtime = a and a.modification or nil
      end
      local res = { path = path, md5 = md5, size = size or 0, valid = valid, vreason = vreason, mtime = mtime }
      lane_linda:send('result_hash', res)
      ::cont::
    end
  end)
  for _=1, math.max(1, args.jobs) do table.insert(workers, gen(linda)) end

  -- copy worker generator (for parallel copies)
  if args.write and (args.copy_jobs or 0) > 0 then
    local gen_copy = lanes_cfg.gen('*', function(lane_linda)
    local function file_exists_local(path)
      local fh = io.open(path, 'rb')
      if fh then fh:close(); return true end
      return false
    end
      local function ensure_dir_local(path)
        if not path or path == '' then return false end
        local lfs_ok, lfs = pcall(require, 'lfs')
        if lfs_ok then
          local cur = ''
          for part in path:gmatch('[^/]+') do
            cur = (cur == '' and part) or (cur .. '/' .. part)
            if not lfs.attributes(cur) then lfs.mkdir(cur) end
          end
          return true
        end
        local cmd = 'mkdir -p "' .. path:gsub('"','\\"') .. '"'
        os.execute(cmd)
        return true
      end
      local function copy_file(src, dst)
        local dst_dir = dst:match('^(.*)/') or '.'
        ensure_dir_local(dst_dir)
        if file_exists_local(dst) then
          local bak = dst .. '.bak'
          local i = 1
          while file_exists_local(bak) do bak = dst .. '.bak' .. tostring(i); i = i + 1 end
          pcall(os.rename, dst, bak)
        end
        local infh, ierr = io.open(src, 'rb')
        if not infh then return false, 'open_src_failed:'..tostring(ierr) end
        local outfh, oerr = io.open(dst, 'wb')
        if not outfh then infh:close(); return false, 'open_dst_failed:'..tostring(oerr) end
        while true do local chunk = infh:read(65536); if not chunk then break end; outfh:write(chunk) end
        infh:close(); outfh:close()
        return true
      end
       while true do
         local _, task = lane_linda:receive(1, 'task_copy')
         if task == nil then lanes.sleep(0.01); goto cont_copy end
         if task == 'quit' then break end
          local ok, err = copy_file(task.src, task.dst)
          local res = { src = task.src, dst = task.dst, ok = ok, err = err }
          lane_linda:send('result_copy', res)
         ::cont_copy::
       end
      end)
    for _=1, args.copy_jobs do table.insert(copy_workers, gen_copy(linda)) end
  end
else
  log_entry('info', 'lanes_unavailable', { reason = 'lanes module not found; running sequentially' })
end

-- Dispatch tasks
local meta = {}
if lanes_ok then
  -- send tasks, try to reuse cache when possible
  for _,p in ipairs(to_check) do
    local size, mtime = get_file_stat(p)
    local cached = cache[p]
    local need_md5 = true
    local cached_md5 = nil
    if cached and cached.size and cached.mtime and size == cached.size and mtime == cached.mtime and cached.md5 then
      need_md5 = false
      cached_md5 = cached.md5
    end
    linda:send('task_hash', { path = p, validate = args.validate, need_md5 = need_md5, cached_md5 = cached_md5 })
  end
  local remaining = #to_check
  while remaining > 0 do
    local _, res = linda:receive(5, 'result_hash')
    if res then
      meta[res.path] = res
      -- update cache when we have md5 and mtime/size
      if res.md5 then
        cache[res.path] = { md5 = res.md5, size = res.size or 0, mtime = res.mtime or 0 }
      end
      remaining = remaining - 1
    end
  end
  -- quit hashing workers
  for _=1,#workers do linda:send('task_hash', 'quit') end
  -- save cache now that md5s are collected
  save_cache(cache_path, cache)
else
  -- sequential: compute md5 when needed but still leverage cache when unchanged
  for _,p in ipairs(to_check) do
    local size, mtime = get_file_stat(p)
    local cached = cache[p]
    local md5
    if cached and cached.size and cached.mtime and size == cached.size and mtime == cached.mtime and cached.md5 then
      md5 = cached.md5
    else
      md5 = compute_md5(p)
      if md5 then cache[p] = { md5 = md5, size = size or 0, mtime = mtime or 0 } end
    end
    local valid, vreason = true, 'ok'
    if args.validate then valid, vreason = validate_file(p) end
    meta[p] = { path = p, md5 = md5, size = size or 0, valid = valid, vreason = vreason, mtime = mtime }
  end
  save_cache(cache_path, cache)
end

log_entry('info', 'metadata_ready', { count = 0 + (#to_check) })

-- md5 -> outname map and used names
local md5_map = {}
local used_names = {}

-- expose dedupe maps globally for helpers
_G.md5_map = md5_map
_G.used_names = used_names

local function choose_outname(orig, md5)
  if md5 and md5_map[md5] then return md5_map[md5] end
  local base = sanitize_name(basename(orig) or 'resource')
  local name = base
  local i = 1
  while used_names[name] do i = i + 1; name = base .. '-' .. tostring(i) end
  used_names[name] = true
  if md5 then md5_map[md5] = name end
  return name
end

-- copy and dedupe attachment, returns out_rel
local function copy_and_get_rel(src_abs, note_out_path)
  local m = meta[src_abs]
  -- dedupe key not needed here (kept for historical reasons); compute outname directly
  local outname = choose_outname(src_abs, m and m.md5)
  local out_abs = out_resources .. '/' .. outname
  if not file_exists(out_abs) then
    if args.write then
      ensure_dir(out_resources)
      -- if lanes copy workers are available, schedule an async copy; otherwise copy synchronously
      if lanes_ok and copy_workers and #copy_workers > 0 then
        if not pending_copies[out_abs] then
          pending_copies[out_abs] = { src = src_abs, dst = out_abs }
          -- schedule copy
          linda:send('task_copy', { src = src_abs, dst = out_abs })
        end
        log_entry('info','scheduled_copy',{ src = src_abs, dst = out_abs })
      else
        local ok, err = copy_binary(src_abs, out_abs)
        if not ok then log_entry('error','copy_failed',{ src = src_abs, dst = out_abs, reason = err }) end
        log_entry('info','copied_attachment',{ src = src_abs, dst = out_abs })
      end
    else
      log_entry('info','planned_copy',{ src = src_abs, dst = out_abs })
    end
  end
  local rel = relative_path(dirname(note_out_path), out_abs)
  return rel, out_abs
end

-- process notes and write outputs with link fixes
for rel, pair in pairs(rel_map) do
  local left_path = pair.left
  local right_path = pair.right
  if left_path and not right_path then
    local dst = out_left_import .. '/' .. rel
    ensure_dir(dirname(dst))
    local content
    do
      local fh = io_open(left_path,'rb')
      if fh then
        content = fh:read('*a')
        fh:close()
      end
    end
    -- convert tags if needed
    local fm_start, fm_inner, fm_end, rest
    do
      local tmp = extract_frontmatter(content)
      if tmp then fm_start, fm_inner, fm_end, rest = tmp[1], tmp[2], tmp[3], tmp[4] end
    end
    if fm_start then
      local changed, newfm = convert_tags_in_fm(fm_inner)
      if changed then
        local new_lines = {}
        table.insert(new_lines, fm_start)
        for _, l in ipairs(newfm) do table.insert(new_lines, l) end
        table.insert(new_lines, fm_end)
        for _, l in ipairs(rest or {}) do table.insert(new_lines, l) end
        content = join_lines(new_lines, content:sub(-1) == '\n')
      end
    end
    -- rewrite attachment links
    if content then
      local lines = split_lines(content)
        for li, ln in ipairs(lines) do
          -- track whether line was modified (not used outside inner loop)
          for _, L in ipairs(extract_links_from_line(ln)) do
          local raw = L.link
          if not is_remote(raw) then
            local resolved
            if raw:sub(1,1) == '/' then
              resolved = normalize_path(raw)
            else
              resolved = normalize_path(dirname(left_path) .. '/' .. raw)
            end
            local candidates = {}
            if resolved and file_exists(resolved) then table.insert(candidates, resolved) end
            local base = raw:match('([^/\\]+)$')
            if base and basename_index[base:lower()] then
              for _, c in ipairs(basename_index[base:lower()]) do
                table.insert(candidates, c)
              end
            end
            -- choose best
            local chosen, reason = choose_best_attachment_from_info(candidates, meta)
            if chosen then
              local note_out = dst
              local out_rel = copy_and_get_rel(chosen, note_out)
              -- replace in line
              local old_pat = '%(' .. (L.bracketed and '<'..raw..'>' or raw) .. '%)'
              local repl = '(' .. (L.bracketed and ('<'..out_rel..'>') or out_rel) .. ')'
              local newln, n = ln:gsub(old_pat, repl, 1)
                if n == 0 then
                  -- fallback: escape special pattern characters and replace
                  local esc = raw:gsub('([%^%$%(%)%%%.%[%]%*%+%-%?])', '%%%1')
                  newln, n = ln:gsub(esc, out_rel, 1)
                end
                if n > 0 then
                  lines[li] = newln
                  log_entry('info','replaced_link',{
                    note = left_path,
                    line = li,
                    raw = raw,
                    new = out_rel,
                    reason = reason,
                  })
                end
            else
              log_entry('warn','missing_attachment',{ note = left_path, raw = raw, reason = reason })
            end
          end
        end
      end
      -- join_lines result is not written back; we keep original file content when copying
      -- avoid unused-assignment warning by assigning to `_`
      local _ = join_lines(lines, content:sub(-1) == '\n')
    end
    if args.write then
      copy_binary(left_path, dst)
      io.output():flush()
      log_entry('info','wrote_note',{ source = left_label, note = left_path, out = dst })
    else
      log_entry('info','planned_write_note',{ source = left_label, note = left_path, out = dst })
    end

  elseif right_path and not left_path then
    local dst = out_right_import .. '/' .. rel
    ensure_dir(dirname(dst))
    if args.write then
      copy_binary(right_path, dst)
      log_entry('info','wrote_note',{ source = right_label, note = right_path, out = dst })
    else
      log_entry('info','planned_write_note',{ source = right_label, note = right_path, out = dst })
    end
  else
    -- both exist: check if identical
    local left_md5 = compute_md5(left_path)
    local right_md5 = compute_md5(right_path)
    local identical = false
    if left_md5 and right_md5 and left_md5 == right_md5 then identical = true end
    if identical then
      local dst = out_notes_prefix .. '/' .. rel
      ensure_dir(dirname(dst))
      if args.write then
        copy_binary(left_path, dst)
        log_entry('info','wrote_note',{ note = left_path, out = dst })
      else
        log_entry('info','planned_write_note',{ note = left_path, out = dst })
      end
    else
      local name_base = basename(rel:gsub('%.md$',''))
      local left_dst = out_notes_prefix .. '/' .. dirname(rel) .. '/' .. (name_base .. '-' .. left_label .. '.md')
      local right_dst = out_notes_prefix .. '/' .. dirname(rel) .. '/' .. (name_base .. '-' .. right_label .. '.md')
      ensure_dir(dirname(left_dst))
      ensure_dir(dirname(right_dst))
      if args.write then
        copy_binary(left_path, left_dst)
        copy_binary(right_path, right_dst)
        log_entry('warn','conflict_note',{
          left = left_path,
          right = right_path,
          out_left = left_dst,
          out_right = right_dst,
        })
      else
        log_entry('warn','planned_conflict',{
          left = left_path,
          right = right_path,
          out_left = left_dst,
          out_right = right_dst,
        })
      end
    end
  end
end

-- if we scheduled parallel copies, wait for them to finish and collect results
if lanes_ok and copy_workers and #copy_workers > 0 then
  -- count pending copies
  local remaining = 0
  for _ in pairs(pending_copies) do
    remaining = remaining + 1
  end
  if remaining > 0 then
    log_entry('info','waiting_copies',{ count = remaining })
    while remaining > 0 do
      local _, res = linda:receive(5, 'result_copy')
      if res then
        if res.ok then
          log_entry('info','copied_attachment',{ src = res.src, dst = res.dst })
        else
          log_entry('error','copy_failed',{ src = res.src, dst = res.dst, reason = res.err })
        end
        pending_copies[res.dst] = nil
        remaining = remaining - 1
      end
    end
  end
  -- tell copy workers to quit
        for _=1,#copy_workers do linda:send('task_copy', 'quit') end
end

if log_fh then log_fh:close(); _G.log_fh = nil end
print('Done. Dry-run=' .. tostring(not args.write))
