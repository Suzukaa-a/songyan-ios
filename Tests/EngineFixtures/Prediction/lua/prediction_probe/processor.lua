-- Opens a zero-length segment after a commit, the way a predicting scheme does, and closes it on Esc.
local predictions = require("prediction_probe/table")
local ESCAPE, BACKSPACE = 0xff1b, 0xff08
local P = {}

function P.init(env)
  local context = env.engine.context
  env.dismissed = false
  env.updating = false
  env.connection = context.update_notifier:connect(function(ctx)
    if env.updating or env.dismissed or not ctx.composition:empty() or not ctx:get_option("prediction") then
      return
    end
    local last = ctx.commit_history:back()
    if not last or not predictions[last.text] then
      return
    end
    local segment = Segment(#ctx.input, #ctx.input)
    segment.tags = Set({ "prediction", "placeholder" })
    ctx.composition:push_back(segment)
    env.updating = true
    ctx.input = ctx.input -- makes the engine translate the new segment
    env.updating = false
  end)
end

function P.func(key, env)
  if key:release() then
    return 2
  end
  env.dismissed = key.keycode == ESCAPE or key.keycode == BACKSPACE
  local composition = env.engine.context.composition
  if env.dismissed and not composition:empty() and composition:back():has_tag("prediction") then
    env.engine.context:clear()
    return 1
  end
  return 2
end

function P.fini(env)
  env.connection:disconnect()
end

return P
