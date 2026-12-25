# Play in your browser

No build needed. The disc is read inside your browser; nothing you give
the page is uploaded.

## The pages

| Page | What it does |
|---|---|
| [Convert](https://plaught-armor.github.io/ps-recomp/) | Converts a disc's code to native code. Use the result with a `play-bin` built from the commit the page shows (see [how it works](how-it-works.md)). |
| [Play](https://plaught-armor.github.io/ps-recomp/play.html) | Plays a disc in the browser tab. |

## How a game's code runs

- A disc you pick starts at once, and is stored as it starts. That run is
  not converted first.
- **Play** on a stored disc first converts the game's code for the browser
  (wasm32) and keeps the result. **Skip** plays without converting; it is
  tried again on the next Play. A new version of the page converts again.
  A function that cannot be converted is left out, and named in the log:
  the converter starts again without it, up to 12 times.
- While a game runs, some of the code it uses is converted in the
  background.

## What the play page keeps

- The disc, settings and memory cards stay in your browser's storage for
  this site, so a disc can be played again without picking it. **Forget**
  removes it.
- The pages themselves are kept too, so a stored disc plays offline.
- Settings and memory cards are stored as the game writes them, not when it
  stops: a save is there if the tab closes right after it. Where a browser
  lacks what this needs (a file's sync access handle), the page says so and
  stores them when the game stops, as before.
- Where you were in the game is kept each minute and when you leave the
  page or switch away from it. **Continue** goes on from there. Two are
  kept, so one cut short leaves the one before. It is offered only while it
  agrees with the memory card: after a newer save in the game, start the
  game and load that save. A new version of the page cannot use the old
  one's. When a game's state cannot be kept, the page says why.
- A disc is copied only when it fits, with the progress shown; **Play
  without storing it**, or too little space, reads the file you picked
  directly, and you pick it again next time.
- The first time you open the page, it reloads once. It needs a browser
  feature that only works on an "isolated" page, and sets that up itself.

## On a phone or tablet

The play page has a page of its own for a touch screen, the
[launcher](launcher.md) itself.

- **Insert a disc** picks an image, and **Play** starts it. The disc is
  copied into the browser and made ready once, each with its progress; keep
  the page open. Later it is a case in the library. Tap a case to select it,
  tap it again or **Play** to go on from where you were, if that is kept.
  **Continue** under the cases goes on with the last one played.
- **Options** (or a long press on a case) has **Start over**, which starts
  the game anew, **Remove this disc**, and help. **Saves** shows your place
  in the game and how many saves its memory cards hold.
- The menu, another app or the lock button pauses the game, which first
  keeps your place: the browser may close the page while you are away.
- On Android, **Install** adds the page as an app, with the discs you already
  added. On an iPhone or iPad, tap Share, then **Add to Home Screen**, before
  you add discs: the app there keeps its own.
- The touch pad has every button and both sticks. A PS1 game's has the left
  stick alone, which is the d-pad then, until the game reads the DualShock's
  sticks: the right one, L3 and R3 come with that. While the game leaves it to
  you, the pad has the ANALOG button, its lamp lit with both sticks. A stick's
  middle is where your thumb lands. The pad is black for a PS2 disc and light grey for a PS1
  one. A finger slides from one button to the next, and one
  between two face buttons holds both.
- **Menu**, the red light, pauses the game: move, size, hide or
  fade the controls, the sticks' dead zone, vibration, full screen and which
  way up the screen stays (each only where the browser allows it), and Quit.
- A game controller hides the touch pad while it is connected.
- **MENU**, then **Fast forward**, hurries through what a game does not let you
  skip: up to 8 times the console's speed, silent. MENU shows two arrows
  meanwhile and brings back normal speed (F4 on a keyboard does both).
- Leaving the page pauses the game until you tap Resume. **Quit game** stores
  the settings and saves, as when a game stops.
- No sound on an iPhone? Silent mode silences web pages too. The menu can
  turn that off where the browser allows it.
- In the library a keyboard and a game controller work as in the
  [launcher](launcher.md): arrows or d-pad move, Enter or Cross plays, S or
  Triangle is Options, A or Square is Saves, Escape or Circle goes back.

## A test version

A build with `WEB_TRY=<name>` (`web/build.sh` says how) is a test version, for
a folder of its own beside the player, such as `/ps-recomp/try/`. It uses the
library above on every device and says "Test version" and its commit at the
foot. It has its own discs, saves, settings, caches and installed app: nothing
done in it changes the player's, and the other way round. Two things are the
browser's, for the whole site: the space all of it may take, and "clear site
data", which removes both. Under **Options** it can have a switch for new PS2
graphics, off to begin with.

## Reports and game data

- **Save a report** opens a new GitHub issue with the run's state filled
  in (frame rate each second, silent audio, the first errors, the end of
  the log), and saves the full report as a file. Say what went wrong at
  the top; see [Report a problem](reporting.md).
- **Send game data** opens a new, **public** GitHub issue under your
  account, with a file to drag into it. The file holds what the run saw of
  the game (addresses, counts, hashes, system calls), never the game's own
  bytes, your file names or your browser. Nothing is sent until you submit
  the issue.

## What has been tested

- Brave and Firefox on Linux, run without a visible window.
- PS2 games draw in software in the browser. Some games may be slow.
- The phone page in Chromium's touch emulation, and in WebKitGTK (Safari's
  engine) on Linux.
- Not tried: other browsers, and real phones.
- Not yet on the public page: playing over the network.
