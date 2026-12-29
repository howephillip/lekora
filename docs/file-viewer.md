# The file viewer (owner's report, 2026-12-25)

**The report:** an agent put two STL files (a water bottle and its cap) on a Board task. Tapping one opened a blank screen. The iPhone's own preview can't show STL, and Lekora handed it every file.

**The decision:** each file opens where it looks best, and the same way everywhere (Board tasks, chats, past chats).

| Files | Opened by |
|---|---|
| Photos, PDF, Word, Excel, PowerPoint, Pages, Numbers, Keynote, RTF, video, audio, USDZ | the iPhone's own preview, as before |
| 3D models: STL, 3MF, OBJ, PLY, GLB, glTF | Lekora's 3D viewer |
| CAD files: STEP (.step, .stp) and IGES (.iges, .igs) | Lekora's 3D viewer too (owner, 2026-12-29) |
| Web pages, Markdown, SVG, Mermaid, code, text, logs | Lekora, laid out like artifacts |
| CSV and TSV | Lekora, as a table with its header in view (the first 2,000 rows; the iPhone's preview showed a tiny one in a corner) |
| Anything else (other CAD programs' own files, zip…) | a page that says what it is, what to ask your agent for, and Share |

Nothing opens as a blank screen. An unknown file is looked at once it's on the phone: readable text opens as text; else the iPhone is asked whether it can show it.

## What you see
- **Rows:** a small picture of the model (or photo) in front of the name, and what it is: "3D model · 493 KB · Juniper".
- **The viewer:** Done, the file's name and what it is; at the bottom Share, and ‹ 1 of 2 › for the other files of the same task or message. It opens at once and loads inside.
- **3D models:** drag to turn, pinch to zoom, two fingers to move, double tap to see all of it. The size is always in sight ("54 × 54 × 166 mm").
  - **View:** from a corner, the front, the top and so on.
  - **See Inside:** a slider cuts it open from the side you're looking at; the cut material is orange.
  - **Measure:** tap two points.
  - **More:** the mesh, the plate, a color, details (triangles, parts, material, closed or with gaps), and See It in Your Room (the iPhone's AR, at real size).

## How it works
- `Views/Files/FileViewer.swift` decides (`FileOpening`) and holds the frame; every screen uses the one `.fileViewer(_:)`.
- 3D models are read and drawn on the phone: nothing is uploaded or loaded from the internet, and no library was added (`ModelReader` reads the files, SceneKit draws them). Web pages and Mermaid diagrams may load online parts, in the same sealed page as artifacts.
- STEP and IGES are exact shapes, so they're first turned into triangles by OpenCascade (`Views/Files/CADReader.swift`), at the file's real size, with its parts and colours. It runs on the phone, in a hidden web view that has only what's bundled in the app and no network: nothing is loaded, the file is handed in as bytes and nothing is written (private files too). A file up to 30 MB and 1.5 million triangles, with a minute to read it; past that, or if iOS ends the web view for memory, the page says so. Rows show a symbol, not a picture (reading takes too long for that). Not with the iPhone's Lockdown Mode on.
- A file is untrusted: counts and offsets are checked against the bytes there are, and a broken file ends in a sentence, not a crash. More than 2.1 million triangles (an STL of 100 MB): "too much detail", because it would use up the phone's memory.
- STL has no unit; it's read as millimetres, as 3D printers do. 3MF says its unit, glTF is in metres, OBJ and PLY don't say (shown without a unit).
- Pictures of models (up to 10 MB) are made on the phone once the row has been in sight a moment, not during a call, and kept in the caches folder.

- An ending can be wrong (a "PDF" that is a web page): text under a PDF, Office, photo or video ending opens as what it is.
- A file you just sent is copied when it's opened, so it stays open and shareable after it's delivered.
- A long file name keeps its ending when the plugin shortens it: the ending says how a file opens.

## Known limits
- See Inside: where separate solids overlap in one file, the inner one shows through the cut.
- Colors picked only in Bambu Studio or OrcaSlicer (filament colors) show as gray. Moving parts of a GLB are shown at rest.
- See It in Your Room is for models up to a million triangles, and needs a real iPhone to try.

## Not done
- Other CAD files (Fusion, SolidWorks, BREP and so on) aren't read. The page says to ask for an STL or 3MF copy.
- Changing a file from the viewer: ask in the task's comments or the chat.

## The one add-on
[occt-import-js](https://github.com/kovacsv/occt-import-js) 0.0.23 (npm), OpenCascade 7.6 compiled to WebAssembly, LGPL-2.1. Source: that repository and [OpenCascade](https://dev.opencascade.org). Its two files and both licence files are in `app/Lekora/Resources/CAD/`, unchanged and shipped with the app (the script is named `.js.txt` so Xcode copies it as a file). To change its version, replace those files.

## Tests
`LekoraTests/Files/`: every format with known sizes (STEP in millimetres and inches, IGES), cut-off and random bytes, which viewer opens what, wording, stepping, shared downloads. Simulator: a hollow bottle and its cap on a Board task and in a chat.
