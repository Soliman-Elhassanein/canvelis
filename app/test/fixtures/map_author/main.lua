canvelis.command{
  id = "practice",
  title = "Plan practice sessions",
  menus = {"more"},
  run = function()
    local sessions = {}
    for day = 1, 3 do
      sessions[day] = {
        heading = "Day " .. day,
        children = {{heading = "Warm up"}, {heading = "Exercise " .. day}}
      }
    end
    local status = canvelis.map.create{
      layout = "horizontal",
      root = {heading = "Practice", children = sessions}
    }
    if status == "refused" then
      canvelis.notice.show{text = "Allow map creation in Settings to plan practice sessions."}
    elseif status == "noRoom" then
      canvelis.notice.show{text = "Close a panel to make room for the practice plan."}
    end
  end
}

canvelis.panel{
  id = "planner",
  title = "Practice Planner",
  controls = {
    {type = "button", label = "Plan practice sessions", command = "practice"}
  }
}
