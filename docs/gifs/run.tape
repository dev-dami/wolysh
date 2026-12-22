# A background run outlives the shell that started it.
Output assets/gifs/run.gif
Source docs/gifs/common.tape
Set Height 389

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "wsh run -d --name suite -- scripts/suite" Sleep 400ms Enter
Wait Sleep 400ms
Type "wsh run status" Sleep 200ms Enter
Wait Sleep 900ms
Type "wsh run wait suite" Sleep 300ms Enter
Wait Sleep 700ms
Type "wsh run logs suite --failures" Sleep 300ms Enter
Wait Sleep 3000ms
