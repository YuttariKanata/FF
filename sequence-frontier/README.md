# Sequence Frontier

FactorDB の未分解候補を収集し、通常の ECM / GNFS で分解し、検証済みの因数と発見記録を FactorDB に登録するツール群です。

**Python 版を利用する場合は [python/README.md](python/README.md) を参照してください。** Python 版は標準ライブラリのみで動作し、FactorDB 通信と sequence walk を Python で行い、数体篩の計算には既存の YAFU 実行ファイルを利用します。uv では次のように起動できます:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py --help
~~~

このフォルダは既存の Bell 数パイプラインとは独立しています。既存の PowerShell スクリプトも引き続き利用できます。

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

The rare-sequence scan shows a progress bar and a short console update every five type IDs. After discovery it prints the best-ranked candidate preview and the selected candidate table. During YAFU, a progress bar shows elapsed time and the latest available stdout line; a console update is printed every ten seconds. The parent sweep then prints the exact locally verified factors, FactorDB status, and the immediate `credited` response.

For a batch workflow, use the automatic sweep. **The default source is now `RareSequences`**: it scans FactorDB sequence types, collects open-sequence blocking composites, and prioritizes types with fewer blockers in the requested digit range. Within equally rare types, shorter composites come first. The selected numbers go through the existing YAFU factor(N) path with generic GNFS enabled, exact BigInteger factor validation, and optional FactorDB submission.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSweep.ps1 -MinDigits 30 -MaxDigits 89 -MaxSequenceType 144 -SequencePerTypeCount 500 -SequencePoolSize 100 -MaxCandidates 5 -Threads 8 -NfsRuntimeSeconds 900 -MaxRuntimeSeconds 1800
~~~

`RareSequences` uses FactorDB's `download_seq_ends` API once per sequence-type ID. The current default scans IDs 1 through 144 (type 144 is included), using the API-supported start interval 1 through 10^65. FactorDB's API does not currently expose a sequence-type catalogue/list method, so this is a bounded ID scan rather than a server-provided exhaustive type list. Increase `MaxSequenceType` when higher IDs are added (the safety limit is 500). IDs that the API explicitly reports as unsupported are skipped; transport errors stop the scan. If HTTP 429 is reached after some types have been read, the partial candidate CSV/JSON is saved and factoring is not started. After the rate limit clears, pass that CSV with `-Source RareSequences -InputCsv <path>`.

`MinDigits` and `MaxDigits` filter the blocking composite itself, not the sequence start or the full terminal term. The defaults are 30–89 digits. `SequencePerTypeCount` caps the number downloaded per type (default 500; maximum 5,000). Types whose returned count is below that cap and is not marked limited have an exact count for this range; they are ranked ahead of capped / lower-bound types. For each number, the CSV and JSON retain all sequence-type IDs that supplied it. Repeated numbers across types are factored only once, with the rarest exact source type as the primary sort key.

The API may return compact algebraic expressions instead of decimal strings. `RareSequences` deliberately skips those expressions and keeps decimal candidates only, so this route stays on the general-number GNFS path rather than introducing expression/SNFS handling. Before YAFU starts, every candidate is rechecked through `get_number`; only numbers still in FactorDB status `C` are sent to the factor runner. This includes residual C factors that appear as blockers of a sequence whose full terminal term has status CF.

`SequencePoolSize` is the maximum number of distinct, unattempted candidates saved for selection. `MaxCandidates` is the maximum number actually sent to YAFU. Candidate order is deterministic: exact rarest type first, then shortest blocker; capped types follow exact-count types. Each integer is attempted only once according to `results/sequence-frontier/auto-sweep/history.jsonl`; use `-RetryPreviouslyAttempted` to include prior numbers again. If a prior YAFU result exists, it is reused.

To use the previous single-type `list_sequences` strategy, select `-Source Sequences` explicitly. This still accepts `-SequenceType`, `-SequenceCategory`, `-SequenceSort`, `-SequenceDirection`, `-SequencePoolSize`, and `-MaxSequences`. For example, to inspect type 144 only:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSweep.ps1 -Source Sequences -SequenceType 144 -SequenceCategory -1 -MinDigits 30 -MaxDigits 89 -SequencePoolSize 100 -MaxSequences 5000 -MaxCandidates 5 -Threads 8
~~~

For the previous random C-table workflow, opt in explicitly with `-Source RandomC`. Only in that mode, `CountPerDigit` means the number requested for each exact digit length. For example, 90–110 digits with `CountPerDigit=3` asks for up to 63 candidates, and `MaxCandidates=5` then limits the number actually factored.

All sources save a decimal candidate CSV and a JSON metadata file under `results/sequence-frontier/`. `RareSequences` metadata records the scanned type range, counts and capped/limited status per type, unsupported type IDs, duplicate-source type IDs, and skipped compact-expression count. The legacy `Sequences` source records the sequence start, length, end kind, and blocker exponent / FactorDB ID.

At the end of each run, the sweep automatically prints the result for only the candidates selected in that run. `CreditedResponse` preserves the raw `report_factors` response field `credited`. `LeaderboardCounted`, `LeaderboardExcluded`, and `LeaderboardPending` are separate counts derived from `contributions.rows[].counted`. The API defines `contributions` as the account's credited factor contributions; its `counted` field only says whether each contribution counts for the factor leaderboards. Therefore, `counted=false` does **not** mean the factor was not credited to the account. Use `-NoSummary` to suppress the final lookup.

The client follows FactorDB's JSON-RPC 2.0 API. The documented endpoints `https://factordb.com/rpc` and `https://factordb.com:4059/rpc` are the same service; this repository uses the standard HTTPS `/rpc` endpoint. In `RareSequences` mode, `download_seq_ends` obtains the open-sequence blockers for each type; in legacy `Sequences` mode, `list_sequences` browses open sequences and their frontier factors. Both modes use `get_number` to recheck each selected blocker; `report_factors` submits verified factors; and `contributions` reads the signed-in account's credit ledger. In RandomC mode, `download` obtains random C-table candidates instead.

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSweep.ps1 -Source RandomC -MinDigits 90 -MaxDigits 110 -CountPerDigit 3 -MaxCandidates 5 -Threads 8 -NfsRuntimeSeconds 900 -MaxRuntimeSeconds 1800
~~~

In `RandomC` mode, candidates are sampled in random order from the downloaded CSV. `CountPerDigit` is the number of random C-table candidates requested for each exact digit length. For example, with `MinDigits=90`, `MaxDigits=110`, and `CountPerDigit=3`, the downloader asks for up to three C-table numbers at each of the 21 digit lengths: at most 63 candidates. `MaxCandidates` then limits the number sent to YAFU (five in the example). The sweep uses the FactorDB `download` method with `table=C`, exact `digits`, `count=CountPerDigit`, `random=true`, and `decimal=true`.

For every source, each number is attempted only once according to results/sequence-frontier/auto-sweep/history.jsonl; use `-RetryPreviouslyAttempted` to include prior numbers again. If a prior YAFU result exists, the sweep reuses that result instead of starting the factorization again.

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

The sweep is sequential, not a background service. Run it again to continue to the next unattempted sequence blockers (or to fetch another random C-table batch in RandomC mode). Requests are paced at about 1.5 per second, within FactorDB's guidance to keep automated traffic to a few requests per second and no more than three concurrent requests. If the download metadata records HTTP 429, the sweep does not start any factoring or reporting; it leaves the successful prefix in the CSV and stops. Wait before using that CSV in a later run. Logs, per-candidate JSON records, and history are kept below results/sequence-frontier/auto-sweep/.

## Discover, choose, and walk a sequence

For the workflow where you want to compare the blocking C sizes first and then choose a sequence, use:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Find-FactorDbWalkCandidates.ps1 -MaxSequenceType 144 -MinFactorDigits 30 -MaxFactorDigits 200 -MaxPagesPerType 2 -MaxTerms 10 -Threads 8 -NfsRuntimeSeconds 900 -MaxRuntimeSeconds 1800
~~~

The discovery script scans every type ID from 1 through `MaxSequenceType`. For each type it calls `list_sequences` with `all=true`, `end_kind=open`, and `sort=composite`; it follows the API's `next` cursor up to `MaxPagesPerType` pages. This preserves the mapping from the blocking C factor back to its exact sequence start and type. It ranks one row per sequence by the smallest eligible C factor's digit count, then by the number of sequences with eligible C factors found for that type. The table displays the type, start, current length, tracked state, and C factor sizes. Full candidate details are saved as CSV and JSON under `results/sequence-frontier/walk-discovery/`.

After showing the candidate table, the script asks for a `candidate_index`. Enter an empty line to stop without walking. To inspect and save candidates without prompting, add `-NoWalk`. If you have inspected the CSV and know the row, pass `-CandidateIndex N` to select that row directly.

`MaxPagesPerType` bounds discovery work. When the API has another page after the cap, the type's candidate count is marked as a lower bound. Increase this value if the sequence you want is not in the candidate file. `MaxSequenceType` is currently 144 by default; increase it when new FactorDB sequence types are added. If FactorDB returns HTTP 429, the completed prefix is saved and no walk starts.

The selected sequence is passed to `Invoke-FactorDbSequenceWalk.ps1`. The walker reads the current final term, takes the smallest eligible C factor, rechecks its FactorDB status, and invokes the existing ECM-pretest / general-GNFS factor-and-report pipeline. It then rereads the sequence. If a partial factorization leaves a new C cofactor, that residual C is considered next. If the sequence is tracked, the walker waits for FactorDB to append the next term; if it is untracked, it stops unless `-ExtendUntracked` was explicitly supplied. It never calls `extend_sequence` while a C blocker remains unresolved.

To walk the known type 144, start 692 sequence directly without running discovery:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Invoke-FactorDbSequenceWalk.ps1 -Type 144 -Start 692 -MaxTerms 10 -Threads 8 -NfsRuntimeSeconds 900 -MaxRuntimeSeconds 1800
~~~

Use `-NoSubmit` to test the factoring path without reporting factors. The default walk limit is 10 newly appended terms; `-MaxTerms` and `-MaxFactorAttempts` bound the run. A C that YAFU cannot split is not retried endlessly in the same walk; the script stops and preserves all run records and work directories. For an untracked sequence, `-ExtendUntracked` authorizes one-term extensions after the current frontier is completely factored.

## Follow one specific sequence

To inspect the exact FactorDB sequence page represented by a type/start pair such as type 144, start 692, use the read-only snapshot command:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Show-FactorDbSequence.ps1 -Type 144 -Start 692
~~~

It calls `sequence_status` and `sequence_view` with `extend=false`, prints whether the sequence is open, tracked, and ready to extend, and saves the full response as JSON. It does not create terms or change tracking.

`Start` is encoded using FactorDB's tagged target-object form: a decimal value such as `692` becomes `{"expr":"692"}`. To pass a stored FactorDB ID instead, use the explicit form `-Start 'id:12345'`.

FactorDB distinguishes tracked and untracked sequences. A tracked sequence advances automatically when its blocking composite is fully factored. An untracked sequence advances only when someone calls `extend_sequence` or uses the sequence page's Extend action. For type 144, a start of 692 is within the documented start threshold for tracking other sequence types, but tracking still requires an account with the required FactorDB permission. Check `tracked` in the snapshot before expecting automatic advancement.

The module now exposes guarded commands for direct sequence operations. First load it into the current PowerShell session:

~~~powershell
Import-Module .\sequence-frontier\SequenceFrontier.psm1 -Force
Get-FactorDbSequenceStatus -Start 692 -Type 144 | Format-List
~~~

Preview an explicit one-term extension without sending a write request:

~~~powershell
Invoke-FactorDbSequenceExtension -Start 692 -Type 144 -Steps 1 -WhatIf
~~~

To actually extend an untracked sequence, run the same command without `-WhatIf`, but only after `can_extend` is true:

~~~powershell
Invoke-FactorDbSequenceExtension -Start 692 -Type 144 -Steps 1
~~~

Tracking itself is also a write operation. Preview it first; enabling it changes FactorDB's tracking state and may extend the sequence immediately:

~~~powershell
Set-FactorDbSequenceTracking -Start 692 -Type 144 -Track $true -WhatIf
~~~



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

The offline tests cover frontier selection, decimal-string preservation, exact digit validation, sequence walk candidate extraction, WireTarget encoding, download/detail-option validation, and local factor-report validation.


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
