# PhotoNotes

A small UIKit sample app used as a fixture for testing the previewd live-preview tool.
It has two screens, Notes and Settings, picked with `--screen notes|settings`.
`--flawed` makes Notes deliberately bad: low-contrast hint, a 76x30 Save button, clipped rows.
`Sources/Metrics.swift` holds constants an edit-and-reload test can change; `.tailscode/preview/screens.json` lists the screens.
Build it with xcodegen on a Mac; the generated project is never committed.
