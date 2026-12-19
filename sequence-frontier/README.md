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

This tool is read-only. It calls factor_tables and get_family only. It does not call get_id with create=true, report_factors, or any other write method.

FactorDB says that stored IDs are permanent and that clients should not bulk-create arbitrary generated numbers. This tool therefore starts from FactorDB's existing table catalog instead of generating broad batches such as b^n-k.

A frontier is a candidate lead, not an ownership claim. Before spending substantial compute, inspect the number's current record with get_number (detail 2), check project reservations, and inspect any available SNFS polynomial.

## Local tests

No network access is needed for the selection tests:

~~~powershell
pwsh -NoProfile -File .\sequence-frontier\tests\Test-SequenceFrontier.ps1
~~~
