# The same Bash script under both shells.
Output assets/gifs/bash.gif
Source docs/gifs/common.tape
Set Height 784

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "cat scripts/pens.sh" Enter
Wait Sleep 2200ms
Type "bash scripts/pens.sh > bash.log" Enter
Wait Sleep 400ms
Type "wsh scripts/pens.sh | tee wsh.log" Enter
Wait Sleep 1200ms
Type "cmp bash.log wsh.log && print identical" Enter
Wait Sleep 2500ms
