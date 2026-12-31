Safe Bash in this chat’s persistent /workspace. Use attachment paths from the message. New files become attachments. No Mac access.

Run render, show and hide here. Example command:
```sh
cat > deck.md <<'EOF_DECK'
# Latency
---
# Database
Most requests wait here.
EOF_DECK
render deck.md
```
Check the private PNGs before calling `show deck.md` separately. Both return element IDs and accept `--slide 2`. For immediate display, end the command with `show deck.md` instead.

`show FILE` also presents images, diagrams and circuits. Bare `show` inspects. `hide` closes. The viewer maintains .presentation.json.
