local Device = require("device")
local Dispatcher = require("dispatcher")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local PanelViewer = require("panel_viewer")
local _ = require("gettext")
local logger = require("logger")
local util = require("util")
local json = require("json")
local DataStorage = require("datastorage")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local Blitbuffer = require("ffi/blitbuffer")
local GutterIntegration = require("gutter_integration")

local USER_SETTINGS = {
    reading_direction_override = "ltr", -- User override for reading direction (rtl/ltr)
    zoom_margin_percent = 0.05, -- Default 5% extra margin for the free zoom mode
    standard_margin_percent = 0.0, -- Default 0% extra margin for standard panel-by-panel navigation
    show_adjacent_panels = true, -- Show adjacent content (Smart Fill)
    zoom_initial_scale = 1.2, -- Default 1.2x initial software scale for the free zoom mode
    zoom_spread_gesture_enabled = true,
    panelzoom_tap_forward_zone = "auto", -- auto, left, or right
    experimental_panel_sorting_enabled = false,
    yonkoma_mode_enabled = false, -- Read 4koma pages column by column instead of row by row
    display_full_page_before = false,   -- Show full page before showing the first panel
    display_full_page_after = false,   -- Show full page after showing the last panel
    two_finger_rotation_enabled = false,   -- Enables rotating the panel with a two finger gesture
    two_finger_rotation_clockwise = true,   -- Default two finger rotation direction
    two_finger_rotation_counterclockwise = false,   -- Default two finger rotation direction
    refresh_type_ui = true, -- Default refresh type, avoid flashing
    refresh_type_flash_ui = false, -- Flash UI refresh Type (slower)
    refresh_type_full = false, -- Full refresh type (slowest)
    progress_tap_enabled = false, -- Shows a tooltip with the current book progress
    quick_menu_tap_enabled = true, -- Bottom-right tap in the panel viewer opens the quick menu (status + Continuous Reading Mode)
    experimental_gutter_detection_enabled = false, -- Detect panels by their gutters (gutter_panel_detector.lua)
    gutter_debug_overlay_enabled = false, -- Show the detected panels on the full page after each analysis
    gutter_save_debug_images = false, -- Save each analysed page as debug_page_<n>.png in the plugin folder
    gutter_sensitivity = "normal", -- low / normal / high: how readily panels are split when art crosses a gutter
    gutter_resolution = "balanced", -- fast / balanced / precise: analysis size of the page
    gutter_fallback_enabled = true, -- Try the classic detector when the gutter detector finds 1 panel or fewer
    auto_start_panel_view = false, -- Open comic files (cbz, cbr, cb7, cbt) straight into panel view
    auto_start_pdf = false, -- ...and PDFs too (only while auto_start_panel_view is on)
}

local PanelZoomIntegration = WidgetContainer:extend{
    name = "dynamic_panelzoom",
    integration_mode = false,
    current_panels = {},
    current_panel_index = 1,
    last_page_seen = -1,
    tap_navigation_enabled = true,
    tap_zones = { left = 0.3, right = 0.7 },
    refresh_mode = "ui", -- default refresh mode that avoid overly flashing the screen
    _panel_cache = {}, -- Cache JSON per document
    _preloaded_image = nil, -- Pre-rendered next panel
    _preloaded_panel_index = nil, -- Index of preloaded panel
    _is_switching = false, -- Debounce guard to prevent fast tap issues
    _is_changing_page = false, -- True while a page change is in progress
    _page_change_diff = nil, -- Direction of current page change (+1 or -1)
    _original_panel_zoom_handler = nil, -- Store original panel zoom handler
    _original_ocr_handler = nil, -- Store original OCR handler
    _original_ocr_menu_enabled = nil, -- Store original OCR menu state
    _original_genPanelZoomMenu = nil, -- Store original panel zoom menu function
    _json_available = false, -- Track if JSON is available for current document
}

function PanelZoomIntegration:savePluginSettings()
    local filepath = self.path .. "/settings.json"
    local file = io.open(filepath, "w")
    if file then
        local settings_to_save = {}
        
        for key, _ in pairs(USER_SETTINGS) do
            settings_to_save[key] = self[key]
        end
        
        file:write(json.encode(settings_to_save))
        file:close()
        
        logger.info("PanelZoom: Settings successfully saved to " .. filepath)
    else
        logger.warn("PanelZoom: Failed to open settings file for writing")
    end
end

function PanelZoomIntegration:loadSavedSettings()
    local filepath = self.path .. "/settings.json"
    local saved_settings = {}
    local file = io.open(filepath, "r")

    if file then
        local content = file:read("*all")
        file:close()
        saved_settings = json.decode(content) or {}
    end

    for key, default_value in pairs(USER_SETTINGS) do
        if saved_settings[key] ~= nil then
            self[key] = saved_settings[key]
        else
            self[key] = default_value
        end
    end

    self:getRefreshModeFromSettings()
end

function PanelZoomIntegration:resetSettingsToDefault()
    local reset_dialog
    reset_dialog = ConfirmBox:new{
        text = _("Are you sure you want to reset all Panel Zoom settings to their default values?"),
        type = "yes_no",
        ok_callback = function()
            for key, default_value in pairs(USER_SETTINGS) do
                self[key] = default_value
            end

            self:savePluginSettings()
            self:invalidatePanelCache()

            UIManager:close(reset_dialog)
            
            local InfoMessage = require("ui/widget/infomessage")
            UIManager:show(InfoMessage:new{
                text = _("Restored default settings successfully!"),
                timeout = 2,
            })

            self:getRefreshModeFromSettings()
        end,
        cancel_callback = function()
            UIManager:close(reset_dialog)
        end,
    }
    UIManager:show(reset_dialog)
end

function PanelZoomIntegration:invalidatePanelCache()
    -- Clear all caches globally so next panel invocation re-sorts
    self._panel_cache = {}
    self.current_panels = {}
    self:refreshCurrentPanelIfActive()
end

function PanelZoomIntegration:init()
    -- Per-instance tables: the defaults in the class table are shared by every instance,
    -- so without this a reopened book would read panels cached by an earlier instance.
    self._panel_cache = {}
    self.current_panels = {}
    self:loadSavedSettings()
    self:onDispatcherRegisterActions()

    -- Auto-detect JSON and integrate with Panel Zoom when document is opened
    self.onDocumentLoaded = function()
        self:checkAndIntegratePanelZoom()
    end

    -- Auto-start: open comics straight into panel view once the reader is ready
    self.onReaderReady = function()
        self:_scheduleAutoStart()
    end
    self.onCloseDocument = function()
        if self._auto_start_fn then
            UIManager:unschedule(self._auto_start_fn)
            self._auto_start_fn = nil
        end
    end
    
    -- Page change handler: event-driven panel transitions
    -- KOReader dispatches PageUpdate as: handler(self, new_page_no, orig_mode)
    -- When _is_changing_page is true, the event was triggered by our changePage()
    -- call to onGotoViewRel(), so we handle the panel transition.
    -- Otherwise it's a normal page change (user swipe, menu, etc.)
    self.onPageUpdate = function(_, new_page_no)
        if self._is_changing_page then
            self:_onPageChangeComplete(new_page_no)
        elseif self._current_imgviewer and not self._spread_viewer then
            -- Moved by something else while the panel viewer is open (KOReader's Go to
            -- dialog, skimming): show the new page's first panel
            self:_followExternalPageChange()
        else
            self:checkAndIntegratePanelZoom()
        end
    end
    
    -- Optional: Re-render current panel if document settings change
    self.onSettingsUpdate = function()
        if self._current_imgviewer and self.integration_mode then
            logger.info("PanelZoom: Settings changed, refreshing current panel")
            self:displayCurrentPanel()
        end
    end
    
    -- Integrate with existing panel zoom menu
    self:setupPanelZoomMenuIntegration()
end

-- Get effective reading direction (override takes precedence over JSON)
function PanelZoomIntegration:getEffectiveReadingDirection()
    -- No longer use a non-existent JSON property. Default is ltr unless overridden.
    if self.reading_direction_override then
        return self.reading_direction_override
    end
    return "ltr"
end

-- Check if document is compatible and integrate with Panel Zoom automatically
function PanelZoomIntegration:checkAndIntegratePanelZoom()
    if not self.ui.document then return end
    
    local doc_path = self.ui.document.file
    if not doc_path then return end
    
    -- Dynamic Panel Zoom is always available, we just integrate it
    self._json_available = true -- we fake it to keep the integration flag happy
    self:integrateWithPanelZoom()
    logger.info("DynamicPanelZoom: Auto-integration enabled")
end

-- Quick tooltip when panel view opens or closes
function PanelZoomIntegration:showPanelViewTooltip(on)
    UIManager:show(InfoMessage:new{
        text = on and _("Panel view on") or _("Panel view off"),
        timeout = 1,
    })
end

local AUTO_START_SUFFIXES = { cbz = true, cbr = true, cb7 = true, cbt = true }

-- Opens a comic straight into panel view (auto_start_panel_view), once per opening. Only
-- for comic archives (and PDFs with auto_start_pdf) in page mode; sets the reader to view
-- mode page and fit full page first, as the plugin needs. Skips silently when anything else
-- is on screen or the book is gone by then.
function PanelZoomIntegration:_scheduleAutoStart()
    if not self.auto_start_panel_view or self._auto_start_done then return end
    local document = self.ui.document
    if not document or not document.file or not self.ui.paging then return end
    local suffix = (util.getFileNameSuffix(document.file) or ""):lower()
    if not (AUTO_START_SUFFIXES[suffix] or (suffix == "pdf" and self.auto_start_pdf)) then return end
    self._auto_start_done = true

    if self.ui.view and self.ui.view.page_scroll then
        logger.info("DynamicPanelZoom: Auto-start: switching to view mode page")
        self.ui:handleEvent(Event:new("SetScrollMode", false))
    end
    if self.ui.zooming and self.ui.zooming.zoom_mode ~= "page" then
        logger.info("DynamicPanelZoom: Auto-start: switching to fit full page")
        self.ui:handleEvent(Event:new("SetZoomMode", "page"))
    end

    self._auto_start_fn = function()
        self._auto_start_fn = nil
        local reason
        if not self.ui.document then
            reason = "document closed"
        elseif not self.integration_mode then
            reason = "not integrated"
        elseif self._current_imgviewer or self._spread_viewer then
            reason = "viewer already open"
        elseif UIManager.getTopmostVisibleWidget and UIManager:getTopmostVisibleWidget() ~= self.ui then
            reason = "something else is on screen"
        end
        if reason then
            logger.info("DynamicPanelZoom: Auto-start skipped: " .. reason)
            return
        end
        logger.info("DynamicPanelZoom: Auto-start: opening panel view")
        local ok, err = pcall(self.onIntegratedPanelZoom, self)
        if not ok then
            logger.warn("DynamicPanelZoom: Auto-start failed: " .. tostring(err))
            self:closeViewer()
        end
    end
    UIManager:scheduleIn(0.5, self._auto_start_fn)
end

-- Integrate with built-in Panel Zoom
function PanelZoomIntegration:integrateWithPanelZoom()
    if not self.ui.highlight then return end
    
    -- Store the original handler if not already stored
    if not self._original_panel_zoom_handler then
        self._original_panel_zoom_handler = self.ui.highlight.onPanelZoom
    end
    
    -- Store the original panel zoom enabled state
    if self._original_panel_zoom_enabled == nil then
        self._original_panel_zoom_enabled = self.ui.highlight.panel_zoom_enabled
    end
    
    -- Override Panel Zoom to use our JSON when available
    self.ui.highlight.onPanelZoom = function(inst, arg, ges)
        return self:onIntegratedPanelZoom(arg, ges)
    end
    
    self.integration_mode = true
    if self.ui.highlight then self.ui.highlight.panel_zoom_enabled = true end
    
    -- Block OCR when Panel Zoom integration is active
    self:blockOCR()
end

-- Restore original Panel Zoom behavior
function PanelZoomIntegration:restoreOriginalPanelZoom()
    if not self.ui.highlight then return end
    
    -- Restore the original handler
    if self._original_panel_zoom_handler then
        self.ui.highlight.onPanelZoom = self._original_panel_zoom_handler
    else
        self.ui.highlight.onPanelZoom = nil
    end
    
    -- Restore the original panel zoom enabled state
    if self._original_panel_zoom_enabled ~= nil then
        self.ui.highlight.panel_zoom_enabled = self._original_panel_zoom_enabled
    end
    
    self.integration_mode = false
    
    -- Restore OCR when Panel Zoom integration is disabled
    self:restoreOCR()
    
    -- Restore original panel zoom menu
    self:restorePanelZoomMenu()
end

-- Block OCR functionality when Panel Zoom is active
function PanelZoomIntegration:blockOCR()
    -- Store original OCR handler if not already stored
    if not self._original_ocr_handler and self.ui.ocr then
        self._original_ocr_handler = self.ui.ocr.onOCRText
    end
    
    -- Disable OCR by replacing the handler with a no-op function
    if self.ui.ocr then
        self.ui.ocr.onOCRText = function()
            logger.info("DynamicPanelZoom: OCR blocked - Panel Zoom integration is active")
            return false
        end
        logger.info("DynamicPanelZoom: OCR functionality blocked")
    end
    
    -- Also disable OCR menu items if available
    if self.ui.menu and self.ui.menu.ocr_menu then
        self._original_ocr_menu_enabled = self.ui.menu.ocr_menu.enabled
        self.ui.menu.ocr_menu.enabled = false
        logger.info("DynamicPanelZoom: OCR menu items disabled")
    end
end

-- Restore OCR functionality when Panel Zoom is disabled
function PanelZoomIntegration:restoreOCR()
    -- Guard against multiple restoration calls
    if not self._original_ocr_handler and (self._original_ocr_menu_enabled == nil) then
        return -- Already restored or never stored
    end
    
    -- Restore original OCR handler
    if self.ui.ocr and self._original_ocr_handler then
        self.ui.ocr.onOCRText = self._original_ocr_handler
        self._original_ocr_handler = nil
        logger.info("DynamicPanelZoom: OCR functionality restored")
    end
    
    -- Restore OCR menu items
    if self.ui.menu and self.ui.menu.ocr_menu and self._original_ocr_menu_enabled ~= nil then
        self.ui.menu.ocr_menu.enabled = self._original_ocr_menu_enabled
        self._original_ocr_menu_enabled = nil
        logger.info("DynamicPanelZoom: OCR menu items restored")
    end
end

-- Callback methods for PanelViewer
-- Spatial navigation methods for PanelViewer
function PanelZoomIntegration:handleTapRight()
    if self._is_switching or self._is_changing_page then return end
    if self:_endFullPagePeek() then return end
    self._is_switching = true
    UIManager:scheduleIn(0.3, function() self._is_switching = false end)
    
    local tap_forward_zone = self.panelzoom_tap_forward_zone or "auto"
    local reading_dir = self:getEffectiveReadingDirection()
    local is_rtl = reading_dir == "rtl"
    
    logger.info(string.format("DynamicPanelZoom: handleTapRight index=%d, is_rtl=%s, reading_dir=%s", 
        self.current_panel_index, tostring(is_rtl), reading_dir))
    
    local intent_forward = false
    if tap_forward_zone == "right" then
        intent_forward = true
    elseif tap_forward_zone == "left" then
        intent_forward = false
    else
        intent_forward = not is_rtl
    end
    
    if intent_forward then
        -- Forward Flow
        -- Check preload first for Next
        if self._preloaded_image and self._preloaded_panel_index == self.current_panel_index + 1 then
            logger.info("PanelZoom: Using preloaded panel for instant switch (Forward)")
            self.current_panel_index = self.current_panel_index + 1
            self:displayPreloadedPanel()
            return
        end
        
        if self.current_panel_index < #self.current_panels then
            self.current_panel_index = self.current_panel_index + 1
            self:displayCurrentPanel()
        else
            -- End of page, go to next page
            logger.info("PanelZoom: End of page reached, jumping to next page")
            self:changePage(1)
        end
    else
        -- Backward Flow
        if self.current_panel_index > 1 then
            self.current_panel_index = self.current_panel_index - 1
            self:displayCurrentPanel()
        else
            -- Top of page reached, go to previous page
            logger.info("PanelZoom: Top of page reached, jumping to previous page")
            self:changePage(-1)
        end
    end
end

function PanelZoomIntegration:handleTapLeft()
    if self._is_switching or self._is_changing_page then return end
    if self:_endFullPagePeek() then return end
    self._is_switching = true
    UIManager:scheduleIn(0.3, function() self._is_switching = false end)
    
    local tap_forward_zone = self.panelzoom_tap_forward_zone or "auto"
    local reading_dir = self:getEffectiveReadingDirection()
    local is_rtl = reading_dir == "rtl"
    
    logger.info(string.format("DynamicPanelZoom: handleTapLeft index=%d, is_rtl=%s, reading_dir=%s", 
        self.current_panel_index, tostring(is_rtl), reading_dir))
    
    local intent_forward = false
    if tap_forward_zone == "left" then
        intent_forward = true
    elseif tap_forward_zone == "right" then
        intent_forward = false
    else
        intent_forward = is_rtl
    end
    
    if intent_forward then
        -- Forward Flow
        -- Check preload first for Next
        if self._preloaded_image and self._preloaded_panel_index == self.current_panel_index + 1 then
            logger.info("PanelZoom: Using preloaded panel for instant switch (Forward)")
            self.current_panel_index = self.current_panel_index + 1
            self:displayPreloadedPanel()
            return
        end
        
        if self.current_panel_index < #self.current_panels then
            self.current_panel_index = self.current_panel_index + 1
            self:displayCurrentPanel()
        else
            -- End of page, go to next page
            logger.info("PanelZoom: End of page reached, jumping to next page")
            self:changePage(1)
        end
    else
        -- Backward Flow
        if self.current_panel_index > 1 then
            self.current_panel_index = self.current_panel_index - 1
            self:displayCurrentPanel()
        else
            -- Top of page reached, go to previous page
            logger.info("PanelZoom: Top of page reached, jumping to previous page")
            self:changePage(-1)
        end
    end
end

-- Bottom-right quick menu: status row + one action button
function PanelZoomIntegration:showQuickMenu(in_spread)
    local QuickMenu = require("quick_menu")
    local refresh_btn = { text = _("Refresh screen"), callback = function() self:fullScreenRefresh() end }
    local rows
    local page
    if in_spread and self._spread_viewer then
        page = self._spread_viewer:getCenterPage()
        rows = {
            {
                { text = _("Fit height"), callback = function()
                    if self._spread_viewer then self._spread_viewer:fitHeight() end
                end },
                { text = _("Fit two pages"), callback = function()
                    if self._spread_viewer then self._spread_viewer:fitTwoPages() end
                end },
                refresh_btn,
            },
            {
                { text = _("Leave Continuous Reading Mode"), callback = function() self:leaveDoubleSpread() end },
            },
        }
    else
        page = self:getSafePageNumber()
        local row1 = {}
        if Device:hasFrontlight() then
            table.insert(row1, { text = _("Frontlight"), callback = function() self:showFrontlightDialog() end })
        end
        table.insert(row1, { text = _("Go to page"), callback = function() self:showGoToPageDialog() end })
        table.insert(row1, { text = _("Full page"), callback = function() self:showFullPagePeek() end })
        rows = {
            row1,
            {
                refresh_btn,
                { text = _("Continuous Reading Mode"), callback = function() self:enterDoubleSpread() end },
            },
        }
    end

    local total = self.ui.document and self.ui.document:getPageCount()
    UIManager:show(QuickMenu:new{
        buttons = rows,
        page_info = { page = page, total = total },
    })
end

-- KOReader's own brightness / warmth panel
function PanelZoomIntegration:showFrontlightDialog()
    local ok, FrontLightWidget = pcall(require, "ui/widget/frontlightwidget")
    if ok and FrontLightWidget then
        UIManager:show(FrontLightWidget:new{})
    end
end

-- Strongest e-ink clear, to remove ghosting: the same gray clear-flash used between panels
-- (refreshPanelViewer), always in "full" mode whatever the refresh setting. Runs on the next
-- tick, after the quick menu has closed, so the redraw shows the panel (or strip) underneath.
function PanelZoomIntegration:fullScreenRefresh()
    UIManager:nextTick(function()
        local viewer = self._spread_viewer or self._current_imgviewer
        if viewer then
            self:refreshPanelViewer(viewer, "full")
        else
            UIManager:setDirty("all", "full")
        end
    end)
end

-- Follows a page change made outside changePage while the panel viewer is open (KOReader's
-- Go to dialog and its Skim widget): the new page opens on its first panel. Waits until the
-- page has stopped changing for a moment, so skimming doesn't detect every page passed.
function PanelZoomIntegration:_followExternalPageChange()
    if self._follow_page_fn then UIManager:unschedule(self._follow_page_fn) end
    self._follow_page_fn = function()
        self._follow_page_fn = nil
        if not self._current_imgviewer or self._spread_viewer or self._is_changing_page then return end
        local page = self:getSafePageNumber()
        if page == self.last_page_seen then return end
        logger.info(string.format("DynamicPanelZoom: Following page change to %d", page))
        self:cleanupPreloadedImage()
        self._is_changing_page = true
        self._page_change_start_first = true
        self._full_page_peek = false
        self:_onPageChangeComplete(page)
    end
    UIManager:scheduleIn(0.3, self._follow_page_fn)
end

-- KOReader's own Go to dialog (the one in the reader menu). It moves the page itself; the
-- panel viewer follows it (_followExternalPageChange).
function PanelZoomIntegration:showGoToPageDialog()
    if self.ui.gotopage then
        self.ui.gotopage:onShowGotoDialog()
    end
end

-- Shows the whole page; the next left/right tap returns to the same panel
function PanelZoomIntegration:showFullPagePeek()
    if not self._current_imgviewer then return end
    self:cleanupPreloadedImage()
    self._full_page_peek = true
    self:displayCurrentPanel({ x = 0, y = 0, w = 1, h = 1 })
end

-- Ends a full-page look; returns true if one was active (the tap is then used up)
function PanelZoomIntegration:_endFullPagePeek()
    if not self._full_page_peek then return false end
    self._full_page_peek = false
    self:displayCurrentPanel()
    return true
end

function PanelZoomIntegration:enterDoubleSpread()
    if self._spread_viewer then return end
    local document = self.ui and self.ui.document
    if not document or not self.ui.paging then
        UIManager:show(InfoMessage:new{ text = _("Continuous Reading Mode needs a comic or PDF document"), timeout = 2 })
        return
    end

    -- The preloaded panel is a cache tile; drop it so it can't be used after eviction
    self:cleanupPreloadedImage()

    local doc_cfg = document.info and document.info.config or {}
    local SpreadViewer = require("spread_viewer")
    local start_page = self:getSafePageNumber()
    self._spread_start_page = start_page
    self._spread_viewer = SpreadViewer:new{
        document = document,
        start_page = start_page,
        reading_direction = self:getEffectiveReadingDirection(),
        render_fn = function(pageno, rect, scale)
            return self:renderPageRegion(pageno, rect, scale)
        end,
        doc_settings = { contrast = doc_cfg.contrast, invert = doc_cfg.invert },
        onMenuTap = function() self:showQuickMenu(true) end,
        onLeave = function() self:leaveDoubleSpread() end,
    }
    -- Shown on top of the PanelViewer (if any), which stays open underneath so the
    -- full page is never revealed between modes
    UIManager:show(self._spread_viewer)
    self._spread_viewer:refresh()
    logger.info(string.format("DynamicPanelZoom: Continuous Reading Mode on at page %d", start_page))
end

-- Closes the spread viewer; `navigate` = false only closes it (used when the whole viewer closes)
function PanelZoomIntegration:leaveDoubleSpread(navigate)
    local viewer = self._spread_viewer
    if not viewer then return end
    local page = viewer:getCenterPage()
    local start_page = self._spread_start_page or page
    self._spread_viewer = nil
    self._spread_start_page = nil
    logger.info(string.format("DynamicPanelZoom: Continuous Reading Mode off at page %d (started at %d)", page, start_page))

    -- NOTE: the PanelViewer's image is a tile-cache buffer, and spread rendering may have
    -- evicted (freed) it. So it is never repainted as is: its panel is rendered again first.
    if navigate ~= false and self._current_imgviewer and page ~= start_page then
        -- Keep the spread viewer covering the screen until the normal page-change flow
        -- has shown the new page's first panel (last one when moving backward), then close it
        self._spread_pending_close = viewer
        self:changePage(page - start_page)
        return
    end

    UIManager:close(viewer) -- frees its buffer (onCloseWidget)
    if navigate == false then return end

    if self._current_imgviewer then
        self:displayCurrentPanel()
    elseif page ~= self:getSafePageNumber() then
        -- Opened from the reader (gesture): just move the reader to that page
        self.ui:handleEvent(Event:new("GotoPage", page))
    end
end

-- Closes a spread viewer that was kept open to cover a page change
function PanelZoomIntegration:_closePendingSpread()
    local viewer = self._spread_pending_close
    if viewer then
        self._spread_pending_close = nil
        UIManager:close(viewer)
    end
end

function PanelZoomIntegration:onToggleDoubleSpread()
    if self._spread_viewer then
        self:leaveDoubleSpread()
    else
        self:enterDoubleSpread()
    end
    return true
end

function PanelZoomIntegration:onDispatcherRegisterActions()
    Dispatcher:registerAction("dynamic_panelzoom_double_spread", {
        category = "none",
        event = "ToggleDoubleSpread",
        title = _("Continuous Reading Mode (Dynamic Panel Zoom)"),
        paging = true,
    })
end

function PanelZoomIntegration:closeViewer()
    if self._spread_viewer then
        self:leaveDoubleSpread(false)
    end
    self:_closePendingSpread()
    if self._follow_page_fn then
        UIManager:unschedule(self._follow_page_fn)
        self._follow_page_fn = nil
    end
    self._full_page_peek = false
    self._displayed_panel = nil
    if self._current_imgviewer then
        -- Ensure E-Ink refresh suppression is restored if we were mid-page-change
        if UIManager.currently_scrolling then
            UIManager.currently_scrolling = false
        end
        UIManager:close(self._current_imgviewer)
        self._current_imgviewer = nil
        self:cleanupPreloadedImage()
        -- Restore OCR when panel viewer is closed
        self:restoreOCR()
    end
    -- Always clear in-flight page-change state on exit so re-entering panel
    -- view on a new page can't inherit a stuck _is_changing_page from a
    -- prior session where onPageUpdate didn't fire.
    self._is_changing_page = false
    self._page_change_diff = nil
end

-- Preload the next panel in background
function PanelZoomIntegration:preloadNextPanel()
    -- Clean up any existing preloaded image
    self:cleanupPreloadedImage()
    
    local reading_dir = self:getEffectiveReadingDirection()
    local is_rtl = reading_dir == "rtl"
    
    -- In absolute terms, "next" means index+1 (if LTR) or index-1 (if RTL)
    -- Actually, wait: the index IS correctly sorted in importToggleZoomPanels based on reading direction!
    -- Yes, the array is ALWAYS sorted so that index 1 is the START and index N is the END of the page.
    -- So "next panel in logical reading order" is always index + 1!
    local next_panel_index = self.current_panel_index + 1
    
    -- Check if there's a next panel to preload
    if next_panel_index <= #self.current_panels then
        local next_panel = self.current_panels[next_panel_index]
        
        if next_panel then
            logger.info(string.format("DynamicPanelZoom: Preloading panel %d in background", next_panel_index))
            
            local page = self:getSafePageNumber()
            local dim = self.ui.document:getNativePageDimensions(page)
            
            if dim then
                -- Calculate and log panel center coordinates for preloaded panel
                local center = self:calculatePanelCenter(next_panel, dim)
                
                -- Use helper function for center-preserving quantization
                local margin = self.standard_margin_percent or 0.0
                local rect = self:panelToRect(next_panel, dim, margin)
                
                -- Render the next panel with document settings (standard margins for preloading)
                local image, rotate, custom_position = self:drawPagePartWithSettings(page, rect, center, next_panel, dim)
                -- Store preloaded image with panel data for proper centering
                if image then
                    self._preloaded_image = image
                    self._preloaded_panel_index = next_panel_index
                    self._preloaded_panel = next_panel  -- Store panel data
                    self._preloaded_dim = dim          -- Store dimensions
                    self._preloaded_custom_position = custom_position  -- Store calculated position
                    logger.info("DynamicPanelZoom: Successfully preloaded next panel with document settings")
                else
                    logger.warn("DynamicPanelZoom: Failed to preload next panel")
                end
            end
        end
    end
end

-- Display preloaded panel instantly
function PanelZoomIntegration:displayPreloadedPanel()
    if not self._preloaded_image or not self._current_imgviewer then
        logger.warn("DynamicPanelZoom: No preloaded image or viewer available")
        return false
    end
    
    logger.info("DynamicPanelZoom: Displaying preloaded panel instantly")
    
    -- Update existing viewer with preloaded image using PanelViewer's method
    self._current_imgviewer:updateImage(self._preloaded_image)
    
    -- Get screen and image dimensions
    local Screen = require("device").screen
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local image_w = self._preloaded_image:getWidth()
    local image_h = self._preloaded_image:getHeight()
    
    -- Use the pre-calculated center-locked position instead of simple centering
    local custom_position = self._preloaded_custom_position or {
        x = math.floor(((screen_w - image_w) / 2) + 0.5),
        y = math.floor(((screen_h - image_h) / 2) + 0.5),
    }
    
    logger.info(string.format("PanelZoom: Using preloaded center-locked position - x:%d, y:%d (image:%dx%d, screen:%dx%d)", 
        custom_position.x, custom_position.y, image_w, image_h, screen_w, screen_h))
    
    self._current_imgviewer:updateCustomPosition(custom_position)
    logger.info(string.format("PanelZoom: Updated custom position for preloaded panel - x:%d, y:%d (image:%dx%d, screen:%dx%d)", 
        custom_position.x, custom_position.y, image_w, image_h, screen_w, screen_h))
    
    self:refreshPanelViewer(self._current_imgviewer)
    self._displayed_panel = nil -- the current panel (see displayCurrentPanel)

    -- Clear preloaded data after use
    self._preloaded_image = nil
    self._preloaded_panel_index = nil
    self._preloaded_panel = nil
    self._preloaded_dim = nil
    self._preloaded_custom_position = nil
    
    -- Start preloading the next panel
    UIManager:scheduleIn(0.1, function()
        self:preloadNextPanel()
    end)
    
    return true
end

-- Renders `rect` (page-native units) of `pageno` at `scale`, with the document's gamma.
-- The returned buffer belongs to KOReader's tile cache: never free it, and copy it out
-- before rendering anything else if you need it to survive (the cache frees evicted tiles).
-- `rect.scaled_rect` (zoomed pixels) makes renderPage draw exactly that region instead of
-- possibly the whole page; it is derived from `rect` when the caller didn't set it.
function PanelZoomIntegration:renderPageRegion(pageno, rect, scale)
    local doc_cfg = self.ui.document.info.config or {}
    local gamma = self.ui.view.state.gamma or doc_cfg.gamma or 1.0

    if not rect.scaled_rect then
        local scaled_rect = Geom:new(rect):copy()
        scaled_rect:transformByScale(scale, scale)
        rect.scaled_rect = scaled_rect
    end

    local tile
    local info = debug.getinfo(self.ui.document.renderPage, "u")
    if info and info.nparams and info.nparams >= 8 then
        -- New signature: pageno, rect, zoom, rotation, gamma, saturation, hinting
        tile = self.ui.document:renderPage(pageno, rect, scale, 0, gamma, 1.0, true)
    else
        -- Old signature: pageno, rect, zoom, rotation, gamma, hinting
        tile = self.ui.document:renderPage(pageno, rect, scale, 0, gamma, true)
    end
    return tile and tile.bb
end

-- Custom drawPagePart that applies document settings
function PanelZoomIntegration:drawPagePartWithSettings(pageno, rect, panel_center, panel, dim, scale_override)
    -- 1. Document & Screen Settings
    local doc_cfg = self.ui.document.info.config or {}
    local gamma = self.ui.view.state.gamma or doc_cfg.gamma or 1.0
    local contrast = doc_cfg.contrast or 1.0
    
    local Screen = require("device").screen
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    -- 2. DEFINE ABSOLUTE LIMIT SAFE ZONE
    local padding = 5
    local safe_w = screen_w - (padding * 2)
    local safe_h = screen_h - (padding * 2)

    -- 3. CALCULATE SCALE (Must fit inside Safe Zone)
    local final_scale = 1.0
    if scale_override then
        final_scale = scale_override
        logger.info(string.format("DynamicPanelZoom: Using override scale %.4f", final_scale))
    else
        local scale_w = safe_w / rect.w
        local scale_h = safe_h / rect.h
        final_scale = math.min(scale_w, scale_h)
    end

    -- Calculate final display dimensions
    local display_w = math.floor(rect.w * final_scale + 0.5)
    local display_h = math.floor(rect.h * final_scale + 0.5)

    -- 4. ORIGINAL CENTERING LOGIC
    -- We calculate the top-left to perfectly center the box on screen
    local pos_x = (screen_w - display_w) / 2
    local pos_y = (screen_h - display_h) / 2

    -- 5. CLAMPING TO ABSOLUTE LIMITS
    -- Forces the panel to stay at least 5px from any edge
    local custom_position = {
        x = math.floor(math.max(padding, math.min(pos_x, screen_w - display_w - padding)) + 0.5),
        y = math.floor(math.max(padding, math.min(pos_y, screen_h - display_h - padding)) + 0.5)
    }

    -- 6. ASPECT RATIO NUDGES (Original offsets)
    if panel and dim then
        local panel_aspect_ratio = (panel.w * dim.w) / (panel.h * dim.h)
        if panel_aspect_ratio >= 0.67 then
            custom_position.x = custom_position.x - 1
        else
            custom_position.y = custom_position.y - 0
        end
    end

    -- 7. RENDER
    -- Create the geometry for MuPDF
    local geom_rect = Geom:new(rect)
    local scaled_rect = geom_rect:copy()
    scaled_rect:transformByScale(final_scale, final_scale)
    rect.scaled_rect = scaled_rect

    local image = self:renderPageRegion(pageno, rect, final_scale)

    -- 8. POST-PROCESSING
    if image then
        if contrast ~= 1.0 and image.contrast then
            image:contrast(contrast)
        end
        if doc_cfg.invert and image.invert then
            image:invert()
        end
        
        logger.info(string.format("DynamicPanelZoom: [Safe Zone %dpx] Rendered %dx%d at (%d,%d)", 
            padding, display_w, display_h, custom_position.x, custom_position.y))
    end

    return image, false, custom_position
end

-- Apply KOReader's contrast and gamma settings to image buffer
-- This can be used for preloaded images or manual refreshes
function PanelZoomIntegration:applyDocumentSettings(image)
    if not image then return false end
    
    local doc_cfg = self.ui.document.info.config or {}
    local contrast = doc_cfg.contrast or 1.0
    local gamma = self.ui.view.state.gamma or doc_cfg.gamma or 1.0
    
    -- Contrast
    if image.contrast and contrast ~= 1.0 then
        image:contrast(contrast)
        logger.info(string.format("DynamicPanelZoom: Applied contrast %.2f", contrast))
    end
    
    -- Gamma (if not handled during renderPage)
    if image.gamma and gamma ~= 1.0 then
        image:gamma(gamma)
        logger.info(string.format("DynamicPanelZoom: Applied gamma %.2f", gamma))
    end
    
    -- Invert
    if image.invert and doc_cfg.invert then
        image:invert()
        logger.info("DynamicPanelZoom: Applied image inversion")
    end
    
    return true
end

-- Clean up preloaded image to prevent memory leaks
function PanelZoomIntegration:cleanupPreloadedImage()
    if self._preloaded_image then
        logger.info("DynamicPanelZoom: Cleaning up preloaded image")
        self._preloaded_image = nil
        self._preloaded_panel_index = nil
        self._preloaded_custom_position = nil
    end
end

-- `start_at_first`: open the new page on its first panel even when moving backward (Go to page)
function PanelZoomIntegration:changePage(diff, start_at_first)
    -- DO NOT close the current panel viewer immediately. 
    -- Leaving it open keeps the screen covered with the last panel 
    -- while KOReader renders the new full page in the background, 
    -- preventing the "flash of full page" spoiler.

    -- Clear preloaded cache immediately to prevent ghost images
    self:cleanupPreloadedImage()

    -- Save current state for the event-driven flow
    self._is_changing_page = true
    self._page_change_diff = diff
    self._page_change_start_first = start_at_first and true or false
    self._full_page_peek = false

    -- FLASH PREVENTION: Suppress E-Ink screen refreshes while KOReader
    -- renders the new page underneath our PanelViewer.
    -- `currently_scrolling = true` forces all refresh modes to "fast" (no flash).
    UIManager.currently_scrolling = true

    -- Safety net: if onPageUpdate never fires (legacy Kindle builds, missed
    -- events, etc.), _is_changing_page would stay true forever and silently
    -- drop every subsequent handleTapRight/Left/Key navigation, making the
    -- viewer look softlocked. Force-reset both the E-Ink refresh suppression
    -- and the page-change flag after 1s so the worst case is a 1s delay, not
    -- a permanent dead viewer.
    UIManager:scheduleIn(1.0, function()
        if UIManager.currently_scrolling then
            logger.warn("DynamicPanelZoom: Safety net restored currently_scrolling to false")
            UIManager.currently_scrolling = false
        end
        if self._is_changing_page then
            logger.warn("DynamicPanelZoom: Safety net forced _is_changing_page to false (onPageUpdate likely never fired)")
            self._is_changing_page = false
            self._page_change_diff = nil
        end
        -- Never leave a spread viewer stuck on screen if the page change didn't complete
        self:_closePendingSpread()
    end)

    -- Trigger page navigation.
    -- onGotoViewRel is SYNCHRONOUS: it calls _gotoPage() which emits PageUpdate
    -- before returning. Our onPageUpdate handler will detect _is_changing_page
    -- and call _onPageChangeComplete() via nextTick.
    if self.ui.paging and self.ui.paging.onGotoViewRel then
        self.ui.paging:onGotoViewRel(diff)
        logger.info(string.format("DynamicPanelZoom: Used ui.paging.onGotoViewRel(%d)", diff))
    else
        -- Fallback to key event — this path does NOT guarantee a PageUpdate event,
        -- so we handle it directly with nextTick as a safety measure.
        local key = diff > 0 and "Right" or "Left"
        UIManager:sendEvent({ key = key, modifiers = {} })
        logger.info(string.format("DynamicPanelZoom: Used %s key event as fallback", key))
        -- Since key events may not trigger onPageUpdate synchronously,
        -- schedule the completion handler ourselves.
        self:_onPageChangeComplete(nil)
    end
end

-- Handle page change completion. Called by onPageUpdate (event-driven) or
-- directly from changePage() fallback path. Uses nextTick to ensure all
-- other PageUpdate handlers (ReaderView, ReaderZooming, etc.) have finished
-- processing before we load our panel.
function PanelZoomIntegration:_onPageChangeComplete(new_page_no)
    UIManager:nextTick(function()
        -- Restore normal refresh behavior now that we're ready to show our panel
        UIManager.currently_scrolling = false
        -- Prevent the partial->full flash promotion counter from triggering
        UIManager:avoidFlashOnNextRepaint()

        local default_rotation = Screen.DEVICE_ROTATED_UPRIGHT
        if Screen:getRotationMode() ~= default_rotation then
            logger.info("DynamicPanelZoom: Resetting screen rotation to portrait on page change")
            self.ui:handleEvent(Event:new("SetRotationMode", default_rotation))
        end
        
        -- Clear our custom rotation tracker so it doesn't try to auto-enforce it later
        self.custom_rotation = nil

        local new_page = new_page_no or self:getSafePageNumber()
        local diff = self._page_change_diff or 1
        logger.info(string.format("DynamicPanelZoom: Page change complete - page %d (diff: %d)", new_page, diff))
        self.last_page_seen = new_page

        self:importToggleZoomPanels()

        if #self.current_panels > 0 then
            -- Moving Forward (diff > 0): Start at first panel of new page.
            -- Moving Backward (diff < 0): Start at last panel of previous page.
            self.current_panel_index = (diff > 0 or self._page_change_start_first) and 1 or #self.current_panels
            self:displayCurrentPanel()
        else
            UIManager:show(InfoMessage:new{ text = _("DynamicPanelZoom: No panels available after page change, closing viewer"), timeout = 1 })
            self:closeViewer()
        end

        self._is_changing_page = false
        self._page_change_diff = nil
        self._page_change_start_first = false

        -- Leaving Continuous Reading Mode on another page: the new panel is ready, uncover it
        self:_closePendingSpread()
    end)
end

function PanelZoomIntegration:getSafePageNumber()
    -- Try multiple methods to get the current page number
    local page = nil
    
    -- Method 1: Try ui.paging.getPage()
    if self.ui.paging and self.ui.paging.getPage then 
        page = self.ui.paging:getPage()
        logger.info(string.format("PanelZoom: Method 1 - ui.paging.getPage() -> %d", page))
    end
    
    -- Method 2: Try ui.paging.cur_page
    if not page and self.ui.paging and self.ui.paging.cur_page then 
        page = self.ui.paging.cur_page
        logger.info(string.format("PanelZoom: Method 2 - ui.paging.cur_page -> %d", page))
    end
    
    -- Method 3: Try ui.document.current_page
    if not page and self.ui.document and self.ui.document.current_page then 
        page = self.ui.document.current_page
        logger.info(string.format("PanelZoom: Method 3 - ui.document.current_page -> %d", page))
    end
    
    -- Method 4: Try ui.view.state.page
    if not page and self.ui.view and self.ui.view.state and self.ui.view.state.page then 
        page = self.ui.view.state.page
        logger.info(string.format("PanelZoom: Method 4 - ui.view.state.page -> %d", page))
    end
    
    -- Method 5: Try getting from the highlighting system
    if not page and self.ui.highlight and self.ui.highlight.page then 
        page = self.ui.highlight.page
        logger.info(string.format("PanelZoom: Method 5 - ui.highlight.page -> %d", page))
    end
    
    -- Fallback
    if not page then 
        page = 1
        logger.info("PanelZoom: Using fallback page number 1")
    end
    
    return page
end

function PanelZoomIntegration:onIntegratedPanelZoom(arg, ges)
    -- Ensure we have the gesture object
    local actual_ges = (type(arg) == "table" and arg.pos) and arg or ges
    
    -- If JSON is not available, fall back to built-in Panel Zoom
    if not self._json_available then
        logger.info("DynamicPanelZoom: JSON not available, using built-in Panel Zoom")
        if self._original_panel_zoom_handler then
            return self._original_panel_zoom_handler(self.ui.highlight, arg, ges)
        end
        return false
    end
    
    local current_page = self:getSafePageNumber()
    logger.info(string.format("DynamicPanelZoom: onIntegratedPanelZoom called - current_page: %d, last_page_seen: %d, panels_count: %d", 
        current_page, self.last_page_seen or -1, #self.current_panels))
    
    -- Force import if page changed or panels empty
    if current_page ~= self.last_page_seen or #self.current_panels == 0 then
        logger.info(string.format("DynamicPanelZoom: Page changed or no panels - importing for page %d", current_page))
        self.last_page_seen = current_page
        self:importToggleZoomPanels()
    else
        logger.info(string.format("DynamicPanelZoom: Using cached panels for page %d", current_page))
        self:maybeShowPanelDebugOverlay(current_page)
    end

    if #self.current_panels > 0 then
        -- Initial launch of Panel Viewer on a page
        -- In LTR, start at index 1 (top-left). In RTL, start at index 1 (top-right).
        self.current_panel_index = 1
        return self:displayCurrentPanel()
    end

    logger.warn("DynamicPanelZoom: No panels found for this page in JSON.")
    return false
end

function PanelZoomIntegration:importToggleZoomPanels()
    local doc_path = self.ui.document.file
    if not doc_path then return end
    
    local page_idx = self:getSafePageNumber()
    local reading_dir = self:getEffectiveReadingDirection()
    -- The cache key includes the reading direction and every setting that changes detection,
    -- so a cached layout is never reused for different settings.
    local cache_key = self:_detectionCacheKey()

    if not self._panel_cache[doc_path] then self._panel_cache[doc_path] = {} end
    if not self._panel_cache[doc_path][cache_key] then self._panel_cache[doc_path][cache_key] = {} end

    -- Check if we already have panels for this page cached in memory for these settings
    if self._panel_cache[doc_path][cache_key][page_idx] then
        logger.info(string.format("DynamicPanelZoom: Using cached %s panels for page %d", reading_dir, page_idx))
        self.current_panels = self._panel_cache[doc_path][cache_key][page_idx]
        self:maybeShowPanelDebugOverlay(page_idx)
        return
    end
    
    logger.info(string.format("DynamicPanelZoom: Analyzing page %d for %s panels dynamically", page_idx, reading_dir))
    self._last_detection_info = nil
    if self.experimental_gutter_detection_enabled then
        self.current_panels = self:analyzePageForPanelsGutter(page_idx)
    elseif self.experimental_panel_sorting_enabled then
        self.current_panels = self:analyzePageForPanelsExperimental(page_idx)
    else
        self.current_panels = self:analyzePageForPanels(page_idx)
    end

    if #self.current_panels > 0 then
        logger.info(string.format("DynamicPanelZoom: SUCCESS! Detected %d panels for page %d (%s)", #self.current_panels, page_idx, reading_dir))
    else
        -- No panels detected: treat the whole page as a single panel so the viewer stays open
        logger.warn(string.format("DynamicPanelZoom: No panels detected on page %d, using full page as panel", page_idx))
        self.current_panels = { { x = 0, y = 0, w = 1, h = 1 } }
    end

    -- Cache it for this document and page and direction
    self._panel_cache[doc_path][cache_key][page_idx] = self.current_panels
    -- Keep the detection info with its panel list, so cached pages can show it too.
    -- Weak keys: entries vanish when the panel cache drops the list.
    self._detection_info_by_panels = self._detection_info_by_panels or setmetatable({}, { __mode = "k" })
    if self._last_detection_info then
        self._detection_info_by_panels[self.current_panels] = self._last_detection_info
    end

    self:maybeShowPanelDebugOverlay(page_idx)
end

-- Shows the debug overlay for the current page's panels, whether they were just
-- detected or came from the cache.
function PanelZoomIntegration:maybeShowPanelDebugOverlay(pageno)
    if not (self.experimental_gutter_detection_enabled and self.gutter_debug_overlay_enabled) then return end
    local info = self._detection_info_by_panels and self._detection_info_by_panels[self.current_panels]
    if info then
        info.cached = info.shown_once or nil
        info.shown_once = true
    end
    self:showPanelDebugOverlay(pageno, self.current_panels, info)
end

-- Cache key for detected panels: reading direction plus every setting that changes detection
function PanelZoomIntegration:_detectionCacheKey()
    return table.concat({
        self:getEffectiveReadingDirection(),
        self.experimental_gutter_detection_enabled and "gutter" or "classic",
        tostring(self.gutter_sensitivity),
        tostring(self.gutter_resolution),
        tostring(self.gutter_fallback_enabled),
        tostring(self.experimental_panel_sorting_enabled),
        tostring(self.yonkoma_mode_enabled),
        tostring(self.display_full_page_before),
        tostring(self.display_full_page_after),
    }, "|")
end

-- Shows the detected panels on the full page. Scheduled on the next tick so it opens
-- above the panel viewer, which is shown right after the panels are imported.
function PanelZoomIntegration:showPanelDebugOverlay(pageno, panels, info)
    local document = self.ui.document
    UIManager:nextTick(function()
        local ok, err = pcall(function()
            local PanelDebugOverlay = require("panel_debug_overlay")
            UIManager:show(PanelDebugOverlay:new{
                document = document,
                pageno = pageno,
                panels = panels,
                info = info,
            }, "full")
        end)
        if not ok then
            logger.warn("DynamicPanelZoom: Could not show the panel debug overlay: " .. tostring(err))
        end
    end)
end

-- Splits panels wherever there is an empty gap (gutter) that no panel crosses.

-- To split into rows (top to bottom), call with pos = "y", size = "h".
-- To split into columns (left to right), call with pos = "x", size = "w".

-- Returns a list of groups, each group being a list of panels.
-- Groups are ordered top-to-bottom (rows) or left-to-right (columns).
local function splitByGutters(boxes, pos, size)
    local tolerance = 0.01 -- allow tiny overlaps (e.g. bleeding art) to still count as a gutter
    local sorted = {}
    for i, box in ipairs(boxes) do sorted[i] = box end
    table.sort(sorted, function(a, b) return a[pos] < b[pos] end)

    local groups = {}
    local current, current_end = nil, nil
    for _, box in ipairs(sorted) do
        if current and box[pos] < current_end - tolerance then
            table.insert(current, box)
            current_end = math.max(current_end, box[pos] + box[size])
        else
            current = { box }
            current_end = box[pos] + box[size]
            table.insert(groups, current)
        end
    end
    return groups
end

-- Removes boxes that are near-duplicates of, or nested inside, a bigger box
-- (e.g. background noise detected as extra frames around a real panel).
-- Boxes are checked from largest to smallest, so the outer box is always the one kept.
-- `tolerance` is how far (as a fraction of the page) an edge may stick out and still count as inside.
local function removeDuplicatePanels(panels, tolerance)
    tolerance = tolerance or 0.02
    local sorted = {}
    for i, p in ipairs(panels) do sorted[i] = p end
    table.sort(sorted, function(a, b) return a.w * a.h > b.w * b.h end)

    local kept = {}
    for _, box in ipairs(sorted) do
        local inside = false
        for _, outer in ipairs(kept) do
            if box.x >= outer.x - tolerance and box.y >= outer.y - tolerance
               and box.x + box.w <= outer.x + outer.w + tolerance
               and box.y + box.h <= outer.y + outer.h + tolerance then
                inside = true
                break
            end
        end
        if not inside then table.insert(kept, box) end
    end
    return kept
end

-- Yonkoma (4koma) ordering: columns are independent strips, so cut columns first.
-- When no column gutter exists, a panel spans the columns (title splash, wide panel):
-- cut only at those spanning rows and recurse into each band.
local function sortYonkomaPanels(panels, is_rtl)
    local ordered = {}

    local function visit(boxes)
        if #boxes <= 1 then
            if boxes[1] then table.insert(ordered, boxes[1]) end
            return
        end

        local cols = splitByGutters(boxes, "x", "w")
        if #cols > 1 then
            if is_rtl then
                for i = #cols, 1, -1 do visit(cols[i]) end
            else
                for _, col in ipairs(cols) do visit(col) end
            end
            return
        end

        local rows = splitByGutters(boxes, "y", "h")
        if #rows > 1 then
            local min_x, max_x = math.huge, -math.huge
            for _, box in ipairs(boxes) do
                min_x = math.min(min_x, box.x)
                max_x = math.max(max_x, box.x + box.w)
            end
            local group_w = max_x - min_x

            -- A spanning row is a single panel crossing the columns (title splash, wide panel).
            -- A single panel that only fills one column stays in the band so the column cut can split it.
            local bands, current = {}, {}
            for _, row in ipairs(rows) do
                if #row == 1 and row[1].w >= group_w * 0.6 then
                    if #current > 0 then table.insert(bands, current); current = {} end
                    table.insert(bands, row)
                else
                    for _, box in ipairs(row) do table.insert(current, box) end
                end
            end
            if #current > 0 then table.insert(bands, current) end

            -- Every band or row is a strict subset of boxes, so the recursion always ends
            for _, band in ipairs(#bands > 1 and bands or rows) do visit(band) end
            return
        end

        -- Overlapping panels: top-to-bottom, then by reading direction
        table.sort(boxes, function(a, b)
            if math.abs(a.y - b.y) > 0.02 then return a.y < b.y end
            if is_rtl then return a.x + a.w > b.x + b.w end
            return a.x < b.x
        end)
        for _, box in ipairs(boxes) do table.insert(ordered, box) end
    end

    visit(panels)
    return ordered
end

-- Order panels using a recursive XY-cut: split the page into horizontal bands,
-- split each band into columns ordered by reading direction, and recurse.
-- This keeps stacked and nested panels together in reading order.
function PanelZoomIntegration:sortPanelsByReadingOrder(panels)
    local is_rtl = self:getEffectiveReadingDirection() == "rtl"
    if self.yonkoma_mode_enabled then
        return sortYonkomaPanels(panels, is_rtl)
    end
    local ordered = {}

    local function visit(boxes)
        if #boxes <= 1 then
            if boxes[1] then table.insert(ordered, boxes[1]) end
            return
        end

        local rows = splitByGutters(boxes, "y", "h")
        if #rows > 1 then
            for _, row in ipairs(rows) do visit(row) end
            return
        end

        local cols = splitByGutters(boxes, "x", "w")
        if #cols > 1 then
            if is_rtl then
                for i = #cols, 1, -1 do visit(cols[i]) end
            else
                for _, col in ipairs(cols) do visit(col) end
            end
            return
        end

        -- No clean gutter in either direction (overlapping panels): fall back to top-to-bottom,
        -- then by reading direction
        table.sort(boxes, function(a, b)
            if math.abs(a.y - b.y) > 0.02 then return a.y < b.y end
            if is_rtl then return a.x + a.w > b.x + b.w end
            return a.x < b.x
        end)
        for _, box in ipairs(boxes) do table.insert(ordered, box) end
    end

    visit(panels)
    return ordered
end

function PanelZoomIntegration:analyzePageForPanels(pageno)
    local ffi = require("ffi")
    local leptonica = ffi.loadlib("leptonica", "6")
    
    if not self.ui.document or not self.ui.document._document then return {} end
    
    -- Re-use or instantiate KOPTContext
    local KOPTContext = require("ffi/koptcontext")
    local page_size = self.ui.document:getNativePageDimensions(pageno)
    
    if not page_size then return {} end
    
    -- Limit the dimensions to avoid OOM or slow processing
    local target_w = page_size.w
    local target_h = page_size.h
    
    local bbox = {
        x0 = 0, y0 = 0,
        x1 = target_w,
        y1 = target_h,
    }
    
    -- We can get the koptinterface from pdfdocument/cbzdocument if needed,
    -- or manually via KoptInterface:createContext
    local Document = require("document/document")
    local koptinterface
    if self.ui.document.koptinterface then
        koptinterface = self.ui.document.koptinterface
    end
    
    local kc
    if koptinterface and koptinterface.createContext then
        kc = koptinterface:createContext(self.ui.document, pageno, bbox)
    else
        -- Fallback: manual creation
        kc = KOPTContext.new()
        kc:setZoom(1.0)
        kc:setBBox(bbox.x0, bbox.y0, bbox.x1, bbox.y1)
    end
    
    local page = self.ui.document._document:openPage(pageno)
    if not page then 
        if kc.free then kc:free() end
        return {} 
    end
    
    page:getPagePix(kc, self.ui.document.render_mode)
    
    local panels = {}
    
    if kc.src.data then
        local KOPTContextClass = require("ffi/koptcontext")
        local k2pdfopt = KOPTContextClass.k2pdfopt
        
        -- Helper destructors for FFI to avoid memory leaks
        local function _gc_ptr(p, destructor)
            return p and ffi.gc(p, destructor)
        end
        local function pixDestroy(pix)
            leptonica.pixDestroy(ffi.new('PIX *[1]', pix))
            ffi.gc(pix, nil)
        end
        local function boxDestroy(box)
            leptonica.boxDestroy(ffi.new('BOX *[1]', box))
            ffi.gc(box, nil)
        end
        local function boxaDestroy(boxa)
            leptonica.boxaDestroy(ffi.new('BOXA *[1]', boxa))
            ffi.gc(boxa, nil)
        end

        local pixs = _gc_ptr(k2pdfopt.bitmap2pix(kc.src, 0, 0, kc.src.width, kc.src.height), pixDestroy)
        
        local pixg
        if leptonica.pixGetDepth(pixs) == 32 then
            pixg = leptonica.pixConvertRGBToGrayFast(pixs)
        else
            pixg = leptonica.pixClone(pixs)
        end
        pixg = _gc_ptr(pixg, pixDestroy)
        
        local pix_inverted = _gc_ptr(leptonica.pixInvert(nil, pixg), pixDestroy)
        local pix_thresholded = _gc_ptr(leptonica.pixThresholdToBinary(pix_inverted, 50), pixDestroy)
        leptonica.pixInvert(pix_thresholded, pix_thresholded)
        
        local bb = _gc_ptr(leptonica.pixConnCompBB(pix_thresholded, 8), boxaDestroy)
        
        local img_w = leptonica.pixGetWidth(pixs)
        local img_h = leptonica.pixGetHeight(pixs)
        
        local function boxGetGeometry(box)
            local geo = ffi.new('l_int32[4]')
            leptonica.boxGetGeometry(box, geo, geo + 1, geo + 2, geo + 3)
            return tonumber(geo[0]), tonumber(geo[1]), tonumber(geo[2]), tonumber(geo[3])
        end

        local count = leptonica.boxaGetCount(bb)
        for index = 0, count - 1 do
            local box = _gc_ptr(leptonica.boxaGetBox(bb, index, leptonica.L_CLONE), boxDestroy)
            
            local pix_tmp = _gc_ptr(leptonica.pixClipRectangle(pixs, box, nil), pixDestroy)
            local w = leptonica.pixGetWidth(pix_tmp)
            local h = leptonica.pixGetHeight(pix_tmp)
            
            if w >= img_w / 8 and h >= img_h / 8 then
                local box_x, box_y, box_w, box_h = boxGetGeometry(box)
                
                table.insert(panels, {
                    x = box_x / target_w,
                    y = box_y / target_h,
                    w = box_w / target_w,
                    h = box_h / target_h,
                })
            end
            -- Note: Memory is handled automatically by _gc_ptr!
        end
    end
    
    page:close()
    if kc.free then kc:free() end
    
    -- Drop noise boxes that duplicate or sit inside a real panel
    panels = removeDuplicatePanels(panels)

    -- Sort panels based on reading direction (Manga TR->BL)
    panels = self:sortPanelsByReadingOrder(panels)

    local has_panels = #panels > 0
    local has_full_page = self.display_full_page_before or self.display_full_page_after
    if has_panels and has_full_page and #panels > 1 then
        if self.display_full_page_before then
            table.insert(panels, 1, { x = 0, y = 0, w = 1, h = 1})
        end

        if self.display_full_page_after then
            table.insert(panels, { x = 0, y = 0, w = 1, h = 1,})
        end
    end
    
    return panels
end

-- Experimental: detect panels from the gutters (see gutter_panel_detector.lua).
-- Falls back to the classic detector if it fails, finds nothing, or (when enabled)
-- finds only one panel while the classic detector finds more.
function PanelZoomIntegration:analyzePageForPanelsGutter(pageno)
    if not self.ui.document then return {} end

    local function countRealPanels(panels)
        local n = 0
        for _, p in ipairs(panels) do
            if not (p.x <= 0.001 and p.y <= 0.001 and p.w >= 0.999 and p.h >= 0.999) then n = n + 1 end
        end
        return n
    end

    -- Detection and the use / full page / classic decision live in gutter_integration.lua
    local boxes, info, verdict = GutterIntegration.detect(self.ui.document, pageno,
        GutterIntegration.options(self, self.path), self.gutter_fallback_enabled, removeDuplicatePanels)

    if verdict == "full_page" then
        self._last_detection_info = info
        return {}
    end

    if verdict == "try_classic" then
        local classic = self:analyzePageForPanels(pageno)
        if #boxes == 0 or countRealPanels(classic) > #boxes then
            logger.info(string.format("DynamicPanelZoom (Gutter): using the classic detector (%d vs %d panels)",
                countRealPanels(classic), #boxes))
            info.detector = "classic fallback"
            self._last_detection_info = info
            return classic
        end
    end

    local panels = self:sortPanelsByReadingOrder(boxes)
    for i, p in ipairs(panels) do
        logger.info(string.format("  Gutter panel %d: x=%.3f, y=%.3f, w=%.3f, h=%.3f", i, p.x, p.y, p.w, p.h))
    end

    if #panels > 1 then
        if self.display_full_page_before then
            table.insert(panels, 1, { x = 0, y = 0, w = 1, h = 1 })
        end
        if self.display_full_page_after then
            table.insert(panels, { x = 0, y = 0, w = 1, h = 1 })
        end
    end

    self._last_detection_info = info
    return panels
end

function PanelZoomIntegration:analyzePageForPanelsExperimental(pageno)
    local ffi = require("ffi")
    local leptonica = ffi.loadlib("leptonica", "6")
    
    if not self.ui.document or not self.ui.document._document then return {} end
    
    local KOPTContext = require("ffi/koptcontext")
    local page_size = self.ui.document:getNativePageDimensions(pageno)
    
    if not page_size then return {} end
    
    local target_w = page_size.w
    local target_h = page_size.h
    
    local bbox = {
        x0 = 0, y0 = 0,
        x1 = target_w,
        y1 = target_h,
    }
    
    local Document = require("document/document")
    local koptinterface
    if self.ui.document.koptinterface then
        koptinterface = self.ui.document.koptinterface
    end
    
    local kc
    if koptinterface and koptinterface.createContext then
        kc = koptinterface:createContext(self.ui.document, pageno, bbox)
    else
        kc = KOPTContext.new()
        kc:setZoom(1.0)
        kc:setBBox(bbox.x0, bbox.y0, bbox.x1, bbox.y1)
    end
    
    local page = self.ui.document._document:openPage(pageno)
    if not page then 
        if kc.free then kc:free() end
        return {} 
    end
    
    page:getPagePix(kc, self.ui.document.render_mode)
    
    local initial_boxes = {}
    
    if kc.src.data then
        local KOPTContextClass = require("ffi/koptcontext")
        local k2pdfopt = KOPTContextClass.k2pdfopt
        
        local function _gc_ptr(p, destructor)
            return p and ffi.gc(p, destructor)
        end
        local function pixDestroy(pix)
            leptonica.pixDestroy(ffi.new('PIX *[1]', pix))
            ffi.gc(pix, nil)
        end
        local function boxDestroy(box)
            leptonica.boxDestroy(ffi.new('BOX *[1]', box))
            ffi.gc(box, nil)
        end
        local function boxaDestroy(boxa)
            leptonica.boxaDestroy(ffi.new('BOXA *[1]', boxa))
            ffi.gc(boxa, nil)
        end

        local pixs = _gc_ptr(k2pdfopt.bitmap2pix(kc.src, 0, 0, kc.src.width, kc.src.height), pixDestroy)
        
        local pixg
        if leptonica.pixGetDepth(pixs) == 32 then
            pixg = leptonica.pixConvertRGBToGrayFast(pixs)
        else
            pixg = leptonica.pixClone(pixs)
        end
        pixg = _gc_ptr(pixg, pixDestroy)
        
        local pix_inverted = _gc_ptr(leptonica.pixInvert(nil, pixg), pixDestroy)
        local pix_thresholded = _gc_ptr(leptonica.pixThresholdToBinary(pix_inverted, 50), pixDestroy)
        leptonica.pixInvert(pix_thresholded, pix_thresholded)
        
        local bb = _gc_ptr(leptonica.pixConnCompBB(pix_thresholded, 8), boxaDestroy)
        
        local img_w = leptonica.pixGetWidth(pixs)
        local img_h = leptonica.pixGetHeight(pixs)
        
        local function boxGetGeometry(box)
            local geo = ffi.new('l_int32[4]')
            leptonica.boxGetGeometry(box, geo, geo + 1, geo + 2, geo + 3)
            return tonumber(geo[0]), tonumber(geo[1]), tonumber(geo[2]), tonumber(geo[3])
        end

        local count = leptonica.boxaGetCount(bb)
        for index = 0, count - 1 do
            local box = _gc_ptr(leptonica.boxaGetBox(bb, index, leptonica.L_CLONE), boxDestroy)
            
            -- We don't filter during extraction, we just get all boxes
            local box_x, box_y, box_w, box_h = boxGetGeometry(box)
            table.insert(initial_boxes, {
                x = box_x / target_w,
                y = box_y / target_h,
                w = box_w / target_w,
                h = box_h / target_h,
            })
        end
    end
    
    page:close()
    if kc.free then kc:free() end

    logger.info(string.format("DynamicPanelZoom (Experimental): Extracted %d raw components from Leptonica", #initial_boxes))

    -- 3.1 Minimum area filter
    local filtered_boxes = {}
    local min_area_threshold = 0.02 -- 2% of page area
    for _, box in ipairs(initial_boxes) do
        local area = box.w * box.h
        -- Also check minimum w/h proportions to avoid extremely thin lines being accepted
        if area >= min_area_threshold and box.w > 0.05 and box.h > 0.05 then
            table.insert(filtered_boxes, box)
        end
    end

    -- 3.2 Nesting check (discard boxes completely contained in others)
    local final_boxes = {}
    for i, box1 in ipairs(filtered_boxes) do
        local is_nested = false
        for j, box2 in ipairs(filtered_boxes) do
            if i ~= j then
                -- Add a small margin of error (0.01) for the nesting check
                if box1.x >= box2.x - 0.01 and box1.y >= box2.y - 0.01 and 
                   (box1.x + box1.w) <= (box2.x + box2.w) + 0.01 and 
                   (box1.y + box1.h) <= (box2.y + box2.h) + 0.01 then
                    is_nested = true
                    break
                end
            end
        end
        if not is_nested then
            table.insert(final_boxes, box1)
        end
    end

    logger.info(string.format("DynamicPanelZoom (Experimental): %d components remaining after filtering", #final_boxes))

    -- 4. Order panels with a recursive XY-cut (rows, then columns, then rows within columns...)
    local effective_dir = self:getEffectiveReadingDirection()
    local final_panels = self:sortPanelsByReadingOrder(final_boxes)

    -- 5.1 Debug log the final ordered panel sequence
    logger.info(string.format("DynamicPanelZoom (Experimental): Final sequence (%d panels) for %s reading direction:", #final_panels, effective_dir))
    for i, p in ipairs(final_panels) do
        logger.info(string.format("  Panel %d: x=%.3f, y=%.3f, w=%.3f, h=%.3f", i, p.x, p.y, p.w, p.h))
    end

    local has_panels = #final_panels > 0
    local has_full_page = self.display_full_page_before or self.display_full_page_after

    if has_panels and has_full_page and #final_panels > 1 then
        if self.display_full_page_before then
            table.insert(final_panels, 1, {x = 0, y = 0, w = 1, h = 1})
        end

        if self.display_full_page_after then
            table.insert(final_panels, {x = 0, y = 0, w = 1, h = 1})
        end
    end

    return final_panels
end

function PanelZoomIntegration:calculatePanelCenter(panel, dim)
    -- Calculate absolute center coordinates from panel JSON data
    -- Center_x = x + w/2, Center_y = y + h/2
    local center_x = panel.x + (panel.w / 2)
    local center_y = panel.y + (panel.h / 2)
    
    -- Convert to absolute pixel coordinates
    local abs_center_x = math.floor(center_x * dim.w + 0.5)
    local abs_center_y = math.floor(center_y * dim.h + 0.5)
    
    logger.info(string.format("PanelZoom: Panel center - normalized:(%.3f, %.3f), absolute:(%d, %d)", 
        center_x, center_y, abs_center_x, abs_center_y))
    
    return {
        x = center_x,
        y = center_y,
        abs_x = abs_center_x,
        abs_y = abs_center_y
    }
end

function PanelZoomIntegration:panelToRect(panel, dim, apply_margin_percent)
    -- Step 1: Compute panel center (NO padding involved) - semantic center only
    local panel_cx = (panel.x + panel.w / 2) * dim.w
    local panel_cy = (panel.y + panel.h / 2) * dim.h
    
    -- Step 2: Build a padded render rect (crop source)
    -- panel rect in page pixels
    local px = panel.x * dim.w
    local py = panel.y * dim.h
    local pw = panel.w * dim.w
    local ph = panel.h * dim.h
    
    local left_extension = 0
    local right_extension = 0
    local top_extension = 0
    local bottom_extension = 0

    if apply_margin_percent and apply_margin_percent > 0 then
        -- Zoom mode (or standard mode with custom margins): Apply constant absolute margin based on page size
        local base_dimension = math.max(dim.w, dim.h)
        local constant_margin = math.floor(base_dimension * apply_margin_percent + 0.5)
        
        left_extension = constant_margin
        right_extension = constant_margin
        top_extension = constant_margin
        bottom_extension = constant_margin
        logger.info(string.format("PanelZoom: Applying constant %.0fpx expanded margins", constant_margin))
    else
        -- Standard Panel Mode: Use default tight constraints
        local panel_aspect_ratio = pw / ph
        
        left_extension = 2   -- Less extension on left side
        right_extension = 2 -- 4px + 5px more extension on right
        top_extension = 0.5
        bottom_extension = 2.5
    end
    
    local render_rect = {
        x = px - left_extension,
        y = py - top_extension,
        w = pw + left_extension + right_extension,
        h = ph + top_extension + bottom_extension,
    }
    
    -- Clamp to page bounds
    render_rect.w = math.min(render_rect.w, dim.w)
    render_rect.h = math.min(render_rect.h, dim.h)
    render_rect.x = math.max(0, math.min(render_rect.x, dim.w - render_rect.w))
    render_rect.y = math.max(0, math.min(render_rect.y, dim.h - render_rect.h))

    -- Step 3: Smart Fill (Aspect Ratio Expansion)
    if self.show_adjacent_panels then
        local screen_width = Screen:getWidth()
        local screen_height = Screen:getHeight()
        -- Handle landscape mode if orientation changed
        if self.view and self.view.mode == "landscape" then
            screen_width, screen_height = screen_height, screen_width
        end

        local screen_ratio = screen_width / screen_height
        local rect_ratio = render_rect.w / render_rect.h

        if rect_ratio > screen_ratio then
            -- Panel is wider than screen: Need to expand vertically (height)
            local target_new_h = render_rect.w / screen_ratio
            local total_expansion_needed = target_new_h - render_rect.h
            local expansion_per_side = total_expansion_needed / 2
            
            -- V4: Apply expansion symmetrically WITHOUT clamping to document bounds
            -- This allows render_rect.y to be negative and render_rect.h to exceed dim.h
            render_rect.y = render_rect.y - expansion_per_side
            render_rect.h = render_rect.h + (expansion_per_side * 2)
            
        elseif rect_ratio < screen_ratio then
            -- Panel is taller than screen: Need to expand horizontally (width)
            local target_new_w = render_rect.h * screen_ratio
            local total_expansion_needed = target_new_w - render_rect.w
            local expansion_per_side = total_expansion_needed / 2
            
            -- V4: Apply expansion symmetrically WITHOUT clamping to document bounds
            -- This allows render_rect.x to be negative and render_rect.w to exceed dim.w
            render_rect.x = render_rect.x - expansion_per_side
            render_rect.w = render_rect.w + (expansion_per_side * 2)
        end
    end
    
    logger.info(string.format("PanelZoom: Panel center:(%.1f,%.1f) render_rect:(%d,%d,%dx%d)", 
        panel_cx, panel_cy, render_rect.x, render_rect.y, render_rect.w, render_rect.h))
    
    -- Return render rect and panel center for later calculations
    return {
        x = render_rect.x,
        y = render_rect.y,
        w = render_rect.w,
        h = render_rect.h,
        panel_cx = panel_cx,  -- Semantic center (no padding)
        panel_cy = panel_cy   -- Semantic center (no padding)
    }
end


function PanelZoomIntegration:switchToZoomMode()
    logger.info("DynamicPanelZoom: Switching to Free Zoom Mode")
    
    local panel = self._displayed_panel or self.current_panels[self.current_panel_index]
    if not panel then return false end

    local page = self:getSafePageNumber()
    local dim = self.ui.document:getNativePageDimensions(page) or self.ui.document:getPageSize(page)
    if not dim then return false end

    -- 1. Get expanded rect (margin for reading text that spills out)
    local margin = self.zoom_margin_percent or 0.05
    local expanded_rect = self:panelToRect(panel, dim, margin)
    local center = self:calculatePanelCenter(panel, dim)
    
    -- 2. DYNAMIC SCALING (To prevent Segmentation Fault)
    -- We cannot render arbitrary large images on E-Ink memory limits.
    -- We calculate the scale so the image buffer NEVER exceeds screen size + a small buffer
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    
    -- Safe memory rendering constraints
    -- E-ink displays can usually handle a buffer 2.5x to 3x their resolution
    -- before hitting SegFaults, but 1.5x is too blurry for comics text.
    -- We raise this to 2.5x to get crisp text while staying safely below the crash threshold.
    local max_buffer_w = screen_w * 2.5
    local max_buffer_h = screen_h * 2.5
    
    -- Find a safe base scale for the MuPDF render phase
    local scale_w = max_buffer_w / expanded_rect.w
    local scale_h = max_buffer_h / expanded_rect.h
    local safe_scale = math.min(scale_w, scale_h, 3.5) -- Raised the hard render scale cap to 3.5x
    
    logger.info(string.format("DynamicPanelZoom: Using safe memory render scale %.4f", safe_scale))

    -- 3. Generate safe expanded image
    local expanded_image, _, _ = self:drawPagePartWithSettings(page, expanded_rect, center, panel, dim, safe_scale)
    if not expanded_image then return false end

    -- Create native ImageViewer using safe dynamic loading
    local ok, ImageViewer = pcall(require, "ui/widget/imageviewer")
    if not ok or type(ImageViewer) ~= "table" then
        logger.warn("DynamicPanelZoom: Failed to load imageviewer widget")
        return false
    end
    
    -- 4. APPLY SOFTWARE ZOOM OVER THE SAFE RENDER
    -- To prevent any visual "jump" when switching to 1.0x, we need to match the exact visual scale 
    -- the user was just looking at in the PanelViewer.
    -- First, calculate what the scale was in the normal PanelViewer:
    local standard_margin = self.standard_margin_percent or 0.0
    local normal_rect = self:panelToRect(panel, dim, standard_margin) -- Rect with standard panel margins
    local padding = 5
    local safe_w = screen_w - (padding * 2)
    local safe_h = screen_h - (padding * 2)
    local normal_scale = math.min(safe_w / normal_rect.w, safe_h / normal_rect.h)
    
    -- The absolute scale we want to achieve on the physical screen (1 pixel image = 1 pixel screen at 1.0x)
    local target_absolute_scale = normal_scale / safe_scale
    
    -- IMPORTANT: ImageViewer doesn't treat scale_factor 1.0 as 1:1 pixels.
    -- It treats 1.0 as "Fit to screen" for the given image within its UI context.
    -- When buttons_visible = true, ImageViewer reserves space at the bottom (usually ~10-12% of screen height).
    local image_w = expanded_image:getWidth()
    local image_h = expanded_image:getHeight()
    
    -- Estimate ImageViewer's actual usable viewport (it reserves bottom space for buttons)
    local Size = require("ui/size")
    local button_bar_height = Size.bottom_menu_height or math.floor(screen_h * 0.1)
    local usable_h = screen_h - button_bar_height
    
    local fit_to_screen_scale = math.min(screen_w / image_w, usable_h / image_h)
    
    -- The software scale factor to pass to ImageViewer to achieve our target absolute scale
    -- Fix: ImageViewer uses explicit scale_factor as absolute scale on the image's native resolution, 
    -- not as a multiplier over fit_to_screen. Therefore, we pass target_absolute_scale directly.
    local base_visual_scale = target_absolute_scale
    
    -- Apply the user's zoom preference on top of that base scale
    local bump_factor = self.zoom_initial_scale or 1.2
    local initial_scale_factor = base_visual_scale * bump_factor
    
    logger.info(string.format("DynamicPanelZoom: ImageViewer usable height approx %d (screen %d)", usable_h, screen_h))
    logger.info(string.format("DynamicPanelZoom: ImageViewer Fit-to-screen scale is %.4f", fit_to_screen_scale))
    logger.info(string.format("DynamicPanelZoom: Required Absolute scale is %.4f", target_absolute_scale))
    logger.info(string.format("DynamicPanelZoom: Setting ImageViewer software scale factor to %.4f (bump: %.1fx)", initial_scale_factor, bump_factor))

    local image_viewer = ImageViewer:new{
        image = expanded_image,
        image_disposable = false, -- Disabled forced deletion to prevent garbage collection races/color noise
        fullscreen = true,
        with_title_bar = false,
        buttons_visible = true, -- Restored native UI buttons and minimap
        scale_factor = initial_scale_factor,
        
        -- Calculate the exact semantic center ratio of the panel inside our cropped expanded image
        -- This ensures the ImageViewer starts positioned right over the panel, compensating for asymmetrical margins near page edges.
        _center_x_ratio = (center.abs_x - expanded_rect.x) / expanded_rect.w,
        _center_y_ratio = (center.abs_y - expanded_rect.y) / expanded_rect.h,
    }

    -- We just push the image_viewer on top of the UI stack. 
    -- The PanelViewer stays underneath. When image_viewer is closed, PanelViewer is instantly revealed without flashing the background page.
    UIManager:show(image_viewer)
    return true
end

-- `panel_override`: show this panel instead of the current one (e.g. the full page)
function PanelZoomIntegration:displayCurrentPanel(panel_override)
    logger.info("DynamicPanelZoom: displayCurrentPanel called")
    local panel = panel_override or self.current_panels[self.current_panel_index]
    -- Zoom gestures read this, so they zoom into what is actually on screen
    self._displayed_panel = panel_override
    if not panel then 
        logger.warn("DynamicPanelZoom: No panel data found for index " .. self.current_panel_index)
        return false 
    end

    local page = self:getSafePageNumber()
    
    -- Get dimensions from document for consistent coordinate space
    local dim = self.ui.document:getNativePageDimensions(page) or self.ui.document:getPageSize(page)
    if not dim then 
        logger.warn("DynamicPanelZoom: Could not get page dimensions")
        return false 
    end
    logger.info(string.format("DynamicPanelZoom: Using document dimensions - w:%d, h:%d", dim.w, dim.h))

    -- Use helper function for center-preserving quantization with dynamic frame
    local margin = self.standard_margin_percent or 0.0
    local rect = self:panelToRect(panel, dim, margin)
    
    -- Calculate and log panel center coordinates
    local center = self:calculatePanelCenter(panel, dim)
    
    logger.info(string.format("DynamicPanelZoom: Panel rect - x:%d, y:%d, w:%d, h:%d", rect.x, rect.y, rect.w, rect.h))
    
    -- Create new image for the panel with document settings
    local image, rotate, custom_position = self:drawPagePartWithSettings(page, rect, center, panel, dim)
    self._current_panel_screen_rect = {
        x = custom_position.x,
        y = custom_position.y,
        w = image:getWidth(),
        h = image:getHeight(),
    }
    if not image then 
        logger.warn("DynamicPanelZoom: Could not draw page part")
        return false 
    end
    
    logger.info("DynamicPanelZoom: Successfully created panel image with document settings")

    -- enforces custom rotation
    if self.custom_rotation and Screen:getRotationMode() ~= self.custom_rotation then
        self.ui:handleEvent(Event:new("SetRotationMode", self.custom_rotation))
    end

    -- Calculate panel aspect ratio for border logic
    local panel_aspect_ratio = nil
    if panel and dim then
        local panel_w = panel.w * dim.w
        local panel_h = panel.h * dim.h
        panel_aspect_ratio = panel_w / panel_h
        logger.info(string.format("DynamicPanelZoom: Panel aspect ratio: %.3f", panel_aspect_ratio))
    end

    -- Reuse existing viewer if available instead of closing to prevent flash of full page
    if self._current_imgviewer then 
        logger.info("DynamicPanelZoom: Updating existing PanelViewer")
        self._current_imgviewer:updateReadingDirection(self:getEffectiveReadingDirection())
        self._current_imgviewer:updateCustomPosition(custom_position)
        self._current_imgviewer:updatePanelAspectRatio(panel_aspect_ratio)
        self._current_imgviewer:updateImage(image)
        self:refreshPanelViewer(self._current_imgviewer)
        
        -- Start preloading the next panel after a short delay
        UIManager:scheduleIn(0.2, function()
            self:preloadNextPanel()
        end)
        return true
    end
    
    -- Create new PanelViewer instance with our custom implementation
    logger.info("DynamicPanelZoom: Creating new PanelViewer instance")
    local panel_viewer = PanelViewer:new{
        image = image,
        fullscreen = true,
        buttons_visible = false,
        reading_direction = self:getEffectiveReadingDirection(),
        custom_position = custom_position,  -- Pass custom position for center matching
        panel_aspect_ratio = panel_aspect_ratio,  -- Pass panel aspect ratio for border logic
        onTapRight = function() self:handleTapRight() end,
        onTapLeft = function() self:handleTapLeft() end,
        onClose = function()
            self:closeViewer()
            -- Restore OCR when panel viewer is closed
            self:restoreOCR()
            self:showPanelViewTooltip(false)
        end,
        onHold = function()
            self:switchToZoomMode()
        end,
        onTwoFingerTap = function()
            return self:toggleRotation()
        end,
        onSpreadZoom = function(ges)
            self:switchToZoomModeAtBox(ges)
        end,
        progress_tap_enabled = self.progress_tap_enabled,
        onProgressTap = function() self:showProgressTooltip() end,
        onQuickMenuTap = function()
            if not self.quick_menu_tap_enabled then return false end
            self:showQuickMenu(false)
            return true
        end,
    }
    
    self._current_imgviewer = panel_viewer
    logger.info("DynamicPanelZoom: Showing new PanelViewer")
    UIManager:show(panel_viewer)
    
    self:refreshPanelViewer(panel_viewer)
    logger.info("DynamicPanelZoom: New PanelViewer shown with flash-free refresh")
    self:showPanelViewTooltip(true)

    -- Start preloading the next panel after a short delay
    UIManager:scheduleIn(0.2, function()
        self:preloadNextPanel()
    end)
    
    return true -- Success, new viewer created
end

-- Use "ui" refresh for initial panel display to avoid E-Ink flash.
-- "flashui" / "full" would cause a visible full-screen flash on E-Ink devices.
-- Dithering is still enabled for image quality on grayscale E-Ink displays.
-- Directly clear the screen to a flat gray and flash it, bypassing
-- UIManager's dirty-widget queue entirely, so the e-ink clear is
-- guaranteed to happen before the new panel is painted (fixes ghosting)
-- `mode_override`: use this refresh mode instead of the setting (the quick menu's Refresh screen)
function PanelZoomIntegration:refreshPanelViewer(panel_viewer, mode_override)
    if not panel_viewer then return end
    local refresh_mode = mode_override or self.refresh_mode

    local full_region = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }

    -- direct hardware clear-flash (bypasses UIManager)
    if Screen.bb then
        Screen.bb:paintRect(full_region.x, full_region.y, full_region.w, full_region.h,
            Blitbuffer.Color8(128))
        if refresh_mode == "full" and Screen.refreshFull then
            Screen:refreshFull(full_region.x, full_region.y, full_region.w, full_region.h)
        elseif refresh_mode == "flashui" and Screen.refreshFlashUI then
            Screen:refreshFlashUI(full_region.x, full_region.y, full_region.w, full_region.h)
        end
        -- "ui" mode: skip the direct clear-flash entirely
    end

    -- normal widget draw + refresh with the actual new panel content
    UIManager:setDirty(panel_viewer, function()
        return "ui", full_region, Screen.sw_dithering
    end)
end

function PanelZoomIntegration:toggleRotation()
    if not self.two_finger_rotation_enabled then
        return
    end
    
    local current = Screen:getRotationMode()

    local direction
    if self.two_finger_rotation_clockwise then
        direction = Screen.DEVICE_ROTATED_CLOCKWISE
    else
        direction = Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE
    end

    local new_mode
    if current == Screen.DEVICE_ROTATED_UPRIGHT then
        new_mode = direction
    else
        new_mode = Screen.DEVICE_ROTATED_UPRIGHT
    end

    logger.info("DynamicPanelZoom: toggleRotation from ", current, "->", new_mode)
    
    self.custom_rotation = new_mode
    
    self.ui:handleEvent(Event:new("SetRotationMode", new_mode))

    -- Recalculate and repaint the active panel
    if self._current_imgviewer and #self.current_panels > 0 then
        UIManager:nextTick(function()
            self:displayCurrentPanel()
        end)
    end

    return true
end

function PanelZoomIntegration:switchToZoomModeAtBox(ges)
    if self._zoom_overlay_active then return false end

    local panel = self._displayed_panel or self.current_panels[self.current_panel_index]
    if not panel or not ges or not ges.pos or not ges.span then
        return false
    end

    local page = self:getSafePageNumber()
    local dim = self.ui.document:getNativePageDimensions(page) or
                self.ui.document:getPageSize(page)
    if not dim then
        return false
    end

    local screen_rect = self._current_panel_screen_rect
    if not screen_rect or screen_rect.w == 0 or screen_rect.h == 0 then
        return self:switchToZoomMode()
    end

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    -- Selection rectangle (same aspect ratio as the screen)
    local aspect = screen_w / screen_h

    local box_h = ges.span
    local box_w = box_h * aspect

    local center = ges.end_pos or ges.pos

    local box_x0 = center.x - box_w / 2
    local box_y0 = center.y - box_h / 2
    local box_x1 = center.x + box_w / 2
    local box_y1 = center.y + box_h / 2

    -- Snap near screen edges
    local EDGE_THRESHOLD = 0.05

    if box_x0 < screen_w * EDGE_THRESHOLD then box_x0 = 0 end
    if box_y0 < screen_h * EDGE_THRESHOLD then box_y0 = 0 end
    if box_x1 > screen_w * (1 - EDGE_THRESHOLD) then box_x1 = screen_w end
    if box_y1 > screen_h * (1 - EDGE_THRESHOLD) then box_y1 = screen_h end

    -- Convert to panel-relative coordinates
    local rel_x0 = math.max(0, math.min(1, (box_x0 - screen_rect.x) / screen_rect.w))
    local rel_y0 = math.max(0, math.min(1, (box_y0 - screen_rect.y) / screen_rect.h))
    local rel_x1 = math.max(0, math.min(1, (box_x1 - screen_rect.x) / screen_rect.w))
    local rel_y1 = math.max(0, math.min(1, (box_y1 - screen_rect.y) / screen_rect.h))

    local box = {
        x = panel.x * dim.w + rel_x0 * panel.w * dim.w,
        y = panel.y * dim.h + rel_y0 * panel.h * dim.h,
        w = (rel_x1 - rel_x0) * panel.w * dim.w,
        h = (rel_y1 - rel_y0) * panel.h * dim.h,
    }

    if box.w < 10 or box.h < 10 then
        return false
    end

    -- Bounds for panning: the whole page, like KOReader's own zoom
    local render_rect = { x = 0, y = 0, w = dim.w, h = dim.h }
    local panel_center = self:calculatePanelCenter(panel, dim)

    -- Target scale (page units -> screen pixels) so the selected box fills the screen.
    -- Capped relative to the current panel display scale to ignore accidental tiny spreads.
    local MAX_ZOOM_OVER_PANEL = 8.0
    local panel_display_scale = screen_rect.w / (panel.w * dim.w)
    local target_scale = math.min(screen_w / box.w, screen_h / box.h)
    target_scale = math.min(target_scale, panel_display_scale * MAX_ZOOM_OVER_PANEL)

    -- Render the region directly at the target scale, so ImageViewer can show it 1:1
    -- (scale_factor = 1 skips ImageWidget's full-image rescale copy, which can run out of memory).
    -- Limit the rendered region to a fixed multiple of the screen size around the box,
    -- clipped to the page, so the buffer stays bounded no matter how large the page is.
    local MAX_BUFFER_SCREENS = 2.0
    local max_region_w = (screen_w * MAX_BUFFER_SCREENS) / target_scale
    local max_region_h = (screen_h * MAX_BUFFER_SCREENS) / target_scale

    local box_cx = box.x + box.w / 2
    local box_cy = box.y + box.h / 2

    local region_w = math.min(render_rect.w, max_region_w)
    local region_h = math.min(render_rect.h, max_region_h)

    -- Builds a region of the fixed size centered on (cx, cy), clipped to the page
    local function makeRegion(cx, cy)
        local rx = math.max(render_rect.x, math.min(cx - region_w / 2, render_rect.x + render_rect.w - region_w))
        local ry = math.max(render_rect.y, math.min(cy - region_h / 2, render_rect.y + render_rect.h - region_h))
        return { x = rx, y = ry, w = region_w, h = region_h }
    end

    local region = makeRegion(box_cx, box_cy)

    logger.info(string.format("DynamicPanelZoom: Spread zoom scale %.4f, region (%.0f,%.0f,%.0fx%.0f)",
        target_scale, region.x, region.y, region.w, region.h))

    local expanded_image = self:drawPagePartWithSettings(
        page,
        region,
        panel_center,
        panel,
        dim,
        target_scale
    )

    if not expanded_image then
        return false
    end

    local ok, ImageViewer = pcall(require, "ui/widget/imageviewer")
    if not ok then
        return false
    end

    self._zoom_overlay_active = true

    local center_x_ratio = math.max(0, math.min(1, (box_cx - region.x) / region.w))
    local center_y_ratio = math.max(0, math.min(1, (box_cy - region.y) / region.h))

    local image_viewer = ImageViewer:new{
        image = expanded_image,
        image_disposable = false,
        fullscreen = true,
        with_title_bar = false,
        buttons_visible = true,
        scale_factor = 1,
        _center_x_ratio = center_x_ratio,
        _center_y_ratio = center_y_ratio,
    }

    -- Only part of the panel is rendered, so panning would stop at the region's edges.
    -- When a pan would go past an edge that still has more page behind it, render a new
    -- region (same size, so memory stays bounded) shifted in the pan direction, and swap it in.
    local original_panBy = image_viewer.panBy
    image_viewer.panBy = function(this, x, y)
        local wg = this._image_wg
        local sf = this.scale_factor or 1
        if not (wg and wg.getPanByCenterRatio and sf > 0) then
            return original_panBy(this, x, y)
        end

        -- Wanted view center in page coordinates (getPanByCenterRatio doesn't clamp)
        local want_rx, want_ry = wg:getPanByCenterRatio(x, y)
        local want_cx = region.x + want_rx * region.w
        local want_cy = region.y + want_ry * region.h

        -- Half of the visible viewport, in page units
        local half_vw = (wg.width or screen_w) / (2 * target_scale * sf)
        local half_vh = (wg.height or screen_h) / (2 * target_scale * sf)

        local EPS = 1
        local past_left   = want_cx - half_vw < region.x - EPS and region.x > render_rect.x + EPS
        local past_right  = want_cx + half_vw > region.x + region.w + EPS and region.x + region.w < render_rect.x + render_rect.w - EPS
        local past_top    = want_cy - half_vh < region.y - EPS and region.y > render_rect.y + EPS
        local past_bottom = want_cy + half_vh > region.y + region.h + EPS and region.y + region.h < render_rect.y + render_rect.h - EPS

        if not (past_left or past_right or past_top or past_bottom) then
            return original_panBy(this, x, y)
        end

        -- Place the new region so the view sits at its trailing side,
        -- leaving as much room as possible in the pan direction.
        local lead_x = math.max(0, region_w / 2 - half_vw)
        local lead_y = math.max(0, region_h / 2 - half_vh)
        local new_cx = want_cx + (past_right and lead_x or 0) - (past_left and lead_x or 0)
        local new_cy = want_cy + (past_bottom and lead_y or 0) - (past_top and lead_y or 0)
        local new_region = makeRegion(new_cx, new_cy)

        local new_image = self:drawPagePartWithSettings(
            page,
            new_region,
            panel_center,
            panel,
            dim,
            target_scale
        )
        if not new_image then
            return original_panBy(this, x, y)
        end

        logger.info(string.format("DynamicPanelZoom: Pan re-render region (%.0f,%.0f,%.0fx%.0f)",
            new_region.x, new_region.y, new_region.w, new_region.h))

        region = new_region
        this.image = new_image
        this._center_x_ratio = math.max(0, math.min(1, (want_cx - region.x) / region.w))
        this._center_y_ratio = math.max(0, math.min(1, (want_cy - region.y) / region.h))
        this:update()
        return true
    end

    local original_onClose = image_viewer.onClose
    image_viewer.onClose = function(this, ...)
        self._zoom_overlay_active = false
        if original_onClose then
            return original_onClose(this, ...)
        end
    end

    UIManager:show(image_viewer)

    return true
end

function PanelZoomIntegration:setStandardMarginPercent(percent)
    self.standard_margin_percent = percent
    self:savePluginSettings()
end

function PanelZoomIntegration:setZoomMarginPercent(percent)
    self.zoom_margin_percent = percent
    self:savePluginSettings()
end

function PanelZoomIntegration:setZoomInitialScale(scale)
    self.zoom_initial_scale = scale
    self:savePluginSettings()
end

-- Integrate reading direction options into existing panel zoom menu
function PanelZoomIntegration:setupPanelZoomMenuIntegration()
    -- Store original genPanelZoomMenu function
    if not self._original_genPanelZoomMenu and self.ui.highlight and self.ui.highlight.genPanelZoomMenu then
        self._original_genPanelZoomMenu = self.ui.highlight.genPanelZoomMenu
        
        -- Override genPanelZoomMenu to include our reading direction options
        self.ui.highlight.genPanelZoomMenu = function()
            local menu_items = self._original_genPanelZoomMenu(self.ui.highlight)
            
            -- Add reading direction submenu at the beginning
            table.insert(menu_items, 1, {
                text = _("Reading direction"),
                sub_item_table = {
                    {
                        text = _("Left-to-Right (LTR)"),
                        checked_func = function()
                            return self.reading_direction_override == "ltr" or self.reading_direction_override == nil
                        end,
                        callback = function()
                            self.reading_direction_override = "ltr"
                            logger.info("DynamicPanelZoom: Reading direction override set to LTR")
                            self:invalidatePanelCache()
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Right-to-Left (RTL)"),
                        checked_func = function()
                            return self.reading_direction_override == "rtl"
                        end,
                        callback = function()
                            self.reading_direction_override = "rtl"
                            logger.info("DynamicPanelZoom: Reading direction override set to RTL")
                            self:invalidatePanelCache()
                            self:savePluginSettings()
                        end,
                    },
                },
                separator = true,
            })

            -- Add Tap Zone settings
            table.insert(menu_items, 2, {
                text = _("Next panel tap zone"),
                sub_item_table = {
                    {
                        text = _("Auto (based on reading direction)"),
                        checked_func = function() return self.panelzoom_tap_forward_zone == "auto" end,
                        callback = function()
                            self.panelzoom_tap_forward_zone = "auto"
                            logger.info("DynamicPanelZoom: Tap forward zone set to auto")
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Left side"),
                        checked_func = function() return self.panelzoom_tap_forward_zone == "left" end,
                        callback = function()
                            self.panelzoom_tap_forward_zone = "left"
                            logger.info("DynamicPanelZoom: Tap forward zone set to left")
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Right side"),
                        checked_func = function() return self.panelzoom_tap_forward_zone == "right" end,
                        callback = function()
                            self.panelzoom_tap_forward_zone = "right"
                            logger.info("DynamicPanelZoom: Tap forward zone set to right")
                            self:savePluginSettings()
                        end,
                    },
                },
                separator = true,
            })

            -- Add Standard Panel options
            table.insert(menu_items, 3, {
                text = _("Standard panel settings"),
                sub_item_table = {
                    {
                        text = _("Show adjacent page content"),
                        checked_func = function() return self.show_adjacent_panels end,
                        callback = function()
                            self.show_adjacent_panels = not self.show_adjacent_panels
                            self:refreshCurrentPanelIfActive()
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Padding around panel"),
                        sub_item_table = {
                            {
                                text = _("0% (None)"),
                                checked_func = function() return self.standard_margin_percent == 0.0 end,
                                callback = function() self:setStandardMarginPercent(0.0) end,
                            },
                            {
                                text = _("2% (Tight)"),
                                checked_func = function() return self.standard_margin_percent == 0.02 end,
                                callback = function() self:setStandardMarginPercent(0.02) end,
                            },
                            {
                                text = _("5% (Normal)"),
                                checked_func = function() return self.standard_margin_percent == 0.05 end,
                                callback = function() self:setStandardMarginPercent(0.05) end,
                            },
                            {
                                text = _("10% (Wide)"),
                                checked_func = function() return self.standard_margin_percent == 0.10 end,
                                callback = function() self:setStandardMarginPercent(0.10) end,
                            },
                        }
                    },
                    {
                        text = _("Display full page before first panel"),
                        checked_func = function() return self.display_full_page_before end,
                        callback = function()
                            self.display_full_page_before = not self.display_full_page_before
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Display full page after last panel"),
                        checked_func = function() return self.display_full_page_after end,
                        callback = function()
                            self.display_full_page_after = not self.display_full_page_after
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Rotate panel with two finger gesture options"),
                        sub_item_table = {
                            {
                                text = _("Rotate panel with two finger gesture"),
                                checked_func = function() return self.two_finger_rotation_enabled end,
                                callback = function()
                                    self.two_finger_rotation_enabled = not self.two_finger_rotation_enabled
                                    self:savePluginSettings()
                                end,
                            },
                            {
                                text = _("Two Finger gesture rotates clockwise"),
                                checked_func = function() return self.two_finger_rotation_clockwise end,
                                callback = function()
                                    self.two_finger_rotation_clockwise = not self.two_finger_rotation_clockwise
                                    self.two_finger_rotation_counterclockwise = not self.two_finger_rotation_clockwise
                                    self:savePluginSettings()
                                end,
                            },
                            {
                                text = _("Two Finger gesture rotates counter-clockwise"),
                                checked_func = function() return self.two_finger_rotation_counterclockwise end,
                                callback = function()
                                    self.two_finger_rotation_counterclockwise = not self.two_finger_rotation_counterclockwise
                                    self.two_finger_rotation_clockwise = not self.two_finger_rotation_counterclockwise
                                    self:savePluginSettings()
                                end,
                            }
                        }
                    }
                },
                separator = true,
            })
            
            -- Add Free Zoom options
            table.insert(menu_items, 4, {
                text = _("Zoom settings"),
                sub_item_table = {
                    {
                        text = _("Spread-to-Zoom"),
                        checked_func = function() return self.zoom_spread_gesture_enabled end,
                        callback = function()
                            self.zoom_spread_gesture_enabled = not self.zoom_spread_gesture_enabled
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Hold-to-Zoom padding"),
                        sub_item_table = {
                            {
                                text = _("2% (Tight)"),
                                checked_func = function() return self.zoom_margin_percent == 0.02 end,
                                callback = function() self:setZoomMarginPercent(0.02) end,
                            },
                            {
                                text = _("5% (Normal)"),
                                checked_func = function() return self.zoom_margin_percent == 0.05 end,
                                callback = function() self:setZoomMarginPercent(0.05) end,
                            },
                            {
                                text = _("10% (Wide)"),
                                checked_func = function() return self.zoom_margin_percent == 0.10 end,
                                callback = function() self:setZoomMarginPercent(0.10) end,
                            },
                            {
                                text = _("20% (Context)"),
                                checked_func = function() return self.zoom_margin_percent == 0.20 end,
                                callback = function() self:setZoomMarginPercent(0.20) end,
                            },
                        }
                    },
                    {
                        text = _("Initial zoom level"),
                        sub_item_table = {
                            {
                                text = _("Fit to screen (1.0x)"),
                                checked_func = function() return self.zoom_initial_scale == 1.0 end,
                                callback = function() self:setZoomInitialScale(1.0) end,
                            },
                            {
                                text = _("Slight Zoom (1.2x)"),
                                checked_func = function() return self.zoom_initial_scale == 1.2 end,
                                callback = function() self:setZoomInitialScale(1.2) end,
                            },
                            {
                                text = _("Medium Zoom (1.5x)"),
                                checked_func = function() return self.zoom_initial_scale == 1.5 end,
                                callback = function() self:setZoomInitialScale(1.5) end,
                            },
                            {
                                text = _("Heavy Zoom (2.0x)"),
                                checked_func = function() return self.zoom_initial_scale == 2.0 end,
                                callback = function() self:setZoomInitialScale(2.0) end,
                            },
                        }
                    },
                },
                separator = true,
            })

            -- Add Panel Refresh options
            table.insert(menu_items, 5, {
                text = _("Panel Refresh settings"),
                sub_item_table = {
                    {
                        text = _("UI (Default)"),
                        checked_func = function() return self.refresh_type_ui end,
                        callback = function() 
                            self.refresh_type_ui = true
                            self.refresh_type_flash_ui = false
                            self.refresh_type_full = false
                            self:setRefreshMode("ui")
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Flash UI - Less Ghosting"),
                        checked_func = function() return self.refresh_type_flash_ui end,
                        callback = function() 
                            self.refresh_type_ui = false
                            self.refresh_type_flash_ui = true
                            self.refresh_type_full = false
                            self:setRefreshMode("flashui")
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Full Refresh - Slowest"),
                        checked_func = function() return self.refresh_type_full end,
                        callback = function() 
                            self.refresh_type_ui = false
                            self.refresh_type_flash_ui = false
                            self.refresh_type_full = true
                            self:setRefreshMode("full")
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Information about these options."),
                        keep_menu_open = true,
                        callback = function()
                            UIManager:show(InfoMessage:new{
                                text = _([[
UI (Default): Fastest, no screen flash. May leave faint ghosting from the previous panel on some devices.

Flash UI - Less Ghosting: Adds a quick full-screen flash before drawing the new panel, clearing most ghosting with only a small speed cost.

Full Refresh - Slowest: The strongest screen clear. Eliminates ghosting completely but is the slowest option.]]),
                            })
                        end,
                    },
                },
                separator = true,
            })
            
            -- Add other settings
            table.insert(menu_items, 6, {
                text = _("Other Settings"),
                sub_item_table = {
                    {
                        text = _("Open comics in panel view"),
                        checked_func = function() return self.auto_start_panel_view end,
                        callback = function()
                            self.auto_start_panel_view = not self.auto_start_panel_view
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Also open PDFs in panel view"),
                        enabled_func = function() return self.auto_start_panel_view end,
                        checked_func = function() return self.auto_start_pdf end,
                        callback = function()
                            self.auto_start_pdf = not self.auto_start_pdf
                            self:savePluginSettings()
                        end,
                        separator = true,
                    },
                    {
                        text = _("Show progress on top right tap"),
                        checked_func = function() return self.progress_tap_enabled end,
                        callback = function()
                            self.progress_tap_enabled = not self.progress_tap_enabled
                            logger.info("DynamicPanelZoom: Progress Tap Enabled to " .. tostring(self.progress_tap_enabled))
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Show quick menu on bottom right tap"),
                        checked_func = function() return self.quick_menu_tap_enabled end,
                        callback = function()
                            self.quick_menu_tap_enabled = not self.quick_menu_tap_enabled
                            logger.info("DynamicPanelZoom: Quick menu tap enabled: " .. tostring(self.quick_menu_tap_enabled))
                            self:savePluginSettings()
                        end,
                    },
                },
                separator = true,
            })

            -- Add Experimental features
            table.insert(menu_items, 7, {
                text = _("Experimental features"),
                sub_item_table = {
                    {
                        text = _("Experimental Panel Sorting (Z-pattern)"),
                        checked_func = function() return self.experimental_panel_sorting_enabled end,
                        callback = function()
                            self.experimental_panel_sorting_enabled = not self.experimental_panel_sorting_enabled
                            logger.info("DynamicPanelZoom: Experimental Panel Sorting set to " .. tostring(self.experimental_panel_sorting_enabled))
                            self:invalidatePanelCache()
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Yonkoma (4koma) layout"),
                        checked_func = function() return self.yonkoma_mode_enabled end,
                        callback = function()
                            self.yonkoma_mode_enabled = not self.yonkoma_mode_enabled
                            logger.info("DynamicPanelZoom: Yonkoma mode set to " .. tostring(self.yonkoma_mode_enabled))
                            self:invalidatePanelCache()
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Gutter-based panel detection"),
                        checked_func = function() return self.experimental_gutter_detection_enabled end,
                        callback = function()
                            self.experimental_gutter_detection_enabled = not self.experimental_gutter_detection_enabled
                            logger.info("DynamicPanelZoom: Gutter detection set to " .. tostring(self.experimental_gutter_detection_enabled))
                            self:invalidatePanelCache()
                            self:savePluginSettings()
                        end,
                    },
                    {
                        text = _("Gutter detection options"),
                        enabled_func = function() return self.experimental_gutter_detection_enabled end,
                        sub_item_table_func = function()
                            return GutterIntegration.menu(self)
                        end,
                    },
                },
                separator = true,
            })

            -- Add Reset defaults option
            table.insert(menu_items, 8, {
                text = _("Reset PanelZoom settings to default"),
                callback = function()
                    self:resetSettingsToDefault()
                end,
                separator = true,
            })
            
            return menu_items
        end
        
        logger.info("DynamicPanelZoom: Integrated reading direction options into panel zoom menu")
    end
end

function PanelZoomIntegration:setRefreshMode(refresh_mode)
    self.refresh_mode = refresh_mode;
end

function PanelZoomIntegration:getRefreshModeFromSettings()
    if self.refresh_type_full then
        self:setRefreshMode("full")
    elseif self.refresh_type_flash_ui then
        self:setRefreshMode("flashui")
    else
        -- Default to "ui" (covers refresh_type_ui = true, or nothing set yet)
        self:setRefreshMode("ui")
    end
end

function PanelZoomIntegration:showProgressTooltip()
    local doc = self.ui.document
    if not doc or not doc.getPageCount then return end

    local total = doc:getPageCount()
    if not total or total <= 0 then return end

    local current_page = self:getSafePageNumber()
    local percent = math.floor((current_page / total) * 100 + 0.5)

    UIManager:show(InfoMessage:new{
        text = string.format(_("%d%% complete (page %d of %d)"), percent, current_page, total),
        timeout = 1.5,
    })
end

-- Restore original panel zoom menu when plugin is disabled
function PanelZoomIntegration:restorePanelZoomMenu()
    -- Guard against multiple restoration calls
    if not self._original_genPanelZoomMenu then
        return -- Already restored or never stored
    end
    
    if self._original_genPanelZoomMenu and self.ui.highlight then
        self.ui.highlight.genPanelZoomMenu = self._original_genPanelZoomMenu
        self._original_genPanelZoomMenu = nil
        logger.info("DynamicPanelZoom: Restored original panel zoom menu")
    end
end

-- Refresh current panel if viewer is active (for reading direction changes)
function PanelZoomIntegration:refreshCurrentPanelIfActive()
    if self._current_imgviewer and self.integration_mode and #self.current_panels > 0 then
        logger.info("DynamicPanelZoom: Refreshing panel viewer with new reading direction")
        
        -- To ensure correct spatial flow, we must re-sort the panels
        -- by the new reading direction and map the current panel to its new index
        local old_panel = self.current_panels[self.current_panel_index]
        
        -- Import will automatically use the NEW reading direction and 
        -- either generate a new layout or pull it from the direction-specific cache.
        self:importToggleZoomPanels()
        
        -- Find the old panel in the newly sorted array so we stay on the same physical panel
        if old_panel and #self.current_panels > 0 then
            for i, p in ipairs(self.current_panels) do
                -- Compare coordinates (allowing tiny float variations)
                if math.abs(p.x - old_panel.x) < 0.001 and math.abs(p.y - old_panel.y) < 0.001 then
                    self.current_panel_index = i
                    break
                end
            end
        end
        
        -- Propagate reading direction immediately
        if self._current_imgviewer.updateReadingDirection then
            self._current_imgviewer:updateReadingDirection(self:getEffectiveReadingDirection())
        end
        self:displayCurrentPanel()
    end
end

-- Helper function: Calculate position to move panel center exactly to screen center
function PanelZoomIntegration:panelCenterToScreenPosition(panel, rect, dim, zoom)
    if not panel or not rect or not dim or not zoom then
        logger.warn("DynamicPanelZoom: Invalid parameters in panelCenterToScreenPosition")
        -- Fallback to screen center
        local screen_w = Screen:getWidth()
        local screen_h = Screen:getHeight()
        return {
            x = math.floor(screen_w / 2),
            y = math.floor(screen_h / 2),
        }
    end
    
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    -- Absolute panel center (page space) from normalized JSON coordinates
    local panel_cx = (panel.x + panel.w / 2) * dim.w
    local panel_cy = (panel.y + panel.h / 2) * dim.h

    -- Center inside rect (page space)
    local cx_in_rect = panel_cx - rect.x
    local cy_in_rect = panel_cy - rect.y

    -- Scaled center (screen space)
    local cx_screen = cx_in_rect * zoom
    local cy_screen = cy_in_rect * zoom

    -- Translation to move center to screen center
    return {
        x = math.floor(screen_w / 2 - cx_screen + 0.5),
        y = math.floor(screen_h / 2 - cy_screen + 0.5),
    }
end

return PanelZoomIntegration