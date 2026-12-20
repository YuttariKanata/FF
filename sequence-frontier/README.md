# Sequence Frontier

FactorDB の未分解候補を収集し、通常の ECM / GNFS で分解し、検証済みの因数と発見記録を FactorDB に登録する PowerShell ツール群です。

このフォルダは既存の Bell 数パイプラインとは独立しています。PowerShell 7 を使用します。

## What it does

- factor_tables で FactorDB の数表カタログを1回取得します。
- 各数表で最初に完全分解されていない項 (frontier) を抽出します。
- 既定では C (既知因数なしの合成数) と CF (一部因数既知の合成数) を対象にします。
- 必要に応じて U (未検査) も含められます。
- 選んだ数列の近傍項は get_family で取得できます。
- JSON と CSV を results/sequence-frontier/ に保存します。

frontier_n は数列内で変化するパラメータ値です。FactorDB の ID や十進整数そのものとは限りません。open_digits はその項の最大の未分解部分の桁数、open_count は未分解部分の個数です。

## Get the table frontiers

Run from the FF repository root:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-TableFrontiers.ps1
~~~

By default this selects C and CF frontiers of every size.

To focus on open parts in the range 80–500 digits:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-TableFrontiers.ps1 -Kinds C,CF -MinOpenDigits 80 -MaxOpenDigits 500
~~~

To include untested entries:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-TableFrontiers.ps1 -Kinds C,CF,U -MinOpenDigits 80 -MaxOpenDigits 500
~~~

The JSON file contains the filter settings and normalized frontier rows. The CSV is intended for sorting and reviewing candidates in a spreadsheet.

## Download C/U candidates by exact digit count

Use FactorDB's bounded download API method to sample stored entries directly, rather than walking number IDs or table pages. The default searches C (composite, no known factor) and U (not tested) entries from 90 through 110 digits.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-NumberCandidates.ps1
~~~

The default takes 3 random examples for each exact digit count and table: 42 small API requests, paced by the same 650 ms limiter as the other scripts. The sample count can be increased or reduced. Read-only download requests use up to five bounded attempts for transient transport failures; use `-MaxRequestAttempts` to lower that limit. If an individual digit sample still fails due to a transient connection/server error, the downloader records the failure and continues with the remaining digit sizes. It saves all successfully retrieved candidates in a partial CSV/JSON. HTTP 429 is different: requests stop immediately and the successful prefix is saved before exiting the download loop.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-NumberCandidates.ps1 -MinDigits 100 -MaxDigits 100 -CountPerDigit 50
~~~

For a conservative one-pass retry policy, for example:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-NumberCandidates.ps1 -MinDigits 90 -MaxDigits 110 -CountPerDigit 3 -MaxRequestAttempts 3
~~~

To include other FactorDB states, pass a comma-delimited table list such as C,CF,U. The API's random option means the requested digit count is exact. Each request asks for decimal values, and the JSON output stores them as strings so integers are not rounded. The CSV is convenient for filtering, but do not open and resave its integer column as spreadsheet numbers (spreadsheets may round integers beyond 15 significant digits).

The API response contains values, not FactorDB IDs. This downloader deliberately does not resolve or create IDs; inspect chosen candidates separately before starting computation.

## Run ordinary ECM or general GNFS on a downloaded C candidate

The candidate CSV can be passed directly to the generic factor runner. No sequence or special-form analysis is involved.

Run GMP-ECM on one selected candidate:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-CandidateFactor.ps1 -CandidateIndex 31 -Mode ECM -B1 250000 -Curves 25
~~~

Run YAFU's generic GNFS path on the same candidate:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-CandidateFactor.ps1 -CandidateIndex 31 -Mode GNFS -Threads 8 -XoverDigits 89 -NfsRuntimeSeconds 1800 -MaxRuntimeSeconds 3600
~~~

The default CSV is the newest \`number-candidates-*.csv\`; \`CandidateIndex\` is 1-based in that file. Pass \`-InputCsv\` to select another download explicitly.

ECM mode runs the configured GMP-ECM executable using \`-c Curves -one B1\`. YAFU GNFS mode runs \`factor(N)\`, uses \`-gnfs\` to suppress the SNFS path, and sets the GNFS/QS crossover using \`-XoverDigits\`. YAFU retains its ECM pretest unless \`-SkipEcm\` is supplied. Both modes have an overall runtime cap and save logs/results under \`results/sequence-frontier/factorization/\`. Nothing is submitted to FactorDB.

For a 90–110 digit target, 25 curves at B1=250,000 is only an initial ECM trial, not an exhaustive search. A failure to find a factor does not imply that the number is prime or that ECM cannot factor it.

## Automatic factoring and FactorDB reporting

For a batch workflow, use the automatic sweep. **The default source is now FactorDB's open sequences**, not a random C-table sample. It lists sequences, extracts their unresolved C/U factors, runs the ordinary YAFU factor(N) path with generic GNFS enabled, validates the factors with exact BigInteger division, and submits verified factors with report_factors.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSweep.ps1 -MinDigits 90 -MaxDigits 110 -SequenceCategory 0 -SequenceSort length -SequenceDirection asc -SequencePoolSize 100 -MaxSequences 5000 -MaxCandidates 5 -Threads 8 -NfsRuntimeSeconds 900 -MaxRuntimeSeconds 1800
~~~

The default sequence query matches the FactorDB CLI example's main filters: type 1 (aliquot), category 0, open sequences. `SequenceCategory=0` covers sequence starts up to 1,000. `SequenceSort=length -SequenceDirection asc` processes the shortest recorded sequences first. For each sequence, the sweep examines its terminal term's factorization and keeps only factors whose FactorDB status is C or U. Repeated blockers shared by multiple sequences are deduplicated; the first (shortest-sequence) occurrence supplies the sequence metadata.

The sequence-specific parameters are:

- `SequenceCategory`: starting-number category; 0 is starts up to 1,000. Use -1 to omit the category filter.
- `SequenceType`: sequence type; 1 is aliquot.
- `SequenceSort`: `length` (sequence length), `start`, `driver`, or `composite`. With `length asc`, shortest sequences come first. With `composite asc`, sequences are ordered by the digit count of their blocking composite, smallest first.
- `SequencePoolSize`: maximum number of distinct C/U blockers saved for selection.
- `MaxSequences`: maximum sequence rows inspected; results are paged using `SequencePageSize` (maximum 500).

`MinDigits` and `MaxDigits` apply to the **blocking composite factor**, not the sequence's starting number or the total aliquot term. `MaxCandidates` is the maximum number of blockers actually sent to YAFU in the current run. In sequence mode, the selected blockers retain the API's sort order; they are not randomized. Each blocker is attempted only once according to results/sequence-frontier/auto-sweep/history.jsonl; use `-RetryPreviouslyAttempted` to include prior numbers again. If a prior YAFU result exists, the sweep reuses that result instead of starting the factorization again.

For the previous random C-table workflow, opt in explicitly with `-Source RandomC`. Only in that mode, `CountPerDigit` means the number requested for each exact digit length. For example, 90–110 digits with `CountPerDigit=3` asks for up to 63 candidates, and `MaxCandidates=5` then limits the number actually factored.

Both sources save a decimal candidate CSV and a JSON metadata file under `results/sequence-frontier/`. The sequence metadata records the sequence start, sequence length, end kind, and the blocker exponent / FactorDB id, so results can be traced back to the sequence that supplied them.

At the end of each run, the sweep automatically prints the result for only the candidates selected in that run. `CreditedResponse` preserves the raw `report_factors` response field `credited`. `LeaderboardCounted`, `LeaderboardExcluded`, and `LeaderboardPending` are separate counts derived from `contributions.rows[].counted`. The API defines `contributions` as the account's credited factor contributions; its `counted` field only says whether each contribution counts for the factor leaderboards. Therefore, `counted=false` does **not** mean the factor was not credited to the account. Use `-NoSummary` to suppress the final lookup.

The client follows FactorDB's JSON-RPC 2.0 API. The documented endpoints `https://factordb.com/rpc` and `https://factordb.com:4059/rpc` are the same service; this repository uses the standard HTTPS `/rpc` endpoint. In sequence mode, `list_sequences` browses open sequences and their frontier factors; `get_number` rechecks each selected blocker; `report_factors` submits verified factors; and `contributions` reads the signed-in account's credit ledger. In RandomC mode, `download` obtains random C-table candidates instead.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSweep.ps1 -MinDigits 90 -MaxDigits 110 -CountPerDigit 3 -MaxCandidates 5 -Threads 8 -NfsRuntimeSeconds 900 -MaxRuntimeSeconds 1800
~~~

The default is five candidates per run. Candidates are sampled in random order from the downloaded CSV. Each number is attempted only once according to results/sequence-frontier/auto-sweep/history.jsonl; use -RetryPreviouslyAttempted to include prior numbers again. If a prior YAFU result exists, the sweep reuses that result instead of starting the factorization again.

The two candidate-count parameters control different stages:

- `CountPerDigit` is the number of random candidates requested for each exact digit length. For example, with `MinDigits=90`, `MaxDigits=110`, and `CountPerDigit=3`, the downloader asks for up to three C-table numbers at each of the 21 digit lengths: at most 63 candidates.
- `MaxCandidates` is the maximum number selected from that downloaded pool for actual factoring in this run. With `MaxCandidates=5`, at most five of those 63 candidates are sent to YAFU.

The sweep uses the FactorDB `download` method with `table=C`, exact `digits`, `count=CountPerDigit`, `random=true`, and `decimal=true`. The random pool is downloaded first; `MaxCandidates` then limits local compute time.

At the end of each run, the sweep automatically prints the result for only the candidates selected in that run. `CreditedResponse` preserves the raw `report_factors` response field `credited`. `LeaderboardCounted`, `LeaderboardExcluded`, and `LeaderboardPending` are separate counts derived from `contributions.rows[].counted`. The API defines `contributions` as the account's credited factor contributions; its `counted` field only says whether each contribution counts for the factor leaderboards. Therefore, `counted=false` does **not** mean the factor was not credited to the account. Use `-NoSummary` to suppress the final lookup.

The client follows FactorDB's JSON-RPC 2.0 API. The documented endpoints `https://factordb.com/rpc` and `https://factordb.com:4059/rpc` are the same service; this repository uses the standard HTTPS `/rpc` endpoint. In this workflow, `download` obtains random C-table numbers, `get_number` rechecks their current status, `report_factors` submits verified factors, and `contributions` reads the signed-in account's credit ledger. The API reference's `list_sequences` method is for browsing known sequences (such as aliquot sequences), not for drawing random C-table candidates.

To backfill a run that has already been factored and reported, point the sweep at the original candidate CSV and its 1-based row. The saved YAFU result and log are reused; if FactorDB already says FF, factor submission is skipped and any matching ECM discovery is still reported:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSweep.ps1 -Source RandomC -InputCsv .\results\sequence-frontier\number-candidates-20261220-140139.csv -CandidateIndex 31 -MinDigits 90 -MaxDigits 110 -MaxCandidates 1
~~~

Explicit CandidateIndex bypasses the sweep history exclusion for that one row. It does not bypass the current FactorDB status check or factor verification.

For each YAFU run, the sweep also reads ECM discovery entries from the YAFU log, such as prp28 with curve, stage, B1, and sigma. After the factorization has been submitted, it resolves the stored prime factor ID and sends a report_ecm request. The YAFU-linked GMP-ECM default is recorded as parameter 1. With no numeric B2 in the YAFU log, only stage-1 finds are submitted; stage-2 entries are skipped rather than guessing B2. For stage 1, B2 is omitted; FactorDB accepts an omitted B2. GNFS/MPQS factors without an ECM discovery entry are submitted with report_factors only.

To associate reports and factor credits with your FactorDB account, save an API token once:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Set-FactorDbToken.ps1
~~~

The script prompts for your FactorDB credentials, calls the API login method over HTTPS, and saves only the API token encrypted with Windows DPAPI under %LOCALAPPDATA%\FF. The password and token are not written to the repository or printed. The token can only be decrypted by the same Windows user on that machine. You can also set FF_FACTORDB_API_TOKEN in the current process environment; that takes precedence over the DPAPI file.

report_factors credit is requested by default. FactorDB ignores credit when no signed-in token is available. ECM find records are also associated with the authenticated account when the token is configured.

Use -NoSubmit for a factoring-only dry run. Use -NoCredit to submit factors without requesting factor credits. A report is sent only after the factor list has passed exact divisibility checks locally. FactorDB independently verifies reported factors. A failed or timed-out factoring run is recorded in the sweep history and is not submitted as a factorization.

Print an aggregate report for all recorded runs, including submitted/complete factorizations, factor counts, elapsed time, accepted ECM reports, and recent FactorDB contribution credit status:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-FactorDbSweepSummary.ps1
~~~

To filter the summary to several exact run records when launching via `pwsh -File`, pass the paths as one semicolon-separated argument. Do not pass a PowerShell array directly after `-RecordPaths`, because the outer shell expands it into separate command-line arguments:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-FactorDbSweepSummary.ps1 -RecordPaths ($paths -join ';')
~~~

The report reads the local JSONL history and fetches the latest contribution rows using the saved FactorDB token. Per-run credit matching uses the parent digit count and decimal prefix; missing rows are shown as unconfirmed rather than zero-credit. Use `-NoContributions` for an offline history-only summary.

The sweep is sequential, not a background service. Run it again to download another random candidate batch. Requests are paced at about 1.5 per second, within FactorDB's guidance to keep automated traffic to a few requests per second and no more than three concurrent requests. If the download metadata records HTTP 429, the sweep does not start any factoring or reporting; it leaves the successful prefix in the CSV and stops. Wait before using that CSV in a later run. Logs, per-candidate JSON records, and history are kept below results/sequence-frontier/auto-sweep/.

## Inspect candidate details before factoring

Use \`get_number\` with detail 2 and \`snfs=true\` to inspect the stored term, sequence/family metadata, project reservations, and available SNFS polynomials for each downloaded candidate.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-CandidateDetails.ps1
~~~

By default this reads the newest \`number-candidates-*.csv\` and inspects every row. To inspect a specific file or a small prefix:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-CandidateDetails.ps1 -InputCsv .\results\sequence-frontier\number-candidates-20261220-140139.csv -MaxCandidates 10
~~~

The output JSON retains the complete read-only API responses. The CSV is a compact summary for sorting by family membership, project metadata, and SNFS polynomial availability. Each lookup is paced by the same 650 ms request limiter. If FactorDB returns HTTP 429, the script stops and saves the completed prefix.

## Inspect neighboring members of a family

Use the generic get_family wrapper after choosing a family expression:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-FamilyMembers.ps1 -Expression '2^n-1' -Start 100 -Count 20 -IncludeFactors
~~~

Expression is the family expression understood by FactorDB's get_family method. Start is the first index. If the returned object has next, use that value as the next Start to continue.

The complete API response is retained in the JSON output. The CSV provides a compact member summary.

## FactorDB request handling

- Uses the JSON-RPC endpoint https://factordb.com/rpc.
- Sends a distinct User-Agent: FF-SequenceFrontier/0.1.
- Waits at least 650 ms between requests from one process.
- Stops immediately on HTTP 429. Do not retry rapidly; wait before making another request.
- Retries only transient transport/server errors, with bounded delays.
- Reads FF_FACTORDB_API_TOKEN from the current PowerShell process environment, or the Windows DPAPI token saved by Set-FactorDbToken.ps1.

For example, an API token can be provided for the current PowerShell session without putting it in a source file:

~~~powershell
$env:FF_FACTORDB_API_TOKEN = 'your-token'
~~~

## Safety and scope

The discovery and download scripts are read-only. The automatic sweep is the explicit write path: it calls report_factors only after checking the proposed factors by exact integer division, and calls report_ecm only for a matching probable-prime ECM factor with the recorded curve metadata. FactorDB independently verifies all reports. The scripts do not generate arbitrary new candidate IDs; they start from FactorDB's existing C table.

FactorDB says that stored IDs are permanent and that clients should not bulk-create arbitrary generated numbers. The sweep therefore uses existing database candidates rather than generating broad batches such as b^n-k.

A frontier is a candidate lead, not an ownership claim. Before spending substantial compute on sequence-frontier items, inspect the number's current record, check project reservations, and inspect any available SNFS polynomial.

## Local tests

No network access is needed for the selection tests:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\tests\Test-SequenceFrontier.ps1
~~~

The offline tests cover frontier selection, decimal-string preservation, exact digit validation, download/detail-option validation, and local factor-report validation.
