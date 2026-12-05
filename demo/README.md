# agent-type-with-me demo document

This buffer is what the human and the agent edit together, live.

## Notes

- The agent types word by word, or submits small diffs.
- The human can interrupt at any time; the agent's next op then fails
  with `stale_nonce` and must re-read the buffer.

## Scratchpad

Hello from the human.
