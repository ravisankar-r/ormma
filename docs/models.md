# Getting the models

Ormma needs two Core ML models (about 270 MB on disk). This page shows the two ways to get them.

Use one of the two. Most people should fetch.

## 1. Download the prebuilt models (recommended)

```bash
scripts/fetch-models.sh
```

`fetch-models.sh` downloads the prebuilt Core ML models (a zip of about 240 MB) into `Models/`.

Already have the zip? Use it without the network:

```bash
scripts/fetch-models.sh --from /path/to/ormma-models.zip
```

## 2. Export them yourself

```bash
scripts/export-models.sh
```

What it does:

- Creates `.venv`.
- Installs the pinned packages from `scripts/requirements-models.txt`.
- Downloads about 1 GB from Hugging Face.
- Converts the models to Core ML.
- Writes `Models/manifest.json`.

Things to know:

- You need Python 3.10 to 3.12 for this. You do not need Python otherwise.
- `Models/manifest.json` is tracked in git, so `git status` will show it as changed.
- The pinned package versions are untested. See the comments in `scripts/requirements-models.txt`.

To see what it would do without changing anything:

```bash
scripts/export-models.sh --dry-run
```

## What the integrity check does

| Step | What happens |
|---|---|
| Zip check | `fetch-models.sh` checks the zip's SHA-256, which is pinned in the script. |
| Scratch unpack | It unpacks the zip in a scratch folder. |
| Manifest check | It checks every file against the manifest inside the zip (`Models/manifest.json`). It stops if anything does not match. |
| Copy | Only then does it copy the files into `Models/`. |

`Models/` is never changed if a check fails. `scripts/build-app.sh` also checks the files and stops if `Models/` is missing.

In the app, open **Settings** (Command-comma), then **Privacy & Index**. "Model SHA-256 manifest" should say "Verified".

## For maintainers

`scripts/package-models.sh` zips `Models/` for a GitHub release. It prints the SHA-256 to pin in `scripts/fetch-models.sh`.

See also: [Troubleshooting](troubleshooting.md), [Architecture](architecture.md#models).
