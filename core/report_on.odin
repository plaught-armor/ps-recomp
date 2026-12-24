// The switches of the game's record (report.odin). A wasm32 build keeps none, and
// its hosts read them all the same.
package core

// Whether the record is kept: set before the game starts.
report_on: bool

// The console is not keeping real time now: it skips through a load or a black
// screen, which says nothing of its speed.
report_skipping: bool
