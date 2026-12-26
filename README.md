<p align="center"><img src="docs/tek.png" width="96" alt="The TeK logo"></p>

<h1 align="center">NerdyTeK Audio <sup>beta</sup></h1>

<p align="center">▶ <a href="https://youtu.be/2jPUFPE1hp8"><b>Watch the full guide to all three audio apps (5 min)</b></a></p>
<p align="center"><a href="https://youtu.be/2jPUFPE1hp8?t=113">Jump to NerdyTeK Audio</a> · <a href="https://youtu.be/GKbp9LlBJrc">33-second film</a> · <a href="https://youtube.com/shorts/WygQFlbVdt0">Short</a></p>

<p align="center">A small, clean volume mixer for Windows.<br>Your main volume, your mic and every app in a little bar on top of your game, with everything else one click away.</p>

<p align="center"><a href="../../releases/latest"><b>Download the latest release</b></a> · made by TeK</p>

<p align="center"><img src="docs/img/bar.png" width="88%" alt="The small bar: picked for you, or your own tiles"></p>

> [!WARNING]
> **This app is not finished.** It is a first public version and it can have errors. It has been tested on one PC running Windows 11. If something goes wrong, see [Found a problem?](#found-a-problem)

## What it does

It is the Windows volume mixer, made small and easy. It works with any speakers, headset or microphone: no special hardware.

- **A small bar** that floats on top of games running in Borderless or Windowed mode:
  - **Volume:** the speakers or headphones Windows is using.
  - **Mic:** your microphone. Its name turns red while it is muted.
  - **Apps:** a tile for each app that has a volume, such as a game, a browser, a voice chat or a music player.
  - On any tile: **drag the color bar** or **scroll the mouse wheel** to change the volume, **click** to mute.
- **Your own tiles, up to five.** Press the pin at the end of any line on the Mixer or Devices page and the bar shows only what you picked, in the order you picked it. It can be any device or any app.
- **A big window, one click away:**
  - **Mixer:** your speakers, your mic and every app, each with a slider, a mute button and a bar that shows how loud it is right now.
  - **Devices:** every speaker, headset and microphone Windows knows, each with its own volume and mute, and which one is the default.
  - **Settings:** looks, the small bar, and help.
- **Put every volume back:** when the app opens it remembers how every volume was. One button in Settings restores them all.
- **On the taskbar and by the clock:** its own TeK button opens and closes the big window, and a TeK icon by the clock mutes your mic or speakers from a right-click.
- **Looks:** the same ones as the other NerdyTeK apps, including one that follows [NerdyTeK Music](https://github.com/NerdyTeK/NerdyTeK-Music).
- **Pairs with NerdyTeK Music:** run both and the small bar sits right under the Music bar and moves with it. Each app works fine alone.
- **Help built in:** the **?** button shows what every button and icon does.

<p align="center"><img src="docs/img/mixer.png" width="49%" alt="The Mixer page"> <img src="docs/img/devices.png" width="49%" alt="The Devices page"></p>

<p align="center"><sub>Pictures are drawn with example devices and apps. Yours will show your own.</sub></p>

> **Have a GoXLR?** [NerdyTeK GoXLR](https://github.com/NerdyTeK/NerdyTeK-GoXLR) is the same idea built for that mixer: faders, routing, mic, effects and lights.

## What you need

- Windows 10 or 11, with the PowerShell that comes with Windows. Nothing to install.

## Start it

1. Download `NerdyTeK-Audio-….zip` from [Releases](../../releases/latest) and unzip it anywhere, for example your Desktop.
2. Double-click **Start NerdyTeK Audio.cmd**. The small bar opens. The arrows button on it opens the big window.

The full guide is in the zip as `README.txt`.

> [!IMPORTANT]
> **Run your game in Borderless Window or Windowed (Fullscreen) mode.** In exclusive Fullscreen the game draws over everything on the screen, including this bar.

## Is this safe for my sound?

Windows may warn about running a downloaded script. That's normal for any script, and this one is plain text you can open in Notepad and read. Here is everything it touches:

- **Windows sound:** the only things it can change are a volume and a mute, of one device or one app. Those are the same things the Windows volume mixer changes, and it only changes them when you move a slider, scroll on a tile or press a button.
- **What it never does:** it never changes which device Windows uses, never touches a driver, never records or listens to your sound (it only reads the same level meters Windows draws), and uses nothing exclusive.
- **The internet:** nothing. It never goes online.
- **Your files:** its settings and a log in `%APPDATA%\NerdyTeK`. If you use NerdyTeK Music, it reads that app's look and bar position from the same folder.
- **Your keyboard:** nothing. It has no hotkeys and the bar never takes the keyboard from your game.

Closing the app never changes your sound.

## Found a problem?

Open **Settings > Report a problem**. It builds one block of text: the app version, your Windows version, your settings, and the last lines of the app's log. It leaves out your Windows user name, your PC name, and the names of your devices and apps. Nothing is sent by itself: copy it and paste it into a [new issue](../../issues/new).

If the app won't open at all, the log is at `%APPDATA%\NerdyTeK\audio.log`.

## License

© 2026 TeK (NerdyTeK). All rights reserved. Free to download, use and share as the original zip; not to be sold, or republished as someone else's, without permission. See [LICENSE.txt](LICENSE.txt).

Windows is a trademark of Microsoft. This app is not made or endorsed by Microsoft.
