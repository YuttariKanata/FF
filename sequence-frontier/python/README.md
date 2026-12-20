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

## Continuous walk: hunt

For a long-running job that continually moves to promising sequences, use `hunt`.
It requires a valid saved FactorDB login and both `--submit` and `--credit`.
Before starting, it calls the account-only `contributions` method to verify that the
saved token is accepted.

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py hunt `
    --max-sequence-type 144 `
    --min-factor-digits 30 `
    --max-factor-digits 200 `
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

The hunter does the following continuously until Ctrl+C:

- Rescans FactorDB and ranks open sequence frontiers by terminal size and average growth.
- Considers tracked sequences by default, since FactorDB advances tracked sequences automatically.
- Walks a selected sequence without a term-count or factor-attempt-count limit. When its frontier cannot be factored, is outside the configured digit window, or does not advance during the wait window, it yields to the next candidate.
- Avoids retrying the same C blocker for six hours by default, so one difficult number does not monopolize the run.
- Refreshes the candidate list after the cycle and repeats. A partial rate-limited scan is never used to start new walks; the hunter waits before trying discovery again.

`--max-candidates-per-cycle 0` processes every candidate in the current snapshot.
`--refresh-seconds` is the pause after processing a cycle, and
`--failed-cooldown-seconds` controls when an unsuccessful C blocker may be tried again.
The cooldown is in-memory for the current process; stopping and restarting `hunt` begins
a fresh cooldown history. Press Ctrl+C to stop; completed attempt records remain under
`results/sequence-frontier-python/attempts/`.

Untracked sequences are filtered out by default. To include them and explicitly authorize
one-term extensions after their current frontier is fully factored, add `--extend-untracked`.
Without that flag, the hunter never extends an untracked sequence.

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
