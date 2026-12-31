Allow this local check?

Command
git diff \
  --check \
  -- packages/hey-conversation/Sources/ConversationStore.swift \
     packages/hey-conversation/Sources/HeyConversationApp.swift \
     packages/hey-conversation/Sources/VoiceAudio.swift \
     packages/hey-conversation/Sources/Connection.swift \
     packages/hey-conversation/Sources/NativeTunnel.swift \
     packages/hey-conversation/Tests/MarkdownTests.swift \
     packages/hey-conversation/Tests/RecoverySequenceTests.swift \
     packages/hey-conversation/Tests/VoiceLifecycleTests.swift \
     packages/hey-conversation/Tests/TranscriptContractTests.swift \
     packages/hey-conversation/Tests/ProtocolTests.swift

Working directory
/Users/example/Workspace/hey-boss

Reason
Check the pending native changes for whitespace errors before recording the next conversation flow.

Scope
Read these local working changes. Keep the conversation draft intact while this decision is open.

Details
This fixture records the selected decision and its approval identifier. It does not run the displayed command or change any files.

Review ends here.
