# Step-out walks one straight line, without the pathfinder

When a companion with a running job stands in ground fire (spitter acid), it steps out in one straight line. It picks one of the 8 engine directions and walks 1.5 to 6 tiles, using `walking_state` and not the pathfinder or `walk.lua`. We chose a straight segment because the guard can check it in full every tick, from the current position: fit, own entities, rails, enemies measured from the origin with a 0.25-tile tolerance, and fire. Wrapping the general walker kept producing edge cases in review: re-routing mid-step, belts, path results arriving during a step, and timing. In live tests every puddle was left within 1.5 to 3 tiles.

## Considered Options

- **Pathfinder walk to the nearest safe tile within 8 tiles** (the original #96 proposal). Tried first and dropped. A path can't be fully re-checked while it runs, and each fix to the walker integration raised new review findings.
- **Prefer target tiles that keep the job target in reach.** Dropped. The nearest safe point wins, and the job's own walking brings the companion back into reach.
