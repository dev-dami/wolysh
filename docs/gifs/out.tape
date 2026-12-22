# 4,200 lines in, the one that matters out.
Output assets/gifs/out.gif
Source docs/gifs/common.tape
Set Height 625

Hide
Type "film" Enter
Wait
Sleep 400ms
Type "scripts/suite > test.log; clear" Enter
Sleep 3s
Show
Sleep 600ms

Type "wc -l test.log" Enter
Wait Sleep 1000ms
Type "out failures --file test.log" Sleep 400ms Enter
Wait Sleep 2200ms
Type "out budget 400 --file test.log" Sleep 400ms Enter
Wait Sleep 3000ms
