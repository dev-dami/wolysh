# A named shell that keeps its directory and variables between calls.
Output assets/gifs/session.gif
Source docs/gifs/common.tape
Set Height 290

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "wsh session new work" Enter
Wait Sleep 500ms
Type "wsh session exec work -- 'cd src; let sheep = 12'" Enter
Wait Sleep 900ms
Type `wsh session exec work -- 'pwd; print "$sheep sheep"'` Sleep 400ms Enter
Wait Sleep 3000ms
