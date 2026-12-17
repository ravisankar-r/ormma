# Supported file types

What Ormma indexes, what it skips, and the limits.

## Indexed

| Kind | Extensions |
|---|---|
| Notes | `.md` `.markdown` `.txt` `.text` `.rst` `.org` `.note` |
| PDFs (scanned pages are read with OCR) | `.pdf` |
| Saved web pages | `.html` `.htm` `.xhtml` `.webarchive` |
| Email | `.eml` `.emlx` |
| Subtitles and transcripts | `.vtt` `.srt` |
| Documents and books | `.rtf` `.rtfd` `.docx` `.epub` |
| Spreadsheets | `.csv` `.tsv` `.xlsx` |
| Presentations | `.pptx` |
| Images (read with OCR) | `.png` `.jpg` `.jpeg` `.heic` `.tiff` `.tif` `.webp` |

## Skipped

- Audio files (`.m4a`, `.mp3`, `.wav`, `.aiff`, `.caf`, `.ogg`, `.flac`, `.aac`). Ormma does not transcribe audio.
- Any other extension.
- Files over 30 MB.
- Empty files, and text files that are binary or cannot be decoded.
- Password-protected PDFs.
- Symlinks that point outside the folder you added.
- Hidden files, and folders such as `.git`, `node_modules`, `.build`, `.venv` and `Caches`.

## Limits

| Limit | Value |
|---|---|
| Largest file | 30 MB |
| OCR per PDF | At most 40 pages |
| Parse time | A file that takes too long to parse is cut off. |

Every skipped file is recorded with a reason. `ormma add` prints the reasons and the app lists them. See [the CLI reference](cli.md).
