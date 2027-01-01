local predictions = require("prediction_probe/table")

return function(_, segment, env)
  if not segment:has_tag("prediction") then
    return
  end
  local last = env.engine.context.commit_history:back()
  local text = last and predictions[last.text]
  if text then
    yield(Candidate("prediction", segment.start, segment._end, text, ""))
  end
end
