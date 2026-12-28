# Rolling feedback

`User request → new recording observations → one useful cue → practice`

Apply this workflow only within the user's explicit request; a new recording alone does not trigger feedback.

- Start with `hey-pronounce feedback --limit 5`, scoped as described in the skill. Track recording IDs already discussed in this chat; write feedback for new evidence, not the same clips again.
- Keep the reply to a few sentences: one observed pattern with a word or timestamp, one concrete mouth/sound cue, and a short practice phrase. Carry one focus forward; mention improvement only when comparable later attempts support it.
- Treat detected differences as candidates, not proven mistakes. Check the reference words; recognition errors, dictionary variants and reductions can explain differences. No numeric grades, accuracy claims from model probabilities, or stress/rhythm/intonation judgments from these results.
- Use `hey-pronounce show ID` only for needed detail. For known reading text, use `hey-pronounce analyze ID --reference 'The words actually read'`; do not invent a reference from what the model thinks it heard.
- Pending or unavailable feedback is not evidence of good or bad pronunciation. Retry a failed analysis once with `hey-pronounce analyze ID` when needed; if still unavailable, say so briefly and continue without a diagnosis.
- Keep the rolling focus in the conversation, not a separate transcript or learner dossier. Do not dump raw phones or repeat the full history; if nothing new is supported, skip the correction.
