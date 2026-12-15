# Prototypes: a smaller, faster execution environment

Experiments, not part of the build. Nothing here is wired into CI or the
published images. Every number below was measured on one x86_64 build host,
local connections only (no SSH targets), against
`ghcr.io/ssimpson89/main-ee:latest` as published on 2026-11-03.

## slim/: the same contents, reshaped

`slim/Containerfile` starts from the published image, changes it with
`reshape.sh`, then lays the result down in layers ordered by how often they
change. Build it from this directory:

```bash
touch ca.crt   # or the CA of your HTTPS proxy
docker build -f Containerfile --network host -t main-ee:proto .
```

What it changes:

- Mitogen 0.3.55 is installed but **not** enabled. A job opts in with
  `ANSIBLE_STRATEGY=mitogen_linear` and
  `ANSIBLE_STRATEGY_PLUGINS=<site-packages>/ansible_mitogen/plugins/strategy`.
- The Azure SDK family (azure, msgraph, msal, kiota, about 59,000 files) is
  two zips holding source and bytecode, under `/opt/azure-sdk`. `lazyzip.py`
  is a finder that opens them only when one of those packages is imported:
  a zip left on `sys.path` costs every Python process about 0.2 s, Azure or
  not. It is two zips because one would pass 65,535 entries, which needs
  ZIP64, and zipimport reads ZIP64 only from Python 3.13 on. The dist-info
  directories stay in site-packages, so pip and `importlib.metadata` still
  see the packages.
- gcloud runs on the system Python (`CLOUDSDK_PYTHON`). Its bundled 3.14
  interpreter and the 18,737 bytecode files compiled for it are gone, and
  the SDK is recompiled for 3.12.
- `ansible_test`, docs and man pages are removed.

| | Published | Prototype |
| --- | --- | --- |
| Compressed, gzip | 985 MB | 730 MB |
| Compressed, zstd | not measured | 571 MB |
| Unpacked | 3.6 GB | 2.4 GB |
| Files | 167,567 | about 104,000 |
| `ansible-playbook --version` | 256 ms | 240 ms |
| Azure import set | 367 ms | 622 ms |
| `gcloud --version` as uid 1000 | 312 ms | 314 ms |

The ten-playbook compatibility suite and an Azure module run (which gets as
far as its authentication call) behave the same on both.

The Azure zips trade compressed size for disk: entries are compressed one
file at a time, so the layer cannot recompress them. A first attempt that
zipped source only came to 577 MB gzip but took 4.4 s per Azure import. If
pull size matters more than disk, leave Azure as directories and keep the
rest.

## volant/: a faster engine that keeps Python plugins

[Volant](https://volant.sh) is a Rust reimplementation of
`ansible-playbook` (beta, GPL-3.0-or-later) that keeps ansible-core in a
Python helper for collection modules, filters, lookups and callbacks. It
supports ansible-core **2.19 only**; these runs used ansible-core 2.19.12 in
a venv inside the published image.

- It passed all eleven compatibility cases, including a custom module in
  `library/`, a custom filter plugin, collection filters and lookups, and
  amazon.aws and azure.azcollection modules.
- Through `ansible-runner worker`, which is how Ascender runs a job, it gave
  the same 739 events as ansible-core on a 20-host play with a failing host,
  in 3.6 s instead of 28.3 s.
- That needed `task-uuid.patch`: Volant gives a task its file path as a
  uuid, and ansible-runner names event files after the uuid, so every
  `playbook_on_task_start` event was lost and its children pointed at
  nothing. The patch hands callbacks a uuid derived from that path.

go-ansible and ansible-core-rs were tried too and are not candidates:
go-ansible runs no Python at all, and ansible-core-rs failed every
collection module and produced no structured events.
