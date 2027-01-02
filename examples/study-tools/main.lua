canvelis.default("map.new.layout", "vertical")

canvelis.command{
  id = "journey",
  title = "Create Journey map",
  menus = {"more", "pdf"},
  shortcut = "ctrl+alt+j",
  run = function()
    local _, layout = canvelis.preference.get{key = "layout"}
    local status = canvelis.map.create{
      layout = layout,
      root = {
        heading = "Journey",
        children = {
          {heading = "Travel", children = {{heading = "Tickets"}, {heading = "Route"}}},
          {heading = "Stay", children = {{heading = "Hotel"}, {heading = "Meals"}}}
        }
      }
    }
    if status == "refused" then
      canvelis.notice.show{text = "Allow map creation in Settings to create Journey."}
    elseif status == "noRoom" then
      canvelis.notice.show{text = "No room for Journey. Close a panel or make the window larger and try again."}
    end
  end
}

canvelis.panel{
  id = "study",
  title = "Study Tools",
  controls = {
    {type = "selection"},
    {
      type = "choice", label = "Layout", preference = "layout", initial = "twoSided",
      options = {{"twoSided", "Two-sided"}, {"horizontal", "Horizontal"}, {"vertical", "Vertical"}}
    },
    {type = "button", label = "Create Journey map", command = "journey"}
  }
}
