NerdyTeK Audio (beta)
A small, clean volume mixer for Windows. Made by TeK / NerdyTeK.

THIS APP IS NOT FINISHED. It is a first version and it can have errors.
If something goes wrong: Settings > Report a problem (see "If something goes wrong").


WHAT IT IS
  - The Windows volume mixer, made small and easy.
  - A small bar that floats on top of your game or stream with your main volume, your mic, and a tile
    for each app that is making sound (a game, a browser, a voice chat, a music player).
  - A big window, one click away, with every app and every speaker, headset and microphone.
  - It works with any sound hardware. Nothing special is needed.
  - It wears the same look as NerdyTeK Music if you use that too, and can sit right under the Music bar.

WHAT YOU NEED
  - Windows 10 or 11. That is all.


IS IT SAFE FOR MY SOUND?
  - It only ever changes two things: a volume and a mute, of a device or of one app. The same things
    the Windows volume mixer changes.
  - It only changes them when YOU move a slider, scroll on a tile or press a button.
  - It never changes which device Windows uses, never touches a driver, never records or listens to
    your sound, and never goes online.
  - When it opens it remembers how every volume was. Settings > Put every volume back undoes it all.
  - Closing the app never changes your sound.


START IT
  Double-click "Start NerdyTeK Audio.cmd".
  The small bar opens. The More button on it opens the big window.


THE SMALL BAR
  Volume tile   Your main volume: the speakers or headphones Windows is using.
  Mic tile      Your microphone. The name turns red while it is muted.
  App tiles     One for each app that has a volume. Settings sets how many (0 to 6).
                An app keeps its tile until it closes. When every tile is taken and another app
                starts playing, it takes the place of the app that has been quiet the longest.

  YOUR OWN TILES (up to 5)
    On the Mixer or Devices page, press the pin at the end of any line: your speakers, a headset,
    a microphone or any app. The bar then shows only what you pinned, in the order you pinned it.
    Press a pin again to take it off. Settings > The small bar switches this on and off, shows
    your list, and has Clear my tiles. A pinned app that is closed leaves its place until it is back.

  On any tile:
    Drag the colour bar          sets the volume
    Scroll the mouse wheel       2% a notch, 5% when you spin it fast
    Click the tile               mute / unmute
    Small speaker or mic button  mute / unmute

  Grip (three lines)   drag to move the bar. Double-click the bar to open the big window.
  Link button          only shows while NerdyTeK Music is running: link or unlink the two bars.
  More                 opens the big window.
  X                    hides the bar if the big window is open; otherwise closes the app.

  The bar never takes the keyboard from your game.


ON THE TASKBAR AND BY THE CLOCK
  TeK button on the taskbar   click to open the big window, click again to put it away.
                              Right-click > Close window closes the app.
  TeK icon by the clock       click to open the big window. Right-click to mute your mic or your
                              speakers, show or hide the small bar, or close the app. Windows may
                              keep it under the little arrow there.


THE BIG WINDOW
  Mixer      Your speakers, your mic and every app: slider, percent, mute, and a green bar that shows
             how loud it is right now. The mouse wheel scrolls the page here, so a volume never moves
             by accident.
  Devices    Every speaker, headset and microphone Windows knows, each with its own volume and mute.
             "Default" marks the one Windows is using. Buttons at the bottom open the Windows pages
             for the things this app never changes.
  Settings   Help and Report a problem, Put every volume back, looks, the small bar (how many app
             tiles, open small, fade, link with NerdyTeK Music, red edge while your mic is muted),
             TeK icon by the clock, Start with Windows, Keep on top.


WITH NERDYTEK MUSIC
  Each app works on its own. Run both and the small bar docks under the Music bar and moves with it.
  Drag the bar away, or press the link button, to unlink.


IF SOMETHING GOES WRONG
  Settings > Report a problem builds one block of text with what happened. Nothing is sent by itself:
  you copy it and paste it into a new issue at
  github.com/NerdyTeK/NerdyTeK-Audio/issues (the window has a button that opens that page). Device names, app names, your user name and your PC name are not in it.
  The log is a plain text file: %APPDATA%\NerdyTeK\audio.log
  Your settings are in:          %APPDATA%\NerdyTeK\audio.json (delete it to start fresh)


REMOVING IT
  Close it (the X on the small bar, or the TeK icon by the clock > Close) and delete this folder.
  If you turned on Start with Windows, turn it off first.


Free to use and share. All rights reserved by TeK (NerdyTeK).
