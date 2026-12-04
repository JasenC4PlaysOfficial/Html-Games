REMOTE DESKTOP - HOST
=====================

This folder goes on the PC you want to control. The "Remote Desktop" game on the
site is the remote control; this is the part that shows your screen and moves
your mouse and keyboard.

You need Windows 10 or 11 with Chrome or Edge. Nothing to install.


FIRST TIME
----------
1. Double-click Start-Host.bat. A small black window (the helper) opens, plus a
   "Remote Desktop Host" window. If you have more than one monitor, one extra
   small window per extra monitor opens minimised - leave those alone.
2. Type a Host ID - a name for this PC, like JasensPC - and a password, then
   press "Save and start". Write the password down.
3. If the window says the Host ID is already in use, someone else picked the
   same name: press "Change Host ID or password" and choose another.
4. That's it. Every monitor is shared automatically. Leave the windows open;
   minimising them is fine.

TO CONNECT
----------
Open the Remote Desktop game from anywhere, type the Host ID and password, and
press Connect. With more than one monitor, a "Screen 1 / Screen 2" box appears
in the toolbar - pick any monitor there. Nobody has to touch the PC.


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
Start-Host.bat             Starts the host. Shares every monitor by itself.
Start-Host-Manual.bat      Fallback: you pick one screen in the browser's own
                           "choose what to share" box. Only needed if the
                           normal start can't share the screen by itself.
Add-To-Startup.bat         Makes the host start every time you sign in to
                           Windows, so it survives a restart.
Remove-From-Startup.bat    Undoes that.
RemoteDesktopHost.ps1      The helper itself. The .bat files run it.

To stop hosting, close the "Remote Desktop Host" window (or the black one).
The other windows close by themselves a few seconds later.


GOOD TO KNOW
------------
* The PC must be on, awake, signed in and NOT locked. The helper stops the PC
  from going to sleep while it runs, but it can't get past the Windows lock
  screen or a "Do you want to allow this app..." (UAC) prompt, and it can't
  type into programs that were started as administrator.
* After a restart Windows waits at the sign-in screen, so the host only comes
  back once someone signs in (unless Windows is set to sign in automatically).
* Nothing is captured while nobody is connected. The picture starts when you
  connect and stops about 20 seconds after you leave.
* Only one device can be connected at a time. A new one replaces the old one.
* Sound comes with Screen 1 only.
* When the host starts you may see small coloured squares flash in the corner
  of each monitor for a second. That is how it works out which monitor is
  which, so your clicks land on the right one.
* Each monitor's window uses its own browser profile, kept in
  %LOCALAPPDATA%\RemoteDesktopHost, separate from your normal browser.


SAFETY
------
* Anyone with BOTH the Host ID and the password can see and control this PC,
  and put files on its desktop.
  A simple Host ID is easy to guess, so the password is what protects you.
  Use a long one ("Suggest" makes a good one) and don't share it.
* The picture and your key presses go straight between the two browsers,
  encrypted. Both sides prove they know the password before anything is shown,
  and five wrong passwords in a row lock sign-in for a while (up to 15 minutes).
* Your password is not stored anywhere. A scrambled version is kept on this PC
  in %LOCALAPPDATA%\RemoteDesktopHost. Delete that folder to reset everything.
* Tick "View only" in the host window to let someone watch without control.
* Files you send are marked the way downloads are, so Windows still shows
  its usual warning before running a program that arrived this way.
* The helper only listens on this PC itself (127.0.0.1). It opens no ports to
  your network or the internet.
