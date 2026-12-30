# Ask record

Every message the captain sends through the registered prompt-submit hook becomes one record, and only proof can finish it.
Messages from a harness without that hook must be added with `bin/fm-ask.sh add` before the turn ends.
This page is the contract of `data/asks.jsonl`: its lines, its states, what counts as proof, and how to turn the parts on.
`bin/fm-ask.sh` is the command that writes it, and its header owns the exact commands and writer mechanics.

## Setup

The record needs no setting: `bin/fm-ask.sh add` creates it.
To save the captain's chat messages without anyone remembering to, register the prompt-submit hook in the firstmate home's own `.claude/settings.local.json`, which `/updatefirstmate` never touches.
Add this entry beside any hooks already there, then start a new session:

```json
{
  "hooks": {
    "UserPromptSubmit": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "[ -z \"${FM_TASK_ID:-}\" ] || exit 0; [ -z \"${GROK_AGENT:-}${GROK_HOOK_EVENT:-}\" ] || exit 0; exec \"$CLAUDE_PROJECT_DIR\"/bin/fm-ask-hook.sh",
            "timeout": 20
          }
        ]
      }
    ]
  }
}
```

`bin/fm-ask-hook.sh` saves the message unchanged and hands firstmate the new ask's id.
Its header lists the automatic messages it does not save.
Claude Code is the only harness with a verified hook; on any other, firstmate saves an ask with `add`.

| Part | On when |
| --- | --- |
| Save each chat message | The hook above is registered |
| Open asks at session start | `data/asks.jsonl` exists |
| Turn-end warning for an ask with no job | `data/asks.jsonl` exists |
| Turn-end refusal instead of the warning | `config/ask-guard-refuse` also exists ([turn-end guard](turnend-guard.md#captain-asks-with-no-job)) |
| Merged and live proof for local landings and done checks | The [fleet activity ledger](fleet-ledger.md) is on |

## The file

`data/asks.jsonl` holds one JSON object per line, and lines are only ever appended.
The first line of an ask carries every member below; a later line with the same `id` carries only the members it changes, and it overrides them.
To read an ask, merge its lines in file order.

| Member | Meaning |
| --- | --- |
| `id` | The ask's id |
| `at` | When it was asked, in ISO 8601 UTC |
| `source` | `chat` or `card` |
| `words` | The captain's text, unchanged |
| `question_only` | `true` when it needed an answer and no job |
| `jobs` | The ids of the work items that answer it |
| `state` | One of the states below |
| `stopped_reason` | Why it was stopped, or `null` |
| `proof` | The URL or home-relative path that proves `merged` or `live`, or `null` |

A line may also reopen an ask the captain says was not done right: `{"id", "reopen_at", "reopen_jobs"}`.
The jobs in `reopen_jobs` then no longer count, and the ask is open again until another job is linked.

Other writers may add members and lines of their own.
Readers ignore what they do not know, and `bin/fm-ask.sh` never changes or removes a line.
The words are stored verbatim with no scrubbing, so the file is readable by its owner only and deserves the trust given to the rest of `data/`.

## States

| State | Meaning | Who sets it |
| --- | --- | --- |
| `asked` | No job yet | `add`, or a reopen |
| `job-made` | A job is on the task list | `link`, then `refresh` |
| `started` | A worker was launched, or the job is closed without proof | `refresh` |
| `merged` | GitHub says the job's pull request merged, or a local landing is recorded | `refresh` |
| `live` | A done check passed and its proof opened | `refresh` |
| `stopped` | It will not be done, for the recorded reason | `stop` |

An ask with several jobs is only as far as its slowest job.
Firstmate can link a job, mark a plain question, or stop an ask with a reason; no command sets the other states, and `refresh` corrects one written by hand.
An ask is open until it is `live`, `stopped`, or question only, so a merged change nobody proved live stays on the list.

`live` needs one of these:

- The job's newest `item.live` or `check.passed` [ledger record](fleet-ledger.md#events) names a page or a file as evidence, and `refresh` can open it; a link to the pull request or commit is not evidence, and a later `check.failed` takes `live` away.
- The job is a finished investigation and its `data/<id>/report.md` exists.

`refresh` proves that the named page or file opens, not that it shows the asked change, so the evidence must point at something that does.

## When states are refreshed

Each primary turn end starts a refresh in the background when the last one is older than `FM_ASK_REFRESH_SECS` (default 600).
Run `bin/fm-ask.sh refresh` for an answer now.

## Verification

- `tests/fm-ask.test.sh` covers the record, the states, and the hook, including the snippet above.
- `tests/fm-turnend-guard.test.sh` covers the turn-end report and refusal.
- `tests/fm-session-start.test.sh` covers the list at session start and its size after a summary.
- `tests/fm-ask-hook-live-e2e.test.sh` proves the hook against the real Claude Code, including a message sent while a turn runs.
