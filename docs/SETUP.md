# Setup

Budget about 45 minutes for a first run, most of it spent getting Postgres and the OAuth credentials in place. The workflow itself imports in one step.

---

## 1. Postgres with pgvector

You need a Postgres 13+ database where you can `create extension vector`. Supabase, Neon, RDS and a plain Docker Postgres all work.

Quickest local option:

```bash
docker run -d --name support-desk-pg \
  -e POSTGRES_PASSWORD=changeme \
  -e POSTGRES_DB=support \
  -p 5432:5432 \
  pgvector/pgvector:pg16
```

Then run the schema:

```bash
psql postgresql://postgres:changeme@localhost:5432/support -f sql/01-schema.sql
```

Verify:

```sql
\dt support_*
-- support_answers, support_kb_ledger, support_kb_vectors, support_tickets
```

If `create extension vector` fails, your Postgres does not have pgvector installed. On managed providers it is usually a toggle; on self-hosted it is a package.

**Do not skip the least-privilege role** at the bottom of the schema file if this is going anywhere near production. The workflow needs no DDL after this point.

---

## 2. Credentials

Create these in n8n first, so they are selectable during import cleanup.

| Credential type | Used by | Notes |
|---|---|---|
| **Postgres** | 6 nodes | The database from step 1 |
| **OpenRouter API** | 3 model nodes | One key covers both models |
| **OpenAI API** | 2 embedding nodes | Embeddings only. A separate key is fine and keeps the spend legible |
| **Gmail OAuth2** | 5 nodes | Needs send, read and modify scopes |
| **Google Drive OAuth2** | 2 nodes | Read access to the KB folder is enough |
| **Header Auth** | webhook | Only if you will use the helpdesk webhook. Long random secret |

Gmail and Drive OAuth in n8n both need a Google Cloud project with the respective API enabled and n8n's redirect URI registered. n8n's own [Google credential docs](https://docs.n8n.io/integrations/builtin/credentials/google/) walk through it.

---

## 3. Import the workflow

**Workflows → Import from File** → `workflows/support-deflection-desk.json`.

You get 51 nodes in three sticky-note frames. Nothing is active yet.

Open every node showing a credential warning and pick yours. There are 18 of them; the sticky-note frames tell you which segment you are in.

---

## 4. Fill in the two placeholders

**`KB_FOLDER_ID`** in **List KB Files** → `filter.folderId`.

Open your help-centre folder in Drive and copy the id out of the URL:

```
https://drive.google.com/drive/folders/1a2B3cD4eF5gH6iJ7kL8mN9oP
                                        └──────── this ─────────┘
```

Switch the folder field to **By ID** and paste it.

**`SUPPORT_LEAD_EMAIL`** in three nodes:

- **Request Human Approval** → `sendTo`
- **Escalate To Human Queue** → `sendTo`
- **Send Metrics Digest** → `sendTo`

Use a monitored address. Approvals expire after four hours by default.

---

## 5. Set up the Gmail intake

The trigger polls `label:support`. Create that label and route incoming support mail to it with a Gmail filter, or change the query in **Ticket From Gmail** → `filters.q` to whatever matches your setup.

Two things worth knowing:

- The trigger is set to unread only, so anything already read is skipped
- It does **not** mark messages as read. On a busy mailbox add a Gmail `markAsRead` or `addLabels` node after `Assemble Ticket Record` so tickets are not reprocessed on the next poll

---

## 6. Run Segment A once

Put a few documents in the Drive folder first. PDFs, Google Docs, DOCX and plain text all work. Three or four real help articles is enough to test with.

Click **Ingest On Demand** → **Test step**, then run the segment.

Check it landed:

```sql
select count(*) from support_kb_vectors;
select doc_title, doc_version, ingested_at from support_kb_ledger;
```

If `support_kb_vectors` is empty, the rest of the workflow cannot work — the gate requires citations, and there is nothing to cite.

Run it a second time. It should insert nothing new and finish almost instantly, because the ledger matches. That is the change detection working. If it re-embeds everything on the second run, check that `List KB Files` has `version` in its returned fields.

---

## 7. Test Segment B by hand

Send yourself an email that a document in your KB actually answers, with the `support` label on it.

Open **Ticket From Gmail** → **Fetch Test Event**, then execute the workflow step by step and read what each node produced:

| Node | What to check |
|---|---|
| Normalize Ticket | `from_email` parsed correctly out of the `Name <addr>` form |
| Mask PII | `pii_count` > 0 if the body had an address or number in it |
| Classify Ticket | `policy_class` is what you would have picked |
| Draft Grounded Answer | `citations` is non-empty and the `quote` values really appear in your docs |
| Critic Review | `issues` reads like something a colleague would say |
| Deflection Gate | Which branch, and does it match your reading of the scores |

**Expect the first ticket to escalate.** With a small knowledge base the drafter usually cannot fully ground an answer, `unsupported_claims` is non-empty, and the gate fails. That is the design working, not a bug. Read the approval email it produced.

---

## 8. Activate

Only after a manual run you are happy with:

1. Deactivate anything you do not want. Removing the `Ticket From Helpdesk` webhook, or the whole metrics segment, is a safe edit
2. Attach the Header Auth credential if you are keeping the webhook
3. Decide on execution data retention — see [SECURITY.md](SECURITY.md#data-flow-and-where-the-sensitive-parts-go)
4. **Activate**

The Gmail trigger polls every two minutes, ingest runs nightly at 02:00, and the digest arrives Monday at 07:00.

---

## Troubleshooting

**"relation support_kb_vectors does not exist"** — the schema was not run, or was run against a different database than the credential points at.

**Ingest re-embeds everything every night** — `version` is missing from `List KB Files` → `options.fields`, so every file looks changed.

**Every ticket escalates, forever** — check `select count(*) from support_kb_vectors` first. If it is zero, segment A never succeeded. If it is healthy, run the outcome breakdown query at the bottom of `sql/01-schema.sql` to see which gate condition is failing.

**"Dimension mismatch" on insert** — the vector column is 1536 but the embedding model returns something else. Either set `dimensions: 1536` on both embedding nodes, or drop the table and recreate it at the width your model returns.

**Agent errors with a parser failure** — the drafting model returned something the schema rejected. `onError: continueErrorOutput` sends these to escalation, so nothing is lost. If it is frequent, set `autoFix: true` on **Draft Schema**, which costs an extra model call per failure.

**Approval email arrives but clicking does nothing** — n8n needs a reachable `WEBHOOK_URL`. On a local instance the approval link points at `localhost` and only works from that machine.

**Postgres node returns no rows and the branch stops** — that is n8n's default. `Fetch Ingest Ledger` has **Always Output Data** on for exactly this reason. If you add another query node whose empty result should not halt the branch, set the same flag.
