# Saber Drive Dev

[简体中文](README.md) · [Preview downloads](https://github.com/opekefuya64-oss/saber-drive-dev/releases/tag/v1.38.0-drive-preview.1) · [Build notes in Chinese](docs/build.md) · [GPL v3](LICENSE.md)

A personal development build of [Saber](https://github.com/saber-notes/saber/tree/4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0) for writing notes on Android and reading or annotating handouts on Windows. It uses a separate app identity and a local notebook. No Google account is needed for local work.

> [!IMPORTANT]
> Transfer your own files manually in this preview. The Google Drive lab works with generated examples only. Automatic uploads of personal notes and local offloading are disabled. Keep independent backups.

## Try the preview

| Package | Getting started |
| --- | --- |
| [Windows x64 installer](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-Windows-Setup.exe) | Install for the current user on Windows 10 or 11. Launch **Saber Drive Dev** from Start. |
| [Windows x64 portable](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-Windows-x64.zip) | Extract the whole folder before running `SaberDriveDev.exe`. Both Windows packages use the same notebook under `%LOCALAPPDATA%\SaberDriveDev\Notes`. |
| [Android 8+ APK](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-138015.apk) | Look for `com.adilhanney.saber.drivedev`. Keep the default local folder separate from the one used by upstream Saber. |
| [Example handouts](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-Samples.zip) | Compare an original, two annotated PDFs and their editable SBA files without signing in. |

The Windows binaries are unsigned. Android uses a dedicated development certificate. Check the [SHA-256 sums](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/SHA256SUMS.txt) before installation. If an update requires removing upstream Saber or clearing data, stop and verify the package.

## One handout, two useful formats

| Original page | Exported PDF with ink and highlighting |
| --- | --- |
| ![Vector addition before annotation](docs/media/zh-original.png) | ![The same page with red ink and a yellow highlight](docs/media/zh-ordered.png) |

1. Open `zh-ordered.pdf` from the examples. On Windows, press `F3` and search for **平行四边形法则**. The sample retains the original text and vector drawing. Scans without a text layer have no searchable text.
2. To start writing on the current page, select **新建批注副本**. Reopen the copy from recent notes to continue. Press `Ctrl+S` to request a save and `Ctrl+Shift+S` for export options.
3. Choose PDF for reading. Choose SBA to keep editable ink and attachments. Copy the SBA between devices and restore a separate copy. A lone `.sbn2` file can leave the handout behind.

## What has been tested

The editor saves a captured generation and schedules further saves for newer edits. A local operation journal and immutable snapshots protect the note body and attachments. Windows tests cover reading, local recovery, export and interrupted saves. The [performance results](docs/windows-build.md) include generated handouts up to 300 pages. [Android integration notes](docs/drive-phase-6.md) separate local and emulator checks from pending device validation.

The Android lab can publish test samples. Windows only reads sample files from Drive, although the OAuth `drive.file` scope can also permit writes. Real Google sign-in, long-lived authorization, remote write races and OPPO background behavior still need device testing. The design assumes one writer.

This is an independent preview. Thanks to [the original Saber contributors](https://github.com/saber-notes/saber/graphs/contributors). See [upstream releases](https://github.com/saber-notes/saber/releases) for official builds.
