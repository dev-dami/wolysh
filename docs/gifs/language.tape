# The scripting language, typed at the prompt: indentation is automatic.
Output assets/gifs/language.gif
Source docs/gifs/common.tape
Set Height 454

Hide
Type "film" Enter
Wait
Sleep 400ms
Show
Sleep 600ms

Type@45ms "fn feed(pen, sheep = 1) {" Enter
Type@45ms "let bales = max(1, sheep / 4)" Enter
Type@45ms 'if bales > 2 { print "$pen: call for help"; return 1 }' Enter
Type@45ms 'print "$pen: $bales bale for $sheep sheep"' Enter
Type@45ms "}" Sleep 400ms Enter
Wait Sleep 500ms
Type "let south = 4 * 3" Enter
Wait Sleep 300ms
Type "feed east" Sleep 300ms Enter
Wait Sleep 500ms
Type "feed south $south || print 'on my way'" Sleep 500ms Enter
Wait Sleep 2800ms
