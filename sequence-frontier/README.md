# Sequence Frontier

FactorDB が管理している数列・数表の未分解フロンティアを収集し、調査対象を選ぶための読み取り専用ツールです。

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

The default takes 3 random examples for each exact digit count and table: 42 small API requests, paced by the same 650 ms limiter as the other scripts. The sample count can be increased or reduced:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\Get-NumberCandidates.ps1 -MinDigits 100 -MaxDigits 100 -CountPerDigit 50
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
- Optionally reads FF_FACTORDB_API_TOKEN from the current PowerShell process environment.

For example, an API token can be provided for the current PowerShell session without putting it in a source file:

~~~powershell
$env:FF_FACTORDB_API_TOKEN = 'your-token'
~~~

## Safety and scope

This tool is read-only. It calls factor_tables, get_family, download, and get_number only. It does not call get_id with create=true, report_factors, or any other write method.

FactorDB says that stored IDs are permanent and that clients should not bulk-create arbitrary generated numbers. This tool therefore starts from FactorDB's existing table catalog instead of generating broad batches such as b^n-k.

A frontier is a candidate lead, not an ownership claim. Before spending substantial compute, inspect the number's current record with get_number (detail 2), check project reservations, and inspect any available SNFS polynomial.

## Local tests

No network access is needed for the selection tests:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\tests\Test-SequenceFrontier.ps1

The offline tests cover frontier selection, decimal-string preservation, exact digit validation, and download/detail-option validation.
~~~
