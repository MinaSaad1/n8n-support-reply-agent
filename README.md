# n8n Support Deflection Desk

![Canvas](screenshots/canvas.png)

A production-shaped [n8n](https://n8n.io) template that answers the support tickets it can **prove** an answer for, and escalates the ones it cannot.

A drafting agent writes a grounded reply out of your own documentation. Then a **second model, from a different vendor**, grades that reply before anything is sent. Only drafts that survive the grader go out on their own. Everything else reaches a human with the draft and the grader's objections attached, so reviewing is faster than writing from scratch.

![n8n](https://img.shields.io/badge/n8n-template-EA4B71?logo=n8n) ![pgvector](https://img.shields.io/badge/RAG-pgvector-336791?logo=postgresql) ![LangChain](https://img.shields.io/badge/LangChain-Tools%20Agent-121212) ![License](https://img.shields.io/badge/License-MIT-yellow.svg)

> Part of the **[n8n-ai-agents catalog](https://github.com/MinaSaad1/n8n-ai-agents)** — see the catalog for the shared [architecture principles](https://github.com/MinaSaad1/n8n-ai-agents/blob/main/docs/architecture-principles.md), [security framework](https://github.com/MinaSaad1/n8n-ai-agents/blob/main/docs/security-framework.md), and [output conventions](https://github.com/MinaSaad1/n8n-ai-agents/blob/main/docs/output-conventions.md) every template follows.

---

## One canvas, three segments

Everything is in a single workflow file. Import once, and you have all three segments with no sub-workflow re-linking to do.

| Segment | Trigger | What it does |
|---|---|---|
| **A** Knowledge Base Ingest | Manual, or nightly 02:00 | Drive folder → chunks → pgvector, only re-embedding what changed |
| **B** Deflection Pipeline | Gmail poll, or webhook | Ticket in → cited reply, or an escalation a human can act on |
| **C** Weekly Metrics | Mondays 07:00 | Deflection rate, escalation reasons, and the KB gaps behind them |

## What makes it different from "an AI answers your email"

Most support-bot demos are one LLM call and a send node. The interesting parts are the four things that sit around the model:

**1. A critic that did not write the draft.** The drafting agent runs on `anthropic/claude-opus-5`; the grader runs on `openai/gpt-5.6-luna`. Asking a model to grade its own output mostly gets you agreement. Two vendors disagree in useful ways, and the grader is prompted adversarially: assume it is wrong until the citations show otherwise.

**2. A gate that is an AND, not a score.** Five conditions, all of which must hold:

```
critic overall      >= 8
critic verdict      == "send"
drafter confidence  >= 0.7
citation count      >= 1
unsupported claims  == 0
```

A single averaged score lets a beautifully written, completely ungrounded answer through. Splitting it means the weakest dimension decides.

**3. Policy routing before the model spends anything.** Billing, refunds, security and legal never auto-answer, regardless of how confident the draft looks. That is a business rule, not a model judgement, so it lives in a Switch node upstream of the agent.

**4. PII masked before the model, restored after.** Emails, phone numbers, card numbers and IBANs become `[[EMAIL_1]]`-style tokens in a Code node before classification. The map travels with the item and is applied in reverse on the way out, so the customer still reads a normal reply and no direct identifier ever reaches a model vendor. Only the masked body is written to the database.

## The flow

```
Gmail poll ─┐
            ├─► Normalize ─► Mask PII ─► Classify ─► Assemble ─┬─► Log Ticket
Webhook ────┘                                                  │
                                                               ▼
                                                        Policy Router
                          ┌──────────────────────────────────┼──────────────┐
                          │ auto_answerable                  │ drop         │ restricted
                          ▼                                  ▼              │
              ┌───────────────────────┐              Log Suppressed         │
              │ Draft Grounded Answer │◄── Search Knowledge Base (pgvector) │
              │  claude-opus-5        │                                     │
              └───────────┬───────────┘                                     │
                          ▼                                                 │
              ┌───────────────────────┐                                     │
              │    Critic Review      │  different vendor, adversarial      │
              │  gpt-5.6-luna         │                                     │
              └───────────┬───────────┘                                     │
                          ▼                                                 │
                   Deflection Gate                                          │
                   │              │                                         │
              pass │              │ fail                                    │
                   ▼              ▼                                         │
             Unmask Answer   Request Human Approval                         │
                   │          (Gmail sendAndWait, 4h cap)                   │
                   │              │            │                            │
                   │      approved│            │declined                    │
                   │◄─────────────┘            ▼                            │
                   ▼                    Build Escalation Packet ◄───────────┘
          Reply / Send + Log                   │
                                               ▼
                                   Escalate To Human Queue + Log
```

## Requirements

| Thing | Why |
|---|---|
| n8n 1.6x+ (self-hosted or cloud) | LangChain nodes, `sendAndWait`, Switch v3.4 |
| Postgres 13+ with `pgvector` | Vector store, plus the ticket and outcome tables |
| OpenRouter API key | Both chat models |
| OpenAI API key | Embeddings only (`text-embedding-3-small`) |
| Gmail OAuth2 | Ticket intake, replies, approval, escalation, digest |
| Google Drive OAuth2 | The knowledge-base folder |

Postgres is the only piece with no easy substitute. Everything else can be swapped: any OpenRouter model, any embedding provider whose dimensions you match, Slack instead of Gmail for approvals.

## Setup

Full walkthrough in [docs/SETUP.md](docs/SETUP.md). The short version:

1. Run [`sql/01-schema.sql`](sql/01-schema.sql) against your Postgres
2. Import [`workflows/support-deflection-desk.json`](workflows/support-deflection-desk.json)
3. Attach credentials to every node showing a warning
4. Replace `KB_FOLDER_ID` in **List KB Files** with your Drive folder id
5. Replace `SUPPORT_LEAD_EMAIL` in **Request Human Approval**, **Escalate To Human Queue** and **Send Metrics Digest**
6. Run **Segment A** once, so the vector store is not empty
7. Run **Segment B** by hand on one ticket before activating anything

## Tuning the gate

The thresholds ship deliberately strict. On week one most tickets will escalate, which is the correct failure direction: an empty knowledge base produces zero citations, zero citations fail the gate, and a failed gate reaches a human. It does not guess when it has nothing to cite.

Read what is actually blocking you before loosening anything. There is a query at the bottom of [`sql/01-schema.sql`](sql/01-schema.sql) that breaks outcomes down by average critic score, confidence, and citation count. If citations are usually zero, the fix is writing documentation, not lowering the bar.

The `kb_gap_note` field exists for exactly this. When the drafter cannot ground an answer it names the article that should exist, and the Monday digest groups those by category. That list is your documentation backlog, written by the thing that needed the documentation.

## Cost shape

Per ticket, roughly: one small classification call, one drafting call with two to four retrieval round trips, one grading call. The expensive model only runs on tickets that passed policy routing, and spam is dropped before any model sees it.

If volume makes that uncomfortable, the first move is swapping the drafting model for a cheaper one and watching whether the critic scores fall. The critic is what makes that experiment safe to run.

## Honest limits

- **Not multi-turn.** Each ticket is handled independently. A customer replying to the auto-answer starts a new ticket with no memory of the last one. Adding Postgres chat memory keyed on `thread_id` is the obvious extension.
- **Retrieval is plain cosine similarity, top 6.** No reranker, no hybrid keyword search. The PGVector node has a reranker slot (`useReranker`) if you want one.
- **The approval email is a two-button decision**, not an editor. A reviewer who wants to change a word has to write the reply themselves. A custom form (`responseType: customForm`) would let them edit the draft in place.
- **PII masking is regex.** It catches emails, phone numbers, card numbers and IBANs. It does not catch names, addresses, or account numbers in a format it has not seen. Treat it as reducing exposure, not eliminating it.
- **The critic and the drafter can both be wrong about the same thing** if your documentation is wrong. Grounding protects against invention, not against bad source material.

See [docs/SECURITY.md](docs/SECURITY.md) for the full threat model, including prompt injection through ticket bodies.

## Docs

- [Architecture](docs/ARCHITECTURE.md) — every node, why it exists, and the item-linking rules that make the Code nodes work
- [Security](docs/SECURITY.md) — PII handling, prompt injection, SQL parameterisation, least-privilege roles
- [Setup](docs/SETUP.md) — the full first-run walkthrough

## License

MIT. See [LICENSE](LICENSE).
