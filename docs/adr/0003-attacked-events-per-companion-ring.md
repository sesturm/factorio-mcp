# `attacked` events are throttled per cause and kept in one ring per companion

A companion's `attacked` events are throttled per cause, keyed by damage type plus cause label. Each cause gets at most one event in 5 s, and a new cause is reported at once, so an earlier melee event never hides acid. At most 4 attacker causes per companion are reported in 5 s. Ground causes (acid, fire) are exempt, and dropped attacker causes are named as `(+N more causes not reported)` on the next event. The events live in a ring per companion (30 entries; attacker events are evicted first), separate from the main FIFO ring of 100. Both use one id counter, and readers merge them. As a result, one companion's fight can't evict another companion's events or any job result.

## Considered Options

- **One event per companion per 5 s listing every cause, with late notices for causes seen after it was read.** Dropped: every review round found a new edge case.
- **One event per companion per 5 s, nothing more once read.** Dropped: it broke #96's requirement that acid is never hidden by an earlier melee event.
- **A priority ring inside the shared list** (job results > ground > other > attacker). Dropped: unread-unaware priorities let old job results pile up and block every new acid event after about an hour of play.

## Consequences

The main ring is still a plain FIFO, so a burst of `destroyed` events can evict unread job results (#101; this also happens on main). An older mod version sees only the main ring.
