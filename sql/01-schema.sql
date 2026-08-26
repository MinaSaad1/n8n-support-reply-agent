-- Support Deflection Desk — schema
--
-- Run this once against the Postgres database the workflow points at, before
-- the first execution. Four objects:
--
--   support_kb_vectors  the RAG store. n8n's PGVector node would create it on
--                       first insert, but then the vector width is whatever the
--                       first embedding happened to be, and the doc_id index
--                       that makes re-ingest cheap would not exist. Create it
--                       here instead.
--   support_kb_ledger   what has been ingested, and at which Drive version.
--                       This is the change detection.
--   support_tickets     one row per ticket, with the MASKED body only.
--   support_answers     one row per outcome, including escalations.
--
-- Postgres 13+ with the pgvector extension available.

create extension if not exists vector;


-- ---------------------------------------------------------------------------
-- Knowledge base
-- ---------------------------------------------------------------------------

-- 1536 dims matches OpenAI text-embedding-3-small, which is what the workflow
-- ships with. If you swap the embedding model you must drop and recreate this
-- table, because the column width is fixed and a mismatched insert fails.
create table if not exists support_kb_vectors (
    id        uuid primary key default gen_random_uuid(),
    text      text,
    metadata  jsonb,
    embedding vector(1536)
);

-- Purge Old Chunks filters on metadata->>'doc_id' for every changed file, so
-- this index is the difference between a fast re-ingest and a full scan.
create index if not exists support_kb_vectors_doc_id_idx
    on support_kb_vectors ((metadata->>'doc_id'));

-- Approximate nearest neighbour. Build it AFTER the first bulk ingest: ivfflat
-- picks its cluster centroids from whatever is in the table at build time, so
-- creating it on an empty table gives you a bad index.
--
--   create index support_kb_vectors_embedding_idx
--       on support_kb_vectors using ivfflat (embedding vector_cosine_ops)
--       with (lists = 100);
--
-- Under roughly 10k chunks the sequential scan is fast enough that the index is
-- not worth the recall loss.


create table if not exists support_kb_ledger (
    doc_id      text primary key,
    doc_title   text        not null,
    doc_version text,
    doc_url     text,
    ingested_at timestamptz not null default now()
);


-- ---------------------------------------------------------------------------
-- Tickets and outcomes
-- ---------------------------------------------------------------------------

-- body_masked holds the PII-masked text, which is deliberate. The raw body is
-- never written anywhere by this workflow: it exists in the item stream for the
-- length of one execution and is restored only into the outbound reply. If you
-- change that, you have changed the data-protection story, so change the docs
-- with it.
create table if not exists support_tickets (
    id           bigserial primary key,
    ticket_ref   text unique not null,
    channel      text        not null,
    from_email   text,
    subject      text,
    body_masked  text,
    language     text,
    category     text,
    intent       text,
    urgency      text,
    sentiment    text,
    policy_class text,
    pii_count    integer     not null default 0,
    received_at  timestamptz not null default now()
);

create index if not exists support_tickets_received_idx
    on support_tickets (received_at desc);


create table if not exists support_answers (
    id               bigserial primary key,
    ticket_ref       text        not null,
    draft_markdown   text,
    citations        jsonb       not null default '[]'::jsonb,
    draft_confidence numeric,
    critic_overall   numeric,
    critic_verdict   text,
    critic_issues    jsonb       not null default '[]'::jsonb,
    kb_gap_note      text,
    -- auto_sent | approved_sent | escalated | suppressed
    outcome          text        not null,
    human_reviewer   text,
    created_at       timestamptz not null default now()
);

create index if not exists support_answers_ticket_idx
    on support_answers (ticket_ref);

create index if not exists support_answers_created_idx
    on support_answers (created_at desc);

-- Note there is no foreign key from support_answers.ticket_ref to
-- support_tickets. Log Ticket runs on a parallel branch to Policy Router and is
-- set to continue on error, so an answer can legitimately be written for a
-- ticket whose insert failed. A constraint here would turn a logging hiccup
-- into a lost customer reply. The weekly metrics query uses an inner join, so
-- orphans are excluded from reporting rather than blocking delivery.


-- ---------------------------------------------------------------------------
-- Least privilege
-- ---------------------------------------------------------------------------

-- The workflow needs to read and write these four tables and nothing else.
-- Do not point it at a superuser. Replace the role name and run:
--
--   create role n8n_support login password '...';
--   grant connect on database <db> to n8n_support;
--   grant usage on schema public to n8n_support;
--   grant select, insert, update, delete
--       on support_kb_vectors, support_kb_ledger, support_tickets, support_answers
--       to n8n_support;
--   grant usage, select on all sequences in schema public to n8n_support;


-- ---------------------------------------------------------------------------
-- Handy while tuning the gate
-- ---------------------------------------------------------------------------

-- Which of the five gate conditions is actually blocking you? Run this after a
-- week. If it is almost always citations = 0, your knowledge base is the
-- problem, not the threshold.
--
--   select outcome,
--          count(*)                                         as n,
--          round(avg(critic_overall), 2)                    as avg_critic,
--          round(avg(draft_confidence), 2)                  as avg_confidence,
--          round(avg(jsonb_array_length(citations)), 2)      as avg_citations
--   from support_answers
--   where created_at >= now() - interval '30 days'
--   group by outcome
--   order by n desc;
