--[[
    similarity_search.lua - find similar photos in darktable (macOS only)

    Copyright (C) 2026 Christoph Pelz

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation; either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
]]
--[[
    similarity_search - find similar photos

    Adds a lighttable panel:
    * find similar: groups the photos shown that look alike and were taken
      close together, and steps through the groups
    * more like this: shows the photos of the whole library that look most
      like the selected one

    The script only filters the collection. It never changes photos, ratings or tags.
    Everything runs locally, with the image model that is part of macOS.

    ADDITIONAL SOFTWARE NEEDED FOR THIS SCRIPT
    * macOS 14 or later
    * the helper similarity_search, built once from similarity_search.swift (see README.md)

    USAGE
    * see README.md
]]

local dt = require "darktable"

local MODULE = "similarity_search"

local function _(msgid) return dt.gettext.gettext(msgid) end

local script_data = {}

script_data.metadata = {
  name = _("similarity search"),
  purpose = _("find similar photos (macOS only)"),
  author = "Christoph Pelz",
  help = ""
}

script_data.destroy = nil
script_data.destroy_method = nil
script_data.restart = nil
script_data.show = nil

if dt.configuration.running_os ~= "macos" then
  dt.print(_("similarity search works on macOS only"))
  script_data.destroy = function() end
  return script_data
end

local HERE = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")
local HELPER = HERE .. "/similarity_search"
local CONFIG = dt.configuration.config_dir
local STORE = CONFIG .. "/similarity_search_prints.bin"  -- each photo is read only once; safe to delete
local SEEN = CONFIG .. "/similarity_search_seen.txt"  -- groups passed with next; delete to see all again
local HELPER_ERRORS = {
  [4] = _("cannot write to the darktable config folder"),
  [5] = _("the selected photo cannot be read"),
  [6] = _("macOS 14 or later is needed"),
}

-- A setting shown as slider. Lua sliders report no changes, so the values are saved before each search.
local function setting(key, kind, default, text, tooltip, low, high, digits)
  local saved = dt.preferences.read(MODULE, key, kind)
  local slider = dt.new_widget("slider") { label = text, tooltip = tooltip }
  -- one by one: a table is applied in random order, and a range set after the value resets the value
  slider.hard_min = low
  slider.hard_max = high
  slider.soft_min = low
  slider.soft_max = high
  slider.digits = digits
  slider.step = 10 ^ -digits
  slider.value = saved and saved > 0 and saved or default
  return { key = key, kind = kind, slider = slider }
end
local threshold, minutes, like_threshold, info  -- created in build

local function value(s)
  local v = s.slider.value
  return s.kind == "integer" and math.floor(v + 0.5) or v
end

local function save_settings()
  for _, s in ipairs { threshold, minutes, like_threshold } do dt.preferences.write(MODULE, s.key, s.kind, value(s)) end
end

local groups, pos, origin, busy = {}, 1, nil, false  -- origin: collection rules that were active before the first group
local like_origin, like_label  -- collection rules and panel text from before "more like this"
local filtered, in_group = false, false  -- the panel's own filter is active; it was when "more like this" started
local buttons = {}

-- greys out the buttons that cannot be used now
local function update_buttons()
  buttons.find.sensitive = not busy
  buttons.like.sensitive = not busy
  buttons.previous.sensitive = not busy and #groups > 0 and pos > 1
  buttons.next.sensitive = not busy and #groups > 0
  buttons.back.sensitive = not busy and filtered
end

-- the folder chosen in the panel; "" = whole library (saved as "/", nothing is saved before the first choice)
local function root()
  return ((dt.preferences.read(MODULE, "folder", "string") or ""):gsub("/+$", ""))
end

local function show_help()
  info.text = (root() == "" and _("searches the whole library; to limit it, choose a folder in settings") or _("searches only in ") .. root())
    .. "\n\n" .. _("open a folder and press “find similar”, or select a photo and press “more like this”")
end

local function in_root(folder)
  local r = root()
  return r == "" or folder == r or folder:sub(1, #r + 1) == r .. "/"
end

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local function stem_of(name) return (name:gsub("%.%w+$", "")) end

-- seconds and text of the capture time; nil without a usable time
local function capture_time(img)
  local y, m, d, H, M, S = (img.exif_datetime_taken or ""):match("(%d+):(%d+):(%d+) (%d+):(%d+):(%d+%.?%d*)")
  if not y or tonumber(y) < 1970 then return end
  local s = tonumber(S)
  -- isdst = false: the camera clock is read without summer time jumps
  local t = os.time { year = y, month = m, day = d, hour = H, min = M, sec = math.floor(s), isdst = false }
  return t and t + s % 1, string.format("%s:%s:%s %s:%s:%02d", y, m, d, H, M, math.floor(s))
end

-- shows the next picture of a spinner; called again and again while the photo list is read
local SPINNER, turn = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }, 0
local function spin(count)
  turn = turn % #SPINNER + 1
  info.text = (count and string.format(_("reading %d photos"), count) or _("reading photo list")) .. "  " .. SPINNER[turn]
end

-- All photos shown. Walking dt.collection takes 16 s for 4500 photos, reading a selection is immediate.
-- For 17000 photos it takes 4 s, in one call during which the spinner cannot turn.
local function shown()
  local count = #dt.collection
  dt.gui.selection {}
  dt.gui.action("lib/select/select all", "", "", 1.0)
  for i = 1, 150 do  -- the action runs in the background: wait up to 3 s
    dt.control.sleep(20)
    if i % 4 == 1 then spin(count) end
    local images = dt.gui.selection {}  -- returns the old selection and clears it, in one call
    if #images == count then return images end
  end
  local images = {}
  for i, img in ipairs(dt.collection) do
    images[#images + 1] = img
    if i % 25 == 0 then spin(count) end
  end
  return images
end

-- path -> number of the group it was in when the user passed that group
local function read_seen()
  local seen, n, f = {}, 0, io.open(SEEN)
  if f then
    for line in f:lines() do
      if line == "" then n = n + 1 else seen[line] = n end
    end
    f:close()
  end
  return seen
end

local function mark_seen(g)
  local f = g and not g.saved and io.open(SEEN, "a")
  if not f then return end
  f:write("\n")
  for _, name in ipairs(g.files) do f:write(g.folder, "/", name, "\n") end
  f:close()
  g.saved = true
end

-- Runs the helper in the background on the photo list in file input (deleted afterwards).
-- Returns the lines it wrote. photo: search for photos like this one.
local function compare(job, input, count, threshold, photo)
  -- the helper writes one dot per photo to progress, the shell its exit code to status
  local output, progress, status = os.tmpname(), os.tmpname(), os.tmpname()
  dt.control.execute(string.format("(%s %s %s %s %s %s %s > %s 2>/dev/null; echo $? > %s) &",
    quote(HELPER), quote(input), quote(output), threshold, 60 * value(minutes),
    quote(STORE), photo and quote(photo) or "", quote(progress), quote(status)))
  local rc
  repeat
    dt.control.sleep(300)
    local p = io.open(progress)
    local done = p and p:seek("end") or 0
    if p then p:close() end
    local part = math.min(1, done / count)
    job.percent = part
    info.text = string.format(_("comparing photos: %d %%"), math.floor(100 * part)) .. "\n"
      .. ("-"):rep(math.floor(40 * part)) .. "\n" .. string.format(_("%d of %d"), done, count)
    local s = io.open(status)
    rc = s and s:read("n")
    if s then s:close() end
  until rc
  local lines = {}
  if rc == 0 then for line in io.lines(output) do lines[#lines + 1] = line end end
  for _, name in ipairs { input, output, progress, status } do os.remove(name) end
  if rc ~= 0 then error(HELPER_ERRORS[rc] or "helper exit code " .. rc, 0) end
  return lines
end

-- Groups of similar photos. Rejected photos are left out; a RAW+JPG pair or a second version is one photo.
local function scan(job)
  local photos, by_key = {}, {}
  local images = shown()
  for i, img in ipairs(images) do
    if i % 400 == 0 then spin(#images) end
    local t, text = capture_time(img)
    if t and img.rating >= 0 and in_root(img.path) then
      local name = img.filename
      local key = img.path .. "/" .. stem_of(name)
      local p = by_key[key]
      if not p then
        p = { folder = img.path, t = t, text = text, file = name, names = {}, has = {} }
        by_key[key] = p; photos[#photos + 1] = p
      end
      if not p.has[name] then p.has[name] = true; p.names[#p.names + 1] = name end
      if p.file:lower():match("%.jpe?g$") then p.file = name end  -- compare the RAW of a pair
    end
  end
  if #photos < 2 then return {}, #photos end
  table.sort(photos, function(a, b)
    if a.folder ~= b.folder then return a.folder < b.folder end
    if a.t ~= b.t then return a.t < b.t end
    return a.file < b.file
  end)
  local input = os.tmpname()
  local f = assert(io.open(input, "w"))
  for _, p in ipairs(photos) do f:write(p.folder, "/", p.file, "\t", string.format("%.3f", p.t), "\n") end
  f:close()
  local found, seen = {}, read_seen()
  for _, line in ipairs(compare(job, input, #photos, value(threshold))) do
    local g, new, id = { files = {}, count = 0 }, false, nil
    for n in line:gmatch("%d+") do
      local p = photos[tonumber(n)]
      g.folder, g.from, g.count = p.folder, g.from or p.text, g.count + 1
      for _, name in ipairs(p.names) do g.files[#g.files + 1] = name end
      local s = seen[p.folder .. "/" .. p.file]
      if g.count == 1 then id = s end
      if not s or s ~= id then new = true end
    end
    if new then found[#found + 1] = g end  -- else: all photos were already compared with each other
  end
  return found, #photos
end

-- Filter rules that show the given photos: list = list of { folder =, files = }. darktable allows 10 rules of
-- 256 bytes and binds AND before OR, so each part repeats its folder. Names go without extension (they match anywhere).
-- Second result: a note for the user if the filter cannot be exact.
local function photo_rules(list)
  local function build(with_folder)
    local rules, line = {}, nil
    local function add(mode, item, data)
      local rule = dt.gui.libs.collect.new_rule()
      rule.mode, rule.item, rule.data = "DT_LIB_COLLECT_MODE_" .. mode, "DT_COLLECTION_PROP_" .. item, data
      rules[#rules + 1] = rule
    end
    local function flush(folder)
      if not line then return end
      if with_folder then add(#rules > 0 and "OR" or "AND", "FILMROLL", folder); add("AND", "FILENAME", line)
      else add(#rules > 0 and "OR" or "AND", "FILENAME", line) end
      line = nil
    end
    for _, g in ipairs(list) do
      local last
      for _, name in ipairs(g.files) do
        local stem = stem_of(name)
        if stem ~= last then  -- a RAW+JPG pair needs its name only once
          if line and #line + #stem + 1 > 250 then flush(g.folder) end
          line = line and line .. "," .. stem or stem
          last = stem
        end
      end
      if with_folder then flush(g.folder) end
    end
    flush()
    return rules
  end
  local rules = build(true)
  if #rules <= 10 then return rules, "" end
  rules = build(false)
  if #rules <= 10 then return rules, _("\n(plus photos with the same names)") end
  return table.move(rules, 1, 10, 1, {}), _("\n(too many photos, only a part is shown)")
end

local function signature(rules)
  local parts = {}
  for _, r in ipairs(rules) do parts[#parts + 1] = tostring(r.mode) .. tostring(r.item) .. r.data end
  return table.concat(parts, "\n")
end

local own_filter  -- signature of the filter the panel set last
local function set_filter(rules)
  dt.gui.libs.collect.filter(rules)
  own_filter = signature(dt.gui.libs.collect.filter())
end

-- Forgets the way back if the user opened something else in the meantime
local function check_filter()
  if filtered and signature(dt.gui.libs.collect.filter()) ~= own_filter then
    filtered, origin, like_origin = false, nil, nil
  end
end

local function show(i)
  if #groups == 0 then dt.print(_("nothing yet: open a folder, then press “find similar”")); return end
  pos = math.max(1, math.min(#groups, i))
  like_origin = nil
  local g = groups[pos]
  local rules, note = photo_rules { g }
  check_filter()
  if not origin then origin = dt.gui.libs.collect.filter() end
  set_filter(rules)
  -- keep nothing selected: a key pressed over a selected image would rate the whole selection
  dt.gui.selection {}
  info.text = string.format(_("group %d of %d: %d photos"), pos, #groups, g.count)
    .. "\n" .. g.folder:match("[^/]*/?[^/]*$") .. "\n" .. g.from .. note
  filtered = true
  update_buttons()
end

-- Runs action(job) with a progress bar and reports errors; returns its results, nil if it failed
local function run(name, action)
  if busy then dt.print(_("still comparing")); return end
  local f = io.open(HELPER)
  if not f then dt.print(_("similarity search: the helper is not built yet, see README.md")); return end
  f:close()
  busy = true
  update_buttons()
  save_settings()
  local before = info.text
  spin()
  local job = dt.gui.create_job(name, true)
  local ok, a, b = pcall(action, job)
  job.valid = false
  busy = false
  update_buttons()
  info.text = before
  if not ok then dt.print(name .. ": " .. tostring(a)); dt.print_error(tostring(a)); return end
  return a, b
end

local function find_similar()
  local found, n = run(_("find similar"), scan)
  if not found then return end
  if #found == 0 then
    dt.print(string.format(_("no new groups among the %d photos compared"), n))
  else
    -- a new search from within a group keeps the way back to the collection before it
    check_filter()
    if not filtered then origin = dt.gui.libs.collect.filter() end
    groups = found
    show(1)
  end
end

-- Unrejected photos of all folders; only the RAW of a RAW+JPG pair. Reading dt.database takes minutes.
local CANDIDATES = [[
select distinct f.folder || '/' || i.filename || char(9) || '0' from images i join film_rolls f on f.id = i.film_id
where i.flags & 8 = 0 and (%s = '' or substr(f.folder || '/', 1, length(%s) + 1) = %s || '/')
and not (lower(i.filename) like '%%.jp%%g' and exists (
select 1 from images r where r.film_id = i.film_id and r.filename not like '%%.jp%%g'
and substr(r.filename, 1, length(r.filename) - 3) = substr(i.filename, 1, length(r.filename) - 3)))]]

local function library_file()
  local name = dt.preferences.read("darktable", "database", "string")
  if not name or name == "" then name = "library.db" end
  return name:sub(1, 1) == "/" and name or CONFIG .. "/" .. name
end

local function like_this()
  local img = dt.gui.selection()[1] or dt.gui.hovered
  if not img then dt.print(_("select a photo first")); return end
  local photo, before = img.path .. "/" .. img.filename, info.text
  local rules, text = run(_("more like this"), function(job)
    local input = os.tmpname()
    local folder = "'" .. root():gsub("'", "''") .. "'"
    dt.control.execute(string.format("/usr/bin/sqlite3 -readonly -cmd '.timeout 5000' %s %s > %s",
      quote(library_file()), quote(CANDIDATES:format(folder, folder, folder)), quote(input)))
    local paths, listed = {}, false
    for line in io.lines(input) do
      paths[#paths + 1] = line:match("^[^\t]*")
      listed = listed or paths[#paths] == photo
    end
    if #paths == 0 then error(_("no photos to compare; check the photo folder in the panel"), 0) end
    if not listed then  -- a rejected photo or the JPG of a pair can be searched for too
      paths[#paths + 1] = photo
      local f = assert(io.open(input, "a")); f:write(photo, "\t0\n"); f:close()
    end
    local lines = compare(job, input, #paths, value(like_threshold), photo)
    if #lines == 0 then return false end
    local list, by_folder = {}, {}
    local function add(path)
      local folder_name, name = path:match("^(.*)/([^/]*)$")
      local g = by_folder[folder_name]
      if not g then g = { folder = folder_name, files = {} }; by_folder[folder_name] = g; list[#list + 1] = g end
      g.files[#g.files + 1] = name
    end
    add(photo)
    for _, line in ipairs(lines) do add(paths[tonumber(line:match("^%d+"))]) end
    local r, note = photo_rules(list)
    return r, string.format(_("%d photos like %s\nin %d folder(s)"), #lines, img.filename, #list) .. note
  end)
  if rules == false then dt.print(_("no similar photos found")) end
  if not rules then return end
  check_filter()
  if not like_origin then like_origin, like_label, in_group = dt.gui.libs.collect.filter(), before, filtered end
  set_filter(rules)
  dt.gui.selection {}
  info.text = text
  filtered = true
  update_buttons()
end

local function next_group()
  if busy then return end
  mark_seen(groups[pos])
  if #groups > 0 and pos == #groups then dt.print(_("that was the last group")); return end
  show(pos + 1)
end

local function previous_group()
  if not busy then show(pos - 1) end
end

local function back()
  if like_origin then
    set_filter(like_origin)
    info.text, like_origin = like_label, nil
    filtered = in_group
    if not in_group then show_help() end
  elseif origin then
    dt.gui.libs.collect.filter(origin)
    show_help()
    filtered, origin = false, nil
  end
  update_buttons()
end

local function set_folder(path)
  dt.preferences.write(MODULE, "folder", "string", path)
  if not busy then show_help() end
end

local function button(text, action, tooltip)
  return dt.new_widget("button") { label = text, clicked_callback = action, tooltip = tooltip }
end

local function row(...)
  return dt.new_widget("box") { orientation = "horizontal", ... }
end

local function register_shortcuts()
  dt.register_event(MODULE .. "_next", "shortcut", next_group, _("similarity search: next group"))
  dt.register_event(MODULE .. "_previous", "shortcut", previous_group, _("similarity search: previous group"))
  dt.register_event(MODULE .. "_like", "shortcut", like_this, _("similarity search: more like this"))
end
local function build()
  info = dt.new_widget("text_view") { editable = false }  -- unlike a label, it wraps and is left-aligned
  show_help()
  threshold = setting("threshold", "float", 0.3, _("find similar: difference"),
    _("largest difference within a group: 0.2 = nearly identical, 0.3 = same scene"), 0.05, 1, 2)
  minutes = setting("minutes", "integer", 10, _("find similar: minutes"),
    _("longest time between the first and the last photo of a group"), 1, 120, 0)
  like_threshold = setting("like_threshold", "float", 0.6, _("more like this: difference"),
    _("higher values show photos that are less similar"), 0.05, 1.5, 2)

  buttons.find = button(_("find similar"), find_similar, _("group the photos shown that look alike"))
  buttons.like = button(_("more like this"), like_this, _("show the photos of the library that look most like the selected one"))
  buttons.previous = button("◀ " .. _("previous"), previous_group, _("previous group"))
  buttons.next = button(_("next") .. " ▶", next_group, _("next group; the current group is not shown again in later searches"))
  buttons.back = button(_("back to all photos"), back)

  local chooser = dt.new_widget("file_chooser_button") { title = _("choose your photo folder"), is_directory = true,
    value = root() == "" and "/" or root(), tooltip = _("only photos below this folder are compared"),
    changed_callback = function(self) if self.value then set_folder(self.value) end end }
  local settings = dt.new_widget("box") { orientation = "vertical",
    dt.new_widget("label") { label = _("photo folder"), halign = "start" },
    chooser,
    button(_("use whole library"), function() chooser.value = "/"; set_folder("/") end),
    threshold.slider, minutes.slider, like_threshold.slider }

  local toggle
  local function open_settings(open)
    settings.visible = open
    toggle.label = (open and "▾ " or "▸ ") .. _("settings")
  end
  toggle = button("", function()
    save_settings()
    open_settings(not settings.visible)
  end)
  toggle.halign = "start"

  dt.register_lib(MODULE, _("similarity search"), true, false,
    { [dt.gui.views.lighttable] = { "DT_UI_CONTAINER_PANEL_RIGHT_CENTER", 100 } },
    dt.new_widget("box") { orientation = "vertical", info,
      row(buttons.find, buttons.like),
      row(buttons.previous, buttons.next),
      buttons.back, toggle, settings })
  update_buttons()
  -- open until a folder was chosen, which leads new users to that choice
  open_settings((dt.preferences.read(MODULE, "folder", "string") or "") == "")
  register_shortcuts()
end

-- While darktable starts, Lua creates widgets on a second thread at the same time as darktable builds its window,
-- which can crash it (seen with the folder button). So wait for the first view, then until the main loop runs.
-- ponytail: Lua cannot ask whether the main loop runs, hence the fixed 2 s
local wanted, built = true, false
if dt.configuration.has_gui then
  dt.control.dispatch(function()
    while not dt.gui.current_view() do dt.control.sleep(200) end
    dt.control.sleep(2000)
    if wanted then build(); built = true end
  end)
end

-- darktable cannot remove a panel, script manager hides and shows it instead
script_data.destroy_method = "hide"
script_data.destroy = function()
  wanted = false
  if not built then return end
  dt.gui.libs[MODULE].visible = false
  for _, name in ipairs { "_next", "_previous", "_like" } do dt.destroy_event(MODULE .. name, "shortcut") end
end
script_data.restart = function()
  wanted = true
  if not built then build(); built = true; return end
  dt.gui.libs[MODULE].visible = true
  register_shortcuts()
end
-- for other scripts, e.g. to share one key with another panel
script_data.next_group, script_data.previous_group = next_group, previous_group
script_data.show = function() if built then dt.gui.libs[MODULE].visible = true end end

return script_data
