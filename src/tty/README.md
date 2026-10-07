TTY code owns local terminal mechanics: PTY creation, terminal settings,
terminal probing, shared input decoding and local controls, transcript capture,
and xterm-compatible rendering helpers.

Input decoding persists across connection and UI changes. Callers choose
immediate forwarding, discard, or selective filtering; only filtering and
report translation need to retain raw report bytes.
