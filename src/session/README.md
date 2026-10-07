Session code owns terminal-emulator sessions: visible-client presentation,
terminal-worker lifecycle, PTY handling, input translation, repaint state, and
the mux handler that connects daemon tunnel streams to a terminal worker.

On daemon loss, the visible client preserves the last alternate-screen image
in normal terminal history before returning to the local shell. The worker sends
that image ahead of time, alongside the primary-screen restoration; normal
session exit uses only the primary restoration.
