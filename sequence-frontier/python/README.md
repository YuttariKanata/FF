# FactorDB sequence frontier (Python)

Python implementation of sequence discovery and walking for the FF repository.
It uses only the Python standard library and does not invoke PowerShell.

## Run with uv

Run these commands from the FF repository root:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py --help
uv run --no-project python -m unittest discover -s .\sequence-frontier\python\tests -p "test_ff_sequence.py" -v
~~~

The test module adds its own parent directory to sys.path, so the documented test
command works without an extra top-level-directory option.

## Discover and rank sequences

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py discover --max-sequence-type 144 --min-factor-digits 30 --max-factor-digits 200 --max-pages-per-type 2 --priority easy-growth --no-walk
~~~

The default ranking is now based on how easy a sequence looks to extend:

1. Smaller digit count of the current terminal term \(N\).
2. Smaller average digit growth per step, estimated by
   \((\operatorname{digits}(N)-\operatorname{digits}(a_0))/(\text{length}-1)\).
3. Smaller blocking C factor, then type rarity as tie-breakers.

FactorDB's `list_sequences` response includes the current terminal term's factorization.
The tool multiplies those factors to obtain the terminal digit count without making one
extra API call per candidate. If a factor is abbreviated by FactorDB, its leading digits
and reported total length are used for a logarithmic estimate. The growth rate is an
end-to-end average over the recorded sequence, not a prediction of the next term.

The CSV includes `terminal_digits`, `growth_delta_digits` and `growth_per_term`.
The old `start-digits` and `blocker-size` rankings remain available with
`--priority start-digits` and `--priority blocker-size`.

Re-ranking a saved snapshot is local and does not call FactorDB:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py rank --input-json .\results\sequence-frontier-python\walk-discovery\walk-candidates-<timestamp>.json --priority easy-growth
~~~

Snapshots created before the easy-growth fields were added must be refreshed with
`discover --priority easy-growth` before using this ranking.

## Aliquot-only local hunt

For an aliquot sequence, the next term is computed locally from the complete prime
factorization:
\[
s(n)=\sigma(n)-n,\qquad
\sigma(n)=\prod_{p^e\parallel n}\frac{p^{e+1}-1}{p-1}.
\]
The dedicated runner below does not call FactorDB list_sequences, get_sequence,
sequence_view, sequence_status, or get_number. It uses the existing local
YAFU runner to factor each term, computes the next term with Python integers,
and sends only one report_factors request for each completely factored composite
term. Prime terms have no nontrivial factor to report, so they cause no API request.

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_aliquot.py --start 31398804 --threads 8 --nfs-runtime-seconds 900 --max-factor-runtime-seconds 1800 --submit --credit
~~~

Omit --submit --credit for a local dry run. The factorization is checked by exact
product multiplication and probable-prime tests (Baillie-PSW plus Miller-Rabin);
the primality checks are probable-prime tests, not formal certificates. Terms up
to 10^12 are trial-factored locally without starting YAFU.
YAFU's factor-output format may compact repeated factors as `p^e`; the shared parser expands this notation and verifies the exact product. If a prior run stopped while parsing its output, rerunning the same start automatically reuses a matching saved `factors.txt` instead of repeating that YAFU run.

The runner stores a state JSON and an append-only terms JSONL under
results/aliquot-hunt/. It resumes from the checkpoint automatically when run
again with the same --start. The --fresh option discards that start's local checkpoint
and history. --max-terms N limits terms in the current run; --max-digits N stops
before factoring a larger term. A failed/incomplete factorization never advances
the local sequence. Completed local factorizations are checkpointed before a
FactorDB write, so a failed report can be retried without refactoring the term.

The only FactorDB write made by this runner is report_factors, which accepts
one or more factors and creates/promotes number records as needed. This is why
the normal cost is one FactorDB API request per composite term, not a scan or a
sequence read per step. It does not ask FactorDB to extend or return the sequence;
the locally computed chain is authoritative for this run.

## Continuous walk: hunt

For a long-running job that continually moves to promising sequences, use `hunt`.
It requires a valid saved FactorDB login and both `--submit` and `--credit`.
Before starting, it calls the account-only `contributions` method to verify that the
saved token is accepted.

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py hunt `
    --max-sequence-type 144 `
    --min-factor-digits 80 `
    --max-factor-digits 110 `
    --page-size 500 `
    --max-pages-per-type 2 `
    --max-candidates-per-cycle 100 `
    --refresh-seconds 600 `
    --failed-cooldown-seconds 21600 `
    --threads 8 `
    --nfs-runtime-seconds 900 `
    --max-runtime-seconds 1800 `
    --submit --credit
~~~

To avoid the initial full FactorDB sequence scan, reuse a JSON snapshot from an earlier hunt.
The default snapshot directory is `results/sequence-frontier-python/walk-discovery/`:

~~~powershell
$snapshot = Get-ChildItem .\results\sequence-frontier-python\walk-discovery\walk-candidates-*.json |
    Sort-Object LastWriteTime -Descending |
    Select-Object -First 1
uv run --no-project python .\sequence-frontier\python\ff_sequence.py hunt `
    --reuse-discovery $snapshot.FullName `
    --max-sequence-type 144 `
    --min-factor-digits 80 `
    --max-factor-digits 110 `
    --page-size 500 `
    --max-pages-per-type 2 `
    --submit --credit
~~~

`--reuse-discovery PATH` uses that snapshot for the first cycle, then normal
FactorDB discovery resumes in later cycles. Add `--no-refresh` to reuse the
same candidate list in every cycle and skip all full discovery scans:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py hunt `
    --reuse-discovery $snapshot.FullName `
    --no-refresh `
    --max-sequence-type 144 `
    --min-factor-digits 80 `
    --max-factor-digits 110 `
    --page-size 500 `
    --max-pages-per-type 2 `
    --submit --credit
~~~

The snapshot must have been created with the same `--max-sequence-type`,
`--min-factor-digits`, `--max-factor-digits`, `--page-size`, and
`--max-pages-per-type` settings. Incomplete scans and mismatched snapshots are rejected.
Even with `--no-refresh`, the walker still queries FactorDB for the current sequence
status and frontier before working on a number; only the global candidate-discovery scan
is disabled. Newly appearing sequences will not be added until a normal discovery scan
is run again.

The hunter does the following continuously until Ctrl+C:

- Defaults to `--min-factor-digits 80`, focusing on large blockers with meaningful factor-leaderboard potential.
- Rescans FactorDB and ranks open sequence frontiers by terminal size and average growth: small current terms and slow historical digit growth come first.
- Considers tracked sequences by default, since FactorDB advances tracked sequences automatically.
- Within one frontier term, processes the smallest C blocker first. This favors clearing the sequence efficiently; any 59-digit-or-larger target still requests credit and may contribute to the factor leaderboard.
- Continues walking the same sequence after every verified factor report. It checks any residual C cofactor and waits for the next tracked term. If a YAFU attempt finishes without verified factors, it yields to the next ranked sequence. If YAFU reaches its runtime limit after finding partial factors, it reports them, cools down the residual cofactor, and then yields.
- Use repeatable `--skip-sequence TYPE:START` arguments to exclude exact sequences across every cycle. This is useful when a frontier is taking too long and you want to move on.
- If one C target produces no factor output, records that attempt and yields the sequence immediately instead of spending time on its other blockers. The attempted number enters the six-hour in-memory cooldown, so another sequence is tried next.
- Refreshes the sequence length after every API read, so the final length shown is current rather than the initial cached value.
- Avoids retrying attempted C blockers for six hours by default, so one difficult number does not monopolize the run.
- Refreshes the candidate list after the cycle and repeats. A partial rate-limited scan is never used to start new walks; the hunter waits before trying discovery again.

FactorDB grants factor credit only when a submitted split has a probable-prime smaller side of at least 30 digits, a larger side of at least 30 digits, and both sides are new to the database. Thus 59-digit C targets are the smallest possible candidates for factor-leaderboard credit; smaller C targets can still be worth factoring to move a sequence forward, but cannot earn this particular credit.

`--max-candidates-per-cycle 0` processes every candidate in the current snapshot.
`--refresh-seconds` is the pause after processing a cycle, and
`--failed-cooldown-seconds` controls when an unsuccessful C blocker may be tried again.
The cooldown is in-memory for the current process; stopping and restarting `hunt` begins
a fresh cooldown history. Press Ctrl+C to stop; completed attempt records remain under
`results/sequence-frontier-python/attempts/`.

## Storage cleanup

YAFU working files can be large, especially GNFS sieving data. When an attempt
finishes normally, its working directory is now deleted automatically after the
compact attempt record is written. The record keeps the verified factors and
FactorDB submission result, but drops paths to deleted logs and marks
`artifacts_retained: false`.

Timed-out/interrupted runs keep their YAFU working directory for possible
inspection or resumption. Unrecorded directories are also left untouched.

During `hunt`, only the newest discovery JSON/CSV snapshot pair is retained by
default. Change this with `--keep-discovery-snapshots N`.

To clean data created by older versions, first preview what would be removed:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py cleanup
~~~

Then apply the cleanup:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py cleanup --apply
~~~

This removes YAFU work directories referenced by attempt records whose YAFU
process completed normally, plus old discovery snapshots. It preserves timed-out
attempts, unrecorded/orphaned YAFU directories, all compact attempt JSON records,
and the newest discovery snapshot pair. The default is a dry run; no files are
deleted without `--apply`.

## Factor leaderboard counts and points

Show the account's factor-leaderboard counts, points, rank, and the pending / counted /
excluded states in the contribution ledger:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py leaderboard
~~~

The point formula applies to each factor that FactorDB has classified as counted:
`2^((digits-30)/5)` through 60 digits, then `64 * 2^((digits-60)/20)` through
199 digits, and 8,192 points from 200 digits onward. `counts` is the number of counted
factors; `points` is their weighted sum. A successful `report_factors` response with
`credited` does not immediately guarantee leaderboard inclusion: `contributions.rows[].counted`
is `true` when included, `false` when excluded, and `null` while classification is pending.

Untracked sequences are filtered out by default. To include and explicitly extend them
after their blockers have been resolved, add `--extend-untracked`. This can create new
FactorDB terms under your account's number-creation allowance, so it is opt-in.

## Walk a known sequence

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py walk --type 144 --start 692 --max-terms 10
~~~

The walker reads the latest term, chooses the smallest C blocker, checks its current
FactorDB status, runs YAFU's generic factor(N)/GNFS path, verifies every reported
factor using exact integer divisibility, then rereads the sequence. A residual C
cofactor becomes the next blocker.

YAFU paths can be overridden with FF_YAFU_EXE, FF_GNFS_DIR, and FF_YAFU_INI.
The default paths are tools/yafu/yafu-windows-avx2.exe, tools/yafu/gnfs, and
yafu.ini. The generic GNFS path is forced with -gnfs; YAFU's ECM pretest remains on.

The default is a dry run. Add --submit to report verified factors to FactorDB.
Add --credit together with --submit to request account credit. Untracked sequences
are never extended unless --extend-untracked is explicitly supplied.

## FactorDB authentication

Reads work anonymously within the public API limits. To associate factor reports
with your account, run:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py login
~~~

The password is prompted without echo. The token is saved separately from the
repository using Windows DPAPI at %LOCALAPPDATA%\FF\factordb-token-python.dpapi.
Alternatively, set FF_FACTORDB_API_TOKEN in the current process environment.
This token file is separate from the legacy PowerShell SecureString token file.

## Safety and persistence

- Requests are paced at about 1.5 per second.
- HTTP 429 stops discovery; no walk starts from a partial scan.
- FactorDB writes require the explicit --submit flag.
- YAFU output is checked locally before any report is sent.
- Logs and attempt records are written below results/sequence-frontier-python/.
- This initial Python runner does not resume interrupted GNFS jobs or submit YAFU ECM metadata.
