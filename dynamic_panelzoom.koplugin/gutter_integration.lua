--[[
Glue between the plugin (main.lua) and the gutter panel detector
(gutter_panel_detector.lua): setting presets, detector options, the decision whether the
gutter result is used, replaced by the full page, or handed to the classic detector, and the
"Panel detection" menu.

main.lua keeps the setting defaults, the cache key, the classic detector, reading-order
sorting and the full-page before/after entries.
]]

local _ = require("gettext")
local logger = require("logger")

local GutterIntegration = {}

-- Detector presets (see GutterPanelDetector for what each value does)
GutterIntegration.SENSITIVITY_PRESETS = {
    low    = { gutter_max_fill = 0.015, min_gap = 0.010, erosion = 1, bg_tolerance = 30, bridge_max = 0.20, min_chain = 0.06, fill_steps = 0 },
    normal = { gutter_max_fill = 0.03,  min_gap = 0.006, erosion = 1, bg_tolerance = 40, bridge_max = 0.55, min_chain = 0.05 },
    high   = { gutter_max_fill = 0.05,  min_gap = 0.004, erosion = 2, bg_tolerance = 50, bridge_max = 0.65, min_chain = 0.04 },
}
GutterIntegration.RESOLUTION_PRESETS = {
    fast = 500,
    balanced = 700,
    precise = 1000,
}

--- Maps the plugin's gutter settings to GutterPanelDetector options.
-- `settings`: the plugin object (reads gutter_sensitivity, gutter_resolution, gutter_save_debug_images).
-- `plugin_path`: the plugin folder; debug images go to <plugin_path>/Debug.
function GutterIntegration.options(settings, plugin_path)
    local sensitivity = GutterIntegration.SENSITIVITY_PRESETS
    local preset = sensitivity[settings.gutter_sensitivity] or sensitivity.normal
    local options = {
        max_dim = GutterIntegration.RESOLUTION_PRESETS[settings.gutter_resolution]
            or GutterIntegration.RESOLUTION_PRESETS.balanced,
    }
    for key, value in pairs(preset) do options[key] = value end
    -- Debug only: save the analysis image (debug_page_<n>.png) to <plugin>/Debug
    -- so a detection can be reproduced offline.
    if settings.gutter_save_debug_images then
        local dir = plugin_path .. "/Debug"
        local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
        if ok_lfs and lfs then
            if lfs.attributes(dir, "mode") ~= "directory" then
                local made, err = lfs.mkdir(dir)
                if not made then
                    logger.warn("DynamicPanelZoom: could not create " .. dir .. ": " .. tostring(err))
                    dir = plugin_path
                end
            end
        else
            dir = plugin_path
        end
        options.dump_dir = dir
    end
    return options
end

--- Runs the gutter detector on a page and decides what to do with the result.
-- `dedupe(boxes)` removes duplicate boxes (main.lua's removeDuplicatePanels).
-- Returns boxes, info, verdict where verdict is:
--   "full_page"   a dark page without a panel layout: show the whole page
--   "try_classic" the caller should run the classic detector and keep it if it finds more
--   "panels"      use `boxes`
function GutterIntegration.detect(document, pageno, options, fallback_enabled, dedupe)
    local GutterPanelDetector = require("gutter_panel_detector")
    local detector = GutterPanelDetector:new(options)
    local ok, boxes, info = pcall(detector.detect, detector, document, pageno)
    if not ok then
        logger.warn("DynamicPanelZoom (Gutter): detector error: " .. tostring(boxes))
        boxes, info = nil, { error = tostring(boxes) }
    elseif not boxes then
        logger.warn("DynamicPanelZoom (Gutter): detector failed: " .. tostring(info))
        info = { error = tostring(info) }
    end
    info = info or {}
    info.detector = "gutter"

    boxes = boxes and dedupe(boxes) or {}

    -- A dark page (e.g. a black title page with a logo) with at most one box is not a panel
    -- layout: show the whole page. The classic detector would cut the logo into pieces.
    if info.inverted and #boxes <= 1 then
        logger.info("DynamicPanelZoom (Gutter): dark page with no panel layout, showing the full page")
        info.detector = "gutter (dark page)"
        return boxes, info, "full_page"
    end

    -- A single panel built from unframed art (a splash page) is a deliberate result: keep it,
    -- the classic detector would cut that art into pieces.
    local deliberate_single = #boxes == 1 and (info.unframed_merges or 0) > 0
    if #boxes == 0 or (fallback_enabled and #boxes <= 1 and not deliberate_single) then
        return boxes, info, "try_classic"
    end
    return boxes, info, "panels"
end

--- The "Panel detection" sub-menu. `plugin` is the plugin object.
function GutterIntegration.menu(plugin)
    local redetect = function() plugin:invalidatePanelCache() end
    local function isGutter() return plugin.panel_detector == "gutter" end
    local function onlyForGutter(entry)
        entry.enabled_func = isGutter
        return entry
    end

    -- Detector choice, then (below a separator) the fallback that only applies to the gutter detector
    local detector = plugin:radioEntry(_("Detector"), "panel_detector", {
        { text = _("Gutters (finds the gaps between panels)"), short = _("Gutters"), value = "gutter" },
        { text = _("Classic (KOReader's detector)"), short = _("Classic"), value = "classic", separator = true },
    }, redetect, { separator = true })
    table.insert(detector.sub_item_table, onlyForGutter(plugin:toggleEntry(_("Fall back to classic detector"),
        "gutter_fallback_enabled", redetect, {
        help_text = _("When the gutter detector finds one panel or fewer, also run the classic detector and use whichever finds more panels."),
    })))

    return {
        plugin:withHelpHint(detector),
        onlyForGutter(plugin:radioEntry(_("Sensitivity"), "gutter_sensitivity", {
            { text = _("Low (merge more)"), short = _("Low"), value = "low" },
            { text = _("Normal"), value = "normal" },
            { text = _("High (split more)"), short = _("High"), value = "high" },
        }, redetect)),
        onlyForGutter(plugin:radioEntry(_("Resolution"), "gutter_resolution", {
            { text = _("Fast"), value = "fast" },
            { text = _("Balanced"), value = "balanced" },
            { text = _("Precise"), value = "precise" },
        }, redetect, { separator = true })),
        onlyForGutter(plugin:withHelpHint({
            text = _("Developer options"),
            sub_item_table = {
                plugin:toggleEntry(_("Show detected panels"), "gutter_debug_overlay_enabled"),
                -- Re-analyse pages so images are saved for pages already in the cache
                plugin:toggleEntry(_("Save analysis images"), "gutter_save_debug_images", redetect, {
                    help_text = _("Saves each newly analysed page as debug_page_<n>.png in the plugin folder, to reproduce a detection problem. Leave off for normal reading."),
                }),
            },
        })),
    }
end

return GutterIntegration
