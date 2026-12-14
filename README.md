# wa-agent-memory

An LLM "brain" sidecar for a WhatsApp assistant (called **Mod**) that lives in real group chats.
It remembers people by their stable WhatsApp ID, reads every message the way a human member would,
and decides per group and per person whether it is allowed to answer, should stay silent, or should
hand the work to a more capable agent.

This is the code of a system I run privately for my own WhatsApp groups (work and community groups,
in Indonesian), extracted and sanitized for publication. Phone numbers, group IDs, names, internal
hosts and organisation-specific lanes were removed or replaced with placeholders, and all sample data
is synthetic (Alice, Bob, Carol, ...). The architecture and the logic are the ones running in production;
nothing was added for this repository except the README, sample config and example scripts.

> Prompts, identifiers and log messages are in **Indonesian**, the language of the deployment.
> A glossary is at the end of this file.

## What it does

**1. Per-person memory, keyed by a stable ID, isolated per group**
- Every message from the gateway's JSONL logs is indexed incrementally into SQLite + FTS5 (byte offsets per file).
- A curator LLM pass per group writes a rolling summary (max ~300 words) and durable **facts about people**.
  People are referred to by handles (`P1`, `P2`, ...) inside the prompt and mapped back to their WhatsApp
  ID (LID / phone number) by code, so a display-name change or a name collision cannot redirect a fact.
- Each fact carries provenance: `pemilik` (stated by the owner), `sendiri` (stated by the person), `orang_lain`
  (stated by someone else) or `tebakan` (inferred). Code downgrades the label if the claimed speaker did not
  actually speak in that batch. Facts that look like passwords, phone numbers or links are dropped.
- A second pass builds a **per-person profile per group** (nickname, unit, implied role, topics, writing style,
  confidence, up to two short quotes as evidence). A profile can only be used to route or address someone;
  it **never grants rights**. If the LLM thinks someone is a leader, that becomes a suggestion queued for the
  owner, not a permission.
- Retrieval, facts, examples of tone and profiles all come **only from the same group**. Cross-group views
  exist only through an authenticated endpoint for the owner.

**2. Per-group, per-person response rules (`profil/aturan.json`, hot-reloaded)**
- Rights per person, keyed by ID: `main-penuh` (owner, full), `main-terbatas` (scoped work requests),
  `tim` (may trigger the team agent), `jawab-ringan` (may receive light answers only), `diam` (bot stays silent).
- Groups that are not configured are **silent by default**: the bot still reads them, and if someone there
  seems to need it, a one-line note is appended to `profil/perlu-ditanya.md` (max once per 12 h per group)
  so the owner can decide.
- Tone per group (formal / community / casual) with examples, resolved in a fixed order
  (group rule > group profile > group-name pattern > default).

**3. "Reads everything, responds selectively"**
- The gateway posts every group message to `/amati` (non-blocking, <50 ms). Messages are queued per group and
  judged in batches: fast batches (5 s quiet / 15 s max) when someone with rights tagged or replied to the bot,
  slow batches (90 s quiet / 10 min / 40 messages) for ordinary chatter, to keep cost down.
- One LLM call per batch labels each message: *addressed to Mod or human conversation?* plus a proposed action.
  **Code, not the model, applies the person's rights.** A tag or reply to the bot from someone with
  escalation rights escalates deterministically, even if the model call fails.
- Escalations carry context assembled by code: the triggering messages, that person's earlier messages not yet
  forwarded, quoted message IDs, and media received in the group since the bot last spoke.
- **Join-in ("nimbrung")**, i.e. speaking up without being called, is a separate two-stage gate:
  1. a cheap *listen* pass classifies each message (data question, confusion about numbers, bot mentioned,
     greeting, condolence, leadership debate, already answered, addressed to someone else, ...);
  2. candidates wait (10 min for questions, 2 min if the bot was addressed), then code checks hard facts:
     has the bot or the owner spoken since, was a trigger used in the last 45 min, is it within active hours,
     per-group fuses (6/hour, 25/day, never twice in a row without a human in between);
  3. a deeper LLM judgment with an explicit rubric ("what is lost if Mod stays silent?", "is someone else
     better placed to answer?") returns a decision plus a confidence, and Mod joins only above a per-group
     threshold (default 0.8). The guiding rule is *better to miss a chance than to be annoying*.
- New groups start in **shadow mode** (`bayangan`): the full pipeline runs and decisions (plus an optional
  draft from the main agent, max 2/day) are logged, but nothing is sent. Owner labels on past decisions
  (`pas` / `nyebelin` = annoying / `harusnya jawab` = should have answered), read from
  `data/label-nimbrung.jsonl`, are fed back as few-shot examples.

**4. Fast path for explicit requests**
- `"tim ..."` requests go to `/pemicu`, which within an 8 s budget either answers from memory (transcript,
  FTS hits, open requests, facts, shared knowledge) or escalates to the main agent. Requests that start with
  an action verb (create, change, delete, audit, send, ...) or mention passwords/OTP escalate **without**
  calling the model. A public-information question can take a web-search tier (max 2 searches, daily cap).
- `/ack` writes one specific, non-repeating acknowledgement sentence in the group's tone while the main
  agent works.

**5. Kill switches and guard rails**
- `"aktif": false` in `aturan.json` stops all judging (hot reload, no restart). Per group: `nimbrung.mode`
  `diam` / `bayangan` / `nimbrung`, a `sampai` date after which shadow mode falls back to silent, and
  `kering: true` (dry run: actions are marked as tests and never sent).
- Daily **cost fuse** (`SEKRING_USD`, computed from token usage incl. cache reads/writes): above it, every
  lane escalates or stays silent and background LLM work stops. A missing API key has the same effect.
- Prompt-injection hygiene: chat text is neutralised (angle brackets swapped, bidi/invisible characters
  removed, length capped); fixed rules sit in the first cached system block, above any group style; replies
  are discarded if they contain prompt markup, leak words, or long numbers/IDs that do not appear in the
  material shown to the model; identity comes only from IDs supplied by the gateway, never from text.
- Every decision is logged to `data/keputusan.jsonl` (endpoint, action, reason, latency, USD, tokens).

## Architecture

```mermaid
flowchart LR
    WA[WhatsApp] <--> GW["WhatsApp gateway<br/>(not included)"]
    GW -- "JSONL chat logs (read-only mount)" --> IDX
    GW -- "POST /amati (every group msg)" --> M
    GW -- "POST /pemicu, /ack (trigger word)" --> FP
    GW -- "POST /ambil (poll every 3 s)" --> OUT

    subgraph otak["otak sidecar (this repo, 127.0.0.1 only)"]
        IDX[indeks: SQLite + FTS5] --> CUR[curator LLM:<br/>group summary + person facts]
        IDX --> PRO[peran: per-person profile<br/>per group]
        M[manusia: per-group queue,<br/>batch LLM judge] --> RULES{{aturan.json:<br/>rights per person ID}}
        RULES --> OUT[(outgoing action queue)]
        M --> NB["nimbrung: listen, wait,<br/>code gates, deep judge + threshold"]
        NB -->|shadow| LOG[(bayangan.jsonl)]
        NB -->|live| OUT
        FP[fast path: answer from memory<br/>or escalate] --> CUR
        FUSE[[daily cost fuse]] -.-> M & NB & FP & CUR
    end

    OUT -- "kirim (send) / eskalasi" --> GW
    GW -- "escalation" --> AG["main agent with tool access<br/>(not included)"]
    AG -- "POST /fakta (group facts)" --> CUR
```

Process layout: one Python process (`app/otak.py`, stdlib HTTP server) with background threads for indexing
+ curation (every 30 s), batch judging (every 1 s), profiling (every 5 min) and join-in checks (every 20 s).
The LLM is called through the Anthropic SDK with structured outputs (JSON schema), low effort for
classification, and prompt caching of the fixed-rules block.

| File | Role |
|---|---|
| `app/otak.py` | DB schema, incremental indexer, profiles/tones, cost fuse, safety filters, fast path `/pemicu`, `/ack`, web-search tier, curator, HTTP server |
| `app/manusia.py` | "Human mode": per-group queues, batch judging, rights enforcement, escalation packets, media rooms |
| `app/peran.py` | Group roles and per-person profiles, leadership *suggestions* queue |
| `app/nimbrung.py` | Two-stage join-in gate, shadow mode, shared group facts/knowledge (`/fakta`), shadow drafts (`/bayangan`) |
| `profil/aturan.json` | Response rules (synthetic example) |
| `profil/grup.json` | Fast-path group profiles and tone definitions (synthetic example) |
| `examples/` | Simulation scripts with synthetic people (see below) |

## HTTP API

All endpoints except `/health` require the header `x-otak-key` (contents of the mounted key file).
The server binds to `127.0.0.1` only.

| Method & path | Body (main fields) | Returns |
|---|---|---|
| `GET /health` | - | spend today, fuse, message count |
| `GET /status`, `GET /manusia` | - | cost per lane/day, summaries, open requests / queue sizes |
| `POST /amati` | `grup, msg_id, ids[], nama, teks, tipe, sinyal{tag_bot,kutip_bot,sebut_mod,tag_lain,kutip_id}, pemicu, kutip` | media-room limits for the gateway |
| `POST /media` | `grup, msg_id, path` | attaches a downloaded media path to a queued message |
| `POST /ambil` | - | `{aksi: [...]}` pending `kirim` (send) / `eskalasi` actions |
| `POST /pemicu` | `grup, teks, pengirim_id, pengirim_no, pengirim_nama, pemilik, kutipan` | `{aksi: "jawab", teks}` or `{aksi: "eskalasi"}` |
| `POST /ack` | `grup, teks, pengirim_nama` | `{teks}` |
| `POST /kurasi` | `grup` | forces one curator pass |
| `POST /profil` | `grup` / `orang + gabung` / `grup + segarkan` | profiles in a group / one person across groups / refresh |
| `POST /fakta` | `grup, fakta[], sumber` / `daftar` / `cari` / `impor` | write or read shared group facts and knowledge |
| `POST /bayangan` | `ambil` / `draf{...}` / `status` | shadow-mode hand-off to the main agent |

Gateway log format expected under `WA_DATA_DIR` (one JSON object per line):
`chat-grup/<group>.jsonl`: `{ts, grup, pengirim, nama, dari_bot, tipe, teks, file, kutip}`;
`chat/<chat>.jsonl`: `{ts, jid, num, nama, dari_bot, tipe, teks, file, kutip}`.

## Run with Docker

```bash
cp .env.example .env            # add ANTHROPIC_API_KEY, owner IDs, prices
mkdir -p secrets data wa-data/chat-grup wa-data/chat
head -c 32 /dev/urandom | base64 > secrets/otak-key      # shared secret with your gateway
: > secrets/wa-api-key                                   # gateway /send key (only used by the web-search tier)
chmod 600 secrets/*
docker compose up -d --build
curl -s 127.0.0.1:7761/health
```

Without a gateway you can still exercise it with synthetic traffic (the TEST group is a dry run, nothing is sent):

```bash
OTAK_KEY_FILE=secrets/otak-key python3 examples/sim_manusia.py            # feed /amati like a gateway would
OTAK_KEY_FILE=secrets/otak-key python3 examples/sim_manusia.py --ambil    # inspect the resulting actions
OTAK_KEY_FILE=secrets/otak-key python3 examples/uji_pemicu.py             # fast path: answer vs escalate, injection cases
```

`examples/sim_nimbrung.py --sintetis` replays a synthetic day in a throwaway container against a copy of the
database and reports which messages the join-in gate would have answered and why (see the script header).
Then inspect `data/keputusan.jsonl`.

## Limitations

- **The WhatsApp gateway is not included.** In my setup it is a separate Node.js/Baileys service that writes the
  JSONL logs, posts to `/amati` / `/pemicu`, polls `/ambil` and executes actions; the main agent that handles
  escalations is also separate. The contract above is what you would have to implement.
- Some lanes of the private deployment were **removed** because they were organisation-specific: a private-chat
  receptionist, a customer-service/ticketing lane, a lane for replies from community members, and a read-only
  knowledge-vault lookup. Comments in the code that mention them were kept short or removed.
- Prompts are in Indonesian and tuned to Indonesian WhatsApp conventions; the code would need prompt
  translation for other languages.
- The nightly WhatsApp digest through which the owner labels shadow-mode decisions is not included; the service only
  reads the resulting `data/label-nimbrung.jsonl` (`{kutipan, keputusan, keyakinan, label}` per line).
- No unit-test suite. Behaviour was validated with the simulation scripts and by replaying real history in
  shadow mode before enabling anything (synthetic versions of those scripts are in `examples/`).
- Single process, SQLite, in-memory queues: queued but unprocessed messages are lost on restart (the JSONL logs
  remain the source of truth for memory). Fine for a handful of groups, not for large fleets.
- Join-in decisions and profiles are LLM judgments: the design keeps them behind code gates, thresholds and
  shadow mode, but they can still be wrong. Profiles are explicitly treated as guesses.
- The cost fuse is only as accurate as the prices you configure (`HARGA_MASUK`, `HARGA_KELUAR`).
- Measured in the private deployment (small groups, ~60 messages/day): about $0.0001 per judged message,
  under $0.01/day for the reading lane; about $0.0009 per profiling pass per group. Your numbers will differ.

## Design inspiration

The idea of a cheap fast path in front of a heavier agent, and treating chat text strictly as data, was inspired
by [wagoya](https://github.com/kritzerenkrieg/wagoya) by Ken. This repository is an independent Python
implementation; it is not a fork, and it contains no code from wagoya.

## Glossary (Indonesian identifiers)

| Term | Meaning |
|---|---|
| otak | brain (the sidecar) |
| manusia | human ("human mode": read all, respond selectively) |
| nimbrung | to chime in / join a conversation uninvited |
| bayangan | shadow (shadow mode) |
| peran, profil orang | role, person profile |
| aturan, hak | rules, rights/permissions |
| pemilik | owner |
| pemicu | trigger (explicit request to the bot) |
| eskalasi | escalate to the main agent |
| jawab, diam | answer, stay silent |
| sekring | fuse (cost / rate fuse) |
| kurasi, kurator | curation, curator |
| ringkasan, fakta | summary, facts |
| permintaan | request (tracked open/closed) |
| kamar | room (per-group rolling message + media store) |
| kering | dry run |
| ambang, keyakinan | threshold, confidence |
| gaya, nada | style, tone |
| pesan, teks, grup | message, text, group |

## License

MIT, see [LICENSE](LICENSE). Copyright (c) 2026 Fausta Irsyad Ramadhan.
