# factorio-mcp

An MCP server and a Factorio mod that let an agent play one character in a running game. These
terms are used in issues, reviews and the docs; `docs/PROTOCOL.md` has the details.

## Language

**Job**:
One multi-tick action of a character (walk, mine, build, distribute, fight, …) that the agent asks
for and that runs in the game until it ends as done, failed or cancelled.
_Avoid_: order, command

**Lane**:
The line of **Jobs** of one character: at most one running, the rest queued behind it in order.
Lanes of different characters run in parallel.
_Avoid_: queue (for the whole lane), worker

**Chain**:
**Jobs** in one **Lane** that belong to one plan, so that a failed step cancels the steps after it.
_Avoid_: batch, sequence

**Partial result**:
What a **Job** already changed in the game before it ended without being done, or the plain
statement that this is not known.
_Avoid_: progress (in reports), side effects
