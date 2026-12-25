# One GitHub `::warning` line per output detect could not evaluate (sector7#588).
# Input : annotate.jq's output. Run with jq -r.
# Output: workflow-command lines, a single line each (a nix error is many lines and holds
#         characters the command syntax reserves), naming the output and the reason.
def oneline: gsub("[\r\n]+"; " ") | gsub("%"; "") | gsub("::"; ": ") | .[0:300];
.[] | select(.unevaluated == true)
| "::warning title=unevaluated: \(.attr)::detect could not evaluate \(.attr): \((.error // "no drvPath and no outputs") | oneline). Its build job evaluates it again (nix-fast-build), so a real evaluation error fails that job."
