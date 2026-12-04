# KOReader Dynamic Panel Zoom - Fork

A fork of [koreader-dynamic-panelzoom](https://github.com/JorgeTheFox/koreader-dynamic-panelzoom) that adds features and fixes bugs from the original. The original README is below.

## New Features

- Optional display of the full page before the first panel and after the last panel
- Persistent settings
- Two-finger gesture to rotate the current panel
- Two-finger spread to zoom into the area your fingers frame
- Configurable full page refresh options (based on the excellent work by [darkpf](https://github.com/darkpf/koreader-dynamic-panel-plus/) in their fork)
- Tap zone in the top-right corner to show reading progress (toggleable in settings)
- Experimental: Yonkoma (4koma) layout: reads each column top to bottom, right column first in RTL. To use: Experimental features -> Yonkoma (4koma) layout
- Experimental: gutter-based panel detection, for pages the classic detector struggles with (art crossing gutters, slanted gutters, borderless or black panels). To use: Experimental features -> Gutter-based panel detection

## Fixed

- Pages with no detected panels no longer exit the plugin
- Fixed panel reading order on pages with uneven panel heights (e.g. one tall panel beside two stacked ones)
- Boxes detected too close together are filtered out, so panels aren't repeated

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
3. Select **Reading direction**:
   - **Left-to-Right (LTR)** for Western comics
   - **Right-to-Left (RTL)** for Manga/Eastern comics
4. **Standard panel settings** (Optional):
   - **Show adjacent page content:** Toggle whether parts of the page outside the current panel are masked or visible.
   - **Padding around panel:** Adds a margin (`0%` to `10%`) around the detected panel for the standard panel view.
5. **Hold-to-Zoom settings** (Optional):
   - **Hold-to-Zoom padding:** Adds a safe margin (`2%` to `20%`) around the detected panel to capture overlapping speech bubbles when long-pressing.
   - **Initial zoom level:** Choose how the zoom mode starts (`1.0x Fit` to `2.0x Heavy Zoom`).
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
