-- Smoke test package for the Canvelis extension host.
-- This is a plumbing check, not a product feature: it exercises package
-- storage, a declarative panel, a command, a key binding, and a toast.

local COUNT_KEY = "count"
local LAST_KEY = "last"

local function read_state()
  local stored_count = canvelis.storage.package.get(COUNT_KEY)
  local count = tonumber(stored_count or "0") or 0
  local stored_last = canvelis.storage.package.get(LAST_KEY)
  local last = "none"
  if stored_last ~= nil and stored_last ~= "" then
    last = tostring(stored_last)
  end
  return count, last
end

local count, last = read_state()

local function save_state()
  -- Simple string values keep the package independent of host value encoding.
  canvelis.storage.package.set(COUNT_KEY, tostring(count))
  canvelis.storage.package.set(LAST_KEY, last)
end

local function bump(source)
  count = count + 1
  save_state()
  pcall(canvelis.ui.toast, "Smoke (" .. source .. "): count = " .. tostring(count))
end

local function render()
  return {
    type = "panel",
    children = {
      {
        type = "text",
        text = "Extension system smoke test. This panel only checks the plumbing.",
      },
      {
        type = "text",
        text = "Count: " .. tostring(count) .. "   Last action: " .. last,
      },
      {
        type = "button",
        id = "inc",
        title = "Increment",
      },
      {
        type = "list",
        id = "items",
        items = {
          {
            id = "alpha",
            title = "Alpha",
            detail = "Static list item for testing list clicks",
            badge = "item",
          },
          {
            id = "beta",
            title = "Beta",
            detail = "Second static list item",
            badge = "item",
          },
        },
      },
    },
  }
end

local function on_event(ev)
  if type(ev) ~= "table" then
    return
  end
  if ev.type == "button" and ev.id == "inc" then
    last = "increment button"
    bump("button")
  elseif ev.type == "item" then
    last = "item " .. tostring(ev.id or "unknown")
    bump("item")
  end
end

canvelis.ui.panel({
  id = "smoke",
  title = "Smoke",
  render = render,
  on_event = on_event,
})

canvelis.commands.register("smoke.increment", "Smoke: increment count", function()
  last = "command smoke.increment"
  bump("command")
end)

canvelis.keys.bind("x", function()
  last = "key x"
  bump("key")
end)
