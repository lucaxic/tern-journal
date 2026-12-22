# Tern Journal

A [Tern](https://stencil.so/tern) plugin for keeping daily notes in local Markdown files, with basic support for Vim keybindings.

> [!WARNING]
> I built this for personal use. It’s unstable and still in testing. **Back up your journal folder first.**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/journal-dark.png">
  <img src="assets/journal-light.png" alt="Tern Journal showing a winter photo of Mount Washburn, daily notes, a calendar, and tasks grouped by date.">
</picture>

## Install

```sh
tern plugin install https://github.com/lucaxic/tern-journal.git
```

## Usage

1. Open the command palette (`Ctrl+Shift+P` or `Cmd+Shift+P`) and run **Journal Settings**.
2. Choose a journal folder and a date format, such as `YYYY-MM-DD` or `YYYY/MM-DD`.
3. Run **Open Journal** to browse entries, newest first. Select a date in the calendar to jump to that day.
4. Double-click an entry to edit Markdown. Changes save automatically.

Use `- [ ]` to create a task. Click its checkbox in the preview or sidebar to mark it done.

Use **Retry** if reading or saving fails. If the file changed on disk, **Overwrite** replaces it with your edits. Resolve any save errors before closing Journal to avoid losing changes.
