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
- While a game runs, some of the code it uses is converted in the
  background.

## What the play page keeps

- The disc, settings and memory cards stay in your browser's storage for
  this site, so a disc can be played again without picking it. **Forget**
  removes it.
- The pages themselves are kept too, so a stored disc plays offline.
- Settings and memory cards are written back **when the game stops**.
  Closing the tab while a game runs loses what changed in that session.
- The first time you open the page, it reloads once. It needs a browser
  feature that only works on an "isolated" page, and sets that up itself.

## On a phone or tablet

The play page has a page of its own for a touch screen.

- **Add a disc**, then **Play**. The disc is copied into the browser and made
  ready once, each with its progress; keep the page open. Later it is a tile
  on the start screen, and **Continue** starts the last one played.
- On Android, **Install** adds the page as an app, with the discs you already
  added. On an iPhone or iPad, tap Share, then **Add to Home Screen**, before
  you add discs: the app there keeps its own.
- The touch pad has every button and both sticks. A stick's middle is where
  your thumb lands. The face buttons are T, C, X and S (Triangle, Circle,
  Cross, Square). A finger slides from one button to the next, and one
  between two face buttons holds both.
- The three dots open the menu, which pauses the game: move, size, hide or
  fade the controls, the sticks' dead zone, vibration, full screen and which
  way up the screen stays (each only where the browser allows it), and Quit.
- A game controller hides the touch pad while it is connected.
- Leaving the page pauses the game until you tap Resume. **Quit game** stores
  the settings and saves, as when a game stops.
- No sound on an iPhone? Silent mode silences web pages too. The menu can
  turn that off where the browser allows it.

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
