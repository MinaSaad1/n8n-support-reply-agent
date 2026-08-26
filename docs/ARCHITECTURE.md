# Architecture

51 nodes on one canvas, in three trigger-rooted segments. This document explains why each part exists and the handful of n8n mechanics that make it work.

---

## Why one canvas instead of sub-workflows

The other agent templates in the catalog split their tools into sub-workflows. This one does not, and that is a deliberate reversal.

Sub-workflows earn their cost when a capability is **reused** — the Firecrawl agent has nine operations called from three different parents, so a credit ledger and a scrape cache can live in one place. Here, the drafting step and the grading step are each called exactly once, from one parent. Splitting them would buy nothing and charge:

- Three files to import instead of one, in the right order
- Re-linking every `executeWorkflow` node after import, which is the single most common reason a multi-file template fails on someone else's instance
- A screenshot that shows a third of the system

The pipeline is linear and single-use, so it lives on one canvas. If you later expose the drafting agent to a chat trigger as well, that is the point at which extracting it starts paying.

---

## Segment A — Knowledge Base Ingest

![Segment A](../screenshots/segment-a-knowledge-ingest.png)

```
Ingest On Demand ─┐
                  ├─► List KB Files ─► Fetch Ingest Ledger ─► Select New Or Changed
Ingest Nightly ───┘                                                    │
                                                                       ▼
                                                             Download KB File
                                                                       │
                                                                       ▼
                                                             Purge Old Chunks
                                                                       │
                                                                       ▼
                                                            Embed Into PGVector
                                                            ├── KB Embeddings
                                                            └── KB Loader ── KB Splitter
                                                                       │
                                                                       ▼
                                                             Record In Ledger
```

**Two triggers into one node.** Manual for the first run and for testing, cron for the ongoing case. n8n allows any number of triggers to feed the same node; only the one that fired supplies items.

**Change detection is the whole point.** `Fetch Ingest Ledger` reads `(doc_id, doc_version)` and `Select New Or Changed` compares that against the Drive listing, emitting only files that are new or whose Drive `version` moved. Without it, every nightly run re-embeds the entire folder, which costs money and, worse, duplicates chunks.

`Fetch Ingest Ledger` has **Always Output Data** on. On the very first run the ledger table is empty, and without that flag a Postgres node returning zero rows stops the branch dead, so the first ingest would never happen.

**Purge before insert.** `Purge Old Chunks` deletes rows where `metadata->>'doc_id'` matches the file about to be re-embedded. Skipping this is how a RAG bot ends up citing two different versions of the same refund policy and picking whichever scores higher. Delete-then-insert is not elegant, but it is correct and it is one query.

**The loader reads binary directly.** `KB Loader` is in `binary` mode with `loader: auto`, so it handles PDF, DOCX, plain text and CSV without a separate extraction node. Google Docs are exported as `text/plain` and Sheets as `text/csv` by the download node's conversion options.

The loader attaches `doc_id`, `doc_title` and `doc_url` as chunk metadata. That metadata is what the drafting agent later turns into citations, so a chunk without it is a chunk that cannot be cited, and an uncitable chunk cannot pass the gate. The metadata is load-bearing, not decoration.

**Dimensions are fixed at table creation.** `text-embedding-3-small` at 1536 dims, declared in both the schema and the two embedding nodes. Changing the model means dropping the table.

---

## Segment B — Deflection Pipeline

![Segment B](../screenshots/segment-b-deflection-pipeline.png)

### Intake

Two doors: a Gmail trigger polling a `label:support` query every two minutes, and a webhook on `POST /support-ticket` for helpdesk software.

The webhook uses `responseMode: onReceived` returning **202 Accepted**, not `lastNode`. This matters. The pipeline contains a `sendAndWait` node that can block for up to four hours. If the webhook waited for the last node, the caller's HTTP connection would have to survive that, which no helpdesk will do. Acknowledge receipt, process asynchronously.

`Normalize Ticket` flattens both shapes into one record. It detects the Gmail case by the presence of `threadId` or `labelIds`, and reads the webhook body from `$json.body` when n8n has nested it there. It also caps the body at 8000 characters, because a customer pasting a log file should not become a five-figure token bill.

### Masking

`Mask PII` runs four regexes in a deliberate order — email, IBAN, card, phone — because the card and IBAN patterns are greedy enough to swallow a phone number if they run second. Each match becomes `[[TYPE_n]]` and the original is stored in a `pii_map` that travels with the item.

Everything downstream, including both models and the database, sees only `body_masked`. The map is applied in reverse in `Unmask Answer`, and again in `Build Escalation Packet` — the human reviewer is allowed to see the real values.

### Classification and policy

`Classify Ticket` is a Basic LLM Chain with a Structured Output Parser, not an agent. It has no tools and no decisions to make beyond filling seven fields, so the agent loop would be pure overhead. It runs on the cheap model at `temperature: 0`.

`Assemble Ticket Record` exists because a chain with an output parser emits **only** `{ output: {...} }`. The ticket fields are gone from `$json`. This node re-joins them into one flat record, so everything downstream reads `$json.category` instead of reaching back through three nodes. It also **fails closed**: a missing `policy_class` defaults to `restricted`, which routes to a human.

`Policy Router` is a Switch with three outputs:

| Output | Condition | Goes to |
|---|---|---|
| 0 `auto_answerable` | `policy_class == "auto_answerable"` **and** `is_answerable_from_docs == true` | Drafting agent |
| 1 `drop` | `policy_class == "drop"` | Log Suppressed |
| 2 `restricted` | fallback (`fallbackOutput: extra`) | Escalation |

Using the fallback output for `restricted` rather than an explicit rule is what makes this fail safe: anything the classifier returns that does not match a known rule lands in the human queue. A new enum value, a malformed response, a model outage — all escalate rather than auto-answering.

Note that output 0 requires **both** conditions. A ticket the classifier marked auto-answerable but not documentable still goes to a human.

### Drafting

`Draft Grounded Answer` is a LangChain Tools Agent with one tool, `Search Knowledge Base` — the PGVector store in `retrieve-as-tool` mode, top 6, cosine.

The system message does most of the work. It requires at least two searches with different phrasings, because a customer's words rarely match the documentation's words and a single query on the customer's exact phrasing is the most common cause of a false "not documented". It requires a citation with an exact supporting sentence for every claim, and it requires the model to list what it could **not** ground in `unsupported_claims`.

That last field is the one that makes the gate work. Asking for a confidence number alone gets you a number that correlates with fluency. Asking for an itemised list of unsupported statements gets you something checkable, and it is checked twice: once by the critic, once by the gate.

The node has `onError: continueErrorOutput`, so a model outage or a parser failure routes to escalation on output 1 rather than killing the execution.

### Grading

`Critic Review` is a second Basic LLM Chain on `openai/gpt-5.6-luna` — a different vendor from the drafter, at `temperature: 0`.

Same-model self-critique mostly produces agreement, because the failure modes correlate. Different vendors disagree in ways that catch things. The prompt is adversarial by construction: *"You did not write it and you gain nothing by approving it. Assume it is wrong until the citations show otherwise."*

It scores accuracy, groundedness, tone and completeness separately, plus a holistic `overall` that is explicitly **not** an average — the weakest dimension should dominate. It returns `issues` as concrete objections, which is what a human reviewer actually reads.

A non-empty `unsupported_claims` list caps groundedness at 5, stated in the prompt. That closes the loop between the drafter's own honesty and the score.

### The gate

`Merge Draft And Verdict` collapses ticket, draft and verdict into one record. `Deflection Gate` is an If node with five ANDed conditions:

```
critic_overall     >= 8
critic_verdict     == "send"
draft_confidence   >= 0.7
citation_count     >= 1
unsupported_count  == 0
```

Five separate conditions rather than one composite score, because a composite lets a strong showing on three dimensions carry a fatal weakness on a fourth. Under this gate a fluent, well-toned, complete answer with zero citations fails, which is correct.

### Delivery and the human loop

Pass → `Unmask Answer` → `Choose Delivery Channel` → Gmail `reply` for the Gmail path (keeps the thread) or Gmail `send` for the webhook path (no message to reply to) → `Log Deflection Outcome`.

Fail → `Request Human Approval`, a Gmail `sendAndWait` with a two-button approval, capped at four hours. The email carries the customer's question, the draft, all five gate readings, the critic's objections, the ungrounded claims, and the sources. A reviewer can decide without opening n8n.

- Approved → back into `Unmask Answer`, then out through the same delivery path
- Declined → `Build Escalation Packet`

That backward link from `Approval Granted` into `Unmask Answer` is intentional: one delivery path, whether or not a human touched it.

`Build Escalation Packet` is the join point for three different branches — a restricted ticket that never met the agent, a declined draft, and an agent error. It wraps `$('Merge Draft And Verdict').item` in a `try/catch` because that node genuinely did not run for the restricted and error paths, and referencing a node that did not execute throws.

---

## Segment C — Weekly Metrics

![Segment C](../screenshots/segment-c-weekly-metrics.png)

One CTE over the last seven days, aggregated into a single row with two `jsonb_agg` sub-selects, then formatted to HTML in a Code node and emailed.

The useful output is `kb_gaps`: `kb_gap_note` grouped by category and counted. That is the drafting agent naming the documents that should exist, ranked by how often their absence cost you a deflection. It is a documentation backlog written by the thing that needed the documentation.

Deflection rate excludes `suppressed` rows, so spam volume cannot flatter the number.

---

## n8n mechanics worth knowing

**Item linking in Code nodes.** Four Code nodes run in `runOnceForEachItem` mode specifically so they can use `$('Node Name').item` — n8n's paired-item lookup, which resolves to the ancestor item that produced *this* item. The alternative, `$('Node').all()[i]` in all-items mode, assumes index alignment that breaks the moment a Switch filters some items out.

**Structured output shape.** Chains and agents with an output parser emit `{ output: { ... } }`. Downstream references are `$json.output.fieldName`, which is why `Assemble Ticket Record` and `Merge Draft And Verdict` exist at all.

**SQL parameterisation.** Every Postgres node uses `$1, $2, …` placeholders with an array expression in `options.queryReplacement`. Values from ticket bodies are never interpolated into SQL text. See [SECURITY.md](SECURITY.md).

**The `pollTimes` warning.** Static validators sometimes flag `pollTimes` on the Gmail trigger as unknown. It is a real property that every n8n polling trigger uses; it just does not appear in some generated schema dumps. Leave it.

---

## Extending it

| Want | Change |
|---|---|
| Multi-turn conversations | Add Postgres Chat Memory keyed on `thread_id`, wire to the drafting agent |
| Slack approvals | Swap `Request Human Approval` for the Slack `sendAndWait` node, same two outputs |
| Reviewer edits the draft | Set `responseType: customForm` on the approval node, read the edited text off the resumed item |
| Better retrieval | Set `useReranker: true` on `Search Knowledge Base` and attach a reranker sub-node |
| Cheaper drafting | Change the `Drafting Model` model string, then watch `avg_critic_score` in the weekly digest for a week |
| A different vector store | Swap both PGVector nodes for Supabase, Qdrant, or Pinecone. Keep `doc_id` / `doc_title` / `doc_url` metadata; the citations depend on it |
