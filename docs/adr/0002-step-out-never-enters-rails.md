# A step-out never crosses or enters a rail

A step-out never crosses or enters any rail, of any kind and any force. A rail the companion stands on may only be left: each sample must be farther from that rail than the one before, and the target must be clear of every rail with a margin of one tick of movement. If no such way exists, the job fails, and the companion never ends a step on the track. We chose this because whether a train is coming can't be judged cheaply and safely: a train can start or arrive mid-crossing, automatic trains can be stopped, and manual trains can have a driver.

## Considered Options

- **Rails are walkable; refuse only when a train is near.** Tried and dropped. Review kept finding cases where the companion could stop on a rail when danger appeared mid-crossing, or where a train being driven by hand was not counted.

## Consequences

Near rails the step-out is over-cautious: curved rails are judged by their axis-aligned bounding box. This is tracked in #100.
