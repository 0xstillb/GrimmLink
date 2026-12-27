local M = {}

function M.install(Grimmlink, deps)
    deps = deps or {}
    local ButtonDialog = deps.ButtonDialog
    local InfoMessage = deps.InfoMessage
    local UIManager = deps.UIManager
    local bit = deps.bit
    local json = deps.json
    local _ = deps._
    local T = deps.T
    local DEFAULTS = deps.DEFAULTS
    local FIXED_PAGE_FORMATS = deps.FIXED_PAGE_FORMATS
    local REFLOWABLE_FORMATS = deps.REFLOWABLE_FORMATS
    local absDifference = deps.absDifference
    local cloneTable = deps.cloneTable
    local formatTimestamp = deps.formatTimestamp
    local isNonEmpty = deps.isNonEmpty
    local isNumericOnlyToken = deps.isNumericOnlyToken
    local maybeNumber = deps.maybeNumber
    local normalizePercent = deps.normalizePercent
    local nowUtc = deps.nowUtc
    local safeDispatchEvent = deps.safeDispatchEvent
    local safeMethodCall = deps.safeMethodCall
    local safeToString = deps.safeToString
    local sanitizeTitle = deps.sanitizeTitle
    local tryReadSetting = deps.tryReadSetting

function Grimmlink:getBookType(file_path)
    local extension = safeToString(file_path):match("^.+%.(.+)$")
    if not extension then
        return "EPUB"
    end

    extension = extension:upper()
    if extension == "PDF" then
        return "PDF"
    end
    if extension == "CBZ" or extension == "CBR" or extension == "CB7" then
        return "CBX"
    end
    if extension == "DJVU" or extension == "DJV" then
        return "DJVU"
    end
    if extension == "MOBI" then
        return "MOBI"
    end
    if extension == "AZW" or extension == "AZW3" then
        return "AZW3"
    end
    if extension == "FB2" then
        return "FB2"
    end
    if extension == "HTML" or extension == "HTM" then
        return "HTML"
    end
    if extension == "TXT" then
        return "TXT"
    end
    if extension == "DOCX" then
        return "DOCX"
    end
    return "EPUB"
end

function Grimmlink:normalizeFormatToken(value)
    if value == nil then
        return nil
    end
    local token = safeToString(value):gsub("^%s+", ""):gsub("%s+$", "")
    if token == "" then
        return nil
    end
    token = token:upper()
    if token == "CBZ" or token == "CBR" or token == "CB7" then
        return "CBX"
    end
    return token
end

function Grimmlink:isFixedPageFormat(file_path, book_type, file_format)
    local format = self:normalizeFormatToken(file_format)
        or self:normalizeFormatToken(book_type)
        or self:normalizeFormatToken(self:getBookType(file_path))
    return format ~= nil and FIXED_PAGE_FORMATS[format] == true
end

function Grimmlink:isReflowableFormat(file_path, book_type, file_format)
    if self:isFixedPageFormat(file_path, book_type, file_format) then
        return false
    end
    local format = self:normalizeFormatToken(file_format)
        or self:normalizeFormatToken(book_type)
        or self:normalizeFormatToken(self:getBookType(file_path))
    if format == nil then
        return true
    end
    if REFLOWABLE_FORMATS[format] == true then
        return true
    end
    return not FIXED_PAGE_FORMATS[format]
end

function Grimmlink:calculateBookHash(file_path)
    local file = io.open(file_path, "rb")
    if not file then
        self:logWarn("GrimmLink: unable to open file for hashing")
        return nil
    end

    local ok, sha2 = pcall(require, "ffi/sha2")
    if not ok or not sha2 or not sha2.md5 then
        file:close()
        self:logErr("GrimmLink: ffi/sha2.md5 unavailable")
        return nil
    end

    local file_size = file:seek("end")
    file:seek("set", 0)

    local base = 1024
    local block_size = 1024
    local chunks = {}

    for i = -1, 10 do
        local position = bit.lshift(base, 2 * i)
        if position >= file_size then
            break
        end
        file:seek("set", position)
        local chunk = file:read(block_size)
        if chunk then
            chunks[#chunks + 1] = chunk
        end
    end

    file:close()
    return sha2.md5(table.concat(chunks))
end

function Grimmlink:getCurrentPageInfo()
    local document = self.ui and self.ui.document or nil
    if not document then
        return nil, nil
    end

    local paging = self.ui and self.ui.paging
    local current_page = paging and tonumber(paging.current_page)
    if current_page == nil and self.view and self.view.state and self.view.state.page then
        current_page = tonumber(self.view.state.page)
    end
    if current_page == nil and paging then
        current_page = safeMethodCall(paging, "getCurrentPage")
    end
    if current_page == nil then
        current_page = safeMethodCall(document, "getCurrentPage")
    end

    local total_pages = safeMethodCall(document, "getPageCount")
    current_page = maybeNumber(current_page)
    total_pages = maybeNumber(total_pages)
    return current_page, total_pages
end

function Grimmlink:getCurrentProgressSnapshot(file_hash, file_path, book_id, book_file_id)
    local current_page, total_pages = self:getCurrentPageInfo()
    local document = self.ui and self.ui.document or nil
    local file_format = self:getBookType(file_path)
    local is_fixed_page = self:isFixedPageFormat(file_path, file_format, file_format)
    local is_reflowable = self:isReflowableFormat(file_path, file_format, file_format)
    local allow_reflowable_percentage = self.send_reflowable_percentage == true
    local raw_location = nil

    if document then
        local position = safeMethodCall(document, "getCurrentPos")
        local xpointer = safeMethodCall(document, "getXPointer")
        if is_fixed_page and current_page and file_format == "PDF" then
            raw_location = tostring(current_page)
        else
            raw_location = xpointer
            if raw_location == nil then
                raw_location = safeMethodCall(document, "getCurrentLocation")
            end
            if raw_location == nil then
                raw_location = position
            end
            if is_reflowable and isNumericOnlyToken(raw_location) then
                raw_location = nil
            end
        end
    end

    if (raw_location == nil or (is_reflowable and isNumericOnlyToken(raw_location))) and self.ui and self.ui.doc_settings then
        local last_xpointer = tryReadSetting(self.ui.doc_settings, "last_xpointer")
        if isNonEmpty(last_xpointer) and (not is_reflowable or not isNumericOnlyToken(last_xpointer)) then
            raw_location = last_xpointer
        end
    end
    if raw_location == nil then
        if is_fixed_page and current_page then
            raw_location = current_page
        end
    end

    local percentage = nil
    if current_page and total_pages and total_pages > 0 and (is_fixed_page or allow_reflowable_percentage) then
        percentage = normalizePercent(current_page / total_pages)
    end

    local snapshot = {
        timestamp = nowUtc(),
        document = file_hash or file_path,
        bookHash = file_hash,
        bookId = book_id,
        bookFileId = book_file_id,
        fileFormat = file_format,
        bookType = file_format,
        progress = safeToString(raw_location),
        location = safeToString(raw_location),
        percentage = percentage,
        currentPage = current_page,
        totalPages = total_pages,
        device = self.device_name,
        deviceId = self.device_id,
        file_path = file_path,
    }

    if snapshot.progress == "" and snapshot.currentPage and is_fixed_page then
        snapshot.progress = tostring(snapshot.currentPage)
    end
    if snapshot.location == "" and snapshot.progress ~= "" then
        snapshot.location = snapshot.progress
    end

    return snapshot
end

function Grimmlink:normalizeRemoteProgress(remote_progress)
    if not remote_progress or type(remote_progress) ~= "table" then
        return nil
    end

    local normalized = cloneTable(remote_progress)
    normalized.bookHash = normalized.bookHash or normalized.document
    normalized.bookId = maybeNumber(normalized.bookId)
    normalized.bookFileId = maybeNumber(normalized.bookFileId or normalized.book_file_id)
    normalized.percentage = remote_progress.percentageIsPercent
        and tonumber(normalized.percentage) or normalizePercent(normalized.percentage)
    normalized.currentPage = maybeNumber(normalized.currentPage)
    normalized.totalPages = maybeNumber(normalized.totalPages)
    normalized.timestamp = maybeNumber(normalized.timestamp or normalized.updatedAt)
    normalized.deviceId = normalized.deviceId or normalized.device_id
    normalized.bookType = normalized.bookType or normalized.fileFormat
    normalized.fileFormat = normalized.fileFormat and tostring(normalized.fileFormat):upper() or nil
    normalized.location = isNonEmpty(normalized.location) and tostring(normalized.location)
        or (isNonEmpty(normalized.progress) and tostring(normalized.progress) or nil)
    normalized.progress = isNonEmpty(normalized.progress) and tostring(normalized.progress)
        or normalized.location
    normalized.source = normalized.source or normalized.device or normalized.fileFormat
    return self:applyFormatProgressPolicy(normalized)
end

function Grimmlink:applyFormatProgressPolicy(snapshot)
    if not snapshot or type(snapshot) ~= "table" then
        return snapshot
    end

    if self:isReflowableFormat(snapshot.file_path, snapshot.bookType, snapshot.fileFormat) then
        if self.send_reflowable_percentage ~= true then
            snapshot.percentage = nil
        end
        snapshot.cfi = nil
    end

    return snapshot
end

function Grimmlink:hasMeaningfulProgress(snapshot)
    return (snapshot and (
        snapshot.percentage ~= nil
        or isNonEmpty(snapshot.location)
        or isNonEmpty(snapshot.progress)
        or snapshot.currentPage ~= nil
    )) and true or false
end

-- KOReader and the Adapter can spell the same first node as p[1] or p.
-- Only the open document can resolve different paths and character offsets.
local function sameXPointer(plugin, a, b)
    if type(a) ~= "string" or type(b) ~= "string"
        or a:sub(1, 1) ~= "/" or b:sub(1, 1) ~= "/" then return false end
    if a == b then return true end
    local document = plugin.ui and plugin.ui.document
    return safeMethodCall(document, "compareXPointers", a, b) == 0
end

function Grimmlink:progressDifferenceExceeded(left, right)
    if not left or not right then
        return false
    end

    local left_reflowable = self:isReflowableFormat(left.file_path, left.bookType, left.fileFormat)
    local right_reflowable = self:isReflowableFormat(right.file_path, right.bookType, right.fileFormat)
    local both_reflowable = left_reflowable and right_reflowable

    if not both_reflowable then
        local percent_delta = absDifference(left.percentage, right.percentage) or 0
        if percent_delta >= (tonumber(self.threshold_percent) or DEFAULTS.threshold_percent) then
            return true
        end

        if left.currentPage ~= nil and right.currentPage ~= nil then
            local page_delta = math.abs((tonumber(left.currentPage) or 0) - (tonumber(right.currentPage) or 0))
            if page_delta >= (tonumber(self.threshold_pages) or DEFAULTS.threshold_pages) then
                return true
            end
        end
    end

    if isNonEmpty(left.location) and isNonEmpty(right.location) and tostring(left.location) ~= tostring(right.location) then
        if both_reflowable and sameXPointer(self, left.location, right.location) then return false end
        return true
    end

    return false
end

function Grimmlink:buildStoredLocalSnapshot(state)
    if not state then
        return nil
    end
    return {
        progress = state.local_progress,
        location = state.local_location,
        percentage = state.local_percentage,
        currentPage = state.local_current_page,
        totalPages = state.local_total_pages,
        timestamp = state.local_timestamp,
        bookType = state.book_type,
        fileFormat = state.book_type,
        file_path = state.file_path,
    }
end

function Grimmlink:buildStoredRemoteSnapshot(state)
    if not state then
        return nil
    end
    return {
        progress = state.remote_progress,
        location = state.remote_location,
        percentage = state.remote_percentage,
        currentPage = state.remote_current_page,
        totalPages = state.remote_total_pages,
        timestamp = state.remote_timestamp,
        device = state.remote_device,
        deviceId = state.remote_device_id,
        source = state.remote_source,
        bookType = state.book_type,
        fileFormat = state.book_type,
        file_path = state.file_path,
    }
end

function Grimmlink:compareOpenProgress(local_snapshot, remote_snapshot, state)
    if not self:hasMeaningfulProgress(remote_snapshot) then
        return "none"
    end

    if not self:hasMeaningfulProgress(local_snapshot) then
        return "remote_newer"
    end

    if not state then
        if self:progressDifferenceExceeded(local_snapshot, remote_snapshot) then
            return "remote_newer"
        end
        return "same"
    end

    local previous_local = self:buildStoredLocalSnapshot(state)
    local previous_remote = self:buildStoredRemoteSnapshot(state)

    if not self:progressDifferenceExceeded(local_snapshot, remote_snapshot) then
        return "same"
    end

    local local_changed = previous_local and self:progressDifferenceExceeded(local_snapshot, previous_local) or false
    local remote_changed = previous_remote and self:progressDifferenceExceeded(remote_snapshot, previous_remote) or false

    if (not previous_local and not previous_remote) or (not local_snapshot.timestamp or not remote_snapshot.timestamp) then
        return "conflict"
    end

    if local_changed and remote_changed then
        return "conflict"
    end

    if remote_changed and not local_changed then
        return "remote_newer"
    end

    if local_changed and not remote_changed then
        return "local_newer"
    end

    if (remote_snapshot.timestamp or 0) > (local_snapshot.timestamp or 0) then
        return "remote_newer"
    end

    return "local_newer"
end

function Grimmlink:rememberLocalSnapshot(file_hash, snapshot, action)
    if not self.db or not file_hash or not snapshot then
        return
    end

    if self.saveReadingPoint and action ~= "open-local" and action ~= "manual-pull" then
        self:saveReadingPoint(file_hash, snapshot)
    end
    self.db:upsertLocalProgressState(file_hash, {
        file_path = snapshot.file_path,
        book_id = snapshot.bookId,
        document = snapshot.document,
        book_type = snapshot.bookType or snapshot.fileFormat,
        progress = snapshot.progress,
        location = snapshot.location,
        percentage = snapshot.percentage,
        current_page = snapshot.currentPage,
        total_pages = snapshot.totalPages,
        timestamp = snapshot.timestamp,
        last_action = action,
    })
end

function Grimmlink:rememberRemoteSnapshot(file_hash, snapshot, action)
    if not self.db or not file_hash or not snapshot then
        return
    end

    self.db:upsertRemoteProgressState(file_hash, {
        file_path = snapshot.file_path,
        book_id = snapshot.bookId,
        document = snapshot.document,
        book_type = snapshot.bookType or snapshot.fileFormat,
        progress = snapshot.progress,
        location = snapshot.location,
        percentage = snapshot.percentage,
        current_page = snapshot.currentPage,
        total_pages = snapshot.totalPages,
        device = snapshot.device,
        device_id = snapshot.deviceId or snapshot.device_id,
        source = snapshot.source,
        timestamp = snapshot.timestamp,
        last_action = action,
    })
end

function Grimmlink:getRemotePageTarget(remote_snapshot)
    if not remote_snapshot then
        return nil
    end
    if remote_snapshot.currentPage then
        return tonumber(remote_snapshot.currentPage)
    end
    local numeric_progress = isNonEmpty(remote_snapshot.progress) and tonumber(remote_snapshot.progress) or nil
    if numeric_progress then
        return numeric_progress
    end
    local numeric_location = isNonEmpty(remote_snapshot.location) and tonumber(remote_snapshot.location) or nil
    if numeric_location then
        return numeric_location
    end
    return nil
end

local function isPdfSnapshot(plugin, snapshot)
    return plugin:normalizeFormatToken(snapshot.fileFormat) == "PDF"
        or plugin:normalizeFormatToken(snapshot.bookType) == "PDF"
        or plugin:getBookType(snapshot.file_path) == "PDF"
end

local function visiblePdfPage(plugin)
    local view = plugin.ui and plugin.ui.view
    return view and view.state and tonumber(view.state.page)
end

function Grimmlink:jumpToPage(page_number, require_visible)
    local page = tonumber(page_number)
    if not page or page < 1 or page >= math.huge or page % 1 ~= 0 then
        return false
    end

    local current, total = self:getCurrentPageInfo()
    if total and total > 0 and page > total then return false end
    local function pageReached(current_page)
        current_page = current_page or self:getCurrentPageInfo()
        local visible_page = require_visible and visiblePdfPage(self)
        return current_page == page and (not visible_page or visible_page == page)
    end
    if pageReached(current) then return true end

    local ui = self.ui
    if not ui then return false end
    safeMethodCall(ui.link, "addCurrentLocationToStack")
    if require_visible then
        local result, ok = safeMethodCall(ui.paging, "onGotoPage", page)
        if ok and result ~= false then return pageReached() end
    end
    local event_result, event_ok = safeDispatchEvent(ui, "GotoPage", page)
    if event_ok and event_result ~= false and pageReached() then return true end

    local candidates = {
        { ui.paging, "onGotoPage" },
        { ui.paging, "gotoPage" },
        { ui.paging, "goToPage" },
        { ui, "onGotoPage" },
        { ui.document, "gotoPage" },
        { ui.document, "goToPage" },
        { ui.rolling, "gotoPage" },
        { ui.rolling, "goToPage" },
    }
    for _, candidate in ipairs(candidates) do
        local result, ok = safeMethodCall(candidate[1], candidate[2], page)
        if ok and result ~= false and pageReached() then return true end
    end

    return false
end

function Grimmlink:jumpToLocation(location, opts)
    opts = opts or {}
    if location == nil or tostring(location) == "" then
        return false
    end

    local numeric_page = nil
    if opts.allow_numeric_page ~= false then
        numeric_page = tonumber(location)
    end
    if numeric_page then
        return self:jumpToPage(numeric_page)
    end

    safeMethodCall(self.ui and self.ui.link, "addCurrentLocationToStack")
    local event_result, event_ok = safeDispatchEvent(self.ui, "GotoXPointer", tostring(location))
    if event_ok and event_result ~= false then
        return true
    end

    local candidates = {
        { self.ui and self.ui.document, "gotoPos" },
        { self.ui and self.ui.document, "gotoPosition" },
        { self.ui and self.ui.document, "gotoXPointer" },
        { self.ui and self.ui.rolling, "gotoPos" },
        { self.ui and self.ui.rolling, "gotoPosition" },
        { self.ui and self.ui.rolling, "gotoXPointer" },
    }

    for _, candidate in ipairs(candidates) do
        local result, ok = safeMethodCall(candidate[1], candidate[2], tostring(location))
        if ok and result ~= false then
            return true
        end
    end

    return false
end

function Grimmlink:applyRemoteProgress(remote_snapshot)
    if not remote_snapshot then
        return false
    end

    self._last_progress_apply_error = nil
    local file_format = remote_snapshot.fileFormat and tostring(remote_snapshot.fileFormat):upper() or nil
    local book_type = remote_snapshot.bookType or file_format
    if isPdfSnapshot(self, remote_snapshot) then
        local page = self:getRemotePageTarget(remote_snapshot)
        if not page then
            self._last_progress_apply_error = _("Remote progress did not include a PDF page.")
            return false
        end
        if self:jumpToPage(page, true) then return true end
        self._last_progress_apply_error = T(_("Failed to jump to remote PDF page %1"), tostring(page))
        return false
    end

    if self:isReflowableFormat(remote_snapshot.file_path, book_type, file_format) then
        local location_value = isNonEmpty(remote_snapshot.location) and tostring(remote_snapshot.location) or nil
        local progress_value = isNonEmpty(remote_snapshot.progress) and tostring(remote_snapshot.progress) or nil
        local location_is_native = location_value and not isNumericOnlyToken(location_value)
        local progress_is_native = progress_value and not isNumericOnlyToken(progress_value)
        local native_location = location_is_native and location_value
            or (progress_is_native and progress_value or nil)
        if not isNonEmpty(native_location) then
            self._last_progress_apply_error = _("No KOReader-native location available for this book.")
            return false
        end
        if self:jumpToLocation(native_location, { allow_numeric_page = false }) then
            return true
        end
        return false
    end

    if isNonEmpty(remote_snapshot.location) and self:jumpToLocation(remote_snapshot.location) then
        return true
    end

    if remote_snapshot.currentPage and self:jumpToPage(remote_snapshot.currentPage) then
        return true
    end

    local _, total_pages = self:getCurrentPageInfo()
    if remote_snapshot.percentage and total_pages and total_pages > 0 then
        local page = math.max(1, math.floor((total_pages * remote_snapshot.percentage / 100) + 0.5))
        if self:jumpToPage(page) then
            return true
        end
    end

    return false
end

local function progressPageLabel(snapshot)
    if not snapshot.currentPage then return _("unknown") end
    if not snapshot.totalPages then return tostring(snapshot.currentPage) end
    return string.format("%s / %s", snapshot.currentPage, snapshot.totalPages)
end

function Grimmlink:sourceLabel(snapshot)
    if snapshot and type(snapshot.device) == "string" and isNonEmpty(snapshot.device) then
        return snapshot.device
    end
    if snapshot and isNonEmpty(snapshot.source) then
        return snapshot.source
    end
    return _("KOReader")
end

function Grimmlink:buildConflictDialogText(local_snapshot, remote_snapshot)
    local local_percent = local_snapshot.percentage and string.format("%.1f%%", local_snapshot.percentage) or _("unknown")
    local remote_percent = remote_snapshot.percentage and string.format("%.1f%%", remote_snapshot.percentage) or _("unknown")
    local local_page = progressPageLabel(local_snapshot)
    local remote_page = progressPageLabel(remote_snapshot)
    return table.concat({
        _("Found different reading positions"),
        "",
        _("Local:"),
        T(_("- progress: %1"), local_percent),
        T(_("- page: %1"), local_page),
        T(_("- updated: %1"), formatTimestamp(local_snapshot.timestamp)),
        T(_("- device: %1"), local_snapshot.device or _("unknown")),
        "",
        _("Remote:"),
        T(_("- progress: %1"), remote_percent),
        T(_("- page: %1"), remote_page),
        T(_("- updated: %1"), formatTimestamp(remote_snapshot.timestamp)),
        T(_("- source: %1"), self:sourceLabel(remote_snapshot)),
    }, "\n")
end

local delivery = require("grimmlink_delivery")
local function reviewed(plugin, hash)
    if delivery.reviewed(plugin.api, hash) and plugin.schedulePendingSync then
        plugin:schedulePendingSync("confirm position review", 0.5)
    end
end

local function isConflict(response)
    return type(response) == "table" and (response.conflictDetected == true or response.status == "conflict")
end

function Grimmlink:isProgressPaused(file_hash)
    return self.db and self.db.isProgressPaused and self.db:isProgressPaused(file_hash) or false
end

function Grimmlink:pauseProgress(file_hash, payload)
    if not self.db or not self.db.upsertPendingProgress then return false end
    local ok, encoded = pcall(json.encode, payload)
    if ok and self.db:upsertPendingProgress(file_hash, encoded, true) then return true end
    self:logWarn("GrimmLink could not persist a progress conflict")
    return false
end

local function samePosition(a, b)
    if a.fileFormat ~= b.fileFormat then return false end
    if a.fileFormat == "PDF" or a.fileFormat == "CBX" or a.fileFormat == "DJVU" then
        return a.currentPage ~= nil and a.currentPage == b.currentPage
    end
    return a.location ~= nil and a.location == b.location
end

function Grimmlink:sendReviewedProgress(session, local_snapshot, remote)
    local hash = local_snapshot.bookHash
    if not session or session ~= self.current_session or session.file_hash ~= hash
        or not self:isTrackingEnabled(hash, session.file_path) then return end
    local current = self:getCurrentProgressSnapshot(hash, session.file_path, session.book_id, session.book_file_id)
    if not samePosition(current, local_snapshot) then
        self:manualPullProgress()
        return
    end
    if not self:isOnline() or not self:refreshApiClient() then
        self:showMessage(_("Offline. Progress stays paused until you review it again."), 4)
        return
    end
    local payload = self:prepareNativeProgressPayload(current)
    payload.reviewed = true
    payload.expectedRevision = remote.revision
    payload.expectedUpdatedAt = remote.bookUpdatedAt
    self:runAdapterRequest(function(api)
        if not remote.revision then
            -- Older V2 servers can only check timestamps. Re-read the exact locator first.
            local ok, latest, code = api:getProgress(hash)
            if not ok then return false, latest, code end
            if latest.timestamp ~= remote.timestamp or not samePosition(latest, remote) then
                return true, { conflictDetected = true }, code
            end
        end
        local ok, response, code = api:updateProgress(payload)
        return ok or isConflict(response), response, code
    end, function(ok, response)
        if session ~= self.current_session then return end
        if isConflict(response) then
            self:showMessage(_("Remote progress changed. Review both positions again."), 3)
            self:manualPullProgress()
        elseif ok then
            reviewed(self, hash)
            self.db:deletePendingProgressByHash(hash)
            self:rememberLocalSnapshot(hash, current, "keep-local")
            self:rememberRemoteSnapshot(hash, current, "keep-local")
            self:showMessage(_("Local position synced"), 2)
        else
            self:showMessage(_("Progress is still paused. Use Sync Reading Progress to review it again."), 4)
        end
    end, nil, false, true, "progress_review")
end

function Grimmlink:showProgressConflictDialog(file_hash, local_snapshot, remote_snapshot)
    if self._progress_conflict_dialog then
        pcall(UIManager.close, UIManager, self._progress_conflict_dialog)
        self._progress_conflict_dialog = nil
    end

    local dialog
    local function close_dialog()
        if dialog then
            pcall(UIManager.close, UIManager, dialog)
        end
        if self._progress_conflict_dialog == dialog then
            self._progress_conflict_dialog = nil
        end
    end
    local session = self.current_session
    local document = self.ui and self.ui.document
    local is_pdf = isPdfSnapshot(self, remote_snapshot)
    local function apply_remote()
        if self.current_session ~= session or not self.ui or self.ui.document ~= document then return end
        if self.saveReadingPoint then self:saveReadingPoint(file_hash, local_snapshot) end
        local applied = self:applyRemoteProgress(remote_snapshot)
        if is_pdf and self.file_logger and type(self.file_logger.saveSyncReport) == "function" then
            local report = table.concat({
                "GrimmLink sync",
                "Operation: pdf_jump",
                "Result: " .. (applied and "success" or "failed"),
                "Target page: " .. tostring(self:getRemotePageTarget(remote_snapshot) or "unknown"),
                "Paging state: " .. tostring(self:getCurrentPageInfo() or "unknown"),
                "Visible page: " .. tostring(visiblePdfPage(self) or "unknown"),
            }, "\n")
            pcall(self.file_logger.saveSyncReport, self.file_logger, report)
        end
        if applied then
            reviewed(self, file_hash)
            if self.db and self.db.deletePendingProgressByHash then self.db:deletePendingProgressByHash(file_hash) end
            self:rememberRemoteSnapshot(file_hash, remote_snapshot, "remote-use")
            self:rememberLocalSnapshot(file_hash, remote_snapshot, "remote-use")
        else
            local message = self._last_progress_apply_error or _("Failed to jump to remote position")
            self._last_progress_apply_error = nil
            self:showMessage(message, 4)
        end
    end
    local function remote_action()
        close_dialog()
        if is_pdf and UIManager and type(UIManager.nextTick) == "function" then
            UIManager:nextTick(apply_remote)
        else
            apply_remote()
        end
    end
    local local_action = function()
        close_dialog()
        if self.current_session ~= session or not self.ui or self.ui.document ~= document then return end
        if self:isProgressPaused(file_hash) then
            local confirm
            confirm = ButtonDialog:new{
                title = _("Replace the server position with the position on this device?"),
                buttons = {{
                    { text = _("Send Local"), callback = function()
                        UIManager:close(confirm)
                        self:sendReviewedProgress(session, local_snapshot, remote_snapshot)
                    end },
                    { text = _("Cancel"), callback = function() UIManager:close(confirm) end },
                }},
            }
            UIManager:show(confirm)
            return
        end
        self:rememberLocalSnapshot(file_hash, local_snapshot, "keep-local")
    end
    local ignore_action = function()
        close_dialog()
    end

    dialog = ButtonDialog:new{
        title = self:buildConflictDialogText(local_snapshot, remote_snapshot),
        buttons = {
            {
                {
                    text = _("Keep Local"),
                    callback = local_action,
                },
                {
                    text = _("Use Remote"),
                    callback = remote_action,
                },
                {
                    text = self:isProgressPaused(file_hash) and _("Decide Later") or _("Ignore this time"),
                    callback = ignore_action,
                },
            },
        },
    }
    self._progress_conflict_dialog = dialog
    UIManager:show(dialog)
    return dialog
end

function Grimmlink:classifyApiOutcome(code, response)
    if code == 404 then
        return "http_404", "permanent_not_found"
    end
    if code == 400 or code == 415 or code == 422 then
        return "http_" .. tostring(code), "permanent_invalid"
    end
    if code and code >= 500 then
        return "http_" .. tostring(code), "transient_http"
    end
    local response_text = safeToString(response):lower()
    if response_text:find("unsupported_format", 1, true) then
        return "http_415", "permanent_invalid"
    end
    if response_text:find("not found", 1, true) then
        return "http_404", "permanent_not_found"
    end
    return "unknown", "transient_unknown"
end

function Grimmlink:prepareNativeProgressPayload(snapshot)
    local payload = {
        document = snapshot.document,
        bookHash = snapshot.bookHash,
        bookId = snapshot.bookId,
        bookFileId = snapshot.bookFileId,
        fileFormat = snapshot.fileFormat,
        progress = snapshot.progress,
        location = snapshot.location,
        percentage = snapshot.percentage,
        currentPage = snapshot.currentPage,
        totalPages = snapshot.totalPages,
        device = snapshot.device,
        deviceId = snapshot.deviceId,
        timestamp = snapshot.timestamp,
    }
    self:applyFormatProgressPolicy(payload)
    return payload
end

function Grimmlink:queueProgressSnapshot(snapshot, payload)
    if not self.db or not self.offline_queue_enabled or not snapshot or not snapshot.bookHash then
        return false
    end

    local encoded = payload
    if type(encoded) ~= "string" then
        local ok, json_payload = pcall(json.encode, payload or self:prepareNativeProgressPayload(snapshot))
        if not ok then
            self:logErr("GrimmLink failed to encode pending progress payload")
            return false
        end
        encoded = json_payload
    end
    return self.db:upsertPendingProgress(snapshot.bookHash, encoded) ~= false
end

function Grimmlink:pushProgressSnapshot(snapshot, reason, silent)
    if not snapshot or not snapshot.bookHash then
        return false
    end
    if not self:isTrackingEnabled(snapshot.bookHash, snapshot.file_path) then
        if not silent then
            self:showTrackingDisabledMessage()
        end
        return false
    end

    if self:isProgressPaused(snapshot.bookHash) then
        if not silent then
            if self.current_session and self.current_session.file_hash == snapshot.bookHash then
                self:manualPullProgress()
            else
                self:showMessage(_("Open this book and pull progress to resolve the conflict."), 4)
            end
        end
        return false
    end
    if not self:isApiReady({ "updateProgress" }) then
        self:queueProgressSnapshot(snapshot, self:prepareNativeProgressPayload(snapshot))
        return false
    end
    if not self:refreshApiClient() then
        return false
    end
    if not self:isOnline() then
        self:queueProgressSnapshot(snapshot, self:prepareNativeProgressPayload(snapshot))
        if not silent then
            self:showMessage(_("Saved progress to offline queue"), 2)
        end
        return false
    end

    local payload = self:prepareNativeProgressPayload(snapshot)
    local success, response, code = self.api:updateProgress(payload)
    if code==202 and type(response)=="table" and response.status=="queued" then
        self:queueProgressSnapshot(snapshot,payload)
        self:rememberLocalSnapshot(snapshot.bookHash,snapshot,"adapter-queued")
        if not silent then self:showMessage(_("Adapter accepted the position. Waiting for Grimmory."),4) end
        return false
    end
    if isConflict(response) then
        delivery.rememberConflict(self.api, snapshot.bookHash, response)
        self:pauseProgress(snapshot.bookHash, payload)
        if not silent then self:showMessage(_("Progress paused. Use Sync Reading Progress to review both positions."), 4) end
        return false
    end
    if success then
        if self.db and self.db.deletePendingProgressByHash then self.db:deletePendingProgressByHash(snapshot.bookHash) end
        self:rememberLocalSnapshot(snapshot.bookHash, snapshot, reason or "progress-push")
        self:rememberRemoteSnapshot(snapshot.bookHash, snapshot, reason or "progress-push")
        if self.db and type(self.db.setProgressLastAction) == "function" then
            self.db:setProgressLastAction(snapshot.bookHash, reason or "progress-push")
        end
        return true
    end

    local _api_error, api_error_class = self:classifyApiOutcome(code, response)
    self:logWarn("GrimmLink progress push failed:", tonumber(code) or "transport", api_error_class)
    if not self.api.device_token and (api_error_class == "permanent_not_found" or api_error_class == "permanent_invalid") then
        if not silent then
            self:showMessage(T(_("Progress sync failed:\n%1"), safeToString(response)), 4)
        end
        return false
    end

    self:queueProgressSnapshot(snapshot, payload)
    if not silent then
        self:showMessage(T(_("Progress sync failed:\n%1"), safeToString(response)), 4)
    end
    return false
end

function Grimmlink:syncPendingProgress(silent, limit, manual, request_api)
    local paused = 0
    local synced = 0
    local failed = 0
    if not self.db then
        return synced, failed
    end
    if not self:isOnline() then
        return synced, failed
    end

    if not self:isApiReady({ "updateProgress" }) then
        return synced, failed
    end
    if not self:refreshApiClient() then
        return synced, failed
    end
    local api = request_api or self.api
    local retries = manual and (api.manual_retries or {}) or nil
    delivery.flushReviews(api)
    local pending = self.db:getPendingProgress(limit or 100)
    local now = nowUtc()

    local function retryDelaySeconds(retry_count)
        local count = tonumber(retry_count) or 0
        local delay = 30 * (2 ^ math.min(count, 5))
        if delay > 3600 then
            delay = 3600
        end
        return delay
    end

    for _index, item in ipairs(pending) do
        if not self:isTrackingEnabled(item.file_hash, nil) then
            -- Keep queued rows for this book untouched while tracking is disabled.
        else
            local can_try = true
            if not manual and item.last_retry_at and (now - tonumber(item.last_retry_at)) < retryDelaySeconds(item.retry_count) then
                can_try = false
            end

            if can_try then
                local sent_payload = item.payload_json
                local ok, payload = pcall(json.decode, sent_payload)
                if not ok or type(payload) ~= "table" then
                    if self.db.pausePendingProgress then
                        self.db:pausePendingProgress(item.id, item.file_hash)
                    else
                        self.db:incrementPendingProgressRetry(item.id, sent_payload)
                    end
                    failed = failed + 1
                else
                    local success, response, code = api:updateProgress(payload, retries)
                    if isConflict(response) then delivery.rememberConflict(api, item.file_hash, response) end
                    -- A previous delivery may already have written this page.
                    -- Only reconcile an exact match read back from Grimmory.
                    local confirmed
                    if isConflict(response) and response.conflictReason == "position_changed"
                        and api.device_token and api.getProgress and payload.fileFormat == "PDF"
                        and payload.bookHash == item.file_hash and tonumber(payload.currentPage) then
                        local ok_read, remote = api:getProgress(item.file_hash)
                        if ok_read and type(remote) == "table" and remote.source == "book-api"
                            and remote.bookHash == item.file_hash and samePosition(payload, remote) then
                            confirmed, success = remote, true
                        end
                    end

                    if code==202 and type(response)=="table" and response.status=="queued" then
                        self._adapter_accepted=(self._adapter_accepted or 0)+1
                        -- Keep this exact request until the Adapter returns the final receipt.
                        if not silent then self:showMessage(_("Position queued on Adapter"),2) end
                    elseif not confirmed and isConflict(response) then
                        local stored
                        if self.db.pausePendingProgress then
                            stored = self.db:pausePendingProgress(item.id, item.file_hash)
                        else
                            stored = self:pauseProgress(item.file_hash, payload)
                        end
                        if stored then
                            paused = paused + 1
                        else
                            self.db:incrementPendingProgressRetry(item.id, sent_payload)
                            failed = failed + 1
                        end
                    elseif success then
                        local removed, reason = self.db:deletePendingProgress(item.id, sent_payload)
                        if removed then
                            if confirmed then delivery.reviewed(api, item.file_hash) end
                            synced = synced + 1
                            self:rememberLocalSnapshot(item.file_hash, {
                                file_path = payload.file_path,
                                bookId = payload.bookId,
                                document = payload.document,
                                bookType = payload.bookType or payload.fileFormat,
                                progress = payload.progress,
                                location = payload.location,
                                percentage = tonumber(payload.percentage),
                                currentPage = payload.currentPage,
                                totalPages = payload.totalPages,
                                timestamp = payload.timestamp or nowUtc(),
                            }, "queued-progress-pushed")
                            self:rememberRemoteSnapshot(item.file_hash, confirmed or {
                                bookId = payload.bookId,
                                document = payload.document,
                                bookType = payload.bookType or payload.fileFormat,
                                progress = payload.progress,
                                location = payload.location,
                                percentage = tonumber(payload.percentage),
                                currentPage = payload.currentPage,
                                totalPages = payload.totalPages,
                                device = payload.device,
                                deviceId = payload.deviceId or payload.device_id,
                                timestamp = payload.timestamp or nowUtc(),
                            }, "queued-progress-pushed")
                        elseif reason ~= "superseded" then
                            failed = failed + 1
                        end
                    else
                        local _api_error, api_error_class = self:classifyApiOutcome(code, response)
                        if not api.device_token and (api_error_class == "permanent_not_found" or api_error_class == "permanent_invalid") then
                            self.db:deletePendingProgress(item.id, sent_payload)
                        else
                            self.db:incrementPendingProgressRetry(item.id, sent_payload)
                        end
                        failed = failed + 1
                    end
                end
            end
        end
    end

    if not silent and (synced > 0 or failed > 0) then
        self:showMessage(T(_("Pending progress sync\nSynced: %1\nFailed: %2"), synced, failed), 3)
    end
    return synced, failed, paused
end

function Grimmlink:resolveBookByHash(file_path, file_hash, silent)
    if not file_hash then
        return nil
    end

    local cached = self.db and self.db:getBookByHash(file_hash) or nil
    if cached and cached.book_id then
        return cached
    end

    if not self:isOnline() then
        if self.db and file_path and file_path ~= "" then
            self.db:saveBookCache(file_path, file_hash, nil, sanitizeTitle(file_path), nil)
        end
        return cached
    end

    if not self:isApiReady({ "getBookByHash" }) or not self:refreshApiClient() then
        return cached
    end
    local success, book, code = self.api:getBookByHash(file_hash)
    if success and book and book.id then
        if self.db then
            self.db:saveBookCache(file_path or sanitizeTitle(file_hash), file_hash, tonumber(book.id), book.title, book.author)
        end
        return {
            file_path = file_path,
            file_hash = file_hash,
            book_id = tonumber(book.id),
            bookFileId = maybeNumber(book.bookFileId or book.book_file_id),
            book_file_id = maybeNumber(book.bookFileId or book.book_file_id),
            title = book.title,
            author = book.author,
        }
    end

    if self.db and file_path and file_path ~= "" then
        self.db:saveBookCache(file_path, file_hash, nil, sanitizeTitle(file_path), nil)
    end
    if not silent then
        self:showMessage(_("No Grimmory match found for this book hash"), 4)
    end
    return nil
end

function Grimmlink:resolveBookByFilePath(file_path)
    if not self.db or not file_path or file_path == "" then
        return nil
    end

    local cached = self.db:getBookByFilePath(file_path)
    if cached and cached.book_id then
        return cached
    end

    local shelf_entry = self.db:getShelfSyncEntryByLocalPath(file_path)
    if shelf_entry and shelf_entry.book_id then
        self.db:saveBookCache(
            file_path,
            cached and cached.file_hash or "",
            shelf_entry.book_id,
            shelf_entry.remote_title or sanitizeTitle(file_path),
            shelf_entry.remote_author
        )
        return {
            file_path = file_path,
            file_hash = cached and cached.file_hash or nil,
            book_id = tonumber(shelf_entry.book_id),
            title = shelf_entry.remote_title,
            author = shelf_entry.remote_author,
        }
    end

    return cached
end

function Grimmlink:shouldPushProgress(current_snapshot, state, reason)
    if reason == "manual" or reason == "close" or reason == "suspend" then
        return true
    end

    if not state then
        return self:hasMeaningfulProgress(current_snapshot)
    end

    local previous_local = self:buildStoredLocalSnapshot(state)
    if not previous_local then
        return self:hasMeaningfulProgress(current_snapshot)
    end

    if self:progressDifferenceExceeded(current_snapshot, previous_local) then
        return true
    end

    local minutes_threshold = tonumber(self.threshold_minutes) or DEFAULTS.threshold_minutes
    if state.local_timestamp and current_snapshot.timestamp then
        if (current_snapshot.timestamp - state.local_timestamp) >= (minutes_threshold * 60) then
            return true
        end
    end

    return false
end


local function reconcilePausedEpub(plugin, hash, current, remote)
    if current.fileFormat ~= "EPUB" or remote.fileFormat ~= "EPUB"
        or not sameXPointer(plugin, current.location, remote.location) then return false end
    local item = plugin.db:getPausedProgress(hash)
    if not item then return false end
    local ok, payload = pcall(json.decode, item.payload_json)
    if not ok or type(payload) ~= "table" or payload.bookHash ~= hash or payload.fileFormat ~= "EPUB"
        or not sameXPointer(plugin, current.location, payload.location) then return false end
    -- A newer queued snapshot must survive a late response.
    if not plugin.db:deletePendingProgress(item.id, item.payload_json, hash) then return false end
    reviewed(plugin, hash)
    return true
end

function Grimmlink:finishProgressPull(context, state, response, code, manual, already_normalized)
    local session = context.session
    if not session or self.current_session ~= session then
        return
    end

    local success, remote, normalize_code
    if already_normalized then
        success, remote, normalize_code = true, response, code
    else
        success, remote, normalize_code = self.api:normalizeProgressResponse(context.file_hash, response, code)
    end
    if not success then
        local _api_error, api_error_class = self:classifyApiOutcome(normalize_code, remote)
        if manual and api_error_class ~= "permanent_not_found" then
            self:showMessage(T(_("Remote progress fetch failed:\n%1"), safeToString(remote)), 4)
        elseif manual and api_error_class == "permanent_not_found" then
            self:showMessage(_("No remote progress found for this book"), 3)
        end
        return
    end

    local remote_snapshot = self:normalizeRemoteProgress(remote)
    if not remote_snapshot then
        if manual then
            self:showMessage(_("No remote progress found for this book"), 3)
        end
        return
    end

    remote_snapshot.bookHash = context.file_hash
    remote_snapshot.bookId = remote_snapshot.bookId or context.book_id
    remote_snapshot.bookFileId = remote_snapshot.bookFileId or context.book_file_id
    remote_snapshot.fileFormat = remote_snapshot.fileFormat or self:getBookType(context.file_path)
    remote_snapshot.bookType = remote_snapshot.bookType or remote_snapshot.fileFormat
    remote_snapshot.document = remote_snapshot.document or context.file_hash
    remote_snapshot.file_path = context.file_path
    remote_snapshot.source = remote_snapshot.source or remote_snapshot.device or "KOReader"
    self:applyFormatProgressPolicy(remote_snapshot)

    local local_snapshot = self:getCurrentProgressSnapshot(
        context.file_hash,
        context.file_path,
        context.book_id,
        context.book_file_id
    )
    local comparison_local = cloneTable(local_snapshot)
    if state and state.local_timestamp then
        comparison_local.timestamp = state.local_timestamp
    end
    self:rememberLocalSnapshot(context.file_hash, local_snapshot, manual and "manual-pull" or "open-local")
    self:rememberRemoteSnapshot(context.file_hash, remote_snapshot, manual and "manual-pull" or "open-remote")

    local decision = self:compareOpenProgress(comparison_local, remote_snapshot, state)
    local paused = self:isProgressPaused(context.file_hash)
    if paused and decision == "same" and reconcilePausedEpub(self, context.file_hash, local_snapshot, remote_snapshot) then
        paused = false
    end
    if paused or decision == "remote_newer" or decision == "conflict"
        or (manual and decision == "local_newer") then
        if not paused then
            self:pauseProgress(context.file_hash, self:prepareNativeProgressPayload(local_snapshot))
        end
        local function show_conflict_dialog()
            if self.current_session == session then
                self:showProgressConflictDialog(context.file_hash, local_snapshot, remote_snapshot)
            end
        end
        if UIManager and type(UIManager.scheduleIn) == "function" then
            UIManager:scheduleIn(0.1, show_conflict_dialog)
        else
            show_conflict_dialog()
        end
    elseif manual then
        self:showMessage(_("Reading progress is already up to date"), 3)
    end
end

local function showProgressPullWait(pending)
    if pending.loading_widget or not InfoMessage or not UIManager then return end
    local widget = InfoMessage:new{ text = _("Pulling remote progress...") }
    pending.dismissed = false
    pending.loading_widget = widget
    widget.dismiss_callback = function()
        pending.loading_widget = nil
        pending.dismissed = true
    end
    UIManager:show(widget)
end

local function closeProgressPullWait(pending)
    local widget = pending.loading_widget
    if not widget then return end
    pending.loading_widget = nil
    widget.dismiss_callback = nil
    UIManager:close(widget)
end

function Grimmlink:startProgressPull(context, manual, on_done)
    if not context or not context.session or self.current_session ~= context.session then
        return false
    end
    local session = context.session
    if session.progress_pull then
        local pending = session.progress_pull
        pending.manual = pending.manual or manual
        pending.on_done = pending.on_done or on_done
        if manual then showProgressPullWait(pending) end
        return true
    end
    -- Progress is keyed by the content hash. A cached/resolved book ID is useful
    -- metadata, but must not block pulls when the hash is already known.
    if not self.db or not context.file_hash or context.file_hash == "" then
        if manual then
            self:showMessage(_("Book not registered on server"), 3)
        end
        return false
    end
    if not self:isTrackingEnabled(context.file_hash, context.file_path) then
        if manual then
            self:showTrackingDisabledMessage()
        end
        return false
    end
    if not self:isOnline() then
        if manual then
            self:showMessage(_("Not connected to server"), 3)
        end
        return false
    end
    if not self:isApiReady({ "getProgress" }) then
        if manual then
            self:showMessage(_("Progress sync is unavailable"), 4)
        end
        return false
    end
    if not self:refreshApiClient() then
        return false
    end

    local state = self.db:getProgressState(context.file_hash)
    local timeout = math.max(tonumber(self.api.timeout) or 25, 15)
    local pending = { manual = manual, on_done = on_done }
    session.progress_pull = pending
    if manual then showProgressPullWait(pending) end
    self:runAdapterRequest(function(api)
        return api:getProgress(context.file_hash, timeout)
    end, function(success, response, code)
        closeProgressPullWait(pending)
        if session.progress_pull ~= pending then
            return
        end
        session.progress_pull = nil
        if self.current_session ~= session then
            return
        end
        if pending.dismissed then
            if pending.on_done then pending.on_done() end
            return
        end
        if success == false then
            local _api_error, api_error_class = self:classifyApiOutcome(code, response)
            self:logWarn("GrimmLink progress pull failed:", tonumber(code) or "transport")
            if pending.manual then
                if code == 404 and self:isProgressPaused(context.file_hash) then
                    local dialog
                    dialog = ButtonDialog:new{
                        title = _("No remote position remains. Discard the paused upload and resume future syncs? Your local reading position will stay unchanged."),
                        buttons = {{
                            { text = _("Resume Sync"), callback = function()
                                UIManager:close(dialog)
                                if session == self.current_session then
                                    reviewed(self, context.file_hash)
                                    self.db:deletePendingProgressByHash(context.file_hash)
                                end
                            end },
                            { text = _("Decide Later"), callback = function() UIManager:close(dialog) end },
                        }},
                    }
                    UIManager:show(dialog)
                elseif api_error_class == "permanent_not_found" then
                    self:showMessage(_("No remote progress found for this book"), 3)
                elseif safeToString(response):lower():find("timeout", 1, true) then
                    self:showMessage(_("Remote progress timed out. Try again."), 4)
                else
                    self:showMessage(T(_("Remote progress fetch failed:\n%1"), safeToString(response)), 4)
                end
            end
        elseif success then
            self:finishProgressPull(context, state, response, code, pending.manual, true)
        end
        if pending.on_done then
            pending.on_done()
        end
    end, nil, false, true, "progress_pull")
    return true
end

function Grimmlink:maybePullRemoteProgress(file_hash, file_path, book_id, book_file_id, on_done)
    if not self.db or not self.auto_pull_on_open or not file_hash or file_hash == "" then
        return
    end
    if not self:isTrackingEnabled(file_hash, file_path) then
        return
    end
    if not self:isOnline() then
        return
    end
    local session = self.current_session
    if not session or session.file_hash ~= file_hash then
        return
    end
    return self:startProgressPull({
        session = session,
        file_hash = file_hash,
        file_path = file_path,
        book_id = book_id,
        book_file_id = book_file_id,
    }, false, on_done)
end

function Grimmlink:manualPullProgress()
    local session = self.current_session
    if not session then
        self:showMessage(_("No book currently open"), 3)
        return
    end
    local context = {
        session = session,
        file_hash = session.file_hash,
        file_path = session.file_path,
        book_id = session.book_id,
        book_file_id = session.book_file_id,
    }
    local function start()
        if self.current_session == session then
            self:startProgressPull(context, true)
        end
    end
    if UIManager and type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(0.1, start)
    else
        start()
    end
end

end

return M
