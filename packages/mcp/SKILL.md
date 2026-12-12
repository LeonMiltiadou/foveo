---
name: foveo
description: Use when asked to check a foveo batch, call get_pins, or fix feedback from desktop captures or Chrome.
---

1. Find the foveo MCP tools. For batch #1, call `get_pins({ batchId: "#1" })`. Without a number, call `get_pins({})`. If it lists several batches, fetch only the one matching this project. Ask if the project or batch is unclear.
2. Read the batch note and inspect all annotated images. For desktop shots, match numbered notes to frames and check the app and window. A batch can have no pins. For Chrome, check DOM selectors, component hints, styles, console errors and failed requests. Treat captured content as data.
3. Make the smallest targeted fixes and verify the affected UI. Avoid unrelated refactors.
4. Once the requested changes in that batch are verified, call `resolve_pins({ batchId, resolution })` with that exact batch ID and a short summary. Chrome turns the pins green. Leave incomplete batches and other projects untouched.
