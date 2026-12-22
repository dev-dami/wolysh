# Shared look for every recording. The colours are the sheep's: black, wool
# white, and one muted hue for each thing the highlighter distinguishes.
Set Shell bash
Set FontFamily "JetBrains Mono"
Set FontSize 20
Set LineHeight 1.25
Set Width 1000
Set Height 420
Set Padding 26
# A hairline frame, so the edge shows on a light page and on a dark one.
Set Margin 2
Set MarginFill "#45454f"
Set Framerate 25
# vhs drops frames while the terminal redraws; this brings the pace back.
Set PlaybackSpeed 0.8
Set TypingSpeed 55ms
Set CursorBlink false
# Open on the finished screen, so a paused or loading GIF still shows something.
Set LoopOffset 90%
Set WaitTimeout 60s
Set WaitPattern /❯ *$/
Set Theme { "name": "wolysh", "black": "#1b1b1f", "red": "#ff7b86", "green": "#8fd6a0", "yellow": "#f2cf84", "blue": "#8fb4ff", "magenta": "#dba8e8", "cyan": "#86cfe0", "white": "#ece9e2", "brightBlack": "#83838f", "brightRed": "#ff9aa2", "brightGreen": "#a9e6b7", "brightYellow": "#ffe0a0", "brightBlue": "#adc8ff", "brightMagenta": "#e8c2f1", "brightCyan": "#a6e0ee", "brightWhite": "#ffffff", "background": "#151518", "foreground": "#ece9e2", "selection": "#3a3a42", "cursor": "#ece9e2" }
