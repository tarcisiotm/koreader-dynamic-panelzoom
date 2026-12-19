# KOReader Dynamic Panel Zoom - Fork

A fork of [koreader-dynamic-panelzoom](https://github.com/JorgeTheFox/koreader-dynamic-panelzoom) that adds features and fixes bugs from the original. The original README is below.

## New Features

**Panel detection**
- Gutter-based panel detection (the default), for pages the classic detector struggles with: art crossing gutters, slanted gutters, borderless or black panels. To switch: Panel detection -> Detector
- 4-koma layout: reads each column top to bottom, right column first in RTL. To use: Panel view -> 4-koma

**Reading**
- Open comics (cbz, cbr, cb7, cbt), and optionally PDFs, straight into panel view, with the reader set to page mode and full-page fit. Off by default. To use: Panel view -> Open comics in panel view
- Optional display of the full page before the first panel and after the last panel
- Continuous Reading Mode: pages side by side on one strip that you pan and zoom across, with fit height and fit two pages
- Quick menu on a bottom-right tap: Go to page (KOReader's own dialog), full page peek, frontlight, screen refresh and Continuous Reading Mode
- Reading progress on a top-right tap (optional)
- A guide to the tap areas and gestures, shown the first time panel view opens. To see it again: Panel view -> How to use panel view
- A short "Panel view on / off" toast when panel view opens or closes. On by default. To turn off: Panel view -> Show "Panel view on / off" message

**Gestures**
- Two-finger spread to zoom into the area your fingers frame, then pan freely around the page
- Two-finger tap to rotate the current panel, clockwise or counter-clockwise

**Display and settings**
- Configurable screen refresh to reduce ghosting: Fast, Less ghosting or Full refresh (based on the excellent work by [darkpf](https://github.com/darkpf/koreader-dynamic-panel-plus/) in their fork)
- Settings are saved between sessions, and can be reset to defaults
- Settings grouped into Panel view, Panel display, Gestures and Panel detection, with each entry showing its current value. Options marked ⓘ explain themselves on long-press.

## Fixed

- Pages with no detected panels no longer exit the plugin; the whole page is shown as one panel
- Panel reading order on pages with uneven panel heights (e.g. one tall panel beside two stacked ones)
- Boxes detected too close together are filtered out, so panels aren't repeated
- The full page before/after is skipped when a page has a single panel, so it isn't shown three times
- Spread to zoom no longer runs out of memory: only the area around the zoom box is rendered
- Spread to zoom frames the right area anywhere on screen, including after moving between panels and with adjacent content or padding on
- Leaving panel view refreshes the whole screen, so the panel no longer lingers on the display

## Examples

Some of the examples below feature the free comic [Pepper&Carrot](https://www.peppercarrot.com) by [David Revoy](https://www.davidrevoy.com), licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

### Targeted Zoom

https://github.com/user-attachments/assets/78857dc3-7d3c-4440-8103-9055e921b1e1

### Full Refresh

https://github.com/user-attachments/assets/6b28f905-e413-425f-87bf-6546e130660b

# KOReader Dynamic Panel Zoom

A KOReader plugin that automatically detects and displays comic and manga panels one by one for a seamless reading experience on E-Ink devices. 

No pre-processing, external scripts, or JSON files required—it analyzes the page on the fly.

<p align="center">
  <img src="https://github.com/user-attachments/assets/839285a6-00c0-4308-82cb-ba637a2e0284" width="300" alt="Demo GIF showing Dynamic Panel Zoom in action" style="border: 5px solid #ccc; border-radius: 4px;">
</p>

## Features
- **🤖 Real-time Detection:** Analyzes pages instantly using KOReader's native engine.
- **📖 Focused View:** Centers each panel and masks adjacent content to reduce distractions.
- **⚡ Smart Pre-loading:** Renders the next panel in the background for zero-lag transitions.
- **🔄 Reading Direction:** Supports Left-to-Right (Western) and Right-to-Left (Manga).
- **🔍 Hold-to-Zoom Mode:** Long-press on any panel to instantly enter a free-zoom state with smart text padding to read cut-off speech bubbles or admire wide landscape art.

## Installation
1. Download the latest `dynamic_panelzoom.koplugin.zip` from [Releases](https://github.com/JorgeTheFox/koreader-dynamic-panelzoom/releases).
2. Unzip and copy the `dynamic_panelzoom.koplugin` folder to your KOReader's `plugins/` directory.
3. Restart KOReader.

## Usage
1. Open a comic (`.cbz`, `.pdf`, etc.) in "full page mode": fit = full and view mode = page (see the gif above).
2. Go to the top menu, tap on the document tab and check **Allow panel zoom**.
3. In **Panel view**, select **Reading direction**:
   - **Left to right** for Western comics
   - **Right to left** for Manga/Eastern comics
4. **Panel display** (Optional):
   - **Show adjacent page content:** Toggle whether parts of the page outside the current panel are masked or visible.
   - **Padding around panel:** Adds a margin (`0%` to `10%`) around the detected panel for the standard panel view.
5. **Gestures** (Optional):
   - **Hold to zoom padding:** Adds a safe margin (`2%` to `20%`) around the detected panel to capture overlapping speech bubbles when long-pressing.
   - **Hold to zoom start level:** Choose how the zoom mode starts (`1.0×` fit to `2.0×`).
6. **Navigation:**
   - Long-press on a panel to enable panel view.
   - Tap the **edges** of the screen to move between panels or pages.
   - **Hold (Long-press)** anywhere while viewing a panel to trigger the **Free Zoom Mode**.
   - Tap the **center** to exit panel view.

## Known Issues
- **Full page mode Only:** If you use the plugin without full page view, you may see some repeated panels.

- *Tested primarily on Linux (Native/AppImage) and Kindle Colorsoft (2025).*

## Credits & License
Inspired by Kaito0's [panelreader.koplugin](https://github.com/Kaito0/panelreader.koplugin), but built from scratch to use on-the-fly detection via Leptonica instead of pre-generated JSON files.

Licensed under the MIT License.
