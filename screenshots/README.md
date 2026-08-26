# Screenshots

`canvas.png` is the full workflow rendered on a real n8n canvas, not a redrawn
diagram. It is produced by loading `workflows/support-deflection-desk.json` into
a throwaway n8n running in preview mode and photographing the editor, so node
shapes, icons and edge routing are exactly what you get on import.

Sticky notes are included, because in this template the notes carry the design
rationale for each segment and the canvas is meaningfully incomplete without
them.

`segment-a-knowledge-ingest.png`, `segment-b-deflection-pipeline.png` and
`segment-c-weekly-metrics.png` are the same canvas split one segment per image,
rendered without sticky notes so the flow itself is legible at feed size. The
splits are mechanical: each segment is trigger-rooted and shares no connection
with the others, which is why they can be cut apart cleanly at all.
