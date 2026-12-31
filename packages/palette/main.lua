-- Palette package: two-scope clipboard snippets (Global and Local).
-- Global items live in package storage; Local items live in document storage
-- and are read on every render so switching canvases switches Local items.
-- Clip bytes are opaque blobs stored through the host blob API and never
-- inspected in Lua.

local SCOPE_KEY = "palette"
local LEADER_KEY = "leader"

local function toast(msg)
  pcall(canvelis.ui.toast, msg)
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_valid_leader(s)
  return type(s) == "string" and #s == 1 and s:match("^[a-z0-9]$") ~= nil
end

local function is_valid_token(s)
  return type(s) == "string" and #s > 0 and s:match("^[a-z0-9]+$") ~= nil
end

local function normalize_scope(v)
  if type(v) ~= "table" then
    return { items = {}, next_id = 1 }
  end
  local items = {}
  if type(v.items) == "table" then
    for _, it in ipairs(v.items) do
      if type(it) == "table" and it.id ~= nil then
        items[#items + 1] = {
          id = tostring(it.id),
          name = tostring(it.name or "Item"),
          key = type(it.key) == "string" and it.key or "",
        }
      end
    end
  end
  local max_id = 0
  for _, it in ipairs(items) do
    local n = tonumber(it.id)
    if n and n > max_id then
      max_id = n
    end
  end
  local next_id = tonumber(v.next_id) or (max_id + 1)
  if next_id <= max_id then
    next_id = max_id + 1
  end
  if next_id < 1 then
    next_id = 1
  end
  return { items = items, next_id = math.floor(next_id) }
end

-- Returns normalized scope metadata, or nil for Local when no document is open
-- (document reads return nil without a document).
local function read_scope(scope)
  if scope == "local" then
    local ok, val = pcall(canvelis.storage.document.get, SCOPE_KEY)
    if not ok then
      return nil
    end
    return normalize_scope(val)
  end
  local ok, val = pcall(canvelis.storage.package.get, SCOPE_KEY)
  if not ok then
    return normalize_scope(nil)
  end
  return normalize_scope(val)
end

local function write_scope(scope, data)
  if scope == "local" then
    local ok, err = pcall(canvelis.storage.document.set, SCOPE_KEY, data)
    return ok, err
  end
  local ok, err = pcall(canvelis.storage.package.set, SCOPE_KEY, data)
  return ok, err
end

local function write_blob(scope, key, blob)
  if scope == "local" then
    return pcall(canvelis.storage.document.write_blob, key, blob)
  end
  return pcall(canvelis.storage.package.write_blob, key, blob)
end

local function delete_blob(scope, key)
  if scope == "local" then
    pcall(canvelis.storage.document.delete_blob, key)
  else
    pcall(canvelis.storage.package.delete_blob, key)
  end
end

local function read_blob(scope, key)
  if scope == "local" then
    local ok, blob = pcall(canvelis.storage.document.read_blob, key)
    if not ok then
      return nil
    end
    return blob
  end
  local ok, blob = pcall(canvelis.storage.package.read_blob, key)
  if not ok then
    return nil
  end
  return blob
end

-- Default to "l" rather than "p": the app binds plain "p" to the Pen tool
-- and canvas shortcuts run before extension key bindings, so "p" would
-- never reach the palette's leader sequence (users can still type another
-- leader below, but must avoid built-in single-key shortcuts).
local leader = "l"
do
  local ok, stored = pcall(canvelis.storage.package.get, LEADER_KEY)
  if ok and is_valid_leader(stored) then
    leader = stored
  end
end

-- Panel-local UI state. Draft fields mirror the most recent input submissions
-- because button events do not carry input values.
local tab = "global"
local draft_name = ""
local draft_key = ""
local status_line = ""

-- Sequences currently bound by this package, so stale bindings can be unbound.
local bound_sequences = {}

local function scope_label(scope)
  return scope == "local" and "Local" or "Global"
end

local function find_item_in_scope(scope, item_id)
  local data = read_scope(scope)
  if not data then
    return nil
  end
  for _, it in ipairs(data.items) do
    if it.id == item_id then
      return it
    end
  end
  return nil
end

-- Local scope wins over Global when both define the same key sequence.
local function find_item_for_sequence(seq)
  for _, scope in ipairs({ "local", "global" }) do
    local data = read_scope(scope)
    if data then
      for _, it in ipairs(data.items) do
        if it.key ~= "" and (leader .. " " .. it.key) == seq then
          return scope, it
        end
      end
    end
  end
  return nil, nil
end

local function insert_item(scope, item)
  if type(item) ~= "table" then
    toast("Item not found.")
    return
  end
  local name = tostring(item.name or "item")
  local blob = read_blob(scope, "clip:" .. tostring(item.id))
  if blob == nil then
    toast("Clip data missing for " .. name .. ".")
    return
  end
  local ok, pasted = pcall(canvelis.canvas.paste_clip_here, blob)
  if ok and pasted then
    toast("Inserted " .. name .. ".")
  else
    toast("Could not insert " .. name .. ".")
  end
end

-- Reconcile bindings for the current leader and both scopes. Unchanged
-- sequences are left alone: keys.bind clears any pending key prefix in the
-- host, and render() calls this on every panel refresh (including after the
-- leader key of a chord was pressed).
local function refresh_bindings()
  local desired = {}
  for _, scope in ipairs({ "local", "global" }) do
    local data = read_scope(scope)
    if data then
      for _, it in ipairs(data.items) do
        if it.key ~= "" and is_valid_token(it.key) then
          desired[leader .. " " .. it.key] = true
        end
      end
    end
  end

  for seq, _ in pairs(bound_sequences) do
    if not desired[seq] then
      pcall(canvelis.keys.unbind, seq)
      bound_sequences[seq] = nil
    end
  end

  for seq, _ in pairs(desired) do
    if not bound_sequences[seq] then
      local ok = pcall(canvelis.keys.bind, seq, function()
        local scope, item = find_item_for_sequence(seq)
        if item then
          insert_item(scope, item)
        else
          toast("No item bound to " .. seq .. ".")
        end
      end)
      if ok then
        bound_sequences[seq] = true
      end
    end
  end
end

local function add_selection()
  local captured, blob = pcall(canvelis.canvas.capture_selection)
  if not captured or blob == nil then
    toast("Select something first.")
    return
  end

  local data = read_scope(tab) or normalize_scope(nil)
  local key = draft_key
  if key ~= "" then
    if not is_valid_token(key) then
      toast("Item key must be a lower-case a-z/0-9 token.")
      return
    end
    for _, it in ipairs(data.items) do
      if it.key == key then
        toast("Key '" .. key .. "' is already used in " .. scope_label(tab) .. ".")
        return
      end
    end
  end

  local id = tostring(data.next_id)
  local name = draft_name
  if name == "" then
    name = "Item " .. id
  end

  local blob_ok, blob_err = write_blob(tab, "clip:" .. id, blob)
  if not blob_ok then
    if tab == "local" then
      toast("Open a canvas to add Local items.")
    else
      toast("Could not save clip: " .. tostring(blob_err))
    end
    return
  end

  data.items[#data.items + 1] = { id = id, name = name, key = key }
  data.next_id = data.next_id + 1
  local saved, save_err = write_scope(tab, data)
  if not saved then
    delete_blob(tab, "clip:" .. id)
    if tab == "local" then
      toast("Open a canvas to add Local items.")
    else
      toast("Could not save palette item: " .. tostring(save_err))
    end
    return
  end

  draft_name = ""
  draft_key = ""
  status_line = "Added '" .. name .. "' to " .. scope_label(tab) .. "."
  refresh_bindings()
  toast(status_line)
end

local function render()
  refresh_bindings()

  local data = read_scope(tab) or normalize_scope(nil)
  local list_items = {}
  for _, it in ipairs(data.items) do
    local detail = scope_label(tab) .. " item"
    if it.key ~= "" and is_valid_token(it.key) then
      detail = "Key: " .. leader .. " " .. it.key
    end
    list_items[#list_items + 1] = {
      id = "insert:" .. it.id,
      title = it.name,
      detail = detail,
      badge = it.key ~= "" and it.key or "",
    }
  end

  local children = {
    {
      type = "text",
      text = "Palette — " .. scope_label(tab) .. " tab · leader: " .. leader
        .. " · items: " .. tostring(#data.items),
    },
    {
      type = "button",
      id = "tab_global",
      title = (tab == "global" and "[Global]" or "Global"),
    },
    {
      type = "button",
      id = "tab_local",
      title = (tab == "local" and "[Local]" or "Local"),
    },
    {
      type = "button",
      id = "add",
      title = "Add selection",
    },
    {
      type = "input",
      id = "leader",
      value = leader,
      placeholder = "Leader key (one a-z/0-9 character)",
    },
    {
      type = "input",
      id = "name",
      value = draft_name,
      placeholder = "Item name (default: Item N)",
    },
    {
      type = "input",
      id = "itemkey",
      value = draft_key,
      placeholder = "Optional key token (a-z/0-9, e.g. 1 or space)",
    },
    {
      type = "text",
      text = "Press Enter to submit the leader, name, and key fields before pressing Add selection. Click an item or press leader + key to insert.",
    },
  }

  if status_line ~= "" then
    children[#children + 1] = { type = "text", text = "Status: " .. status_line }
  end

  if #list_items == 0 then
    children[#children + 1] = { type = "text", text = "No items in this tab yet." }
  end

  children[#children + 1] = {
    type = "list",
    id = "items",
    items = list_items,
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

  if ev.type == "input" then
    local value = ev.value
    if type(value) ~= "string" then
      value = ""
    end
    value = trim(value)
    if ev.id == "leader" then
      if value == "" or not is_valid_leader(value) then
        toast("Leader must be one lower-case a-z/0-9 key.")
        return
      end
      leader = value
      pcall(canvelis.storage.package.set, LEADER_KEY, leader)
      status_line = "Leader set to '" .. leader .. "'."
      refresh_bindings()
    elseif ev.id == "name" then
      draft_name = value
    elseif ev.id == "itemkey" then
      if value ~= "" and not is_valid_token(value) then
        toast("Item key must be a lower-case a-z/0-9 token.")
        return
      end
      draft_key = value
    end
    return
  end

  if ev.type == "button" then
    if ev.id == "tab_global" then
      tab = "global"
      return
    elseif ev.id == "tab_local" then
      tab = "local"
      return
    elseif ev.id == "add" then
      add_selection()
      return
    end
    return
  end

  if ev.type == "item" and type(ev.id) == "string" then
    local item_id = ev.id:match("^insert:(.+)$")
    if not item_id then
      return
    end
    local item = find_item_in_scope(tab, item_id)
    if not item then
      if tab == "local" then
        toast("Item not found in the open canvas's Local items.")
      else
        toast("Item not found.")
      end
      return
    end
    insert_item(tab, item)
  end
end

canvelis.ui.panel({
  id = "palette",
  title = "Palette",
  render = render,
  on_event = on_event,
})

canvelis.commands.register("palette.add", "Palette: add selection", function()
  add_selection()
end)

-- Apply initial key bindings for persisted items.
refresh_bindings()
