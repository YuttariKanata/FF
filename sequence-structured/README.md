# Kynea-structured factorization

This folder contains a first structure-aware factoring workflow for the Kynea family

\[
K_n=(2^n+1)^2-2.
\]

The initial target is \(K_{244}\), whose FactorDB family snapshot reports five known prime factors and one 114-digit composite cofactor.

## Why this is a special-form target

For even \(n\), put \(m=2^{n/2}\). Then

\[
K_n=m^4+2m^2-1.
\]

For \(n=244\),

\[
m=2^{122},\qquad f(X)=X^4+2X^2-1,
\qquad f(m)=K_{244}.
\]

Thus, if \(C\mid K_{244}\) is the remaining FactorDB cofactor,

\[
f(2^{122})\equiv0\pmod C.
\]

This is exactly the kind of small-coefficient, common-root representation used by the Special Number Field Sieve (SNFS). The quartic polynomial has discriminant \(-1024\) and signature \((r_1,r_2)=(2,1)\).

There is also a cheap necessary condition on every odd prime divisor \(p\) of \(K_n\):

\[
(2^n+1)^2\equiv2\pmod p
\quad\Longrightarrow\quad
\left(\frac2p\right)=1
\quad\Longrightarrow\quad
p\equiv\pm1\pmod8.
\]

The code verifies this condition for FactorDB's known prime factors and checks the full exact product before starting any factorization.

## Run the exact structural checks

From the FF repository root:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\tests\Test-KyneaStructure.ps1
~~~

The test is offline. It checks the quartic identity, exact product reconstruction, the cofactor's 114-digit size, and the modulo-8 condition.

To inspect the target and command line without starting YAFU:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\Invoke-KyneaSNFS.ps1 -PrepareOnly
~~~

Each run is isolated under a workspace label (default: `default`). For a separate trial, use `-RunLabel degree-auto` or another label containing only ASCII letters, digits, `_`, and `-`. The runner uses the latest local file matching:

results/sequence-frontier/family-2_n_1_2-2-244-*.json

You can pass -FamilyJson with a path to select a specific snapshot.

## Run the structure-aware SNFS attempt

~~~powershell
pwsh -NoProfile -File .\sequence-structured\Invoke-KyneaSNFS.ps1 -Mode SNFS -Threads 8 -NfsRuntimeSeconds 3600 -MaxRuntimeSeconds 3900
~~~

The command sent to YAFU uses the expanded power sum:

~~~text
snfs(2^488+2^245-1, <114-digit cofactor>)
~~~

This makes the common root explicit: with m=2^122, the input is m^4+2*m^2-1. Here b=2 and p=122, within YAFU's documented common-root search range.

The runner forces degree 4 by default and asks YAFU to test-sieve its best SNFS polynomial candidates above 100 digits. The current YAFU documentation describes SNFS input as snfs(expression, cofactor), and documents polynomial detection for sums in a common root m=b^p. Here m=2^122, and the coefficients of m^4+2m^2-1 are all small. YAFU's -degree 4 option is used to focus the first experiment on this natural quartic.

If the bundled YAFU build does not recognize -degree, rerun with -AutoDegree; this lets YAFU choose the degree. Do not delete an existing workspace to retry: use a fresh workspace or inspect its state first.

## Run the generic NFS baseline

The comparison target must be exactly the same 114-digit cofactor. The GNFS mode runs NFS polynomial selection on that cofactor without the parent Kynea expression:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\Invoke-KyneaSNFS.ps1 -Mode GNFS -Threads 8 -NfsRuntimeSeconds 3600 -MaxRuntimeSeconds 3900
~~~

The GNFS run passes `-gnfs` to suppress automatic SNFS selection, so this is a GNFS-vs-SNFS comparison on exactly the same 114-digit cofactor. Both modes use separate workspaces, each with its own run label (default `default`):

- results/sequence-structured/Kynea-244/SNFS/default
- results/sequence-structured/Kynea-244/GNFS/default

Compare wall time, polynomial-selection output, relation yield, filtering, matrix dimensions, and whether a nontrivial factor is found. A shorter polynomial-selection phase alone is not enough; the full relation collection and post-processing costs matter.

## Safety and resume behavior

- Before a run, the script makes one read-only get_number request for the cofactor ID in the saved JSON.
- It verifies that the cofactor is still status C, that the decimal value is unchanged, and that no reservation-managed project is reported.
- It does not call any FactorDB write method and never submits factors.
- The YAFU workspace, standard-output/error logs, YAFU log, and result manifest are written under results/sequence-structured/ (ignored by Git). Factors printed by YAFU are retained in the logs.
- A pre-existing YAFU state is never overwritten unless -Resume is supplied.
- -SkipFactorDbCheck is available only when the user has already checked the current FactorDB status and project reservations manually.
- The outer timeout kills the YAFU process tree if the inner NFS timeout fails to return. A forced kill may prevent a clean checkpoint; inspect the workspace before trying -Resume.

## Scope of this first implementation

SNFS is an established algorithm; this folder does not claim to invent a new NFS variant. The structure-specific part is the Kynea recognition, exact cofactor verification, quartic relation, and controlled SNFS/GNFS experiment. The benchmark will tell us whether the sequence structure gives a practical advantage on this target. If it does, the next step is to implement and profile a Kynea-specific polynomial/sieving layer rather than assume that the residue condition alone makes ECM faster.
