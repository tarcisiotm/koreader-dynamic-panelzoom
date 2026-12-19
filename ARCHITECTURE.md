# Architecture: quick start

A KOReader plugin that replaces the built-in Panel Zoom with its own panel detection and a panel-by-panel viewer. Classes and methods are annotated in the code; this page is the map.

## Files (`dynamic_panelzoom.koplugin/`)

| File | Role |
|---|---|
| `_meta.lua` | Plugin name and version. |
| `main.lua` | `PanelZoomIntegration`, the plugin. Hooks KOReader's Panel Zoom, holds the settings and menus, detects and caches panels, sorts them into reading order, drives page changes, and opens every viewer. |
| `panel_viewer.lua` | `PanelViewer`: full-screen widget showing one panel. Its tap zones, keys and gestures call back into `main.lua`. |
| `spread_viewer.lua` | `SpreadViewer`: Continuous Reading Mode. Pages side by side on one strip, with pan and zoom across pages. |
| `quick_menu.lua` | `QuickMenu`: bottom bar opened from the bottom-right corner, with a status row and rows of action buttons. |
| `page_raster.lua` | `PageRaster`: small RGB copy of a page, used for detection. |
| `gutter_panel_detector.lua` | `GutterPanelDetector`: experimental detector that finds panels from the gutters between them. |
| `gutter_separators.lua` | `GutterSeparators`: cuts art that crosses a gutter; used by the gutter detector. |
| `gutter_integration.lua` | `GutterIntegration`: glue between `main.lua` and the gutter detector (presets, options, result checks, its menu). |
| `panel_guide.lua` | `PanelGuide`: guide to the tap areas and gestures, drawn over the faded screen. Its area sizes must match `PanelViewer`'s. |
| `panel_debug_overlay.lua` | `PanelDebugOverlay`: shows the detected panels on the whole page, for checking detection. |

## Main flows (all in `main.lua` unless noted)

**Opening panel view**
`onIntegratedPanelZoom` → `importToggleZoomPanels` (detect, or reuse the cache) → `displayCurrentPanel` → `PanelViewer`.
The first time (`guide_shown`), `showGuide` opens `PanelGuide` on top. `_nextIsOnRight` decides which side is "next", for the guide and the taps.
Auto-start (optional, comics): `onReaderReady` → `_scheduleAutoStart` (sets view mode page, fit full page) → `onIntegratedPanelZoom`.

**Detection**
`importToggleZoomPanels` picks one detector:
- `analyzePageForPanelsGutter`: `GutterIntegration` + `GutterPanelDetector`, falling back to the classic detector when needed.
- `analyzePageForPanels`: the classic KOPT detector (default).

Results are sorted (`sortPanelsByReadingOrder`, with yonkoma support) and cached per document, settings key (`_detectionCacheKey`) and page.

**Panel navigation**
`handleTapRight` / `handleTapLeft` move to the next or previous panel. The next panel is preloaded (`preloadNextPanel`). At the end of a page, `changePage` → KOReader `PageUpdate` → `_onPageChangeComplete` → first panel of the new page (last panel when moving backward). Half a second after a panel is shown (0.1 s on the last panel), `_prepareNextPage` detects the next page's panels into the cache and, on the last panel, renders its first panel into the tile cache, so a forward turn is quick. `_panelsForPage` works for any page; `cleanupPreloadedImage` cancels the pending work.

**Rendering**
`renderPageRegion` (render one region of a page) → `drawPagePartWithSettings` (fit, position, contrast). Then `refreshPanelViewer`, which does the gray clear-flash according to the refresh setting.

**Zoom**
Hold → `switchToZoomMode`; spread → `switchToZoomModeAtBox`, which maps the fingers to the page through `_current_panel_view` (page rect, position and scale of the image on screen, set by every panel display, preloaded ones included). Both use KOReader's `ImageViewer` and re-render a bounded region when you pan into its edge.

**Quick menu**
`PanelViewer` corner tap → `showQuickMenu` → `QuickMenu`. Its actions:
- Frontlight
- Go to page (`showGoToPageDialog`: KOReader's own Go to dialog)
- Full page (`showFullPagePeek`)
- Refresh screen (`fullScreenRefresh`)
- Continuous Reading Mode (`enterDoubleSpread` / `leaveDoubleSpread`)

**Continuous Reading Mode**
`SpreadViewer` opens on top of `PanelViewer`, which stays open underneath. It can also be started from the reader through the Dispatcher action `ToggleDoubleSpread`.

## Key methods in `main.lua`

**Lifecycle and hooks**
- `init`: loads settings, registers the Dispatcher action, sets the `onDocumentLoaded` / `onPageUpdate` handlers, and installs the menu.
- `integrateWithPanelZoom` / `restoreOriginalPanelZoom`: swap KOReader's `onPanelZoom` for `onIntegratedPanelZoom`, and back.
- `onPageUpdate` (set in `init`): during one of our page changes it calls `_onPageChangeComplete`. While the panel viewer is open, a page change made by something else (KOReader's Go to dialog, skimming) is followed with `_followExternalPageChange`. Otherwise it re-checks the integration.

**Settings**
- `USER_SETTINGS`: the table of every persistent option and its default.
- `loadSavedSettings` / `savePluginSettings`: read and write `settings.json`, copying each `USER_SETTINGS` key to and from `self`.
- `resetSettingsToDefault`: restores every `USER_SETTINGS` default, then saves.

**Detection and cache**
- `importToggleZoomPanels`: picks the detector, falls back to the full page when nothing is found, and caches the result.
- `_detectionCacheKey`: every setting that changes detection or panel order; part of the cache key.
- `invalidatePanelCache` / `refreshCurrentPanelIfActive`: clear the cache and re-detect the page that's open.

**Viewing**
- `displayCurrentPanel(panel_override)`: renders and shows a panel, reusing the open `PanelViewer`.
- `changePage(diff, start_at_first)`: page change that keeps the viewer on screen, so the full page is never revealed.
- `closeViewer`: closes every viewer and resets in-progress state.

**Menu**
- `setupPanelZoomMenuIntegration`: wraps KOReader's `genPanelZoomMenu` and inserts `settingsMenu()` at its top. In order:
  1. Panel view: direction, tap side, 4-koma, auto-start, full page before/after, on/off message, guide
  2. Panel display: adjacent content, padding, screen refresh
  3. Gestures: zoom, rotation, corner taps
  4. Panel detection: detector (with fallback), gutter tuning, developer options. Comes from `GutterIntegration.menu`.
  5. Reset
- Helpers: `toggleEntry` (checkbox) and `radioEntry` ("Title: value" entry, using `radioMenu`). Both save, and take an `on_change` callback.
- Options with `help_text` get " ⓘ" added to their label automatically (both helpers). Their submenu ends with `helpHint()`, a greyed "ⓘ Long-press for details" row. `withHelpHint(entry)` adds that row.
- `loadSavedSettings` maps keys from older settings files once (refresh booleans, rotation booleans, `experimental_gutter_detection_enabled`).

## Adding an option

1. **Default:** add `my_option = <default>, -- what it does` to `USER_SETTINGS`. It is then loaded, saved and reset automatically, and read as `self.my_option`.
2. **Menu entry:** add it to the right section in `settingsMenu`:
   ```lua
   self:toggleEntry(_("My option"), "my_option"),
   self:radioEntry(_("My choice"), "my_choice", {
       { text = _("First"), value = "a" },
       { text = _("Second (longer label)"), short = _("Second"), value = "b" },
   }, on_change),
   ```
   Dependent entries get `enabled_func` through the last `extra` argument. Explanations go in `help_text` (long-press).
   When renaming or merging a saved key, map the old one in `loadSavedSettings`.
3. **Options that change detection or panel order:** add the option to `_detectionCacheKey`, and call `self:invalidatePanelCache()` in its callback.
4. **Options an open viewer must see right away:** read `self.my_option` when it's used (in a callback, as `onQuickMenuTap` does), not when the viewer is created.
5. **Gutter detector options:** put the menu entry in `GutterIntegration.menu`, and pass the value to the detector in `GutterIntegration.options`.

## Rules to keep

- **Coordinates:** panels are normalised `{ x, y, w, h }` in 0..1 of the page.
- **Tile cache:** `renderPageRegion` returns a buffer owned by KOReader's tile cache, which frees tiles when it evicts them. Never free it. Copy it before rendering anything else if it has to survive (`SpreadViewer` does), and re-render a panel instead of repainting an old buffer.
- **Memory:** viewers render only the visible area plus a margin, never a whole page at zoom.
- **Settings:** see *Adding an option*. Never write `settings.json` directly.
- **Structure:** add features inside `main.lua` near related code, so merges with the upstream repo stay easy. Only entirely new components get their own file.

## Testing

- The plugin is tested on the device only.
- The gutter detector is tuned with an offline Python copy of the algorithm (not in this repo), run on the device's debug images (*Save debug images* writes `Debug/debug_page_<n>.png`).
- Every detector change is checked against a set of real comic pages for regressions.
