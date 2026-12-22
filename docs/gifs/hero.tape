# The first ten seconds: a suggestion, a menu, a failure with a next step,
# and a loop that reads like one.
Output assets/gifs/hero.gif
Source docs/gifs/common.tape
Set Height 684

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type "zig bu" Sleep 900ms
Right Sleep 500ms Enter
Wait Sleep 1200ms

Type "git switch " Sleep 300ms Tab Sleep 900ms
Tab Sleep 350ms Tab Sleep 700ms Enter Sleep 400ms Enter
Wait Sleep 900ms

Type "cd srcc" Sleep 300ms Enter
Wait Sleep 1500ms

Type "for file in src/*.zig {" Enter Sleep 200ms
Type "let name = basename(file)" Enter Sleep 200ms
Type 'print "baa, $name"' Enter Sleep 200ms
Type "}" Sleep 500ms Enter
Wait Sleep 2500ms
