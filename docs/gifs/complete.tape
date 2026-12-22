# Tab reads the project: zig steps from build.zig, compose services, branches.
Output assets/gifs/complete.gif
Source docs/gifs/common.tape
Set Height 194
# Here the menu says more than the last screen.
Set LoopOffset 14%

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "zig build " Sleep 300ms Tab Sleep 1800ms
Tab Sleep 500ms Tab Sleep 900ms Enter Sleep 500ms
Ctrl+U Sleep 400ms
Type "docker compose logs " Sleep 300ms Tab Sleep 1800ms Escape Sleep 200ms
Ctrl+U Sleep 400ms
Type "git commit --a" Sleep 300ms Tab Sleep 2200ms Escape Sleep 200ms
Ctrl+U Sleep 400ms
Type "ls /u/lo/b" Sleep 700ms Tab Sleep 2200ms
