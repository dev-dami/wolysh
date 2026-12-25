# Getting a line back: Alt-R after Ctrl-C, and Ctrl-R for one from history.
# The fence is changed off camera, so that there is something to commit.
Output assets/gifs/rescue.gif
Source docs/gifs/common.tape
Set Height 339

Hide
Type "git config --global user.name Dolly; git config --global user.email dolly@example.com" Enter
Type "sed -i 's/120/130/' ~/flock/src/fence.zig; film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "git commit -am 'Mend the low fence'" Sleep 700ms
Ctrl+C
Sleep 1000ms
Alt+R Sleep 1800ms
Enter
Wait Sleep 1200ms
Ctrl+R Sleep 900ms
Type@250ms "gra" Sleep 1500ms
Escape Sleep 700ms
Enter
Wait Sleep 2500ms
