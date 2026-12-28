---
name: pronounce
description: Give concise, rolling pronunciation feedback from Hey Pronounce recordings when explicitly requested by the user.
---

# Pronounce

Invoke only when the user explicitly requests Pronounce. Do not start coaching automatically or add unsolicited ongoing feedback.

Read [rolling feedback](references/rolling-feedback.md) when coaching pronunciation. Keep feedback in the current chat and use `hey-pronounce --help` for command details.

Use the inherited `HEY_PRONOUNCE_CHAT_ID`; without it, pass `--chat UUID` for the known current chat. If neither is available, stop recording lookup rather than read other chats. Keep recordings and transcripts local.

Demonstrate a short practice phrase with `<pronounce>The words to practice.</pronounce>` in the reply. Voice settings belong in the CLI, not tag attributes.
