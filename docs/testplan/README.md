# Apple client feature checklist

Separate **iOS** and **macOS** paths for developers and testers who know the app. Each item names a feature and a few things to check, not a test procedure. Results and notes stay separate per platform.

## Open

From the Apple repository root:

```sh
python3 -m http.server 8765 --bind 127.0.0.1 --directory docs/testplan
```

Open <http://127.0.0.1:8765>. No dependencies or build step. This serves the checklist, not the Chahua backend.

## Use

1. Choose a platform and record the build/device/server in **Run details**.
2. Test against a nonproduction server with disposable accounts, a peer client and owner/admin/member roles. Have media, files and enough history for paging. Push, external links and sharing need their normal signing/server setup.
3. Check each feature and choose **Acceptable**, **Needs work**, **Blocked**, or **Not applicable**. Note failures, blockers and exclusions.
4. Use search, status filters, **Next**, or **Next not run** to move through the list.
5. Export each platform's results. For separate iPhone/iPad or build runs, export before starting another run.

Missing prerequisites mean **Blocked**, not Acceptable. The progress bar counts recorded results, not passes.

## Save, export and reset

- Results save automatically in this browser on this host/port. They do not sync or upload.
- **Export backup** saves a restorable JSON (JavaScript Object Notation) file for the selected platform.
- **Export report** saves a Markdown review with results, notes and unresolved feature checks.
- **Restore backup** confirms before replacing the selected platform. Catalog version must match.
- **Run details → Start a new run…** confirms before clearing that platform's results, notes and details. No undo; export first. It does not reset app or server data.

Use one editing tab at a time. A conflicting tab, invalid data or failed save shows a warning; export before leaving if local saving fails. Browser cleanup, private browsing or changing host/port can lose local records. Do not record secrets or commit exports.

## Maintain

`plan.js` contains sections and items with `id`, `title`, `platforms`, and short `checks`. Name the feature and the visible result to check. Use plain wording; explain any term that is not clear from the app. Do not add setup scripts or detailed procedures.

Keep IDs stable so saved progress and backups remain valid. Wording-only changes retain the catalog version; incompatible changes need a new version. The shortened catalog keeps the original IDs and platform coverage.

`index.html`, `styles.css`, and `app.js` provide the static interface and local storage (`chahua-apple-testplan-v1`). Render imported text as text, not HTML. The guide is in English; its language item checks the app in English and both Chinese languages.
