# Kynea-structured factorization with CADO-NFS

This is the active structure-aware factorization workflow for the Kynea family

\[
K_n=(2^n+1)^2-2.
\]

The initial target is \(K_{244}\). FactorDB's family snapshot contains five known prime factors and one 114-digit composite cofactor \(C\).

The previous YAFU experiment is retained for its logs and history, but new NFS experiments should use the CADO-NFS workflow below.

## 1. The exact SNFS polynomial pair

For even \(n\), put \(m=2^{n/2}\). Then

\[
K_n=m^4+2m^2-1.
\]

For \(n=244\),

\[
m=2^{122},\qquad f(x)=x^4+2x^2-1,\qquad g(x)=-x+2^{122}.
\]

The resultant is

\[
\operatorname{Res}(f,g)=f(2^{122})=K_{244}.
\]

Because \(C\mid K_{244}\),

\[
\operatorname{Res}(f,g)\equiv0\pmod C.
\]

This gives CADO-NFS an explicit SNFS polynomial pair instead of asking a generic polynomial selector to rediscover the special form.

The algebraic polynomial \\(f\\) is monic and primitive. It is irreducible over \\(\\mathbb Q\\), since \\(f(x+1)=x^4+4x^3+8x^2+8x+2\\) is Eisenstein at 2. Its discriminant is \\(-1024\\), with signature \\((r_1,r_2)=(2,1)\\). The rational polynomial \\(g\\) is linear.

Every odd prime divisor \(p\) of \(K_n\) also satisfies

\[
(2^n+1)^2\equiv2\pmod p
\quad\Longrightarrow\quad
\left(\frac2p\right)=1
\quad\Longrightarrow\quad
p\equiv\pm1\pmod8.
\]

The preparation program verifies the exact product of FactorDB's listed factors, the digit counts, the modulo-8 condition, and the common-root divisibility before it writes the polynomial file.

## 2. Why WSL2 is required

The current CADO-NFS project explicitly says that native Windows support has been abandoned and recommends WSL2. The current 3.x source requires GCC 10 or newer, C++20, CMake 3.18 or newer, and Python 3.8 or newer. Ubuntu 22.04 or 24.04 under WSL2 is a suitable starting point.

If WSL2 and an Ubuntu distribution are not installed, open an elevated PowerShell and run:

~~~powershell
wsl --install -d Ubuntu-24.04
~~~

Restart Windows if requested, start Ubuntu once, and create its Linux user. Check the installed distributions from PowerShell with:

~~~powershell
wsl --list --verbose
~~~

The Ubuntu distribution used by wsl.exe should show version 2 and should be the default distribution.

## 3. Install and build CADO-NFS

Run from the FF repository root in PowerShell:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\cado-nfs\Install-CadoNfsWsl.ps1 -BuildJobs 8
~~~

The installer uses sudo apt-get to install build dependencies, clones the official repository into ~/src/cado-nfs inside the WSL Linux filesystem, and builds it with make -j8.

The CADO source, binaries, and large NFS work files stay in the WSL Linux filesystem. Only the small FactorDB JSON snapshot and the FF scripts are read through /mnt/c; this avoids putting the large relation database on the Windows-mounted filesystem.

The default source location expected by the runner is:

~~~text
/home/<WSL-user>/src/cado-nfs
~~~

If CADO-NFS is already installed elsewhere, set CADO_NFS_HOME in the WSL environment before running the launcher.

## 4. Offline preparation tests

The polynomial preparation code uses only Python's standard library. Run its tests from PowerShell:

~~~powershell
py -3 -m unittest discover -s .\sequence-structured\cado-nfs\tests -p 'test_*.py'
~~~

The existing PowerShell structural tests remain useful too:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\tests\Test-KyneaStructure.ps1
~~~

## 5. Run the SNFS experiment

The PowerShell launcher:

1. reads the latest local K244 family JSON (or the path passed with -FamilyJson);
2. re-verifies the exact factor product and polynomial congruence;
3. checks the current FactorDB cofactor status, decimal value, and reservation metadata using a read-only request;
4. converts the paths to WSL paths;
5. generates a CADO-NFS .poly file and runs CADO-NFS in WSL2.

Run:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\cado-nfs\Invoke-KyneaCado.ps1 -Mode SNFS -Threads 8 -RunLabel snfs-imported
~~~

The generated CADO-NFS polynomial file has the form below (the n: value is the current 114-digit cofactor):

~~~text
n: <114-digit cofactor>
skew: 1.0
c0: -1
c2: 2
c4: 1
Y0: 5316911983139663491615228241121378304
Y1: -1
~~~

CADO-NFS's polynomial format supports the legacy c_i/Y_i form. The c_i coefficients define side 1 and Y0,Y1 define side 0. The imported polynomial is supplied through tasks.polyselect.import; polynomial search is disabled with tasks.polyselect.admin=0, tasks.polyselect.admax=0, and tasks.polyselect.adrange=0. This is the documented CADO-NFS procedure for using a supplied SNFS polynomial.

The initial skew: 1.0 is a starting value, not a claim that skew optimization has been completed. The first experiment will tell us whether this polynomial pair and initial skew are usable. We will tune the skew and sieve parameters from CADO-NFS's output rather than copying the F9 or generic c115 parameters blindly.

The runner uses CADO-NFS's automatically selected size parameters for the 114-digit target, while importing the explicit quartic polynomial. The special-q side is set to 0, the rational side in this polynomial-file convention.

## 6. Generic GNFS baseline

To compare against CADO-NFS's ordinary GNFS polynomial selection on exactly the same 114-digit cofactor, run:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\cado-nfs\Invoke-KyneaCado.ps1 -Mode GNFS -Threads 8 -RunLabel gnfs-baseline
~~~

GNFS mode does not import the Kynea polynomial. CADO-NFS uses its ordinary size-based parameter selection and GNFS polynomial selection.

The comparison should include polynomial-selection time, relation yield, filtering, matrix dimensions, linear algebra, square root, and total wall time. A shorter polynomial-selection phase by itself is not sufficient evidence of an overall speedup.

## 7. Resume an interrupted CADO-NFS run

CADO-NFS stores snapshots and intermediate state in its work directory. To continue the same run, use the same mode, thread count, and run label with -Resume:

~~~powershell
pwsh -NoProfile -File .\sequence-structured\cado-nfs\Invoke-KyneaCado.ps1 -Mode SNFS -Threads 8 -RunLabel snfs-imported -Resume
~~~

Do not reuse a run label for a fresh experiment. Choose a new label instead, for example snfs-skew2. SNFS and GNFS have separate work directories.

The work directories are under ~/.local/state/ff-cado/ inside WSL2. The generated .poly file and target manifest are under ~/.local/share/ff-cado/. The Windows repository's results/ directory is not used for the large CADO-NFS relation database.

## 8. Scope of this experiment

CADO-NFS is an established implementation of NFS; this workflow does not claim a new NFS algorithm. The structure-specific contribution is the exact Kynea recognition, verified resultant relation, manually supplied SNFS polynomial pair, and a controlled comparison against GNFS on the same cofactor.

If the first SNFS run is viable, the next research task is to optimize the skew and factor-base/sieving parameters for this particular quartic-linear pair. We should only call the method advantageous after comparing the full CADO-NFS pipeline against its GNFS baseline.
