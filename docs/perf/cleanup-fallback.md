# Cleanup fallback rate

How often AI cleanup hands back the words as spoken instead of a cleaned transcript. Nobody has measured this yet; this page says how to read it from your own History.

## What is recorded

Every dictation that asks a cleanup provider saves how that ended in the `cleanupDisposition` column of History's `recordings` table, as JSON. It holds counts and a reason, never words:

| Field | Meaning |
|---|---|
| `result` | `cleaned` (every part came back), `partly_cleaned` (some parts came back, the rest kept the words as spoken) or `original_kept` (nothing came back, so the whole dictation kept the words as spoken) |
| `chunks` | Parts the transcript was sent in. A dictation longer than 600 characters, about 105 words, is cut into parts of about equal length, at sentence ends where it has any, and up to 8 of them are sent side by side. On Claude Haiku 5.5 through Anthropic the limit is 900 characters. |
| `failedChunks` | Parts kept as spoken: each part that failed, plus any part not sent yet when another failed in a way that would fail it too (a rejected key, a used-up allowance, a timeout) |
| `retries` | Second tries spent. A request that timed out used its whole timeout and is never retried. Each part gets at most one, on HTTP 429, a 5xx, a dropped connection or an unusable reply (asked for again in other words), and only when at least 0.5 s of the provider's timeout is left after a short random wait (0.1 to 0.3 s, or the server's Retry-After). |
| `reason` | Why the first failed part failed: `rate_limited`, `server_error`, `timed_out`, `network`, `rejected`, `usage_limit`, `not_set_up`, `unusable_reply` (cut short, refused, empty, malformed, or a rewrite the guard refused) or `other`. Absent when nothing failed. |

The column is empty when cleanup was off for the dictation, when the monthly cost stop was reached (`cleanupSource` says `budget_limited`), when a shortcut dictation of 8 words or fewer skipped cleanup (`short_skipped`), and for every dictation saved before this column existed. A missing key or sign-in sends nothing but is still recorded, as `original_kept` with the reason `not_set_up`. Regenerate replaces a row's outcome with the new run's, except that a cleanup that failed leaves a finished row, and its outcome, as they were. A partly cleaned run replaces it only when a smaller share of its parts failed than in the row; a row with no cleaned text counts as fully failed.

History shows the same thing: a **Partly cleaned** or **Original kept** chip on the row, and the reason in the cleanup badge's help.

## Reading the rate

History is `~/Library/Application Support/com.picturesuo.WorkFlow/recordings.sqlite`. Read a copy, not the live file, so WorkFlow never waits on your query, and delete the copy when you are done; it holds your transcripts.

```bash
cp ~/Library/Application\ Support/com.picturesuo.WorkFlow/recordings.sqlite /tmp/history-copy.sqlite
sqlite3 /tmp/history-copy.sqlite
```

Dictations by outcome:

```sql
SELECT json_extract(cleanupDisposition, '$.result') AS result, COUNT(*) AS dictations
FROM recordings
WHERE cleanupDisposition IS NOT NULL
GROUP BY result ORDER BY result;
```

The fallback rate, the share of dictations where any part kept the words as spoken, over the last 30 days:

```sql
SELECT COUNT(*) AS dictations,
       ROUND(100.0 * SUM(json_extract(cleanupDisposition, '$.result') != 'cleaned') / COUNT(*), 1) AS fallback_percent,
       SUM(json_extract(cleanupDisposition, '$.retries')) AS retries
FROM recordings
WHERE cleanupDisposition IS NOT NULL
  AND timestamp >= datetime('now', '-30 days');
```

It is one rate for every provider together: a dictation with nothing cleaned is saved with `cleanupSource = 'rawFallback'`, so its provider is not on the row, and grouping by `cleanupSource` would count only the partly cleaned ones under each provider. To compare providers, run it over periods when each one was selected.

Why parts failed:

```sql
SELECT json_extract(cleanupDisposition, '$.reason') AS reason, COUNT(*) AS dictations
FROM recordings
WHERE json_extract(cleanupDisposition, '$.result') != 'cleaned'
GROUP BY reason ORDER BY dictations DESC;
```

How many dictations a retry saved: rows with `result = 'cleaned'` and `retries > 0` came back only on a second try.

```sql
SELECT COUNT(*) FROM recordings
WHERE json_extract(cleanupDisposition, '$.result') = 'cleaned'
  AND json_extract(cleanupDisposition, '$.retries') > 0;
```

## What this does not tell you

- Whether the cleaned text was good: the outcome records that a reply came back and passed the guard, not its quality.
- A rate across people: each Mac's History is its own, and nothing is sent anywhere.
- Rows from before this column existed, which have no outcome and are left out of every query above.
