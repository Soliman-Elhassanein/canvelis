-- PDF Snippet package (KISS demo).
-- Turns the current PDF text selection into a one-page raster PDF embed on the
-- canvas, and keeps per-canvas provenance records in document storage so a
-- snippet can reveal its source region. All PDF rendering, file writing, and
-- embed creation happen asynchronously through host requests.

local SNIPPETS_KEY = "snippets"
local DEFAULT_INSTRUCTIONS =
  "Select text in a PDF, then press Make snippet. Snippets are saved per canvas."

local status = "Ready."
local busy = false

local function toast(msg)
  pcall(canvelis.ui.toast, msg)
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Truncate on a byte budget without leaving a split UTF-8 sequence at the end.
local function truncate_utf8(s, max_bytes)
  if #s <= max_bytes then
    return s
  end
  local i = 1
  local last = 0
  while i <= #s do
    local b = s:byte(i)
    local len = 1
    if b >= 0xF0 then
      len = 4
    elseif b >= 0xE0 then
      len = 3
    elseif b >= 0xC0 then
      len = 2
    end
    if i + len - 1 > max_bytes or i + len - 1 > #s then
      break
    end
    last = i + len - 1
    i = i + len
  end
  if last == 0 then
    last = max_bytes
    while last > 0 and s:byte(last) >= 0x80 do
      last = last - 1
    end
  end
  return s:sub(1, last)
end

local function title_from_text(text)
  local flat = trim((text:gsub("%s+", " ")))
  if flat == "" then
    return "Snippet"
  end
  local out = truncate_utf8(flat, 40)
  if #out < #flat then
    out = out .. "..."
  end
  return out
end

local function stem_from_text(text)
  local flat = trim((text:gsub("%s+", " ")))
  local stem = truncate_utf8(flat, 32)
  stem = stem:lower():gsub("[^a-z0-9]+", "-")
  stem = stem:gsub("^%-+", ""):gsub("%-+$", "")
  if #stem > 32 then
    stem = stem:sub(1, 32):gsub("%-+$", "")
  end
  if stem == "" then
    return "snippet"
  end
  return stem
end

local function read_snippets()
  local ok, val = pcall(canvelis.storage.document.get, SNIPPETS_KEY)
  if not ok or type(val) ~= "table" then
    return {}
  end
  local out = {}
  for _, s in ipairs(val) do
    if type(s) == "table" and s.embed ~= nil then
      out[#out + 1] = s
    end
  end
  return out
end

local function append_snippet(snippet)
  local ok, val = pcall(canvelis.storage.document.get, SNIPPETS_KEY)
  if not ok then
    return false, "could not read snippet list"
  end
  local list = {}
  if type(val) == "table" then
    for _, s in ipairs(val) do
      if type(s) == "table" then
        list[#list + 1] = s
      end
    end
  end
  list[#list + 1] = snippet
  local saved, err = pcall(canvelis.storage.document.set, SNIPPETS_KEY, list)
  if not saved then
    return false, err
  end
  return true
end

local function rect_coords(r)
  if type(r) ~= "table" then
    return nil
  end
  local x0 = tonumber(r.x0 or r[1])
  local y0 = tonumber(r.y0 or r[2])
  local x1 = tonumber(r.x1 or r[3])
  local y1 = tonumber(r.y1 or r[4])
  if not (x0 and y0 and x1 and y1) then
    return nil
  end
  if x0 > x1 then
    x0, x1 = x1, x0
  end
  if y0 > y1 then
    y0, y1 = y1, y0
  end
  return x0, y0, x1, y1
end

local function union_bbox(rects)
  local minx, miny, maxx, maxy
  local count = 0
  for _, r in ipairs(rects) do
    local x0, y0, x1, y1 = rect_coords(r)
    if x0 then
      if minx == nil or x0 < minx then
        minx = x0
      end
      if miny == nil or y0 < miny then
        miny = y0
      end
      if maxx == nil or x1 > maxx then
        maxx = x1
      end
      if maxy == nil or y1 > maxy then
        maxy = y1
      end
      count = count + 1
    end
  end
  if count == 0 then
    return nil
  end
  local pad = 0.005
  minx = math.max(0, minx - pad)
  miny = math.max(0, miny - pad)
  maxx = math.min(1, maxx + pad)
  maxy = math.min(1, maxy + pad)
  if maxx <= minx or maxy <= miny then
    return nil
  end
  return { x0 = minx, y0 = miny, x1 = maxx, y1 = maxy }
end

local function error_detail(res)
  if type(res) == "table" then
    if res.error ~= nil and res.error ~= false then
      return tostring(res.error)
    end
  elseif type(res) == "string" and res ~= "" then
    return res
  end
  return nil
end

local function make_snippet()
  if busy then
    toast("Already making a snippet.")
    return
  end

  local called, sel = pcall(canvelis.surfaces.selection, "pdf")
  if not called or type(sel) ~= "table" or type(sel.pages) ~= "table" or #sel.pages == 0 then
    status = "No PDF text is selected."
    toast("Select text inside a PDF first.")
    return
  end

  if #sel.pages > 1 then
    status = "Selection spans multiple PDF pages."
    toast("Select text on one PDF page at a time.")
    return
  end

  local p = sel.pages[1]
  if type(p) ~= "table" then
    status = "Selection has no page data."
    toast("Select text inside a PDF first.")
    return
  end

  local text = type(p.text) == "string" and trim(p.text) or ""
  if text == "" then
    status = "Selected text is empty."
    toast("Select text inside a PDF first.")
    return
  end

  local rects = type(p.rects) == "table" and p.rects or nil
  if not rects or #rects == 0 then
    status = "Selected text has no bounds."
    toast("Selected text has no bounds on the page.")
    return
  end

  local box = union_bbox(rects)
  if not box then
    status = "Selected text bounds are empty."
    toast("Could not compute selection bounds.")
    return
  end

  local source_embed = tonumber(sel.embed_id)
  local page_idx = tonumber(p.page)
  if not source_embed or not page_idx then
    status = "Selection is missing the PDF embed or page number."
    toast(status)
    return
  end

  local title = title_from_text(text)
  local stem = stem_from_text(text)
  local file_name = nil

  busy = true
  status = "Making snippet: " .. title

  local requested, request = pcall(canvelis.host.request, "pdf.region_to_pdf", {
    embed_id = source_embed,
    page = page_idx,
    box = box,
    dpi = 200,
    stem = stem,
  }, function(ok, res)
    if not ok or type(res) ~= "table" or res.file_name == nil or res.file_name == "" then
      busy = false
      local detail = error_detail(res)
      status = "Could not render snippet." .. (detail and (" " .. detail) or "")
      toast(status)
      return
    end

    file_name = tostring(res.file_name)

    local requested2, request2 = pcall(canvelis.host.request, "canvas.add_pdf", {
      file_name = file_name,
      name = title,
      pages = { first = 0, count = 1 },
    }, function(ok2, res2)
      busy = false
      if not ok2 or type(res2) ~= "table" or res2.embed_id == nil then
        local detail = error_detail(res2)
        status = "Could not add snippet embed." .. (detail and (" " .. detail) or "")
        toast(status)
        return
      end
      local new_embed = tonumber(res2.embed_id)
      if not new_embed then
        status = "Could not add snippet embed."
        toast(status)
        return
      end

      local snippet = {
        embed = new_embed,
        source = source_embed,
        page = page_idx,
        box = box,
        text = text,
        file = file_name,
      }
      local saved, save_err = append_snippet(snippet)
      if not saved then
        status = "Snippet embed added, but its record could not be saved: "
          .. tostring(save_err or "no canvas open")
        toast("Snippet added, but its record could not be saved.")
        return
      end

      status = "Snippet added. Click it to go to the source region."
      toast("Snippet added.")
    end)

    if not requested2 or request2 == nil then
      busy = false
      local why = requested2 and "request was not accepted" or tostring(request2)
      status = "Could not request snippet embed: " .. why
      toast(status)
    end
  end)

  if not requested or request == nil then
    busy = false
    local why = requested and "request was not accepted" or tostring(request)
    status = "Could not request PDF render: " .. why
    toast(status)
  end
end

local function goto_source(item_id)
  local suffix = type(item_id) == "string" and item_id:match("^goto:(.+)$") or nil
  if not suffix then
    return
  end

  local target = nil
  for _, s in ipairs(read_snippets()) do
    if tostring(s.embed) == suffix then
      target = s
      break
    end
  end
  if not target then
    status = "Snippet no longer exists in this canvas."
    toast(status)
    return
  end

  local source = tonumber(target.source)
  local page_idx = tonumber(target.page)
  if not source or not page_idx or type(target.box) ~= "table" then
    status = "Snippet is missing its source location."
    toast(status)
    return
  end

  local requested, request = pcall(canvelis.host.request, "canvas.reveal_pdf", {
    embed_id = source,
    page = page_idx,
    box = target.box,
  }, function(ok, res)
    local detail = error_detail(res)
    local failed = not ok or detail ~= nil
    if not failed and type(res) == "table" and res.ok == false then
      failed = true
    end
    if failed then
      status = "Could not reveal source." .. (detail and (" " .. detail) or "")
      toast(status)
    else
      status = "Revealed source snippet."
      toast("Revealed source.")
    end
  end)

  if not requested or request == nil then
    local why = requested and "request was not accepted" or tostring(request)
    status = "Could not request reveal: " .. why
    toast(status)
  end
end

local function render()
  local snippets = read_snippets()
  local items = {}
  for _, s in ipairs(snippets) do
    local text = type(s.text) == "string" and s.text or ""
    local detail = "from embed " .. tostring(s.source or "?") .. " · page "
      .. tostring(s.page or "?")
    items[#items + 1] = {
      id = "goto:" .. tostring(s.embed),
      title = title_from_text(text),
      detail = detail,
      badge = "go",
    }
  end

  local children = {
    {
      type = "text",
      text = DEFAULT_INSTRUCTIONS,
    },
    {
      type = "text",
      text = "Status: " .. status,
    },
    {
      type = "button",
      id = "make",
      title = "Make snippet from selected text",
    },
  }

  if #items == 0 then
    children[#children + 1] = { type = "text", text = "No snippets in this canvas yet." }
  end

  children[#children + 1] = {
    type = "list",
    id = "snippets",
    items = items,
  }

  return {
    type = "panel",
    children = children,
  }
end

local function on_event(ev)
  if type(ev) ~= "table" then
    return
  end
  if ev.type == "button" and ev.id == "make" then
    make_snippet()
    return
  end
  if ev.type == "item" and type(ev.id) == "string" and ev.id:match("^goto:") then
    goto_source(ev.id)
  end
end

canvelis.ui.panel({
  id = "pdf-snippet",
  title = "PDF Snippet",
  render = render,
  on_event = on_event,
})
