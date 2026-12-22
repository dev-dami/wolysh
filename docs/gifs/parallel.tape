# Three one-second jobs side by side, with a machine-readable report.
Output assets/gifs/parallel.gif
Source docs/gifs/common.tape
Set Height 389

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "time parallel --report r.jsonl 'sleep 1' 'sleep 1' 'sleep 1'" Sleep 500ms Enter
Wait Sleep 1500ms
Type "jq -c '{command, status, elapsed_ms}' r.jsonl" Sleep 300ms Enter
Wait Sleep 2800ms
