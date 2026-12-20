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
uv run --no-project python .\sequence-frontier\python\ff_sequence.py discover --max-sequence-type 144 --min-factor-digits 30 --max-factor-digits 200 --max-pages-per-type 2 --no-walk
~~~

The scanner pages through FactorDB's open sequences with C blockers. It ranks each
sequence by the smallest eligible blocking C size; the number of candidates in the
same type is the tie-breaker. CSV and JSON snapshots are saved under
results/sequence-frontier-python/walk-discovery/.

Remove --no-walk to select a candidate interactively. Use --candidate-index N to
select one directly. If HTTP 429 interrupts discovery, the partial snapshot is saved
but no walk starts.

### Re-rank an existing discovery without calling FactorDB again

The default ranking sorts by the size of the blocking C factor. To prioritize
sequences whose original start value has fewer decimal digits, use the JSON snapshot
already saved by a discovery run:

~~~powershell
uv run --no-project python .\sequence-frontier\python\ff_sequence.py rank --input-json .\results\sequence-frontier-python\walk-discovery\walk-candidates-20261220-201121.json
~~~

This reads the saved candidate data locally; it does not make FactorDB requests or
start factorization. The output is a new CSV/JSON pair in the same directory, sorted
by start-value digit count, then by the numeric start value, then by blocking C size.
Rows with a non-decimal start expression are placed last because their start-value
digit count cannot be inferred from the displayed expression.

To choose a candidate from this re-ranked list and start walking it without another
FactorDB discovery scan, add --walk. It prompts for candidate_index. Use
--candidate-index N together with --walk to select a row directly. FactorDB writes
remain disabled unless --submit is also specified.

For future discovery runs, add --priority start-digits to sort the live scan by
original start-value digit count from the outset.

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
