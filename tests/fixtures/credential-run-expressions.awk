# Scan shell bodies in workflow and action YAML without interpreting shell text.
function check_run(    rest, start, stop, expression) {
  rest = body
  while ((start = index(rest, "$" "{{")) != 0) {
    rest = substr(rest, start + 3)
    if (!(stop = index(rest, "}}"))) break
    expression = tolower(substr(rest, 1, stop - 1))
    if (expression ~ /(^|[^[:alnum:]_])secrets([[:space:]]|[.[]|$)/ ||
        expression ~ /(^|[^[:alnum:]_])github[[:space:]]*([.]token|[[][[:space:]]*["\047]token)/ ||
        (expression ~ /(^|[^[:alnum:]_])(env|steps)[[:space:]]*[.[]/ &&
         expression ~ /(token|key|password|credential|secret|capability|bearer)/)) {
      print file ":" line ": credential expression inside run" > "/dev/stderr"
      failed = 1
    }
    rest = substr(rest, stop + 2)
  }
  active = 0
  body = ""
}

FNR == 1 && active { check_run() }
{
  match($0, /^[ ]*/)
  depth = RLENGTH
  if (active && $0 !~ /^[[:space:]]*$/ && depth <= run_depth) check_run()
  if (active) {
    body = body " " $0
    next
  }
  if (match($0, /^[ ]*(-[ ]+)?(run|"run"|\047run\047):[[:space:]]*/)) {
    active = 1
    run_depth = depth
    if (substr($0, depth + 1, 1) == "-") run_depth += 2
    file = FILENAME
    line = FNR
    body = substr($0, RLENGTH + 1)
  }
}
END {
  if (active) check_run()
  exit failed
}
