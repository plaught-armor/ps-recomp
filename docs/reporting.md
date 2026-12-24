# Report a problem

Open an issue on the project's
[GitHub page](https://github.com/plaught-armor/ps-recomp/issues). Please
include:

- Your system (Linux, Windows or macOS) and its CPU type.
- The ps-recomp commit you built from (`git rev-parse HEAD`).
- The command you ran, with any `PS_` settings.
- What you expected, and what happened instead.
- The text `play` printed in the terminal.
- If you can, a [compatibility run](compat.md) of the game: its row from
  `compat.tsv` and its `compat.log`.

Playing in the browser? Press **Save a report** on the play page after the
problem. It opens the issue with the run's details filled in; see
[Play in your browser](browser.md#reports-and-game-data).

Playing in the Android app? Press **MENU**, then **Save a report**, right after
the problem. For a game that stopped, or that the phone closed, open **Options**
in the library and choose **Report on the last game**. The text says which game
it was, the phone, the settings, how fast the game ran in its last ten minutes
and what the player printed. It names none of your folders, and the app sends
nothing: **Share report** hands it to the app you pick.

Elsewhere, `PS_REPORT=1` keeps the same text in `<data dir>/report/last.txt`.

**Do not attach disc images or game files.**
