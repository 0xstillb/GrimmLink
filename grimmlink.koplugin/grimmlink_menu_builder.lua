local M = {}

function M.install(Grimmlink, deps)
    local ConfirmBox, UIManager = deps.ConfirmBox, deps.UIManager
    local _, T, DEFAULTS = deps._, deps.T, deps.DEFAULTS
    local normalizeDeviceIdentityText = deps.normalizeDeviceIdentityText
    local normalizeUpdateChannel = deps.normalizeUpdateChannel
    local safeToString, shortPrefix = deps.safeToString, deps.shortPrefix
    local actions = deps.MenuActions

    function Grimmlink:installSettingsTab()
        local menu = self.ui and self.ui.menu
        if menu then menu.__grimmlink_owner = self end
        local function installOnMenuClass(MenuClass, class_label)
            if type(MenuClass) ~= "table" then
                return false
            end

            MenuClass.__grimmlink_tab_plugin = self
            if MenuClass.__grimmlink_tab_patched then
                return true
            end
            MenuClass.__grimmlink_tab_patched = true

            local orig_set_update_item_table = MenuClass.setUpdateItemTable
            MenuClass.setUpdateItemTable = function(menu_self)
                if type(orig_set_update_item_table) == "function" then
                    orig_set_update_item_table(menu_self)
                end

                local tabs = menu_self.tab_item_table
                if type(tabs) ~= "table" then return end
                for i = #tabs, 1, -1 do
                    if type(tabs[i]) == "table" and tabs[i]._grimmlink_settings_tab then
                        table.remove(tabs, i)
                    end
                end
                local plugin_self = menu_self.__grimmlink_owner or MenuClass.__grimmlink_tab_plugin
                if not plugin_self or plugin_self.settings_tab_enabled == false then return end
                local build_fn = plugin_self.buildTabItems
                if type(build_fn) ~= "function" then return end

                local ok_items, tab_items = pcall(build_fn, plugin_self)
                if not ok_items or type(tab_items) ~= "table" then
                    if plugin_self.logWarn then
                        plugin_self:logWarn("GrimmLink: failed to build settings tab (" .. safeToString(class_label) .. ")", tostring(tab_items))
                    end
                    return
                end

                local tab = { icon = "book.opened", text = _("GrimmLink"), _grimmlink_settings_tab = true }
                for i, item in ipairs(tab_items) do tab[i] = item end
                table.insert(tabs, 1, tab)
            end
            return true
        end

        local targets = {
            { label = "FileManagerMenu", modules = { "apps/filemanager/filemanagermenu" } },
            { label = "ReaderMenu", modules = { "apps/reader/modules/readermenu", "readermenu" } },
        }

        local installed_any = false
        for _, target in ipairs(targets) do
            local menu_class = nil
            for _, module_name in ipairs(target.modules or {}) do
                local ok_mod, mod = pcall(require, module_name)
                if ok_mod and type(mod) == "table" then
                    menu_class = mod
                    break
                end
            end
            if menu_class then
                installed_any = installOnMenuClass(menu_class, target.label) or installed_any
            else
                self:logDbg("GrimmLink: " .. safeToString(target.label) .. " unavailable; settings tab not installed for this menu")
            end
        end

        if not installed_any then
            self:logWarn("GrimmLink: no compatible menu class found for settings tab")
        end
        return installed_any
    end

    local function group(text, items, id)
        return { id = id, text = text, sub_item_table = items }
    end

    local function action(text, callback, id)
        return { id = id, text = text, callback = callback }
    end

    local function toggle(plugin, key, text, enabled)
        local function checked()
            if plugin[key] == nil then return DEFAULTS[key] == true end
            return plugin[key] == true
        end
        return {
            text = text, keep_menu_open = true, checked_func = checked, enabled_func = enabled,
            callback = function()
                if not plugin:saveSetting(key, not checked()) then
                    plugin:showMessage(_("Could not save setting."), 3)
                end
            end,
        }
    end

    local function numberOption(plugin, key, label, hint, minimum, maximum, afterSave)
        local function value() return tonumber(plugin[key]) or DEFAULTS[key] end
        return {
            text_func = function() return T(label, value()) end,
            callback = function()
                plugin:showNumberInput(T(label, value()), value(), hint, function(input)
                    local n = math.floor(tonumber(input) or DEFAULTS[key])
                    n = math.min(maximum, math.max(minimum, n))
                    if not plugin:saveSetting(key, n) then
                        plugin:showMessage(_("Could not save setting."), 3)
                    elseif afterSave then
                        afterSave(n)
                    end
                end)
            end,
        }
    end

    local function connectionMenu(p, paired)
        local device = group(_("Device Identity"), {
            { text_func = function()
                return T(_("Device Name: %1"), normalizeDeviceIdentityText(p.device_name, p:defaultDeviceName(), 80))
            end, callback = function() p:configureDeviceName() end },
            { text_func = function() return T(_("Device ID: %1"), shortPrefix(p.device_id, 16)) end,
                callback = function() p:configureDeviceId() end },
        })
        local account = {
            action(_("Pair Device"), function() p:showPairDevice() end),
            action(_("KOSync Login"), function() p:showSimpleConnect() end),
        }
        if paired then
            account[#account + 1] = action(_("Revoke Device"), function() p:disconnectReader() end)
        else
            account[#account + 1] = group(_("Advanced KOSync Settings"), {
                action(_("Setup Connection"), function() p:configureConnection() end),
                action(_("Local URL"), function() p:configureServerUrl() end),
                action(_("KOSync username"), function() p:configureUsername() end),
                action(_("KOSync password"), function() p:configurePassword() end),
                action(_("First Run Setup Wizard"), function() p:runFirstRunSetupWizard() end),
            })
        end
        local items = {
            { text_func = function() return T(_("Connection Mode: %1"), p.connection_mode or "auto") end,
                callback = function() p:selectConnectionMode() end },
            action(_("Remote URL"), function() p:configurePairedRemote() end),
            device,
        }
        if paired then
            items[#items + 1] = group(_("Change or Revoke Device"), account)
        else
            for i, item in ipairs(account) do table.insert(items, i, item) end
        end
        return group(_("Connection"), items, "connection")
    end

    local function shelfMenu(p, paired)
        local folder = group(_("Shelf Sync Download Directory"), {
            { text = _("Default (Auto)"), checked_func = function() return not p:isShelfDownloadDirectoryCustom() end,
                callback = function() p:setShelfDownloadDirectoryAuto() end },
            { text = _("Edit folder path"), checked_func = function() return p:isShelfDownloadDirectoryCustom() end,
                callback = function() p:configureDownloadDir() end },
        })
        local magic = {
            enabled_func = function() return (p:adapterFeatures() or {}).magicShelfSync ~= false end,
            text_func = function()
                return T(_("Separate magic shelf folder: %1"), p.use_separate_magic_download_dir and _("ON") or _("OFF"))
            end,
            sub_item_table = {
                { text_func = function() return p.use_separate_magic_download_dir and _("Turn OFF") or _("Turn ON") end,
                    callback = function() p:toggleSeparateMagicDownloadDirectory() end },
                action(_("Default (Auto)"), function() p:setSeparateMagicDownloadDirectoryDefault() end),
                action(_("Edit folder path"), function() p:selectSeparateMagicDownloadDirectory() end),
            },
        }
        local items = {
            toggle(p, "shelf_sync_enabled", _("Enable Shelf Sync")),
            group(_("Download Settings"), {
                folder, magic, toggle(p, "shelf_use_original_filename", _("Original Filenames")),
            }),
            group(_("Sync Behavior"), {
                toggle(p, "auto_sync_shelf_on_resume", _("Auto-sync on Resume")),
                toggle(p, "two_way_shelf_delete_sync", _("Two-way Delete Sync"), function()
                    return (p:adapterFeatures() or {}).regularShelfMembershipWrite ~= false
                end),
                toggle(p, "delete_sdr_on_book_delete", _("Delete .sdr on Remove")),
                toggle(p, "refresh_bookinfo_after_shelf_sync", _("Refresh Book Info After Download")),
                numberOption(p, "shelf_plan_batch_size", _("Planning Batch Size: %1"), _("Recommended: 40-120"), 10, 500),
                numberOption(p, "refresh_bookinfo_batch_size", _("Book Info Refresh Batch Size: %1"), _("Recommended: 10-40"), 1, 200),
                numberOption(p, "pending_shelf_removal_retry_cooldown_seconds", _("Removal retry delay: %1s"),
                    _("Recommended: 30"), 0, 86400, function(n)
                        if p.shelf_sync then p.shelf_sync.pending_shelf_removal_retry_cooldown_seconds = n end
                    end),
            }),
            { text = _("Force Full Sync"), enabled_func = function()
                return p.shelf_sync_enabled and not p._pending_job and not p:_isShelfSyncRunning()
            end, callback = function() p:syncShelfNow(false, { force_full = true }) end },
        }
        if paired then
            items[#items + 1] = action(_("Book Updates"), function() p:showBookUpdates() end)
            items[#items + 1] = action(_("Library Repair & Storage"), function() p:inspectLibrary() end)
        end
        return group(_("Shelf Sync"), items)
    end

    local function trackingMenu(p)
        local function metadataEnabled() return p.metadata_sync_enabled == true end
        return group(_("Progress & Tracking"), {
            toggle(p, "auto_pull_on_open", _("Check Progress on Open")),
            toggle(p, "auto_push_on_close", _("Send Progress on Close")),
            group(_("Metadata"), {
                toggle(p, "metadata_sync_enabled", _("Enable Metadata Sync")),
                toggle(p, "rating_sync_enabled", _("Sync Rating"), metadataEnabled),
                toggle(p, "annotations_sync_enabled", _("Sync Highlights / Notes"), metadataEnabled),
                toggle(p, "bookmarks_sync_enabled", _("Sync Bookmarks"), metadataEnabled),
            }),
            group(_("Network"), {
                { text = _("E-reader Friendly Mode"), keep_menu_open = true,
                    help_text = _("Queue offline progress, ask before enabling Wi-Fi, and sync pending items on reconnect."),
                    checked_func = function() return p:isEreaderFriendlyModeActive() end,
                    callback = function()
                        if p:isEreaderFriendlyModeActive() then p:disableEreaderFriendlyMode()
                        else p:applyEreaderFriendlyMode() end
                    end },
                toggle(p, "ask_wifi_before_sync", _("Ask Wi-Fi Before Manual Sync")),
                toggle(p, "sync_on_network_connected", _("Sync on Network Resume")),
                numberOption(p, "network_sync_cooldown_seconds", _("Network Sync Cooldown: %1s"), _("Recommended: 300"), 0, 86400),
            }),
        })
    end

    local function backupMenu(p)
        return group(_("Backup & Updates"), {
            action(_("Export Settings Backup"), function() p:exportSettingsBackup() end),
            action(_("Restore Settings Backup"), function() p:promptRestoreSettingsBackup() end),
            action(_("Check for Updates Now"), function() p:checkForUpdates(false) end),
            group(_("Auto Update"), {
                toggle(p, "auto_update_enabled", _("Enable Auto Update")),
                toggle(p, "check_update_on_startup", _("Check on Startup")),
                action(_("Update Channel"), function()
                    p:showTextInput(_("Update Channel"), p.update_channel, _("stable or prerelease"), false, function(value)
                        p:saveSetting("update_channel", normalizeUpdateChannel(value))
                    end)
                end),
            }),
        })
    end

    local function tabSetting(p)
        return {
            text = _("Settings Tab"),
            help_text = _("Show the GrimmLink tab after restart. Tools → GrimmLink remains available."),
            checked_func = function() return p.settings_tab_enabled end,
            callback = function()
                local visible = not p.settings_tab_enabled
                if not p:saveSetting("settings_tab_enabled", visible) then
                    p:showMessage(_("Could not save setting."), 3)
                    return
                end
                UIManager:show(ConfirmBox:new{
                    text = T(_("The GrimmLink settings tab will be %1 after restart.\n\nRestart now?"),
                        visible and _("shown") or _("hidden")),
                    ok_text = _("Restart"), cancel_text = _("Later"),
                    ok_callback = function()
                        if p.db and p.db.flush then pcall(p.db.flush, p.db) end
                        UIManager:restartKOReader()
                    end,
                })
            end,
        }
    end

    local function settingsMenu(p, paired)
        return group(_("Settings"), {
            connectionMenu(p, paired),
            shelfMenu(p, paired),
            trackingMenu(p),
            backupMenu(p),
            group(_("Advanced"), {
                toggle(p, "enabled", _("Enable GrimmLink")),
                tabSetting(p),
                group(_("Diagnostics"), actions:buildStatusItems(p, deps._gl_load_errors)),
                actions:buildMaintenanceItem(p),
            }),
        }, "settings")
    end

    local function libraryAction(p)
        local function needsShelves()
            return not p.shelf_sync_enabled or #p:getShelfSelections() == 0
        end
        return {
            id = "sync_shelf_now",
            text_func = function()
                if not p:isConnectionConfigured() then return _("Connect to GrimmLink") end
                return needsShelves() and _("My Shelves") or _("Sync Shelves")
            end,
            callback = function()
                if not p:isConnectionConfigured() then return p:showConnectChoices() end
                if needsShelves() then return p:showMyShelves() end
                p:onGrimmLinkSyncShelf()
            end,
        }
    end

    function Grimmlink:buildTabItems()
        if not actions then
            return { action(_("Load Errors"), function()
                self:showMessage(table.concat(deps._gl_load_errors or {}, "\n"), 8)
            end) }
        end
        local reading = actions:isReaderBookContext(self)
        local paired = self:activePair() ~= nil
        local cache = self._tab_item_cache
        if cache and cache.reading == reading and cache.paired == paired and cache.enabled == self.enabled then
            return cache.items
        end
        local items = {}
        if self.enabled then
            if reading then
                items[1] = action(_("Sync Reading Progress"), function() self:manualPullProgress() end, "sync_reading_progress")
                items[2] = actions:buildBookItem(self)
            else
                items[1] = libraryAction(self)
                items[2] = action(_("Continue Reading"), function() self:showContinueReading() end, "continue_reading")
            end
            items[3] = action(_("Sync Center"), function() self:showSyncCenter() end, "sync_center")
        end
        items[#items + 1] = settingsMenu(self, paired)
        self._tab_item_cache = { reading = reading, paired = paired, enabled = self.enabled, items = items }
        return items
    end

    function Grimmlink:addToMainMenu(menu_items)
        -- TouchMenu resolves the live context on entry. Older menus use the static list.
        menu_items.grimmlink = {
            text = _("GrimmLink"), sorting_hint = "tools",
            sub_item_table = self:buildTabItems(),
            sub_item_table_func = function() return self:buildTabItems() end,
        }
    end

    function Grimmlink:clearTabItemsCache()
        self._tab_item_cache = nil
    end
end

return M
