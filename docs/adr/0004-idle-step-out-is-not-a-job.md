# An idle step-out is not a job

An idle companion (no running job, nothing queued, or no lane at all) that stands in ground fire steps out with the same engine and rules as a job's step-out guard. The task loop checks every live companion every tick; a companion with a job keeps the in-job guard, every other one is checked as idle. The idle step-out is no job: its state belongs to the companion (`storage.step_out_idle[name]`), outside the job lanes. It never shows in `job_status`, never blocks a job the agent queues, and never cancels one. Its outcome reaches the agent only as events: `stepped_out` "… while idle" without a job id, one summary event at the 40-per-60-s mark (it keeps stepping out), or `step_out_refused` with the reason. Only step-outs that end out of the fire and off every rail count toward that mark. These events go to the companion's own ring, the one `attacked` uses (ADR 0003), not to the shared main ring.

## Considered Options

- **A synthetic `step_out` job in the companion's lane.** Dropped. A job blocks the lane: a job the agent queues during the step would wait behind it. A failed job cancels the plan steps queued behind it, so a step-out that finds no way out would cancel the agent's work. The agent would also see jobs it never asked for in `job_status`.

## Consequences

A boxed-in idle companion reports a refusal once per reason (cause and kind) and keeps trying silently, at most every 60 ticks and at once when the fire under it changes. It reports again only when the reason changes or after it got out. Under one spitter an idle companion steps out about 20 times a minute; in the shared main ring of 100 entries those events, and refusals repeated every second, would push out other companions' job results. So they go to the companion's own ring (ADR 0003), where a full ring drops attacker events first and routine idle events next. In the result footer, routine idle step-outs rank below force-wide events and never above job results; a refusal the agent has to act on (stopped on a rail, an internal error) stays with the job results.

Without a job to end, nothing would bound how far repeated tries creep toward an enemy (each step allows 0.25 closer than its own origin). So every step of one fire episode measures enemies against the origin of the episode's first step. The episode ends when a try finds no fire, the companion drives or respawns, or a job takes over.

Until the handover (#107), a job that becomes active or is queued drops the whole idle state: a step under way stops the body, and the refusal wait, the reported reasons and the step count go too. The job's own guard starts fresh, with its own 5 s deadline, 8 new picks and 40-per-60-s count. That is safe but does not carry the limits over. A companion whose job fails in fire is checked as idle from the next tick, so a `job_failed` with "no safe straight way out" can be followed at once by a `step_out_refused`.
