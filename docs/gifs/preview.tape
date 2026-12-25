# What the line says before Enter: an unknown command is red, a real file is
# underlined, and a pattern shows how many files it matches.
Output assets/gifs/preview.gif
Source docs/gifs/common.tape
Set Height 289
# Open on the mistake, which is the point here.
Set LoopOffset 30%

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type@90ms "gerp -c yield src/*.zg" Sleep 1500ms
Backspace 1 Sleep 200ms
Type@110ms "ig" Sleep 1500ms
Ctrl+A Sleep 300ms
Right 1 Sleep 300ms
Delete@200ms 2 Sleep 300ms
Type@200ms "re" Sleep 300ms
Ctrl+E Sleep 1500ms
Enter
Wait Sleep 2500ms
