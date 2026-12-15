# Handoff: make the Ascender execution environment smaller and faster

## Problem statement

`ssimpson89/main-ee` builds the Ansible execution environment (EE) that Ascender
(`ctrliq/ascender`, an AWX fork) runs every job in. The Ascender container itself was
recently slimmed down by a major rewrite. The goal now is the same for the EE: a much
smaller image and faster job runs, while staying **fully compatible**. That means
Galaxy collections and their Python plugins (modules, filters, lookups, inventory,
callbacks) must keep working, and Ascender must keep getting its structured job
events through ansible-runner.

The user's preference: something like a Go engine (go-ansible) would be ideal, but
only if it supports collections, which in practice means Python plugins.

## How Ascender runs a job (what must not break)

- Ascender sends work over receptor to `ansible-runner worker`, which runs
  `ansible-playbook` from `PATH`. See `ascender/main/tasks/receptor.py` in `ctrliq/ascender`.
- ansible-runner sets `ANSIBLE_STDOUT_CALLBACK=awx_display` and points
  `ANSIBLE_CALLBACK_PLUGINS` at its own Python callback. That callback writes one JSON
  event per task and host, linked by `uuid` and `parent_uuid`. Ascender builds job
  output and host summaries from those events (`ascender/main/models/events.py`).
- Any engine replacement must therefore load a third-party **Python callback**, not
  just print Ansible-looking text.

## The current image (measured, amd64, published 2026-11-03)

- **Size:** 985 MB compressed in 24 gzip layers, 3.6 GB unpacked, 167,567 files.
  The base is Rocky Linux 10 with system Python 3.12, ansible-core 2.20.9,
  ansible-runner 2.4.3, 20 collections and receptor 1.6.8.
- **Biggest pieces:**

  | Piece | Unpacked | Compressed |
  | --- | --- | --- |
  | Azure SDK + msgraph | 1.4 GB | 165 MB |
  | google-cloud-cli (incl. its own bundled Python 3.14) | 0.9 GB | 175 MB |
  | pandas + numpy | 156 MB | 43 MB |
  | terraform | 120 MB | 35 MB |
  | receptor | 73 MB | 31 MB |

  About 1.1 GB of the unpacked size is `.pyc` bytecode.
- **What a job touches:** a typical job opens about 77 MB of the 3.6 GB.
- **Where the time goes:** each module run costs about 184 ms of Python on the target
  (AnsiballZ unpack and imports). The controller side is only about 10 ms per task,
  and ansible-runner adds about 0.25 s per job. So compiling the controller
  (Nuitka, mypyc, a Go rewrite of the runner) cannot help much.
- **Interpreters:** CPython 3.12, 3.13 and 3.14 performed the same. PyPy is not
  viable (it is at 3.11; ansible-core 2.20 needs 3.12+).
- **ansible-core 2.22** (released 2026-11-02) requires Python 3.13+, while Rocky 10
  ships 3.12. Any move past 2.21 needs a non-system interpreter.

## What was tried

| Option | Result |
| --- | --- |
| **Mitogen 0.3.55** (officially supports core 2.20 since 0.3.33) | 200 commands: 13.5 s → 3.4 s. Facts/become/copy/template play on 20 hosts through the runner worker: 23.4 s → 10.2 s, same events plus 2 deprecation warnings. Opt-in through environment variables. |
| **go-ansible** v0.149.0 (needs Go 1.27) | 20–100× faster on what it supports, but it has **no Python path at all**: an unknown module is a parse error. It failed on custom `library/` modules, collection filters and lookups, amazon.aws and ansible.windows. Under ansible-runner it produced only `verbose` text events. **Rejected.** |
| **ansible-core-rs** 0.18.0 (PyPI wheel) | Passed only the plain-builtin test. Its Python bridge crashed on every collection module, and it produced no structured events. **Rejected.** |
| **Volant** 0.1.0-beta.3 (Rust, GPL-3, `lorica-labs/volant`, built from source) | Passed all 10 compatibility cases plus an Azure module run: custom module, custom filter, collection filters and lookups, AWS and Azure modules. It loads ansible-runner's `awx_display` callback. 20 hosts × 10 commands: 13.1 s → 0.14 s. 20-host mixed play through `ansible-runner worker`: 28.3 s → 3.6 s, with the same 739 events, status and host results. |

The Volant caveats:
- **ansible-core 2.19 only** (the image ships 2.20). Tests used 2.19.12 in a venv.
- **A bug that drops events.** Volant sets the callback task `_uuid` to the task's
  file path; runner puts the uuid in event file names, so every
  `playbook_on_task_start` event was lost and its children had dangling
  `parent_uuid`s. Fixed by `prototype/volant/task-uuid.patch` (8 lines in
  `crates/volant/src/python/callbacks.py`: callbacks get a uuid5 of the path, and the
  engine keeps the path as its key). **Not submitted upstream.**
- **Stats format:** Volant lists every host (with 0) in `failures`/`skipped`.
  Ascender sums the values and reads each host with a default of 0, so this is harmless.
- **Maturity:** beta, single author.
- **Running it:** set `VOLANT_PYTHON=<python with ansible-core 2.19>` and
  `VOLANT_AGENT_DIR`. The local connection wants the agent named plain
  `volant-agent`.

## Slim image prototype (`prototype/slim/`, see `prototype/README.md`)

It starts from the published image, so it is a reshape rather than a fresh build.
`reshape.sh` does the following, then the final stage copies the result into layers
ordered by how often they change:

- Installs Mitogen, opt-in only.
- Zips the Azure family (azure, msgraph, msal, kiota). It is two zips with source and
  unchecked-hash bytecode, plus a lazy `sys.meta_path` finder (`lazyzip.py`).
- Runs gcloud on the system Python: the bundled Python 3.14 and its 18,737 3.14 `.pyc`
  files are removed and the SDK is recompiled for 3.12.
- Removes `ansible_test`, docs and man pages.

Results: gzip 985 → 730 MB, zstd 571 MB, unpacked 3.6 → 2.4 GB, about 104,000 files.
The compatibility suite and an Azure module behave the same as on the current image.
Azure imports are slower: 0.37 → 0.62 s.

Lessons from the zip work:
- **A zip left on `sys.path` (for example via `.pth`) costs every Python process about
  0.2 s**, because a missed import reads the zip's directory. Hence the lazy finder.
- A source-only zip makes each Azure import take about 4.4 s (it recompiles every time).
- **zipimport on Python 3.12 cannot read ZIP64**, and source + `.pyc` for the whole
  family is over 65,535 entries. Hence two zips, with directory entries only for PEP 420
  namespace packages (`azure/` needs one, or the import fails).
- Zip entries are compressed one file at a time, so the image layer can't recompress
  them. The zip saves disk and file count but makes the **pull bigger**. If pull size
  matters most, leave Azure as directories (a variant without zips is estimated at
  about 670 MB gzip).

## Other findings from research (not built)

- **Lazy pulling:** ghcr.io honours byte-range requests (tested: `206`), so
  eStargz/SOCI lazy pulling is possible. That needs a containerd snapshotter on the
  nodes. A job touches about 77 MB of the image.
- **Kubernetes image volumes** (beta and on by default in 1.33–1.35, reported GA in
  1.36) could mount the Azure SDK or gcloud only into the jobs that need them.
- **pandas** is used only by the `azure.azcollection` `azure_kql` inventory plugin.
  receptor may not be needed in job images; that was not confirmed in Ascender's code.

## Suggested next steps

1. Low risk: zstd compression and the layer split, and drop gcloud's bundled Python.
   Decide between zipping Azure (smaller disk) and keeping directories (smaller pull).
2. Mitogen as opt-in, tested on real SSH job templates.
3. Volant trial:
   - Get the task-uuid fix upstream.
   - Either build a 2.19-based variant or wait for Volant to support 2.20.
   - Add an `ansible-playbook` wrapper that selects Volant only when a job template
     sets an environment variable.
   - Test on SSH and Windows targets.
4. Open questions:
   - SSH-target performance for all options (everything here used `ansible_connection=local`).
   - arm64 (only amd64 was measured).
   - The 2.16 legacy variant (not examined).

## Where things are

- **The `main-ee` branch** `claude/loving-babbage-3n4b3h`, under `prototype/`:
  - `slim/Containerfile`, `reshape.sh`, `mkzip.py`, `lazyzip.py`
  - `volant/task-uuid.patch`
  - `README.md` with the measured numbers
  - this file
- **Build the slim prototype:** from `prototype/slim/`, run
  `touch ca.crt && docker build -f Containerfile --network host -t main-ee:proto .`
  (put a proxy CA in `ca.crt` if the build runs behind one).
- **Volant source:** `https://github.com/lorica-labs/volant`, built with
  `cargo build --release` and
  `cargo build -p volant-agent --release --target x86_64-unknown-linux-musl`.
