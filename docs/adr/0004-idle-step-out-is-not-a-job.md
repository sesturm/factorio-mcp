# An idle step-out is not a job

An idle companion (no running job, nothing queued, or no lane at all) that stands in ground fire steps out with the same engine and rules as a job's step-out guard. The task loop checks every live companion every tick; a companion with a job keeps the in-job guard, every other one is checked as idle. The idle step-out is no job: its state belongs to the companion (`storage.step_out_idle[name]`), outside the job lanes. It never shows in `job_status`, never blocks a job the agent queues, and never cancels one. Its outcome reaches the agent only as events: `stepped_out` "… while idle" without a job id, one summary event at the 40-per-60-s mark (it keeps stepping out), or `step_out_refused` with the reason and a retry after 60 ticks at the earliest, sooner when the fire under it changes.

## Considered Options

- **A synthetic `step_out` job in the companion's lane.** Dropped. A job blocks the lane: a job the agent queues during the step would wait behind it. A failed job cancels the plan steps queued behind it, so a step-out that finds no way out would cancel the agent's work. The agent would also see jobs it never asked for in `job_status`.

## Consequences

Until the handover (#107), a job that becomes active during an idle step-out drops that step-out: the body stops and the job's own guard starts fresh, with its own 5 s deadline, 8 new picks and 40-per-60-s count. That is safe but does not carry the limits over. A companion whose job fails in fire is checked as idle from the next tick, so a `job_failed` with "no safe straight way out" can be followed at once by a `step_out_refused`.
