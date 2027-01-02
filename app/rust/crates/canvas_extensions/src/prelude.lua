local register, encode = ...
local yield, resume, raw_setmetatable = coroutine.yield, coroutine.resume, setmetatable
local raw_sort, raw_concat, integer = table.sort, table.concat, math.type
local raw_pcall, raise, kind, raw_get, repeat_text = pcall, error, type, rawget, string.rep
local most_joined = 1000000

local kept = {
  "_G", "_VERSION", "assert", "error", "getmetatable", "ipairs", "math", "next", "pairs", "pcall", "rawequal",
  "rawget", "rawlen", "rawset", "select", "setmetatable", "string", "table", "tonumber", "tostring", "type", "utf8",
}
local kept_text = { "byte", "char", "format", "len", "lower", "rep", "reverse", "sub", "upper" }

local function keep(from, names)
  local wanted = {}
  for _, name in ipairs(names) do wanted[name] = true end
  for name in pairs(from) do
    if not wanted[name] then from[name] = nil end
  end
end

keep(_G, kept)
keep(string, kept_text)
getmetatable("").__metatable = false

local function checked(ok, ...)
  if not ok and (...) == "not enough memory" then raise("not enough memory", 0) end
  return ok, ...
end

function pcall(...)
  return checked(raw_pcall(...))
end

function string.rep(text, count, separator)
  if text == "" and (separator == nil or separator == "") then return "" end
  return repeat_text(text, count, separator)
end

function setmetatable(value, meta)
  if kind(meta) == "table" and raw_get(meta, "__gc") ~= nil then
    raise("finalizers are not available", 2)
  end
  return raw_setmetatable(value, meta)
end

function table.sort(list, less)
  raw_sort(list, less or function(a, b) return a < b end)
end

function table.concat(list, between, first, last)
  first, last = first or 1, last or #list
  if integer(first) ~= "integer" or integer(last) ~= "integer" or first < -most_joined or last > most_joined or last - first >= most_joined then raise("too many values to join", 2) end
  return raw_concat(list, between, first, last)
end

function table.insert(list, ...)
  local given, last = select("#", ...), #list + 1
  if given == 1 then
    list[last] = (...)
    return
  end
  local at, value = ...
  if given ~= 2 then error("wrong number of arguments to 'insert'", 2) end
  if integer(at) ~= "integer" or at < 1 or at > last then error("position out of bounds", 2) end
  for i = last, at + 1, -1 do list[i] = list[i - 1] end
  list[at] = value
end

function table.remove(list, at)
  local size = #list
  at = at or size
  if integer(at) ~= "integer" or at ~= size and (at < 1 or at > size + 1) then error("position out of bounds", 2) end
  local value = list[at]
  for i = at, size - 1 do list[i] = list[i + 1] end
  list[math.max(at, size)] = nil
  return value
end

function table.move(from, first, last, at, to)
  to = to or from
  if at > last or at <= first or to ~= from then
    for i = 0, last - first do to[at + i] = from[first + i] end
  else
    for i = last - first, 0, -1 do to[at + i] = from[first + i] end
  end
  return to
end

local function contribution(kind)
  return function(...)
    local problem = register(kind, ...)
    if problem then raise(problem, 2) end
  end
end

local function ask(operation, input)
  local text, problem = encode(operation, input)
  if problem then raise(problem, 3) end
  return yield(operation, text)
end

local function group(name)
  return setmetatable({}, {
    __index = function(_, operation)
      return function(input)
        local status, value, problem = ask(name .. "." .. tostring(operation), input)
        return status, value, problem
      end
    end,
  })
end

canvelis = {
  api = 1,
  command = contribution("command"),
  panel = contribution("panel"),
  on = contribution("on"),
  default = contribution("default"),
  request = function(operation, input)
    local status, value, problem = ask(operation, input)
    return status, value, problem
  end,
  map = group("map"),
  preference = group("preference"),
  notice = group("notice"),
}

return function(thread, ...)
  local ok, operation, input = resume(thread, ...)
  if not ok then
    if kind(operation) ~= "string" then raise("invalid error value", 0) end
    raise(operation, 0)
  end
  return operation, input
end
