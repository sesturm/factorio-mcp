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

**Companion**:
A character in the game that one agent plays through the mod, as opposed to a human player's
character. It perceives, walks and works by normal player rules, and it may have a **Lane** of
**Jobs**.
_Avoid_: bot, agent (for the character itself), NPC

**Idle companion**:
A **Companion** with no running **Job** and nothing queued in its **Lane**, including one that
never had a **Lane**. A **Companion** on a duty such as following a player, defending an area or
keeping buildings fuelled is not idle, because a duty is a **Job**.
_Avoid_: free, waiting (a waiting job is still a job)

**Step-out**:
A short, straight walk of a **Companion** on foot out of ground fire or acid it stands in, under
the same rules wherever it happens: known ground only, never toward enemies, never over our own
buildings or onto rails. During a **Job** it pauses that **Job**; for an **Idle companion** it is
not a **Job** of its own and never shows in or affects the **Lane**.
_Avoid_: dodge, escape, flee (fleeing is a fight's own retreat)
