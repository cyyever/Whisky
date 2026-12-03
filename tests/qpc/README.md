# QPC conformance and macOS leaf path

Run the upstream Wine/Proton `dlls/ntdll/tests/time.c` without changing its
assertions, followed by extra QPC checks for the macOS implementation:

```sh
bash tests/qpc/run.sh
# Test a separate Wine installation:
bash tests/qpc/run.sh /path/to/Wine
```

The runner builds i686 and x86_64 executables with the repository's LLVM MinGW
toolchain and creates its own prefix. It tests the default implementation,
retains logs and executables, and stops only that prefix's wineserver on exit.
It does not launch, patch or stop a game. `fast_path=unavailable` means the Wine
installation has no leaf path; `enabled`/`disabled` reads the actual
loader-published flag. The runner requires the leaf to be enabled on the test
host when the export exists. An older installation without the export is
explicitly reported as baseline-only. To compare versions, run the script
against each Wine installation; no runtime environment switch is needed.

The upstream time suite includes NT counter success/error handling and a
Windows shared-data QPC bypass test. That bypass test is marked TODO and
returns early on this Wine implementation: passing the suite alone does not
validate our fast path. `stress.c` therefore also checks:

- QPC frequency agrees with the unchanged NT syscall; successive values never
  decrease and lie between surrounding NT counter reads.
- Four workers retain TLS, last-error and x87/MXCSR control settings while a
  controller performs 1,000 suspend/context/resume cycles and queues 1,000 APCs.
  APC callbacks check QPC and TLS too.
- A separate child process exchanges 256 timestamps with its parent; each
  lies between the parent's surrounding NT reads and has the same frequency.
- A 250 ms thread sleep advances QPC. This is not a system suspend/resume test.
- Three one-million-call rounds measure QPC, RtlQPC and NtQPC separately, using
  the unchanged NtQPC to time them. Performance is reported, not asserted.

`debugger.c` additionally starts a debugged child and enables single-stepping
around each of ten QPC calls. It requires both boundary breakpoints for every
call, single-step events and successful child completion, with a 30-second
deadline. It inserts no software breakpoints into Wine or game code. WoW64
delivers fewer single-step events than x86_64 with both implementations; this test does not
establish instruction-by-instruction coverage of the native clock in WoW64.

The standalone Wine test wrapper provides its own bounded thread-local debug
string buffers. It must not implement `__wine_dbg_strdup` using
`wine_dbg_sprintf`, which calls `__wine_dbg_strdup` recursively.

## Mechanism

`patches/proton-wine/0028-ntdll-macos-qpc-leaf.patch` automatically enables a leaf
for macOS x86_64 with a 1:1 Mach timebase. The loader warms the Darwin clock
bindings, then enables a narrow dispatcher branch for this one Unix entry.
The leaf uses the Windows calling convention, stays on the user stack and
reads `mach_continuous_time() / 100`, retaining the existing 10 MHz clock.
The output is a PE-local variable, copied to the caller in PE code. Every
other Unix call retains the existing dispatcher. Unsupported platforms and
timebases retain the original QPC syscall path.

This changes Wine only; it requires no game EXE, import-table or call-site
modifications. Rebuild Wine and restart its processes to use it; no environment
variable or game setting is required.

The leaf relies on the Darwin x86 clock implementation being independent
of TLS: it runs with the Windows TEB in GS. The local stress results do not
establish that property for future macOS/Rosetta versions or injected native
instrumentation. The local debugger test passes, subject to the WoW64 coverage
limit above. System sleep/wake and actual game frame times have not been tested
with this path.

## Local result, 2026-12-03

Apple M2, macOS 27.2.1, Rosetta, temporary Wine installation. The installed game
runtime was not replaced. With automatic selection and no environment setting,
both architectures reported `fast_path=enabled` and each completed
**10,657 upstream checks, 0 failures, 2 expected TODOs**. The TODOs
concern shared-data system time ordering and the unimplemented Windows QPC
bypass test. Both supplemental stress runs passed.

Both debugger runs also passed: each child completed ten individually
stepped QPC calls, reached all 21 expected breakpoints (including startup),
and exited successfully. Single-step events were 270 for i686 and 1,462 for
x86_64. Earlier checks of the original syscall implementation also passed
(240 and 322 events respectively).

Median nanoseconds per call across three rounds:

| API / architecture | Original syscall build | Automatic leaf build |
| --- | ---: | ---: |
| QPC / i686 | 459.92 | 59.69 |
| RtlQPC / i686 | 458.06 | 55.52 |
| NtQPC / i686 (reference) | 464.87 | 454.69 |
| QPC / x86_64 | 400.52 | 26.24 |
| RtlQPC / x86_64 | 414.85 | 25.80 |
| NtQPC / x86_64 (reference) | 401.06 | 391.71 |

The automatic leaf build's stress workers completed 15,696,992 calls for i686
and 68,869,536 for x86_64, with no reported failures.
This measures API overhead, not game FPS. Faster QPC also does not shorten a
game's intentional one-second calibration loop.

The runner prints the artifact directory containing each test's full log.
