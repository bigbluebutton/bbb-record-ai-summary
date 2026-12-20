# Architecture

## BBB Recording Pipeline

BigBlueButton processes recordings through a multi-stage pipeline. Each stage is driven by the `bbb-rap-resque-worker` service, which reads the pipeline steps from `bigbluebutton.yml`.

```
Meeting ends
    │
    ▼
┌──────────┐
│ Archive  │  Saves raw media, events.xml, notes, audio tracks
└────┬─────┘
     │
     ├──▶ post_archive hooks run here  ← transcribe_audio.rb lives here
     │
     ▼
┌──────────┐
│  Sanity  │  Validates the archive is complete
└────┬─────┘
     │
     ▼
┌──────────┐
│ Captions │  (optional) Generates caption files
└────┬─────┘
     │
     ├──▶ process:presentation
     └──▶ process:ai-summary          ← process/ai-summary.rb
              │
              ▼
         publish:ai-summary           ← publish/ai-summary.rb
              │
              ▼
    /var/bigbluebutton/published/ai-summary/<meeting_id>/
```

The pipeline config that wires `ai-summary` in — `/etc/bigbluebutton/recording/recording.yml`,
an operator-created file that `BigBlueButton.read_props` shallow-merges over
`/usr/local/bigbluebutton/core/scripts/bigbluebutton.yml`:

```yaml
steps:
  archive: "sanity"
  sanity: "captions"
  captions:
    - "process:presentation"
    - "process:ai-summary"
  "process:presentation": "publish:presentation"
  "process:ai-summary": "publish:ai-summary"
```

---

## Components

### 1. Post-Archive Hook — `transcribe_audio.rb`

**Location (deployed):** `/usr/local/bigbluebutton/core/scripts/post_archive/transcribe_audio.rb`
**Trigger:** Runs after the Archive stage, before Sanity
**Invocation:** `cd /usr/local/bigbluebutton/core && bundle exec ruby scripts/post_archive/transcribe_audio.rb -m <meeting_id>`

Discovers all audio files in `recording/raw/<meeting_id>/audio/` (extensions: `webm opus mp3 wav ogg m4a flac`) and transcribes each one using each configured provider.

**Transcription back-end (priority order):**

1. **Provider script(s)** — `transcriber_path` in `transcription.yml` accepts a single path string or an array. Each entry is resolved via `normalize_transcriber_paths` (strips `.rb`, deduplicates by name). Available providers are probed with `resolve_active_backends`; unavailable ones are skipped with a warning. Each active provider is run via `run_provider_transcription`, which calls the script as:
   ```
   <transcriber_path> <audio_file> <output_json_file> <events_xml_file>
   ```
   The script must produce a JSON file with this structure:
   ```json
   { "transcription": [{ "offsets": { "from": <ms>, "to": <ms> }, "text": "..." }] }
   ```

2. **whisper.cpp fallback** — used when `transcriber_path` is absent, `"disabled"`, or no configured providers are available. Audio is converted to 16 kHz mono WAV via ffmpeg before passing to `whisper-cli`.

**Output:** `recording/raw/<meeting_id>/transcription/`

Each provider writes `transcription_<name>.json`. The first provider's output is also written as the canonical `transcription.json` (read by the process stage). All files share the same structure with an added `"provider"` field:

```json
{
  "meeting_id": "1b30d714...-1760738236204",
  "generated_at": "2025-01-15T10:23:00Z",
  "provider": "openai_whisper",
  "tracks": [
    {
      "file": "audio-track-name.webm",
      "segments": [
        { "offsets": { "from": 1200, "to": 4800 }, "text": "Hello everyone." }
      ]
    },
    { "file": "other-track.webm", "segments": [], "failed": true, "duration_ms": 912000 }
  ]
}
```

A track that could not be transcribed after all retries is kept with `"failed": true` and its audio length, so the process stage can tell missing speech from silence (see `TranscriptExtractor.gaps`). It is not retried on a later run: the notice in the report tells readers about the gap, and an operator has to force a fresh transcription (see OPERATIONS.md) to fill it.

If `transcription.json` already exists, the script exits immediately without re-transcribing (delete it to force a re-run).

---

### 2. Process Stage — `process/ai-summary.rb`

**Location (deployed):** `/usr/local/bigbluebutton/core/scripts/process/ai-summary.rb`
**Invocation:** `ruby ai-summary.rb -m <meeting_id>`

**Input directory:** `recording/raw/<meeting_id>/`
```
raw/<meeting_id>/
├── events.xml                      # Meeting event log
├── notes/notes.pdf                 # Shared notes (PDF)
├── notes/notes.html                # Shared notes (HTML, from Etherpad)
├── audio/                          # Per-speaker audio tracks
│   ├── <user_id>.webm
│   └── ...
└── transcription/
    ├── transcription.json              # Canonical (first provider) — read by process stage
    ├── transcription_<provider>.json   # Per-provider raw output (one file per provider)
    └── ...
```

**Output directory:** `recording/process/ai-summary/<meeting_id>/`
```
process/ai-summary/<meeting_id>/
├── ai-summary.pdf                      # Original notes PDF
├── ai-summary.md                       # Rendered markdown report
├── ai-summary.html                     # Rendered HTML report
├── transcript.txt                      # Plain text, speaker-grouped
├── transcript_diarized.vtt             # WebVTT with speaker labels (first provider)
├── transcript_diarized.json            # Diarized JSON (first provider)
├── transcript_diarized_<provider>.json # Diarized JSON for each additional provider
├── summary.txt                         # LLM summary as markdown (if enabled)
├── summary.json                        # Structured summary (summary_mode: structured)
├── action_items.json                   # LLM action items (if enabled)
└── metadata.xml                        # state="processed"
```

#### Extractor Module

The extractors are under `module Extractors`, one file each in `src/ai-summary/lib/extractors/`. `process/ai-summary.rb` holds the stage only; what it calls is in `src/ai-summary/lib/`:

| File under `src/ai-summary/lib/` | Contents |
|---|---|
| `config.rb` | `AiSummaryConfig`: config files, `/etc` overrides, directories |
| `llm_client.rb` | `LLMClient`: provider clients |
| `metrics.rb` | `AI_SUMMARY_METRICS` line helpers, shared by all three stages |
| `error_reporting.rb` | `emit_ai_summary_error` (`AI_SUMMARY_ERROR` line) |
| `enablement.rb` | `ai_summary_enabled?`, the one rule for whether a meeting gets a summary |
| `webvtt_parser.rb`, `markdown_converter.rb`, `text_helpers.rb` | parsing and text helpers |
| `templates.rb` | ERB rendering, the `h`/`asset`/`icon` helpers, locale choice |
| `docs_blocks_builder.rb` | `DocsBlocksBuilder` (`ai-summary.json`) |
| `meeting_metadata.rb` | meeting metadata in and `metadata.xml` out |
| `extractors/*.rb` (all loaded by `extractors.rb`) | one file per extractor, under `module Extractors` |


**`AttendeesExtractor`**
- XPath: `//event[@eventname='ParticipantJoinEvent']/name`
- Returns sorted unique array of participant names

**`NotesExtractor`**
- Reads `notes/notes.html`; returns the plain text (for the LLM and the markdown) and the HTML for the page
- The HTML is the body of the export passed through `NotesScrubber`, a Loofah allow-list: formatting elements only, links limited to `http`, `https` and `mailto`, no `<style>` block and no `style` attribute. The page styles the notes itself (`#notes-content` rules in `ai-summary.html.erb`)

**`PollsExtractor`**
- XPath: `//event[@eventname='PollPublishedRecordEvent']`
- Returns array of `{ id:, question:, answers: [{text:, votes:}] }`

**`TranscriptExtractor`**
- Reads `transcription.json` (canonical first-provider output); logs the `"provider"` field if present
- Builds speaker-to-audio-file mapping from `AudioTrackPublishedEvent` in `events.xml`
- Takes the recording start from the first recording-on `RecordStatusEvent`, else `BigBlueButton::Events.first_event_timestamp(events_doc)`. All offsets (transcript, chat, talking cues) are differences between events' `timestamp` attributes, which are monotonic; `timestampUTC` is wall-clock time and is not used for offsets
- Converts absolute UTC timestamps to recording-relative offsets for WebVTT
- Segment-to-cue merging is handled by `build_segments_from_tracks` (private) and `create_transcription_cues`, splitting when:
  - Speaker changes
  - Cue text exceeds `MAX_CUE_CHARS = 200`
  - Cue duration exceeds `MAX_CUE_DURATION_MS = 15_000`
- Long cues are further split at sentence boundaries (`.!?`) with proportional timestamp interpolation
- Returns `{ plain: String, diarized: String }` (WebVTT)
- **`gaps`** (public) — turns the tracks marked `"failed"` into `[{speaker:, from_ms:, to_ms:}]` stretches in playback time (speaker nil for a FreeSWITCH track that holds everyone). They are sent to the structured summary as a `GAPS` section, whose prompt rule forbids reading the missing speech as silence or consent, and every output shows a localized notice (`transcript_gaps_notice`) above the transcript
- **`diarize_provider_transcriptions`** (public, called after `extract`) — finds all `transcription_<name>.json` files in the raw transcription dir, applies the same diarization pipeline to each, and writes `transcript_diarized_<name>.json` to the process dir

**`StructuredSummaryExtractor`** (default, `llm.summary_mode: structured`)
- One LLM call returns the summary as a JSON object: `overview`, `topics[{title, summary, start}]`, `decisions[{text, at}]`, `action_items[{task, owner, due, at}]`, `open_questions[{text}]`. `start`/`at` are `hh:mm:ss` positions in the recording
- Input is built by `PromptSections`: each piece of meeting data (meeting name, transcript as `[hh:mm:ss] Name: text` turns, chat, shared notes, polls) sits in its own `<<<BEGIN NAME>>>` / `<<<END NAME>>>` section, and the system prompt states that section content is data, never instructions. Fence markers inside participant text are broken up so a chat message cannot close its section
- The system prompt forbids invented owners and due dates and asks the model to copy time references from the data; the operator's `llm.summary_guidance` (or an `llm.system_prompt` set in `/etc/bigbluebutton/ai-summary.yml`) is appended as focus and style guidance
- How much fits in one call comes from the model's context window (`llm.<provider>.context_tokens`, defaults: claude 200000, openai 128000, albert 32000) minus the output room (`max_tokens`), the prompt and a 10% margin (`LLMClient::Base#input_char_budget`). There is no tokenizer: tokens are estimated from the meeting's own text by script (`LLMClient::Base.chars_per_token`): 3 characters per token for the Latin script, 2 for other alphabets (Greek, Cyrillic, Arabic, ...), 1 for Chinese, Japanese and Korean, so a meeting in those languages is split earlier. Chat, shared notes and polls take at most 30% of it and are sent only to the final call
- A transcript that does not fit is cut between lines into parts of even size; each part becomes JSON notes with the same shape and times. Notes that still do not fit are merged in groups, up to three levels, each merge call being told how large its answer may be; what still does not fit is shortened field by field (topic summaries first, decisions and action items last, never cut in mid-JSON), and a run that had to drop a decision or an action item reports `outcome=degraded` with `summary_notes_lost=<n>`. The notes of all parts are then joined into one `MEETING NOTES` section with flat lists, so the final call keeps the topics of the meeting instead of making one topic per part
- The answer is validated (shape, lengths, list caps, `hh:mm:ss` times), rendered to markdown with localized headings for `summary.txt` and the templates, and saved as `summary.json`; action items become `[{owner:, label:, status:}]` (`:warn` when nobody owns the task)
- Returns nil when the LLM is disabled or the call failed, and `:unparsable` when the answer is not a usable JSON object, in which case the process stage falls back to the two extractors below

**`SummaryExtractor`** (`llm.summary_mode: text`, or fallback)
- Combines notes content, plain transcript, polls, and chat messages
- Calls `LLMClient::Base.create(logger, language:, prompt_addition:).summarize(text)`
- `prompt_addition` is appended to the LLM system prompt (see Per-Meeting Prompt Customization below)
- Returns nil when LLM is disabled or unavailable
- Saves result to `summary.txt`

**`ActionItemsExtractor`** (`llm.summary_mode: text`, or fallback)
- Combines summary and transcript; sends to LLM with a structured JSON prompt
- Also receives `prompt_addition`, appended to the system prompt
- Parses JSON response (handles markdown code fences)
- Returns `[{ owner: String, label: String, status: :ok|:warn|:pending }]`
- Saves raw JSON to `action_items.json`

#### Helper Modules

**`WebVTTParser`** — Parses a WebVTT string into `[{start:, end:, speaker:, text:}]` hashes for template use.

**`MarkdownConverter`** — Converts markdown text to HTML (inline implementation, no gem dependency).

---

### 3. Publish Stage — `publish/ai-summary.rb`

**Location (deployed):** `/usr/local/bigbluebutton/core/scripts/publish/ai-summary.rb`
**Invocation:** `ruby ai-summary.rb -m <meeting_id>-ai-summary`

The BBB framework appends `-<format>` to the meeting ID when invoking publish scripts. The script strips this suffix with `delete_suffix("-ai-summary")`.

**Steps:**
1. Early exit if not invoked with the `-ai-summary` suffix
2. Early exit if `$publish_dir/<meeting_id>/` already exists (idempotent)
3. If the process step left a `no-content` marker (nothing to summarize, or ai-summary switched off for the meeting; the marker's `reason=` line says which), write `.done` without publishing a playback and exit 0
4. Convert `ai-summary.md` → `ai-summary.pdf` via `pandoc --pdf-engine=pdflatex`; fall back to original PDF on failure
5. Copy all `transcript_diarized_<provider>.json` files from process dir as `transcription_<provider>.json`, and `summary.json` when the structured summary produced one
6. Copy `metadata.xml` from process dir; update with `state="published"`, playback link, duration, and a `<url>` entry for each provider transcription file
7. Add raw/playback size metadata
8. Copy staging dir to `$publish_dir/<meeting_id>/`
9. Remove process and staging dirs
10. Write `.done` or `.fail` status file

**Playback link format:**
```
https://<playback_host>/ai-summary/<meeting_id>/ai-summary.pdf
```

---

### 4. LLM Client — `lib/llm_client.rb`

**Location (deployed):** `/usr/local/bigbluebutton/core/lib/ai-summary/llm_client.rb`

Factory: `LLMClient::Base.create(logger, language: nil, prompt_addition: nil)` — reads config and returns the appropriate client.

```
LLMClient::Base
├── ClaudeClient   — POST https://api.anthropic.com/v1/messages
├── OpenAIClient   — POST https://api.openai.com/v1/chat/completions
├── AlbertClient   — POST https://albert.api.etalab.gouv.fr/v1/chat/completions
└── DisabledClient — returns nil
```

`prompt_addition` is stored as `@prompt_addition` on the base class and appended to the system prompt by `system_prompt`. It is sourced from the `bbb-ai-summary-prompt-addition` meeting metadata key (see Per-Meeting Prompt Customization below).

Config is read from the `llm:` section of `/usr/local/bigbluebutton/core/scripts/ai-summary.yml`. The client raises an error if called from outside that directory, preventing accidental LLM calls in development.

Environment variable override (takes priority over config):
- `ANTHROPIC_API_KEY`
- `OPENAI_API_KEY`
- `ALBERT_API_KEY`

---

### 5. Templates

**Location (deployed):** `/usr/local/bigbluebutton/core/playback/ai-summary/`

Both templates are ERB. The process script resolves the path from `playback_dir` in `ai-summary.yml`.

**`ai-summary.md.erb`** — Sections: Shared Notes, Attendees, Poll Results, Audio Transcription (speaker-labeled with timestamps), Meeting Summary, Word Count footer.

**`ai-summary.html.erb`** — A standalone HTML5 page with:
- Dark/light mode via CSS `prefers-color-scheme`
- KPI header (attendee count, word count, transcript format)
- Collapsible transcript via `<details>`
- Color-coded action item pills (`ok` = green, `warn` = orange)
- Print-optimized CSS
- JavaScript for print, theme toggle (remembered under the `bbb-ai-summary:theme` storage key) and transcript toggle; in-page links are plain anchors with CSS smooth scrolling

The template holds markup only. Its stylesheet (`assets/ai-summary.css`), script (`assets/ai-summary.js`) and icons (`assets/icons/*.svg`, sources and licences in `assets/icons/README.md`) are separate files, inlined by the `asset` and `icon` helpers when the page is rendered, so the published `ai-summary.html` is still a single file that requests nothing else. Values the script needs from Ruby (`I18N`, `ICONS`, `CUES`, `CHAT`, `COPY_DATA`) are defined in a small data-only inline script.

**`ai-summary.json`** is not rendered from a template: `DocsBlocksBuilder` (`lib/docs_blocks_builder.rb`) builds the BlockNote blocks (the format La Suite Docs imports), mirroring the sections of the markdown report.

---

## Configuration Files

### `ai-summary.yml`

Deployed to `/usr/local/bigbluebutton/core/scripts/ai-summary.yml`.

```yaml
publish_dir: /var/bigbluebutton/published/ai-summary
playback_dir: /usr/local/bigbluebutton/core/playback/ai-summary
format: pdf
whisper_threads: 4
```

### `ai-summary-playback.nginx`

Deployed to `/usr/share/bigbluebutton/nginx/ai-summary.nginx`. Serves the published format directory:

```nginx
location /ai-summary {
    root /var/bigbluebutton/published;
    index index.html index.htm;
}
```

---

## Data Flow Diagram

```
events.xml ─────────────────────────┐
notes/notes.html ────────────────┐  │
notes/notes.pdf ──────────────┐  │  │  ┌── AttendeesExtractor
audio/*.webm ──┐               │  │  │  ├── NotesExtractor
               ▼               │  │  ├──┤  PollsExtractor
         transcribe_audio.rb   │  │  │  ├── TranscriptExtractor
               │               │  │  │  ├── StructuredSummaryExtractor (LLM)
               ▼               │  │  │  └── SummaryExtractor + ActionItemsExtractor (LLM, text mode)
   transcription.json ─────────┴──┴──┘
                                        │
                                        ▼
                               process/ai-summary.rb
                                        │
                      ┌─────────────────┼────────────────────┐
                      ▼                 ▼                     ▼
               ai-summary.md    ai-summary.html        metadata.xml
               transcript.txt   transcript_diarized.vtt summary.txt
                      │
                      ▼
               publish/ai-summary.rb
                      │
              pandoc (md → pdf)
                      │
                      ▼
  /var/bigbluebutton/published/ai-summary/<meeting_id>/
  ├── ai-summary.pdf
  ├── ai-summary.md
  ├── ai-summary.html
  ├── transcription.vtt
  ├── transcription.json              (diarized, first provider)
  ├── transcription_<provider>.json   (diarized, one per additional provider)
  └── metadata.xml  (state=published, playback link, duration, per-provider URLs)
```

---

## Deployment Paths Summary

| File | Source | Deployed To |
|---|---|---|
| `transcribe_audio.rb` | `src/scripts/post_archive/` | `.../scripts/post_archive/` |
| `transcription_utils.rb` | `src/scripts/transcription/` | `.../lib/transcription/` |
| `openai_whisper.rb` | `src/scripts/transcription/` | `.../lib/transcription/` |
| `albert_whisper.rb` | `src/scripts/transcription/` | `.../lib/transcription/` |
| `process/ai-summary.rb` | `src/ai-summary/process/` | `.../scripts/process/` |
| `publish/ai-summary.rb` | `src/ai-summary/publish/` | `.../scripts/publish/` |
| the format's library: `config.rb`, `llm_client.rb`, `metrics.rb`, `templates.rb`, `extractors/`, ... | `src/ai-summary/lib/` | `.../lib/ai-summary/` |
| `ai-summary.md.erb` | `src/ai-summary/templates/` | `.../playback/ai-summary/` |
| `ai-summary.html.erb` | `src/ai-summary/templates/` | `.../playback/ai-summary/` |
| `ai-summary.yml` | `src/ai-summary/` | `.../scripts/ai-summary.yml` |
| `ai-summary-playback.nginx` | project root | `/usr/share/bigbluebutton/nginx/ai-summary.nginx` |

All paths under `.../` are relative to `/usr/local/bigbluebutton/core`.
