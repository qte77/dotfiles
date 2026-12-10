---
name: wrap
description: Wrap up the session - park work, sync plan status and memory, stop own background tasks, print a compact message and a title for the next session.
disable-model-invocation: true
---

# /wrap

Wrap up this session.

1. Finish or park the current step. Name any uncommitted work; never leave it unmentioned.
2. Update the plan's opening Status (shipped, next in order, owner gates, pause point) and save
   durable facts to memory.
3. Salvage background tasks this session started, as `/salvage` does.
4. Print two things for the next session:
   - a `/compact` instruction listing what to preserve: arc and state, shipped PRs, ordered next
     steps with done-whens, branch/PR/CI state, uncommitted work, parked owner gates and
     pre-staged artifacts, open decisions with defaults;
   - a short session title.
