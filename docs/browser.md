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
- Not tried: other browsers, and phones.
- Not yet on the public page: playing over the network.
