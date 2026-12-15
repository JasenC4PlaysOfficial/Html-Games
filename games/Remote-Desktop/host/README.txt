REMOTE DESKTOP - HOST
=====================

This folder goes on the PC you want to control. The "Remote Desktop" game on the
site is the remote control; this is the part that shows your screen and moves
your mouse and keyboard.

You need Windows 10 or 11. No browser has to stay open on the PC.


FIRST TIME
----------
1. Double-click Start-Host.bat. A black window opens - that is the host.
2. It asks to download Cloudflare's tunnel program ("cloudflared", free, no
   account, about 55 MB, from Cloudflare's own page on GitHub). Type Y and
   press Enter. This is what lets you reach the PC from other networks. It is
   only asked once.
3. A page opens in your browser. Type a Host ID - a name for this PC, like
   JasensPC - and a password, then press "Save and start". Write the password
   down. You can close that page afterwards.
4. Leave the black window open. Minimising it is fine. Closing it stops
   hosting.

If you used the older version of this host: your Host ID and password are
kept, you don't have to set them again.

TO CONNECT
----------
Open the Remote Desktop game from anywhere, type the Host ID and password, and
press Connect. With more than one monitor, a "Screen 1 / Screen 2" box appears
in the toolbar - pick any monitor there. Nobody has to touch the PC.

PLAYING A GAME
--------------
In a game that turns the camera with the mouse, press "Game" in the toolbar
first. The mouse then stays inside the picture and the camera turns normally;
without it the view jumps and spins. Esc lets go of the mouse (and is also
sent to the PC, where most games open their menu). Click the picture to take
hold of the mouse again. Press "Game" once more to turn it off for ordinary
desktop use. The "Keys" button has F5, F11 and other keys a device may lack.

USING YOUR MICROPHONE ON THE PC
-------------------------------
The microphone button in the toolbar sends the microphone of the device you
are on to the PC. The browser asks for permission the first time. On the PC
your voice arrives as the microphone "CABLE Output (VB-Audio Virtual Cable)":
choose that as the microphone in the app or game you talk in (or make it the
default recording device in Windows' sound settings).
The button only appears when the PC has a virtual sound cable installed -
VB-CABLE (free, from vb-audio.com), Virtual Audio Cable or VoiceMeeter - and
"View only" is off. Windows gives a program no other way to act as a
microphone. A camera is not sent.

ADMINISTRATOR PROMPTS
---------------------
When a program asks "Do you want to allow this app to make changes to your
device?", Windows normally dims the screen and puts the question on a
separate, protected screen. Nothing else on the PC can be used until it is
answered, and the host can't copy that screen, so the picture stops.
Show-Admin-Prompts.bat makes Windows show these questions as a normal window
instead. Then you can see them from here, and the rest of the PC stays usable
while one waits. Run it once, AT THE PC: it asks Windows for permission, and
that question still comes up on the protected screen.
The answer still has to be given at the PC. Windows lets no ordinary program
press Yes or No on these questions, not even one running as administrator.
The game tells you when one is waiting.
The protected screen guards against a harmful program that is already on the
PC faking or interfering with the question. Undo-Show-Admin-Prompts.bat puts
it back.

IF IT WON'T CONNECT FROM SOME NETWORK
-------------------------------------
The connection is ordinary secure web traffic (https), which gets through most
networks. A network can still block the two services this uses:
  * "0.peerjs.com" - a public directory the game asks "where is the PC called
    JasensPC right now?". If that is blocked, the game says so. Open
    "Connect by address" on the connect screen and type the PC's address. You
    find the address in the host page on the PC (Open-Host-Page.bat). It
    changes every time the host starts, so note it down after starting.
    The game also remembers the last address that worked on each device.
  * "trycloudflare.com" - where the PC's address lives. If that is blocked,
    this can't connect from that network.


PASTE AND FILES
---------------
* Press Ctrl+V while connected (or the Paste button) and a small box asks
  where to paste from:
    1  This device - the text or picture you copied on the device in your
       hands is put on the PC's clipboard and pasted there.
    2  The PC      - a normal Ctrl+V on the PC, with whatever the PC copied.
  Press 1 or 2, or click one. Ctrl+V a second time also means "the PC".
* "Send file" in the toolbar sends files to the PC's desktop. You can also
  drag files onto the picture, or copy files and press Ctrl+V, then 3.
  Up to 2 GB each. A file never replaces one with the same name - it is
  saved as "name (2)" instead. Folders have to be zipped first.
* Both are switched off while "View only" is ticked on the PC.


THE FILES
---------
Start-Host.bat             Starts the host.
Open-Host-Page.bat         Opens the host's page: change the Host ID or
                           password, tick "View only", see who is connected,
                           copy the PC's address. The host must be running.
Add-To-Startup.bat         Makes the host start every time you sign in to
                           Windows, so it survives a restart. Run
                           Start-Host.bat once first.
Remove-From-Startup.bat    Undoes that.
Show-Admin-Prompts.bat     Shows administrator prompts as a normal window, so
                           you can see them from here. Run it at the PC.
Undo-Show-Admin-Prompts.bat
                           Undoes that.
RemoteDesktopHost.ps1      The host itself. The .bat files run it.


GOOD TO KNOW
------------
* The PC must be on, awake, signed in and NOT locked. The host stops the PC
  from going to sleep while it runs, but it can't show or get past the Windows
  lock screen, can't answer a "Do you want to allow this app..." (UAC) prompt
  (see ADMINISTRATOR PROMPTS), and it can't type into programs that were
  started as administrator.
* After a restart Windows waits at the sign-in screen, so the host only comes
  back once someone signs in (unless Windows is set to sign in automatically),
  and only if you ran Add-To-Startup.bat.
* Nothing is captured while nobody is connected.
* Only one device can be connected at a time. A new one replaces the old one.
* Sound: whatever the PC plays is sent too, a fraction of a second behind.
  The speaker button in the toolbar turns it on and off, and the settings
  button has a volume slider. Browsers only start sound after a click or a
  key press on the page, so click the picture once if you hear nothing.
  When the connection stumbles, the sound pauses for a moment and then
  catches up; it should never stutter or fall further and further behind.
  The PC keeps playing through its own speakers as well - turn its speakers
  down if that bothers someone at home. Don't connect from the PC itself
  with sound on: it would hear its own echo.
* The picture is sent as smooth video, the same kind streaming sites use,
  made by the PC's graphics card: roughly 40 to 60 pictures a second,
  depending on the PC and on what else its graphics card is doing. When
  nothing moves, the picture sharpens to full detail within a moment.
  "Smooth video" in the toolbar's settings button has three choices:
    On             The graphics card makes the video. Easy on the PC.
    On, quickest   The PC's processor makes it instead. A little quicker
                   to respond, but it works the processor a lot harder -
                   not a good idea while a game runs on the PC.
    Off            Still pictures of the parts of the screen that changed,
                   as older versions sent. Sharp, but not smooth.
  Still pictures are also used by themselves when video isn't possible: a
  browser too old to play it, the Windows lock screen, or a PC without a
  video encoder. The host window says why when that happens.
* It is still not the same as sitting at the PC. The video goes through
  Cloudflare as ordinary web traffic, so a fast game will feel a little
  behind, more so on a slow or far-away connection.
* "Picture" in the settings button trades sharpness for speed. "Automatic"
  uses as much as the connection carries and backs off when it struggles.
  With video off, only "Low" and "Lowest" send a half-size (softer) picture.
* Some full-screen games and protected video show as a black picture.
* Closing the host window stops everything, the tunnel too. If the host
  ends any other way (it crashes, or its process is ended), the tunnel
  program (cloudflared) is left running, and the host carries on with it the
  next time it starts. That keeps the PC's address the same, so devices can
  reconnect straight away instead of waiting for a new address.
* Settings are kept in %LOCALAPPDATA%\RemoteDesktopHost, together with the
  tunnel program.


SAFETY
------
* Anyone with BOTH the Host ID and the password can see and control this PC,
  and put files on its desktop.
  A simple Host ID is easy to guess, so the password is what protects you.
  Use a long one ("Suggest" makes a good one) and don't share it.
* Both sides prove they know the password before anything is shown, and five
  wrong passwords in a row lock sign-in for a while (up to 15 minutes).
* Everything between the game and this PC is encrypted with a key made from
  your password, on top of https. Cloudflare carries the traffic but cannot
  read it or change it.
* The PC's address on its own lets nobody in: the Host ID and password are
  still needed. The tunnel only reaches the host's sign-in door - not the
  settings page, and nothing else on the PC or your network.
* Your password is not stored anywhere. A scrambled version is kept on this PC
  in %LOCALAPPDATA%\RemoteDesktopHost. Delete that folder to reset everything.
* Tick "View only" in the host page to let someone watch without control.
* Files you send are marked the way downloads are, so Windows still shows
  its usual warning before running a program that arrived this way.
* The host only listens on this PC itself (127.0.0.1) and opens no ports on
  your router. The tunnel program is only kept if Windows confirms it is
  signed by Cloudflare.
